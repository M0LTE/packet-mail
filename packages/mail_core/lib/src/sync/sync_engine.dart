import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:ax25/ax25.dart';
import 'package:drift/drift.dart';

import '../address.dart';
import '../driver.dart';
import '../message.dart';
import '../problems.dart';
import '../store/mail_store.dart';
import '../transport/ax25_transport.dart';
import '../transport/line_session.dart';
import '../transport/radio_connection.dart';

/// Returns a driver that is connected and logged in for [connection]. If it
/// fails, it must clean up after itself and throw.
typedef DriverFactory = Future<MailDriver> Function(Connection connection);

final _random = Random.secure();
const _bidChars = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ';

/// A new bulletin or message ID for something we send: 12 letters and
/// digits, so a retry can't make a second copy.
String newBid() => String.fromCharCodes([for (var i = 0; i < 12; i++) _bidChars.codeUnitAt(_random.nextInt(36))]);

/// What one sync session did.
class SyncResult {
  SyncResult({
    this.newMessages = 0,
    this.newBulletins = 0,
    this.sent = 0,
    this.failed = 0,
    this.held = 0,
    this.deleted = 0,
    this.notes = const [],
    this.error,
    this.connected = true,
  });

  final int newMessages;
  final int newBulletins;
  final int sent;

  /// Recipients the BBS refused.
  final int failed;

  /// Recipients left in the outbox because no home BBS is known.
  final int held;

  /// Messages killed on the BBS and removed here.
  final int deleted;

  /// Things the user should know, in plain words.
  final List<String> notes;

  /// What stopped the session, in plain words, or null if it finished.
  final String? error;

  /// False when the session never got as far as logging in.
  final bool connected;

  bool get ok => error == null;

  /// One or two plain sentences, as shown against the connection.
  String get summary {
    final done = [
      if (newMessages > 0) _count(newMessages, 'new message'),
      if (newBulletins > 0) _count(newBulletins, 'new bulletin'),
      if (sent > 0) '$sent sent',
      if (failed > 0) '$failed could not be sent',
      if (held > 0) '$held waiting for an address',
      if (deleted > 0) '$deleted deleted',
    ];
    final doneText = done.isEmpty ? null : '${done.join(', ')}.';
    final notesText = notes.map(_sentence).join(' ');
    if (error != null) {
      if (!connected) return 'Could not connect. ${_sentence(error!)}';
      return [
        'Sync stopped: ${_sentence(error!)}',
        if (doneText != null) 'Before that: $doneText',
        if (notesText.isNotEmpty) notesText,
      ].join(' ');
    }
    return [doneText == null ? 'No new mail.' : _capitalise(doneText), if (notesText.isNotEmpty) notesText].join(' ');
  }

  static String _count(int n, String noun) => '$n $noun${n == 1 ? '' : 's'}';
  static String _capitalise(String s) => s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}';
  static String _sentence(String s) {
    final t = s.trim();
    return t.endsWith('.') || t.endsWith('!') || t.endsWith('?') ? t : '$t.';
  }
}

/// What asking White Pages everywhere found.
class HomeBbsAnswer {
  const HomeBbsAnswer({this.home, this.from, this.asked = const [], this.failed = const {}});

  /// The home BBS, such as GB7XYZ.#42.GBR.EURO, or null if nobody knew.
  final String? home;

  /// The name of the connection that knew it.
  final String? from;

  /// The names of the connections asked.
  final List<String> asked;

  /// What went wrong asking, by connection name.
  final Map<String, Object> failed;
}

/// Runs sync sessions: one login per session, everything done, then
/// disconnect. The same logic serves every driver. See docs/plan.md, Sync rules.
///
/// Each step stores its changes as it goes, so a session that fails part way
/// keeps what it had already done. Only one session runs per connection at a
/// time; opening a message waits for a sync on its connection to finish.
/// Connections with the same BBS type, login name and BBS callsign are one
/// account reached two ways, and a BBS refuses a second login, so their
/// sessions take turns too. Until the BBS callsign is known, connections
/// with the same login that don't know it yet take turns.
class SyncEngine {
  SyncEngine(
    this.store,
    this.connect, {
    DateTime Function()? clock,
    Set<DriverCapability> Function(String bbsType)? capabilitiesOf,
  }) : _clock = clock ?? DateTime.now,
       _capabilitiesOf = capabilitiesOf ?? ((_) => DriverCapability.values.toSet());

  final MailStore store;
  final DriverFactory connect;
  final DateTime Function() _clock;

  /// What a connection's BBS can do, known without connecting.
  final Set<DriverCapability> Function(String bbsType) _capabilitiesOf;

  final _running = <int, Future<SyncResult>>{};
  final _queues = <int, Future<void>>{};

  /// The last session queued per account, keyed by BBS type and login name.
  final _accounts = <String, Future<void>>{};

  /// Connections whose running session has already read its outbox.
  final _outboxRead = <int>{};

  /// The session queued to run after the current one, by connection.
  final _next = <int, Future<SyncResult>>{};

  /// Syncs one connection. Never throws: what went wrong is in the result.
  /// A second call while one is running joins it, unless that session has
  /// already read its outbox: then one more session runs after it, so
  /// anything queued since is sent. Calls in the meantime share that one.
  Future<SyncResult> sync(int connectionId) {
    final running = _running[connectionId];
    if (running == null) {
      return _running[connectionId] = _exclusive(connectionId, () => _sync(connectionId)).whenComplete(() {
        _running.remove(connectionId);
      });
    }
    if (!_outboxRead.contains(connectionId)) return running;
    return _next[connectionId] ??= running.then((_) {
      _next.remove(connectionId);
      return sync(connectionId);
    });
  }

  /// Runs [work], such as merging two connections, when no session is
  /// running on either connection or their account.
  Future<T> whileIdle<T>(int first, int second, Future<T> Function() work) =>
      _queued(second, () => _exclusive(first, work));

  /// Runs [work] after anything already queued on the connection and its account.
  Future<T> _exclusive<T>(int connectionId, Future<T> Function() work) =>
      _queued(connectionId, () => _asAccount(connectionId, work));

