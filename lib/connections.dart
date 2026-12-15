import 'package:ax25_ble/ax25_ble.dart';
import 'package:drift/drift.dart';
import 'package:mail_core/mail_core.dart';

import 'passwords.dart';
import 'radio.dart';

/// The BBS types the app can talk to, by stored id.
enum BbsType {
  bpq('bpq', 'LinBPQ', BpqDriver.supported),
  xrouter('xrouter', 'XRouter', XRouterDriver.supported);

  const BbsType(this.id, this.label, this.capabilities);
  final String id;
  final String label;

  /// What its driver can do, known without connecting.
  final Set<DriverCapability> capabilities;

  /// XRouter has one port kind, its telnet port.
  bool get hasPortKinds => this == bpq;

  static BbsType byId(String id) => values.firstWhere((t) => t.id == id, orElse: () => bpq);
}

/// The port to offer for a new XRouter connection: its telnet port.
const xrouterDefaultPort = 23;

/// LinBPQ port kinds, by stored id. XRouter connections are stored as telnet.
enum PortKind {
  fbb('fbb', 'FBB port', 8011),
  telnet('telnet', 'Telnet port (experimental)', 8010);

  const PortKind(this.id, this.label, this.defaultPort);
  final String id;
  final String label;
  final int defaultPort;

  static PortKind byId(String id) => values.firstWhere((k) => k.id == id, orElse: () => fbb);
}

/// When personal mail downloads, by stored id. On BPQ, downloading a
/// message is what marks it read on the BBS.
enum PersonalDownload {
  onOpen(
    'onOpen',
    'Download when opened (recommended)',
    'The BBS only marks a message read when you open it. Opening new mail needs a connection.',
  ),
  atSync(
    'atSync',
    'Download everything when syncing',
    'Read offline, but the BBS marks all new mail read as soon as the app has it.',
  );

  const PersonalDownload(this.id, this.label, this.explanation);
  final String id;
  final String label;
  final String explanation;

  static PersonalDownload byId(String id) => values.firstWhere((d) => d.id == id, orElse: () => onOpen);
}

/// A connection's settings as typed, before it is saved.
class ConnectionDraft {
  const ConnectionDraft({
    required this.name,
    required this.addresses,
    required this.portKind,
    required this.loginName,
    this.personalDownload = PersonalDownload.onOpen,
    this.bbsType = 'bpq',
    this.linkKind = LinkKind.tcp,
    this.bleDeviceId,
    this.kissHost,
    this.kissPort,
    this.bbsCallsign,
    this.digipeaters,
    this.connectCommand,
  });

  final String name;

  /// A [BbsType] id.
  final String bbsType;

  /// Where the BBS is reached, tried in this order. At least one for network connections.
  final List<HostPort> addresses;
  final PortKind portKind;
  final String loginName;
  final PersonalDownload personalDownload;

  /// How this connection reaches the BBS: TCP or one of the radio links.
  final LinkKind linkKind;

  /// The chosen BLE device id, for the two Bluetooth links.
  final String? bleDeviceId;

  /// The KISS over TCP host and port.
  final String? kissHost;
  final int? kissPort;

  /// The BBS callsign, digipeater path and optional post-connect command.
  final String? bbsCallsign;
  final String? digipeaters;
  final String? connectCommand;

  bool get isRadio => linkKind.isRadio;

  ConnectionsCompanion toCompanion() => ConnectionsCompanion(
    name: Value(name),
    bbsType: Value(bbsType),
    portKind: Value(portKind.id),
    loginName: Value(loginName),
    personalDownload: Value(personalDownload.id),
    linkKind: Value(linkKind.id),
    bleDeviceId: Value(bleDeviceId),
    kissHost: Value(kissHost),
    kissPort: Value(kissPort),
    bbsCallsign: Value(bbsCallsign),
    digipeaters: Value(digipeaters),
    connectCommand: Value(connectCommand),
  );
}

