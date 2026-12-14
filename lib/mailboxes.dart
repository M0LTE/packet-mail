import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mail_core/mail_core.dart';

import 'blocking.dart';
import 'message_order.dart';
import 'providers.dart';
import 'stream_throttle.dart';

enum Mailbox {
  inbox('Inbox'),
  outbox('Outbox'),
  sent('Sent'),
  starred('Starred');

  const Mailbox(this.label);
  final String label;
}

/// The mailbox on show in Mail, shared by its own switcher and the sidebar.
final mailboxProvider = NotifierProvider<MailboxChoice, Mailbox>(MailboxChoice.new);

class MailboxChoice extends Notifier<Mailbox> {
  @override
  Mailbox build() => Mailbox.inbox;

  void set(Mailbox box) => state = box;
}

/// How often a list of messages may refresh while a sync is storing them.
/// Tests make it zero, to refresh at once.
final listRefreshProvider = Provider<Duration>((ref) => const Duration(milliseconds: 300));

/// Messages for a list, as [where] picks them (SQL on the messages table),
/// newest first, without blocked stations. Headers only (see
/// [MailStore.messageHeaders]): open a message through [messageProvider].
///
/// While a sync stores message after message, a list refreshes at most every
/// [quiet], with the latest.
Stream<List<Message>> watchListed(MailStore store, String where, Set<String> blocked, {required Duration quiet}) =>
    throttleLatest(
      store.messageHeaders(where).watch(),
      quiet,
    ).map((list) => newestMessagesFirst(withoutBlocked(list, blocked)));

/// Personal mail (traffic shows as personal), newest first, without
/// messages deleted here and waiting to be killed, or from blocked stations.
final inboxProvider = StreamProvider<List<Message>>((ref) async* {
  final store = ref.watch(storeProvider);
  final blocked = await ref.watch(blockedCallsProvider.future);
  yield* watchListed(store, "type <> 'bulletin' AND NOT pending_kill", blocked, quiet: ref.watch(listRefreshProvider));
});

final starredProvider = StreamProvider<List<Message>>((ref) async* {
  final store = ref.watch(storeProvider);
  final blocked = await ref.watch(blockedCallsProvider.future);
  yield* watchListed(store, 'starred AND NOT pending_kill', blocked, quiet: ref.watch(listRefreshProvider));
});

/// One message we wrote, with its recipients.
class OutgoingItem {
  const OutgoingItem(this.message, this.recipients);
  final OutgoingData message;
  final List<OutgoingRecipient> recipients;
}

Stream<List<OutgoingItem>> _outgoing(MailStore store, {required bool sent}) {
  final q =
      store.select(store.outgoing).join([
          leftOuterJoin(store.outgoingRecipients, store.outgoingRecipients.outgoingId.equalsExp(store.outgoing.id)),
        ])
        ..where(sent ? store.outgoing.sentAt.isNotNull() : store.outgoing.sentAt.isNull())
        ..orderBy([
          OrderingTerm.desc(sent ? store.outgoing.sentAt : store.outgoing.createdAt),
          OrderingTerm.desc(store.outgoing.id),
          OrderingTerm.asc(store.outgoingRecipients.id),
        ]);
  return q.watch().map((rows) {
    final items = <int, OutgoingItem>{};
    for (final row in rows) {
      final m = row.readTable(store.outgoing);
      final item = items.putIfAbsent(m.id, () => OutgoingItem(m, []));
      final r = row.readTableOrNull(store.outgoingRecipients);
      if (r != null) item.recipients.add(r);
    }
    return items.values.toList();
  });
}

/// Waiting to be sent, oldest first in the queue but shown newest first.
final outboxProvider = StreamProvider<List<OutgoingItem>>((ref) => _outgoing(ref.watch(storeProvider), sent: false));

final sentProvider = StreamProvider<List<OutgoingItem>>((ref) => _outgoing(ref.watch(storeProvider), sent: true));

/// What we wrote in reply to a message, waiting or sent, oldest first.
final repliesProvider = Provider.autoDispose.family<List<OutgoingItem>, int>((ref, messageId) {
  final all = [...?ref.watch(outboxProvider).value, ...?ref.watch(sentProvider).value];
  return all.where((i) => i.message.replyTo == messageId).toList()..sort(
    (a, b) => switch (a.message.createdAt.compareTo(b.message.createdAt)) {
      0 => a.message.id.compareTo(b.message.id),
      final c => c,
    },
  );
});