  /// Runs [work] after anything already queued on the connection.
  Future<T> _queued<T>(int connectionId, Future<T> Function() work) {
    final result = (_queues[connectionId] ?? Future<void>.value()).then((_) => work());
    final done = result.then<void>((_) {}, onError: (Object _) {});
    _queues[connectionId] = done;
    done.then((_) {
      if (identical(_queues[connectionId], done)) _queues.remove(connectionId);
    });
    return result;
  }

  /// Runs [work] after any session on the same account has finished.
  Future<T> _asAccount<T>(int connectionId, Future<T> Function() work) async {
    final c = await (store.select(store.connections)..where((c) => c.id.equals(connectionId))).getSingleOrNull();
    if (c == null) return work();
    final key = '${c.bbsType} ${c.loginName.trim().toUpperCase()} ${c.bbsCall?.toUpperCase() ?? '?'}';
    final before = _accounts[key] ?? Future<void>.value();
    final done = Completer<void>();
    _accounts[key] = done.future;
    try {
      await before;
      return await work();
    } finally {
      done.complete();
      if (identical(_accounts[key], done.future)) _accounts.remove(key);
    }
  }

  Future<SyncResult> _sync(int connectionId) async {
    final s = _Session();
    MailDriver? driver;
    Connection? connection;
    try {
      connection = await _connection(connectionId);
      driver = await connect(connection);
      s.connected = true;
      await _sendOutbox(driver, connection, s);
      await _resolveHeldElsewhere(driver, connection, s);
      await _applyKills(driver, connection, s);
      await _listPersonal(driver, connection, s);
      // Over radio only headers are fetched at sync; bodies wait until opened.
      final radio = connection.isRadio;
      if (!radio && connection.personalDownload == 'atSync') await _downloadPersonal(driver, connection);
      if (driver.capabilities.contains(DriverCapability.listSent)) await _listSent(driver, connection);
      if (driver.capabilities.contains(DriverCapability.bulletins)) {
        await _listBulletins(driver, connection, s);
        if (!radio) await _downloadSubscribed(driver, connection, s);
      }
    } catch (e) {
      final first = connection == null ? null : (await store.addressesOf(connection.id)).firstOrNull;
      final radio = connection?.isRadio ?? false;
      final host = first?.host ?? (radio ? connection?.kissHost ?? connection?.name : connection?.name) ?? '';
      final port = first?.port ?? (radio ? connection?.kissPort ?? 0 : 0);
      s.error = connection != null && !s.connected
          ? describeConnectionProblem(e, host: host, port: port)
          : describeError(e);
    } finally {
      _outboxRead.remove(connectionId);
      if (driver != null) await _quietly(driver.disconnect);
    }
    final result = s.result();
    await (store.update(store.connections)..where((c) => c.id.equals(connectionId))).write(ConnectionsCompanion(
      lastSyncAt: Value(_clock()),
      lastSyncResult: Value(result.summary),
      // Which address answered is only known when one did.
      lastVia: s.connected ? const Value.absent() : const Value(null),
    ));
    return result;
  }

  /// Returns a message's text, downloading it if the app doesn't have it yet
  /// (on BPQ that marks it read on the BBS). Marks it read here either way.
  Future<String> openMessage(int messageId) async =>
      _exclusive((await _message(messageId)).connectionId, () => _open(messageId));

  Future<String> _open(int messageId) async {
    final message = await _message(messageId);
    var body = message.body;
    if (body == null) {
      final driver = await connect(await _connection(message.connectionId));
      try {
        final read = await driver.read(message.bbsNumber);
        await _storeBody(message, read, driver);
        body = read.body;
      } finally {
        await _quietly(driver.disconnect);
      }
    }
    await (store.update(store.messages)..where((m) => m.id.equals(messageId)))
        .write(const MessagesCompanion(read: Value(true)));
    return body;
  }

  /// Returns the text of mail we sent as the BBS lists it, downloading it
  /// the first time. Reading our own mail changes nothing on the BBS.
  Future<String> openSent(int sentId) async {
    Future<SentListing> row() => (store.select(store.sentListings)..where((t) => t.id.equals(sentId))).getSingle();
    return _exclusive((await row()).connectionId, () async {
      final m = await row();
      if (m.body != null) return m.body!;
      final driver = await connect(await _connection(m.connectionId));
      try {
        final read = await driver.read(m.bbsNumber);
        await (store.update(store.sentListings)..where((t) => t.id.equals(sentId))).write(SentListingsCompanion(
          body: Value(read.body),
          routing: Value(read.routing.isEmpty ? null : read.routing.join('\n')),
          bid: Value(read.bid.isEmpty ? null : read.bid),
          date: _readDate(read),
        ));
        return read.body;
      } finally {
        await _quietly(driver.disconnect);
      }
    });
  }

  /// Asks White Pages on [connectionId] for [callsign]'s home BBS. Returns
  /// the full address, or null if the BBS doesn't know it. Throws
  /// [UnsupportedError] if the BBS has no White Pages. Changes nothing here:
  /// the caller decides whether to keep the answer.
  Future<String?> lookUpHomeBbs(int connectionId, String callsign) =>
      _exclusive(connectionId, () async {
        final driver = await connect(await _connection(connectionId));
        try {
          if (!driver.capabilities.contains(DriverCapability.whitePagesLookup)) {
            throw UnsupportedError('This BBS has no White Pages lookup.');
          }
          final found = (await driver.lookUpHomeBbs(callsign.toUpperCase()))?.trim().toUpperCase();
          if (found == null || found.isEmpty) return null;
          final parsed = MailAddress.parse('${callsign.toUpperCase()}@$found');
          return parsed.address?.at != null && !parsed.problems.any((p) => p.blocking) ? found : null;
        } finally {
          await _quietly(driver.disconnect);
        }
      });