/// Saves a new connection (no [id]) or updates one, with its password.
/// A null [password] leaves the stored one as it is.
Future<int> saveConnection(
  MailStore store,
  PasswordStore passwords,
  ConnectionDraft draft, {
  int? id,
  required String? password,
}) async {
  final saved = await store.transaction(() async {
    if (id == null) {
      final id = await store.into(store.connections).insert(draft.toCompanion());
      await store.setAddresses(id, draft.addresses);
      return id;
    }
    final old = await (store.select(store.connections)..where((c) => c.id.equals(id))).getSingle();
    final oldAddresses = [for (final a in await store.addressesOf(id)) a.hostPort];
    // Another account or BBS may or may not start the BBS by itself.
    final same =
        _sameList(oldAddresses, draft.addresses) &&
        old.loginName == draft.loginName &&
        old.bbsType == draft.bbsType &&
        old.linkKind == draft.linkKind.id &&
        old.bleDeviceId == draft.bleDeviceId &&
        old.kissHost == draft.kissHost &&
        old.kissPort == draft.kissPort &&
        old.bbsCallsign == draft.bbsCallsign &&
        old.digipeaters == draft.digipeaters &&
        old.connectCommand == draft.connectCommand;
    await (store.update(store.connections)..where((c) => c.id.equals(id))).write(
      same
          ? draft.toCompanion()
          : draft.toCompanion().copyWith(
              startsBbs: const Value(null),
              lastVia: const Value(null),
              bbsCall: const Value(null),
            ),
    );
    await store.setAddresses(id, draft.addresses);
    return id;
  });
  if (password != null) await passwords.write(saved, password);
  return saved;
}

/// What deleting a connection removes from this phone with it.
class ConnectionContents {
  const ConnectionContents({this.messages = 0, this.bulletins = 0, this.unsent = 0, this.sent = 0});

  final int messages;
  final int bulletins;

  /// In the Outbox, not yet sent.
  final int unsent;

  /// In Sent.
  final int sent;

  static Future<ConnectionContents> count(MailStore store, int id) async {
    Future<int> n(String sql) async =>
        (await store.customSelect(sql, variables: [Variable.withInt(id)]).getSingle()).read<int>('n');
    return ConnectionContents(
      messages: await n("SELECT COUNT(*) AS n FROM messages WHERE connection_id = ? AND type != 'bulletin'"),
      bulletins: await n("SELECT COUNT(*) AS n FROM messages WHERE connection_id = ? AND type = 'bulletin'"),
      unsent: await n('SELECT COUNT(*) AS n FROM outgoing WHERE connection_id = ? AND sent_at IS NULL'),
      sent: await n('SELECT COUNT(*) AS n FROM outgoing WHERE connection_id = ? AND sent_at IS NOT NULL'),
    );
  }

  /// What the delete dialog says, in plain words.
  String get warning {
    String count(int n, String noun) => '$n $noun${n == 1 ? '' : 's'}';
    final removed = [
      if (messages > 0) count(messages, 'message'),
      if (bulletins > 0) count(bulletins, 'bulletin'),
      if (sent > 0) '${count(sent, 'item')} in Sent',
    ];
    return [
      if (unsent > 0)
        '${count(unsent, 'message')} in the Outbox ${unsent == 1 ? 'has' : 'have'} not been sent and will be lost.',
      if (removed.isNotEmpty) 'Removed from this phone: ${_list(removed)}.',
      'Nothing changes on the BBS.',
    ].join(' ');
  }

  static String _list(List<String> items) =>
      items.length == 1 ? items.single : '${items.sublist(0, items.length - 1).join(', ')} and ${items.last}';
}

bool _sameList(List<HostPort> a, List<HostPort> b) => a.length == b.length && a.indexed.every((e) => e.$2 == b[e.$1]);

/// Merges [pair] into its older connection, which keeps its settings and
/// gains the newer one's addresses and mail. The newer one's password goes
/// with it, unless the older one has none.
/// Waits for any session on either to finish first.
Future<void> mergeDuplicate(MailStore store, PasswordStore passwords, SyncEngine engine, DuplicatePair pair) async {
  await engine.whileIdle(
    pair.older.id,
    pair.newer.id,
    () => mergeConnections(store, keepId: pair.older.id, dropId: pair.newer.id),
  );
  try {
    final newer = await passwords.read(pair.newer.id);
    if (newer != null && (await passwords.read(pair.older.id) ?? '').isEmpty) {
      await passwords.write(pair.older.id, newer);
    }
  } on Exception {
    // A locked keychain keeps the older password as it is.
  }
  await passwords.delete(pair.newer.id);
}

Future<void> deleteConnection(MailStore store, PasswordStore passwords, int id) async {
  await (store.delete(store.connections)..where((c) => c.id.equals(id))).go();
  await passwords.delete(id);
}