/// Mail from us as the BBS lists it, newest first.
final sentListingsProvider = StreamProvider<List<SentListing>>((ref) {
  final store = ref.watch(storeProvider);
  return store
      .select(store.sentListings)
      .watch()
      .map(
        (l) => newestFirst(
          l,
          date: (t) => t.date,
          id: (t) => t.id,
          connection: (t) => t.connectionId,
          number: (t) => t.bbsNumber,
        ),
      );
});

final sentListingProvider = StreamProvider.autoDispose.family<SentListing?, int>((ref, id) {
  final store = ref.watch(storeProvider);
  return (store.select(store.sentListings)..where((t) => t.id.equals(id))).watchSingleOrNull();
});

/// One item in Sent.
sealed class SentEntry {
  const SentEntry();
  DateTime get when;
}

/// Sent from this phone, with what the BBS lists for each copy, by recipient id.
final class PhoneSent extends SentEntry {
  const PhoneSent(this.item, this.listings);
  final OutgoingItem item;
  final Map<int, SentListing> listings;
  @override
  DateTime get when => item.message.sentAt ?? item.message.createdAt;
}

/// Only the BBS lists it: sent some other way, or before this phone.
final class BbsSent extends SentEntry {
  const BbsSent(this.listing);
  final SentListing listing;
  @override
  DateTime get when => listing.date;
}

/// The phone's own sent copies and the BBS's list, without duplicates: a
/// listing belongs to a copy with the same BBS number, or else the same BID.
List<SentEntry> mergeSent(List<OutgoingItem> items, List<SentListing> listings) {
  final used = <int>{};
  SentListing? find(int connectionId, bool Function(SentListing l) match) =>
      listings.where((l) => l.connectionId == connectionId && !used.contains(l.id) && match(l)).firstOrNull;
  final entries = <SentEntry>[];
  for (final item in items) {
    final found = <int, SentListing>{};
    for (final r in item.recipients) {
      final c = item.message.connectionId;
      final l =
          (r.bbsNumber == null ? null : find(c, (l) => l.bbsNumber == r.bbsNumber)) ??
          (r.bbsBid == null ? null : find(c, (l) => l.bid == r.bbsBid));
      if (l == null) continue;
      used.add(l.id);
      found[r.id] = l;
    }
    entries.add(PhoneSent(item, found));
  }
  entries.addAll([
    for (final l in listings)
      if (!used.contains(l.id)) BbsSent(l),
  ]);
  return newestFirst(
    entries,
    date: (e) => e.when,
    id: (e) => switch (e) {
      PhoneSent(:final item) => item.message.id,
      BbsSent(:final listing) => listing.id,
    },
    connection: (e) => switch (e) {
      PhoneSent(:final item) => item.message.connectionId,
      BbsSent(:final listing) => listing.connectionId,
    },
    number: (e) => switch (e) {
      PhoneSent() => null,
      BbsSent(:final listing) => listing.bbsNumber,
    },
  );
}

/// What the BBS lists for each copy of [item], by recipient id.
Map<int, SentListing> listingsFor(OutgoingItem item, List<SentListing> listings) =>
    mergeSent([item], listings).whereType<PhoneSent>().first.listings;

/// Names from the address book, by callsign.
final contactNamesProvider = StreamProvider<Map<String, String>>((ref) {
  final store = ref.watch(storeProvider);
  return (store.select(store.contacts)..where((c) => c.name.isNotNull())).watch().map(
    (list) => {
      for (final c in list)
        if (c.name!.trim().isNotEmpty) c.callsign.toUpperCase(): c.name!.trim(),
    },
  );
});

final messageProvider = StreamProvider.autoDispose.family<Message?, int>((ref, id) {
  final store = ref.watch(storeProvider);
  return (store.select(store.messages)..where((m) => m.id.equals(id))).watchSingleOrNull();
});

Future<void> setStarred(MailStore store, int id, bool starred) =>
    (store.update(store.messages)..where((m) => m.id.equals(id))).write(MessagesCompanion(starred: Value(starred)));

/// Hides a message here; the next sync kills it on the BBS.
Future<void> setPendingKill(MailStore store, int id, bool pending) =>
    (store.update(store.messages)..where((m) => m.id.equals(id))).write(MessagesCompanion(pendingKill: Value(pending)));

/// Marks messages read or unread here; the app's own read state, so nothing
/// goes to the BBS.
Future<void> setMessagesRead(MailStore store, Iterable<int> ids, bool read) =>
    (store.update(store.messages)..where((m) => m.id.isIn(ids))).write(MessagesCompanion(read: Value(read)));