  /// Asks White Pages on every connection that has it, all at once, for
  /// [callsign]'s home BBS, for the user's Look up. The first answer wins.
  /// Each logs in, so sync never calls this.
  Future<HomeBbsAnswer> lookUpHomeBbsEverywhere(String callsign) async {
    final call = callsign.trim().toUpperCase();
    final all = await (store.select(store.connections)..orderBy([(c) => OrderingTerm(expression: c.name)])).get();
    final ask = [
      for (final c in all)
        if (_capabilitiesOf(c.bbsType).contains(DriverCapability.whitePagesLookup)) c,
    ];
    final asked = [for (final c in ask) c.name];
    if (ask.isEmpty) return HomeBbsAnswer(asked: asked);
    final done = Completer<HomeBbsAnswer>();
    final failed = <String, Object>{};
    var left = ask.length;
    for (final c in ask) {
      lookUpHomeBbs(c.id, call)
          .then<String?>(
            (home) => home,
            onError: (Object e) {
              failed[c.name] = e;
              return null;
            },
          )
          .then((home) {
            left--;
            if (done.isCompleted) return;
            if (home != null) {
              done.complete(HomeBbsAnswer(home: home, from: c.name, asked: asked, failed: failed));
            } else if (left == 0) {
              done.complete(HomeBbsAnswer(asked: asked, failed: failed));
            }
          });
    }
    return done.future;
  }

  /// Gives a held copy the home BBS [homeBbs]: puts it back in the queue
  /// with the full address, and saves the home BBS in the address book
  /// unless the user's own entry already has one. Other copies held for the
  /// same callsign go back in the queue too. Returns what is wrong with
  /// [homeBbs] in plain words, or null when done; the caller then syncs.
  Future<String?> fixHeld(int recipientId, String homeBbs) async {
    final r = await (store.select(store.outgoingRecipients)..where((t) => t.id.equals(recipientId))).getSingleOrNull();
    if (r == null || r.state != 'held') return 'This message is no longer waiting.';
    final call = r.address.split('@').first.trim().toUpperCase();
    final home = homeBbs.trim().toUpperCase();
    if (home.isEmpty) return 'Enter their home BBS.';
    if (home.contains('@')) return 'Just the part after @.';
    final parsed = MailAddress.parse('$call@$home');
    final problems = parsed.problems.where((p) => p.blocking).toList();
    final to = parsed.address;
    final at = to?.at;
    if (to == null || at == null || problems.isNotEmpty) {
      return problems.isEmpty ? 'That does not look like a home BBS.' : problems.first.message;
    }
    await store.transaction(() async {
      await (store.update(store.outgoingRecipients)..where((t) => t.id.equals(recipientId))).write(
        OutgoingRecipientsCompanion(
          address: Value(to.toString()),
          state: const Value('queued'),
          note: const Value(null),
        ),
      );
      final existing = await (store.select(store.contacts)..where((c) => c.callsign.equals(call))).getSingleOrNull();
      if (existing == null) {
        if (isCallsign(call)) {
          await store
              .into(store.contacts)
              .insert(
                ContactsCompanion.insert(
                  callsign: call,
                  homeBbs: Value(at.toString()),
                  source: 'typed',
                  edited: const Value(true),
                ),
              );
        }
      } else if (!(existing.edited || existing.source == 'typed') || (existing.homeBbs?.trim() ?? '').isEmpty) {
        await (store.update(store.contacts)..where((c) => c.callsign.equals(call))).write(
          ContactsCompanion(homeBbs: Value(at.toString()), edited: const Value(true)),
        );
      }
    });
    await releaseHeld(call);
    return null;
  }

  /// Puts copies held for a bare [callsign] back in the queue, so the next
  /// sync tries again, for example once the address book knows its home BBS.
  /// Returns how many were released.
  Future<int> releaseHeld(String callsign) => (store.update(store.outgoingRecipients)
        ..where((r) => r.state.equals('held') & r.address.upper().equals(callsign.trim().toUpperCase())))
      .write(const OutgoingRecipientsCompanion(state: Value('queued'), note: Value(null)));

  Future<Message> _message(int id) => (store.select(store.messages)..where((m) => m.id.equals(id))).getSingle();

  Future<Connection> _connection(int id) =>
      (store.select(store.connections)..where((c) => c.id.equals(id))).getSingle();

  // Outbox

  Future<void> _sendOutbox(MailDriver driver, Connection connection, _Session s) async {
    _outboxRead.add(connection.id);
    final waiting = await (store.select(store.outgoing)
          ..where((o) => o.connectionId.equals(connection.id) & o.sentAt.isNull())
          ..orderBy([(o) => OrderingTerm(expression: o.createdAt)]))
        .get();
    for (final message in waiting) {
      final recipients =
          await (store.select(store.outgoingRecipients)..where((r) => r.outgoingId.equals(message.id))).get();
      // 'sending' means an earlier session may or may not have got it through.
      // Held copies are tried again too, in case the home BBS is known now.
      for (final r in recipients.where((r) => r.state == 'queued' || r.state == 'sending' || r.state == 'held')) {
        final update = await _sendOne(driver, connection, s, message, r, only: recipients.length == 1);
        switch (update.state.value) {
          case 'sent':
            s.sent++;
          case 'failed':
            s.failed++;
          case 'held':
            s.held++;
        }
        await (store.update(store.outgoingRecipients)..where((t) => t.id.equals(r.id))).write(update);
      }
      final states = await (store.select(store.outgoingRecipients)..where((r) => r.outgoingId.equals(message.id)))
          .map((r) => r.state)
          .get();
      if (states.every((st) => st == 'sent' || st == 'failed')) {
        await (store.update(store.outgoing)..where((o) => o.id.equals(message.id)))
            .write(OutgoingCompanion(sentAt: Value(_clock())));
      }
    }
  }