/// Tries a connection and says what happened in plain words.
typedef ConnectionTester = Future<String> Function(
  ConnectionDraft draft, {
  required String password,
  required String name,
});

/// How a connection is reached, in a few words: `FBB port`, or `XRouter`.
String connectionKind(String bbsType, String portKind) {
  final type = BbsType.byId(bbsType);
  return type.hasPortKinds ? PortKind.byId(portKind).label : type.label;
}

/// The driver for [bbsType] over [transport]; [portKind] matters for LinBPQ only.
/// For LinBPQ, [startsBbs] is what is known about the account starting the
/// BBS by itself, and [onStartsBbs] hears what login learns.
MailDriver newDriver(
  String bbsType,
  PortKind portKind,
  Transport transport, {
  required Duration timeout,
  bool? startsBbs,
  void Function(bool? startsBbs)? onStartsBbs,
}) => switch (BbsType.byId(bbsType)) {
  BbsType.bpq => BpqDriver(
    transport,
    port: portKind == PortKind.telnet ? BpqPort.telnet : BpqPort.fbb,
    timeout: timeout,
    startsBbs: startsBbs,
    onStartsBbs: onStartsBbs,
  ),
  BbsType.xrouter => XRouterDriver(transport, timeout: timeout),
};

/// The driver for [bbsType] over a radio [transport]: login is by callsign
/// only, with no password.
MailDriver newRadioDriver(String bbsType, Transport transport, {required Duration timeout}) =>
    switch (BbsType.byId(bbsType)) {
      BbsType.bpq => BpqDriver.radio(transport, timeout: timeout),
      BbsType.xrouter => XRouterDriver.radio(transport, timeout: timeout),
    };

/// Connects, logs in, lists personal mail and disconnects, keeping the
/// traffic in [log]. With several addresses, says which one answered.
Future<String> testConnection(
  ConnectionDraft draft, {
  required String password,
  required String name,
  TrafficLog? log,
  TransportOpener open = openTcp,
  BleBackend? ble,
}) async {
  MailDriver? driver;
  if (draft.isRadio) {
    final label = radioLinkLabel(draft.linkKind, kissHost: draft.kissHost, kissPort: draft.kissPort);
    try {
      final transport = await openRadioTransport(
        spec: RadioLinkSpec(
          kind: draft.linkKind,
          bleDeviceId: draft.bleDeviceId,
          kissHost: draft.kissHost,
          kissPort: draft.kissPort,
        ),
        localCallsign: draft.loginName,
        bbsCallsign: draft.bbsCallsign ?? '',
        digipeaters: draft.digipeaters,
        connectCommand: draft.connectCommand,
        ble: ble ?? newBleCentral(),
        timeout: const Duration(seconds: 15),
      );
      final recorded = log?.record(transport, '${draft.name}, $label, connection test') ?? transport;
      final connected = newRadioDriver(draft.bbsType, recorded, timeout: const Duration(seconds: 15));
      driver = connected;
      await connected.logIn(user: draft.loginName, password: '', name: name);
      final count = (await connected.listPersonal()).length;
      return 'Connected via $label. $count ${count == 1 ? 'message' : 'messages'} in your inbox.';
    } on Exception catch (e) {
      return describeConnectionProblem(e, host: draft.kissHost ?? draft.name, port: draft.kissPort ?? 0);
    } finally {
      await driver?.disconnect();
    }
  }
  try {
    final (connected, address) = await connectAndLogIn(
      draft.addresses,
      open: open,
      driverFor: (tcp, address) => newDriver(
        draft.bbsType,
        draft.portKind,
        log?.record(tcp, '${draft.name}, ${connectionKind(draft.bbsType, draft.portKind.id)}, connection test') ?? tcp,
        timeout: const Duration(seconds: 15),
      ),
      logIn: (d) => d.logIn(user: draft.loginName, password: password, name: name),
    );
    driver = connected;
    final count = (await connected.listPersonal()).length;
    final via = draft.addresses.length > 1 ? ' through ${viaName(address, draft.addresses)}' : '';
    return 'Connected$via. $count ${count == 1 ? 'message' : 'messages'} in your inbox.';
  } on Exception catch (e) {
    final first = draft.addresses.first;
    return describeConnectionProblem(e, host: first.host, port: first.port);
  } finally {
    await driver?.disconnect();
  }
}
