import 'package:drift/drift.dart';

import '../charset.dart';
import 'tables.dart';

part 'mail_store.g.dart';

/// The app's local database. Everything the screens show comes from here.
@DriftDatabase(tables: [Identities, Connections, ConnectionAddresses, Messages, SentListings, Outgoing, OutgoingRecipients, Contacts, Subscriptions, BlockedStations])
class MailStore extends _$MailStore {
  MailStore(super.executor);

  @override
  int get schemaVersion => 12;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) => m.createAll(),
        onUpgrade: (m, from, to) async {
          // Add the radio columns before the version 6 connections rebuild:
          // that migration copies every current column.
          if (from < 12) {
            if (await _lacksColumn('connections', 'link_kind')) await m.addColumn(connections, connections.linkKind);
            if (await _lacksColumn('connections', 'ble_device_id')) {
              await m.addColumn(connections, connections.bleDeviceId);
            }
            if (await _lacksColumn('connections', 'kiss_host')) await m.addColumn(connections, connections.kissHost);
            if (await _lacksColumn('connections', 'kiss_port')) await m.addColumn(connections, connections.kissPort);
            if (await _lacksColumn('connections', 'bbs_callsign')) {
              await m.addColumn(connections, connections.bbsCallsign);
            }
            if (await _lacksColumn('connections', 'digipeaters')) {
              await m.addColumn(connections, connections.digipeaters);
            }
            if (await _lacksColumn('connections', 'connect_command')) {
              await m.addColumn(connections, connections.connectCommand);
            }
          }
          if (from < 2) await m.createTable(sentListings);
          if (from < 3) await m.addColumn(outgoingRecipients, outgoingRecipients.knownTop);
          if (from < 4) await m.createTable(blockedStations);
          if (from < 5) await m.addColumn(connections, connections.startsBbs);
          if (from < 6) {
            // Each connection's host and port become its one address.
            // Safe to run again if the app stopped part way.
            await customStatement('DROP TABLE IF EXISTS connection_addresses');
            await m.createTable(connectionAddresses);
            await customStatement('INSERT INTO connection_addresses (connection_id, position, host, port) '
                'SELECT id, 0, host, port FROM connections');
            // Rebuilding the table must not cascade into the mail that refers to it.
            await customStatement('PRAGMA foreign_keys = OFF');
            await m.alterTable(TableMigration(connections, newColumns: [connections.lastVia, connections.bbsCall]));
          }
          if (from >= 6 && from < 7) await m.addColumn(connections, connections.bbsCall);
          // Again at 9, when the older code pages joined in.
          if (from < 9) await _decodeStoredText();
          if (from >= 9 && from < 10) await _dropStrayControls();
          // Only where missing, as some tests start from part of a database or a newer one.
          if (from < 11 && await _lacksColumn('outgoing', 'reply_to')) await m.addColumn(outgoing, outgoing.replyTo);
        },
        beforeOpen: (details) async => customStatement('PRAGMA foreign_keys = ON'),
      );

  Future<bool> _hasTable(String name) async =>
      (await customSelect("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", variables: [Variable(name)])
              .get())
          .isNotEmpty;

  /// Whether [table] is there without [column].
  Future<bool> _lacksColumn(String table, String column) async {
    if (!await _hasTable(table)) return false;
    final columns = await customSelect('PRAGMA table_info($table)').get();
    return !columns.any((c) => c.read<String>('name') == column);
  }

  /// Mail read before the app understood UTF-8 and the older code pages
  /// is stored as Latin-1.
  /// Plain SQL, since an old database may lack later columns or tables.
  Future<void> _decodeStoredText() async {
    for (final table in ['messages', 'sent_listings']) {
      if (!await _hasTable(table)) continue;
      for (final row in await customSelect('SELECT id, subject, body FROM $table').get()) {
        final subject = row.read<String>('subject');
        final body = row.readNullable<String>('body');
        final newSubject = decodeMailText(subject);
        final newBody = body == null ? null : decodeMailText(body);
        if (newSubject == subject && newBody == body) continue;
        await customStatement(
            'UPDATE $table SET subject = ?, body = ? WHERE id = ?', [newSubject, newBody, row.read<int>('id')]);
      }
    }
  }

  /// Mail stored before stray control characters were dropped on reading.
  /// Only those go; the text was decoded already.
  Future<void> _dropStrayControls() async {
    for (final table in ['messages', 'sent_listings']) {
      for (final row in await customSelect('SELECT id, subject, body FROM $table').get()) {
        final subject = row.read<String>('subject');
        final body = row.readNullable<String>('body');
        final newSubject = withoutStrayControls(subject);
        final newBody = body == null ? null : withoutStrayControls(body);
        if (newSubject == subject && newBody == body) continue;
        await customStatement(
            'UPDATE $table SET subject = ?, body = ? WHERE id = ?', [newSubject, newBody, row.read<int>('id')]);
      }
    }
  }

  /// A connection's addresses, in the order they are tried.
  Future<List<ConnectionAddress>> addressesOf(int connectionId) => (select(connectionAddresses)
        ..where((a) => a.connectionId.equals(connectionId))
        ..orderBy([(a) => OrderingTerm(expression: a.position), (a) => OrderingTerm(expression: a.id)]))
      .get();

  /// Every connection's addresses, in order, by connection id.
  Stream<Map<int, List<ConnectionAddress>>> watchAddresses() => (select(connectionAddresses)
        ..orderBy([(a) => OrderingTerm(expression: a.position), (a) => OrderingTerm(expression: a.id)]))
      .watch()
      .map((rows) {
        final byConnection = <int, List<ConnectionAddress>>{};
        for (final a in rows) {
          (byConnection[a.connectionId] ??= []).add(a);
        }
        return byConnection;
      });

  /// Messages as [where] picks them (SQL on the messages table, with
  /// [variables] for its `?`s), without their text or routing: with
  /// thousands of bulletins those are most of the store, and a list or a
  /// listing check needs neither. [Message.body] is '' when the text is here
  /// and null when only the headers are; [Message.routing] is null.
  Selectable<Message> messageHeaders(String where, [List<Variable> variables = const []]) {
    final columns = [
      for (final c in messages.$columns)
        switch (c.name) {
          'body' => "CASE WHEN body IS NULL THEN NULL ELSE '' END AS body",
          'routing' => 'NULL AS routing',
          final name => '"$name"',
        },
    ].join(', ');
    return customSelect('SELECT $columns FROM messages WHERE $where', variables: variables, readsFrom: {messages})
        .map((row) => messages.map(row.data));
  }

  /// Replaces a connection's addresses with [addresses], in that order.
  Future<void> setAddresses(int connectionId, List<HostPort> addresses) => transaction(() async {
        await (delete(connectionAddresses)..where((a) => a.connectionId.equals(connectionId))).go();
        for (final (i, a) in addresses.indexed) {
          await into(connectionAddresses).insert(ConnectionAddressesCompanion.insert(
              connectionId: connectionId, position: i, host: a.host, port: a.port));
        }
      });
}

/// A host and port a BBS can be reached on.
class HostPort {
  const HostPort(this.host, this.port);

  final String host;
  final int port;

  @override
  bool operator ==(Object other) => other is HostPort && other.host.toLowerCase() == host.toLowerCase() && other.port == port;

  @override
  int get hashCode => Object.hash(host.toLowerCase(), port);

  @override
  String toString() => '$host:$port';
}

extension ConnectionAddressHostPort on ConnectionAddress {
  HostPort get hostPort => HostPort(host, port);
}