  /// Sends one copy under its own ID, recorded before sending so a retry
  /// reuses it and the BBS refuses a second copy. A bulletin's chosen ID is
  /// used when it has only one recipient.
  Future<OutgoingRecipientsCompanion> _sendOne(
      MailDriver driver, Connection connection, _Session s, OutgoingData m, OutgoingRecipient r,
      {required bool only}) async {
    final bid = r.bbsBid ?? (m.type == 'bulletin' && only ? m.bid : null) ?? newBid();
    final Future<SendReceipt> Function() send;
    var address = r.address;
    String? found;
    if (m.type == 'bulletin') {
      if (!driver.capabilities.contains(DriverCapability.bulletins)) return _failed('This BBS takes no bulletins.');
      final parsed = BulletinAddress.parse(r.address);
      final problems = parsed.problems.where((p) => p.blocking).toList();
      if (parsed.address == null || problems.isNotEmpty) return _failed(problems.join(' '));
      send = () => driver.sendBulletin(to: parsed.address!, subject: m.subject, body: m.body, bid: bid);
    } else {
      final parsed = MailAddress.parse(r.address);
      final problems = parsed.problems.where((p) => p.blocking).toList();
      if (parsed.address == null || problems.isNotEmpty) return _failed(problems.join(' '));
      var to = parsed.address!;
      // Mail to SYSOP stays on this BBS, for its sysop.
      if (to.isBare && !to.isSysop) {
        final home = await _homeBbs(driver, connection, s, to.call);
        final full = home == null ? null : MailAddress.parse('${to.call}@${home.address}').address;
        if (home == null || full == null) {
          return OutgoingRecipientsCompanion(
            state: const Value('held'),
            note: Value('No home BBS known for ${to.call}; add one to the address and send again.'),
          );
        }
        to = full;
        address = to.toString();
        found = 'Home BBS for ${to.call} from ${home.source}: ${to.at}.';
      }
      send = () => driver.sendPersonal(to: to, subject: m.subject, body: m.body, bid: bid);
    }
    final retrySafely = driver.capabilities.contains(DriverCapability.refusesDuplicates);
    if (r.state == 'sending' && !retrySafely) {
      final earlier = await _alreadySent(driver, m, address, r.knownTop);
      if (earlier != null) {
        return OutgoingRecipientsCompanion(
          state: const Value('sent'),
          bbsNumber: Value(earlier),
          note: Value([?found, 'The BBS already had it from an earlier try.'].join(' ')),
        );
      }
      // A copy killed or forwarded off the BBS since then can't be seen.
      found = [?found, 'May have been sent twice: the first attempt was cut off.'].join(' ');
    }
    await (store.update(store.outgoingRecipients)..where((t) => t.id.equals(r.id))).write(OutgoingRecipientsCompanion(
      state: const Value('sending'),
      address: Value(address),
      bbsBid: Value(bid),
      note: Value(found),
      knownTop: r.knownTop == null && !retrySafely ? Value(await _knownTop(m.connectionId)) : const Value.absent(),
    ));
    return _attempt(send, note: found, retry: retrySafely);
  }

  /// For a BBS that can't refuse a second copy: the number of the copy of
  /// [m] to [address] that an earlier, interrupted try left on the BBS, or
  /// null. Judged by addressee and subject (listings may cut subjects short),
  /// and only a copy listed no earlier than the day before [m] was written
  /// (a listed day is the BBS's, which may be behind UTC), numbered
  /// above [knownTop], and not already claimed by another copy counts.
  Future<int?> _alreadySent(MailDriver driver, OutgoingData m, String address, int? knownTop) async {
    if (knownTop == null || !driver.capabilities.contains(DriverCapability.listSent)) return null;
    final call = await _senderCall(driver);
    if (call == null) return null;
    final to = address.split('@').first.toUpperCase();
    final type = m.type == 'bulletin' ? MessageType.bulletin : MessageType.personal;
    final created = m.createdAt.toUtc();
    final day = DateTime.utc(created.year, created.month, created.day - 1);
    final claimed = {
      for (final n in await (store.selectOnly(store.outgoingRecipients)
            ..addColumns([store.outgoingRecipients.bbsNumber])
            ..where(store.outgoingRecipients.bbsNumber.isNotNull()))
          .map((row) => row.read(store.outgoingRecipients.bbsNumber))
          .get())
        n,
    };
    for (final h in await driver.listSent(call)) {
      if (h.type == type &&
          h.to == to &&
          h.number > knownTop &&
          !claimed.contains(h.number) &&
          !h.date.isBefore(day) &&
          h.subject.isNotEmpty &&
          m.subject.trim().startsWith(h.subject)) {
        return h.number;
      }
    }
    return null;
  }

  /// The highest message number this connection's mail, bulletins, sent
  /// listings and sent copies show: anything the BBS stores next is higher.
  Future<int> _knownTop(int connectionId) async {
    final row = await store.customSelect(
      'SELECT MAX(n) AS n FROM ('
      'SELECT MAX(bbs_number) AS n FROM messages WHERE connection_id = ?1 '
      'UNION ALL SELECT MAX(bbs_number) FROM sent_listings WHERE connection_id = ?1 '
      'UNION ALL SELECT MAX(r.bbs_number) FROM outgoing_recipients r '
      'JOIN outgoing o ON o.id = r.outgoing_id WHERE o.connection_id = ?1)',
      variables: [Variable.withInt(connectionId)],
    ).getSingle();
    return row.read<int?>('n') ?? 0;
  }

  /// The callsign the BBS records as our mail's sender: the driver's, else
  /// the identity's without SSID. Null if neither is a callsign.
  Future<String?> _senderCall(MailDriver driver) async {
    var call = driver.sentAs?.trim().toUpperCase();
    if (call == null) {
      final identity = await (store.select(store.identities)..limit(1)).getSingleOrNull();
      call = identity == null ? '' : identity.callsign.trim().toUpperCase().split('-').first;
    }
    return isCallsign(call) ? call : null;
  }

  /// The address book first, then this BBS's White Pages. Each callsign is
  /// looked up once a session.
  Future<({String address, String source})?> _homeBbs(
    MailDriver driver,
    Connection connection,
    _Session s,
    String call,
  ) async {
    final contact = await (store.select(store.contacts)..where((c) => c.callsign.equals(call))).getSingleOrNull();
    final known = contact?.homeBbs?.trim();
    if (known != null && known.isNotEmpty) return (address: known, source: 'your address book');
    if (s.lookedUp.containsKey(call)) return s.lookedUp[call];
    if (!driver.capabilities.contains(DriverCapability.whitePagesLookup)) return null;
    final wp = await driver.lookUpHomeBbs(call);
    if (wp == null) return s.lookedUp[call] = null;
    final found = MailAddress.parse('$call@$wp');
    if (found.address?.at case final at? when !found.problems.any((p) => p.blocking)) {
      await _learnHomeBbs(call, at, 'whitepages');
    }
    return s.lookedUp[call] = (address: wp, source: 'White Pages');
  }

  /// Mail held on other connections for want of a home BBS: asks this BBS's
  /// White Pages, inside this session, so no extra login is needed. What it
  /// learns goes in the address book, and those copies go back in the queue
  /// for their own connection's next sync.
  Future<void> _resolveHeldElsewhere(MailDriver driver, Connection connection, _Session s) async {
    if (!driver.capabilities.contains(DriverCapability.whitePagesLookup)) return;
    final rows = await store.customSelect(
      "SELECT DISTINCT UPPER(r.address) AS call FROM outgoing_recipients r JOIN outgoing o ON o.id = r.outgoing_id "
      "WHERE r.state = 'held' AND o.sent_at IS NULL AND o.type = 'personal' AND o.connection_id != ?1",
      variables: [Variable.withInt(connection.id)],
      readsFrom: {store.outgoingRecipients, store.outgoing},
    ).get();
    for (final row in rows) {
      final call = row.read<String>('call');
      try {
        if (!isCallsign(call) || await _homeBbs(driver, connection, s, call) == null) continue;
      } on BbsError catch (e) {
        if (e.kind == BbsErrorKind.sessionEnded) rethrow;
        continue;
      }
      final contact = await (store.select(store.contacts)..where((c) => c.callsign.equals(call))).getSingleOrNull();
      if ((contact?.homeBbs?.trim() ?? '').isNotEmpty) await releaseHeld(call);
    }
  }

  // Address book

  /// Remembers [call]'s home BBS in the address book. Contacts the user typed
  /// or edited are never changed, a full route is never replaced by a
  /// shorter one, and only real callsigns get an entry.
  Future<void> _learnHomeBbs(String call, HierarchicalAddress home, String source) async {
    final callsign = call.toUpperCase();
    if (!isCallsign(callsign)) return;
    final existing =
        await (store.select(store.contacts)..where((c) => c.callsign.equals(callsign))).getSingleOrNull();
    if (existing == null) {
      await store.into(store.contacts).insert(ContactsCompanion.insert(
            callsign: callsign,
            homeBbs: Value(home.toString()),
            source: source,
          ));
      return;
    }
    if (existing.edited || existing.source == 'typed') return;
    final old = existing.homeBbs?.trim() ?? '';
    if (old == home.toString()) return;
    if (old.isNotEmpty && !home.isComplete && HierarchicalAddress(old.split('.')).isComplete) return;
    await (store.update(store.contacts)..where((c) => c.callsign.equals(callsign)))
        .write(ContactsCompanion(homeBbs: Value(home.toString()), source: Value(source)));
  }

  /// Learns the sender's home BBS from a From line with a route, such as
  /// `M9TWM@GB7LOX.#19.GBR.EURO`.
  Future<void> _learnFromSender(ReadMessage read) async {
    final parsed = MailAddress.parse(read.from);
    final address = parsed.address;
    if (address == null || address.at == null || parsed.problems.any((p) => p.blocking)) return;
    // A blocked station stays out of the address book too.
    final blocked = store.select(store.blockedStations)..where((b) => b.callsign.equals(address.call));
    if (await blocked.getSingleOrNull() != null) return;
    await _learnHomeBbs(address.call, address.at!, 'mail');
  }

  /// The BBS refusing a copy fails that recipient. A copy it already has
  /// counts as sent. When it is unclear whether the BBS took it, it is sent
  /// again once; losing the connection stops the session, to retry next time.
  /// Without [retry] (the BBS can't refuse a second copy) an unclear reply is
  /// left for the next sync, which looks for the copy before sending again.
  Future<OutgoingRecipientsCompanion> _attempt(Future<SendReceipt> Function() send,
      {String? note, bool retry = true}) async {
    for (var tries = 1;; tries++) {
      try {
        final receipt = await send();
        final notes = [?note, ...receipt.notes];
        return OutgoingRecipientsCompanion(
          state: const Value('sent'),
          bbsNumber: Value(receipt.number),
          bbsBid: receipt.bid.isEmpty ? const Value.absent() : Value(receipt.bid),
          note: Value(notes.isEmpty ? null : notes.join(' ')),
        );
      } on BbsError catch (e) {
        switch (e.kind) {
          case BbsErrorKind.duplicate:
            return OutgoingRecipientsCompanion(
              state: const Value('sent'),
              note: Value([?note, 'The BBS already had it from an earlier try.'].join(' ')),
            );
          case BbsErrorKind.sessionEnded:
            rethrow;
          case BbsErrorKind.protocol when retry && tries < 2:
            continue;
          case BbsErrorKind.protocol:
            return OutgoingRecipientsCompanion(
              state: const Value('sending'),
              note: Value('Not sure the BBS took it, so it will be tried again at the next sync. ${e.message}'),
            );
          default:
            return _failed(e.message);
        }
      } on ArgumentError catch (e) {
        return _failed('The ${e.name ?? 'message'} is not something the BBS can take.');
      }
    }
  }

  static OutgoingRecipientsCompanion _failed(String reason) => OutgoingRecipientsCompanion(
        state: const Value('failed'),
        note: Value(reason.isEmpty ? 'The BBS did not accept it.' : reason),
      );

  // Kills

  /// Bulletins are never killed on the BBS. One deleted here keeps its row,
  /// hidden, until the BBS stops listing it, so it doesn't come back.
  Future<void> _applyKills(MailDriver driver, Connection connection, _Session s) async {
    if (!driver.capabilities.contains(DriverCapability.kill)) return;
    final doomed = await (store.select(store.messages)
          ..where((m) =>
              m.connectionId.equals(connection.id) & m.pendingKill.equals(true) & m.type.equals('bulletin').not()))
        .get();
    for (final m in doomed) {
      try {
        await driver.kill(m.bbsNumber);
      } on BbsError catch (e) {
        if (e.kind == BbsErrorKind.notAllowed) {
          await (store.update(store.messages)..where((t) => t.id.equals(m.id)))
              .write(const MessagesCompanion(pendingKill: Value(false)));
          s.notes.add('Could not delete "${m.subject}" from the BBS, so it is back in your inbox. ${e.message}');
          continue;
        }
        if (e.kind != BbsErrorKind.notFound) rethrow;
      }
      await (store.delete(store.messages)..where((t) => t.id.equals(m.id))).go();
      s.deleted++;
    }
  }

  // Personal mail

  /// Additive: messages the BBS no longer lists stay if their text is here,
  /// until the user deletes them. Headers never downloaded go.
  Future<void> _listPersonal(MailDriver driver, Connection connection, _Session s) async {
    final headers = await driver.listPersonal();
    final added = await _storeHeaders(connection.id, headers, driver);
    // Only mail nobody has read yet counts as new; mail read elsewhere arrives read.
    if (added.isNotEmpty) {
      s.newMessages += await (store.select(store.messages)
            ..where((m) => m.id.isIn(added) & m.read.equals(false)))
          .get()
          .then((rows) => rows.length);
    }
    await _dropUnlisted(connection.id, headers, bulletins: false);
  }

  /// Removes rows the BBS no longer lists that have no text here, or that
  /// the user has deleted (kept hidden only while the BBS still lists them).
  Future<void> _dropUnlisted(int connectionId, List<MessageHeader> headers, {required bool bulletins}) async {
    final listed = {for (final h in headers) h.number};
    final type = store.messages.type.equals('bulletin');
    final stored = await (store.select(store.messages)
          ..where((m) =>
              m.connectionId.equals(connectionId) &
              (bulletins ? type : type.not()) &
              (m.body.isNull() | m.pendingKill.equals(true))))
        .get();
    await _deleteIds([for (final m in stored) if (!listed.contains(m.bbsNumber)) m.id]);
  }

  // Sent

  /// Mail from us as the BBS lists it, with its status. Additive: rows whose
  /// text is here stay after the BBS drops them; headers only go.
  Future<void> _listSent(MailDriver driver, Connection connection) async {
    final call = await _senderCall(driver);
    if (call == null) return;
    final headers = await driver.listSent(call);
    final now = _clock();
    await store.transaction(() async {
      final existing = {
        for (final m in await (store.select(store.sentListings)..where((m) => m.connectionId.equals(connection.id)))
            .get())
          m.bbsNumber: m,
      };
      for (final h in headers) {
        final old = existing[h.number];
        if (old != null && old.subject == h.subject && old.toCall == h.to) {
          await (store.update(store.sentListings)..where((m) => m.id.equals(old.id))).write(SentListingsCompanion(
                status: Value(h.status),
                lastListedAt: Value(now),
                date: old.body == null && _betterListedDate(old.date, h.date, now) ? Value(h.date) : const Value.absent(),
              ));
          continue;
        }
        if (old != null) await (store.delete(store.sentListings)..where((m) => m.id.equals(old.id))).go();
        await store.into(store.sentListings).insert(SentListingsCompanion.insert(
              connectionId: connection.id,
              bbsNumber: h.number,
              type: h.type.name,
              status: h.status,
              toCall: h.to,
              at: Value(h.at),
              subject: h.subject,
              date: h.date,
              size: Value(h.size),
              lastListedAt: now,
            ));
      }
      final listed = {for (final h in headers) h.number};
      final gone = [
        for (final m in existing.values)
          if (!listed.contains(m.bbsNumber) && m.body == null) m.id,
      ];
      if (gone.isNotEmpty) await (store.delete(store.sentListings)..where((m) => m.id.isIn(gone))).go();
    });
  }

  Future<void> _downloadPersonal(MailDriver driver, Connection connection) async {
    final missing = await (store.select(store.messages)
          ..where((m) =>
              m.connectionId.equals(connection.id) &
              m.type.equals('bulletin').not() &
              m.body.isNull() &
              m.pendingKill.equals(false))
          ..orderBy([(m) => OrderingTerm(expression: m.bbsNumber)]))
        .get();
    for (final m in missing) {
      final read = await _readIfThere(driver, m);
      if (read != null) await _storeBody(m, read, driver);
    }
  }

  // Bulletins

  /// The same bulletin seen through two connections is stored once. A listed
  /// bulletin another connection already has (by ID, or by the same sender,
  /// category, area, title and day) is not stored again; once the other copy
  /// goes, the next listing here stores it.
  Future<void> _listBulletins(MailDriver driver, Connection connection, _Session s) async {
    final headers = await driver.listBulletins();
    final mine = {
      for (final m in await store.messageHeaders('connection_id = ?', [Variable(connection.id)]).get()) m.bbsNumber,
    };
    // Asked of each new header only when another connection has bulletins.
    final others = await (store.select(store.messages)
          ..where((m) => m.type.equals('bulletin') & m.connectionId.equals(connection.id).not())
          ..limit(1))
        .get();
    final keep = <MessageHeader>[];
    for (final h in headers) {
      if (mine.contains(h.number) || others.isEmpty || !await _listedElsewhere(h, connection.id)) keep.add(h);
    }
    s.newBulletinIds.addAll(await _storeHeaders(connection.id, keep, driver));

    // Additive, as for personal mail: downloaded bulletins stay.
    await _dropUnlisted(connection.id, headers, bulletins: true);
    await _reviveDuplicates();
  }

  Future<bool> _listedElsewhere(MessageHeader h, int connectionId) async {
    if (h.bid != null && await _storedElsewhere(h.bid!, connectionId)) return true;
    final day = DateTime.utc(h.date.year, h.date.month, h.date.day);
    final q = store.select(store.messages)
      ..where((m) =>
          m.connectionId.equals(connectionId).not() &
          m.type.equals('bulletin') &
          m.fromCall.equals(h.from) &
          m.toCall.equals(h.to) &
          m.at.equalsNullable(h.at) &
          m.subject.equals(h.subject) &
          m.date.isBiggerOrEqualValue(day) &
          m.date.isSmallerThanValue(day.add(const Duration(days: 1))))
      ..limit(1);
    return (await q.get()).isNotEmpty;
  }

  /// True if another connection already holds the text of the bulletin with [bid].
  Future<bool> _storedElsewhere(String bid, int connectionId) async {
    final q = store.select(store.messages)
      ..where((m) => m.bid.equals(bid) & m.body.isNotNull() & m.connectionId.equals(connectionId).not())
      ..limit(1);
    return (await q.get()).isNotEmpty;
  }

  /// Downloads subscribed bulletins. A bulletin another connection already
  /// holds under the same ID (listings don't always carry it) is kept here as
  /// a hidden header with its ID and no text, so it is neither shown twice
  /// nor downloaded again.
  Future<void> _downloadSubscribed(MailDriver driver, Connection connection, _Session s) async {
    final subscriptions = await store.select(store.subscriptions).get();
    if (subscriptions.isEmpty) return;
    final headersOnly = await (store.select(store.messages)
          ..where((m) =>
              m.connectionId.equals(connection.id) &
              m.type.equals('bulletin') &
              m.body.isNull() &
              m.pendingKill.equals(false))
          ..orderBy([(m) => OrderingTerm(expression: m.bbsNumber)]))
        .get();
    for (final m in headersOnly.where((m) => subscriptions.any((sub) => subscribed(sub, m)))) {
      final read = await _readIfThere(driver, m);
      if (read == null) continue;
      if (read.bid.isNotEmpty && await _storedElsewhere(read.bid, connection.id)) {
        await (store.update(store.messages)..where((t) => t.id.equals(m.id)))
            .write(MessagesCompanion(bid: Value(read.bid), pendingKill: const Value(true)));
        s.newBulletinIds.remove(m.id);
        continue;
      }
      await _storeBody(m, read, driver);
    }
  }

  /// Shows hidden duplicates again once no other copy has the text. Only
  /// duplicates are hidden headers with an ID: listed IDs are not stored.
  Future<void> _reviveDuplicates() => store.customUpdate(
        'UPDATE messages SET pending_kill = 0 '
        "WHERE type = 'bulletin' AND pending_kill = 1 AND body IS NULL AND bid IS NOT NULL "
        'AND NOT EXISTS (SELECT 1 FROM messages o '
        'WHERE o.bid = messages.bid AND o.id <> messages.id AND o.body IS NOT NULL)',
        updates: {store.messages},
        updateKind: UpdateKind.update,
      );

  /// A subscription matches on category (the To field) and area (the listed
  /// `@` part); null means any.
  static bool subscribed(Subscription s, Message m) => _matches(s.category, m.toCall) && _matches(s.area, m.at);

  static bool _matches(String? wanted, String? actual) =>
      wanted == null || wanted.trim().isEmpty || wanted.trim().toUpperCase() == actual?.toUpperCase();

  // Shared

  /// Inserts headers not yet stored and refreshes when the rest were listed.
  /// A number the BBS has reused for a different message replaces the old row.
  /// Returns the ids of the new rows. New personal mail is unread here unless
  /// the BBS already counts it as read.
  Future<List<int>> _storeHeaders(int connectionId, List<MessageHeader> headers, MailDriver driver) async {
    final cut = !driver.capabilities.contains(DriverCapability.fullListedSubjects);
    final now = _clock();
    final added = <int>[];
    await store.transaction(() async {
      // Headers only: whether the text is here counts, not the text itself.
      final existing = {
        for (final m in await store.messageHeaders('connection_id = ?', [Variable(connectionId)]).get()) m.bbsNumber: m,
      };
      // Rows listed again with nothing else to change, marked in one go: a
      // BBS can list thousands.
      final unchanged = <int>[];
      for (final h in headers) {
        final old = existing[h.number];
        if (old != null && _same(old, h, cutSubjects: cut)) {
          final date = old.body == null && _betterListedDate(old.date, h.date, now);
          // Personal mail the app hasn't downloaded but the BBS lists as read was
          // read somewhere else (a terminal, another app), so it is read here too.
          // Mail the app downloaded itself is left alone: downloading marks it read
          // on the BBS before the user has seen it.
          final read = !old.read && old.body == null && h.type != MessageType.bulletin && !h.isUnread;
          if (!date && !read) {
            unchanged.add(old.id);
            continue;
          }
          await (store.update(store.messages)..where((m) => m.id.equals(old.id))).write(MessagesCompanion(
                lastListedAt: Value(now),
                date: date ? Value(h.date) : const Value.absent(),
                read: read ? const Value(true) : const Value.absent(),
              ));
          continue;
        }
        if (old != null) await (store.delete(store.messages)..where((m) => m.id.equals(old.id))).go();
        final id = await store.into(store.messages).insert(MessagesCompanion.insert(
              connectionId: connectionId,
              bbsNumber: h.number,
              type: h.type.name,
              fromCall: h.from,
              toCall: h.to,
              at: Value(h.at),
              subject: h.subject,
              date: h.date,
              size: Value(h.size),
              // Mail the BBS already counts as read (read elsewhere) arrives read.
              read: Value(h.type != MessageType.bulletin && !h.isUnread),
              lastListedAt: now,
            ));
        added.add(id);
      }
      for (var i = 0; i < unchanged.length; i += 500) {
        final ids = unchanged.sublist(i, min(i + 500, unchanged.length));
        await (store.update(store.messages)..where((m) => m.id.isIn(ids))).write(MessagesCompanion(lastListedAt: Value(now)));
      }
    });
    return added;
  }

  /// True if a stored row and a listed header are the same message. The
  /// stored date may have gained a time when read, so only the day counts.
  static bool _same(Message m, MessageHeader h, {required bool cutSubjects}) =>
      m.fromCall == h.from &&
      m.toCall == h.to &&
      sameSubject(m.subject, h.subject, cut: cutSubjects, decoded: m.body != null) &&
      _sameDay(m.date, h.date);

  /// True if two dates are on the same day, give or take one: a listed day
  /// is the BBS's own (XRouter's is its local day), while a time is UTC, so
  /// near midnight they can fall on neighbouring days.
  static bool _sameDay(DateTime a, DateTime b) {
    final x = a.toUtc(), y = b.toUtc();
    return DateTime.utc(x.year, x.month, x.day).difference(DateTime.utc(y.year, y.month, y.day)).inDays.abs() <= 1;
  }

  /// True if a header's stored date should take the listed one: the listing
  /// gives a time (never less exact than what a header holds), or it gives
  /// only the day, which XRouter does once mail is 24 hours old, while the
  /// stored time is recent or in the future (a guess near the 24 hours, or
  /// where older versions could put XRouter mail).
  static bool _betterListedDate(DateTime stored, DateTime listed, DateTime now) {
    if (hasTime(listed)) return !stored.isAtSameMomentAs(listed);
    return hasTime(stored) && stored.isAfter(now.subtract(const Duration(hours: 23)));
  }

  /// True if a stored subject and a listed one are the same. Where listings
  /// [cut] subjects short (XRouter), reading gives the whole, so a listed
  /// subject may be the start of the stored one.
  ///
  /// Once a message is read, its stored subject was decoded with the code page
  /// of its text, while a listing judges the subject on its few characters
  /// alone (see [decodeMailText]). With [decoded] the two may then differ in
  /// their non-ASCII letters, which still count as the same.
  static bool sameSubject(String stored, String listed, {required bool cut, bool decoded = false}) {
    final shortened = cut && listed.length >= 20;
    if (stored == listed || (shortened && stored.startsWith(listed))) return true;
    if (!decoded) return false;
    final head = shortened && stored.length > listed.length ? stored.substring(0, listed.length) : stored;
    return head.length == listed.length && _asciiOnly(head) == _asciiOnly(listed);
  }

  /// [s] with each non-ASCII character as a question mark.
  static String _asciiOnly(String s) => s.replaceAll(RegExp(r'[^\x00-\x7f]'), '?');

  Future<void> _deleteIds(List<int> ids) async {
    if (ids.isNotEmpty) await (store.delete(store.messages)..where((m) => m.id.isIn(ids))).go();
  }

  /// Reads a message, or returns null if the BBS no longer has it.
  Future<ReadMessage?> _readIfThere(MailDriver driver, Message m) async {
    try {
      return await driver.read(m.bbsNumber);
    } on BbsError catch (e) {
      if (e.kind == BbsErrorKind.notFound || e.kind == BbsErrorKind.notAllowed) return null;
      rethrow;
    }
  }

  /// Stores a message's text, and for personal mail its sender's home BBS.
  Future<void> _storeBody(Message m, ReadMessage read, MailDriver driver) async {
    final cut = !driver.capabilities.contains(DriverCapability.fullListedSubjects);
    await (store.update(store.messages)..where((t) => t.id.equals(m.id))).write(MessagesCompanion(
      body: Value(read.body),
      routing: Value(read.routing.isEmpty ? null : read.routing.join('\n')),
      bid: Value(read.bid.isEmpty ? m.bid : read.bid),
      date: _readDate(read),
      // The whole subject, where the listing cut it short. And the subject as
      // read: it was decoded together with the text, so it has the text's code
      // page, while the listing judged it on its own few characters.
      subject: _readSubject(m, read, cut: cut),
    ));
    if (m.type != 'bulletin') await _learnFromSender(read);
  }

  static Value<String> _readSubject(Message m, ReadMessage read, {required bool cut}) {
    if (read.subject.isEmpty || read.subject == m.subject) return const Value.absent();
    final whole = cut && read.subject.length > m.subject.length && read.subject.startsWith(m.subject);
    return whole || sameSubject(read.subject, m.subject, cut: cut, decoded: true)
        ? Value(read.subject)
        : const Value.absent();
  }

  /// The date and time from a message's own header, which replaces the
  /// listing's day. Absent when the header had none (read as 1970).
  static Value<DateTime> _readDate(ReadMessage read) =>
      read.date.toUtc().year > 1970 ? Value(read.date) : const Value.absent();

  static Future<void> _quietly(Future<void> Function() f) async {
    try {
      await f();
    } catch (_) {
      // We are leaving anyway.
    }
  }
}

/// Says what went wrong in plain words.
String describeError(Object e) => switch (e) {
      BbsError() => e.message,
      SessionTimeout() => 'The BBS stopped answering.',
      SessionClosed() => 'The BBS hung up.',
      SocketException() => 'The connection to the BBS dropped.',
      TimeoutException() => 'No answer in time.',
      RadioLinkException(:final problem) => describeRadioProblem(problem),
      Ax25ConnectRefused() => describeRadioProblem(RadioProblem.refused),
      Ax25ConnectTimedOut() => describeRadioProblem(RadioProblem.noAnswer),
      Ax25ConnectClosed() => describeRadioProblem(RadioProblem.linkLost),
      _ => 'Something went wrong talking to the BBS: $e',
    };

/// Counts kept while a session runs.
class _Session {
  bool connected = false;
  int newMessages = 0, sent = 0, failed = 0, held = 0, deleted = 0;
  final newBulletinIds = <int>{};
  final notes = <String>[];

  /// Home BBSes White Pages gave this session, or null for none, by callsign.
  final lookedUp = <String, ({String address, String source})?>{};
  String? error;

  SyncResult result() => SyncResult(
        newMessages: newMessages,
        newBulletins: newBulletinIds.length,
        sent: sent,
        failed: failed,
        held: held,
        deleted: deleted,
        notes: List.unmodifiable(notes),
        error: error,
        connected: connected,
      );
}
