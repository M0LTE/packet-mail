import 'package:ax25/ax25.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:mail_core/mail_core.dart';
import 'package:test/test.dart';

void main() {
  group('radio connection model', () {
    test('link kinds map to their stored ids and only TCP is not radio', () {
      expect(LinkKind.tcp.isRadio, isFalse);
      for (final kind in [LinkKind.tdbl1, LinkKind.bleKiss, LinkKind.kissTcp]) {
        expect(kind.isRadio, isTrue);
        expect(LinkKind.byId(kind.id), kind);
      }
      expect(LinkKind.byId('unknown'), LinkKind.tcp);
    });

    test('a connect command is one short alphanumeric word', () {
      expect(() => validateConnectCommand(null), returnsNormally);
      expect(() => validateConnectCommand(''), returnsNormally);
      expect(() => validateConnectCommand('BBS'), returnsNormally);
      expect(() => validateConnectCommand('Mail2'), returnsNormally);
      expect(() => validateConnectCommand('A' * maxConnectCommandLength), returnsNormally);
      for (final bad in ['BBS S', 'BBS;X', 'AB-CD', 'BBS\r', 'A' * (maxConnectCommandLength + 1)]) {
        expect(() => validateConnectCommand(bad), throwsArgumentError, reason: bad);
      }
    });

    test('a digipeater path is zero to eight callsigns, in order', () {
      expect(parseDigipeaterPath(null), isEmpty);
      expect(parseDigipeaterPath(''), isEmpty);
      expect(parseDigipeaterPath('DIGI1 digi2-2'), [Callsign('DIGI1'), Callsign('DIGI2', 2)]);
      final eight = [for (var i = 1; i <= maxRadioDigipeaters; i++) Callsign('D$i')];
      expect(parseDigipeaterPath(formatDigipeaterPath(eight)), eight);
      expect(formatDigipeaterPath(const []), isNull);
      expect(() => parseDigipeaterPath('${formatDigipeaterPath(eight)} D9'), throwsFormatException);
      expect(() => parseDigipeaterPath('DIGI1 NOT-A-CALL'), throwsFormatException);
      expect(() => formatDigipeaterPath([...eight, Callsign('D9')]), throwsArgumentError);
    });

    test('stored connection fields expose the radio settings', () async {
      final db = MailStore(NativeDatabase.memory());
      addTearDown(db.close);
      final id = await db
          .into(db.connections)
          .insert(
            ConnectionsCompanion.insert(
              name: 'GB7RDG radio',
              bbsType: 'bpq',
              portKind: 'fbb',
              loginName: '',
              linkKind: const Value('kissTcp'),
              kissHost: const Value('192.168.1.50'),
              kissPort: const Value(8001),
              bbsCallsign: const Value('GB7RDG-1'),
              digipeaters: const Value('DIGI1 DIGI2-2'),
              connectCommand: const Value('BBS'),
            ),
          );
      final c = await (db.select(db.connections)..where((c) => c.id.equals(id))).getSingle();
      expect(c.isRadio, isTrue);
      expect(c.linkKindValue, LinkKind.kissTcp);
      expect([c.kissHost, c.kissPort], ['192.168.1.50', 8001]);
      expect(c.radioBbsCallsign, Callsign('GB7RDG', 1));
      expect(c.radioDigipeaters, [Callsign('DIGI1'), Callsign('DIGI2', 2)]);
      expect(c.radioConnectCommand, 'BBS');
    });
  });

  test('a version 11 database gains the radio columns, defaulting existing connections to TCP', () async {
    final old = MailStore(
      NativeDatabase.memory(
        setup: (raw) {
          raw.execute(
            'CREATE TABLE connections (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, '
            "bbs_type TEXT NOT NULL, port_kind TEXT NOT NULL, login_name TEXT NOT NULL, personal_download TEXT NOT NULL "
            "DEFAULT 'onOpen', last_sync_at INTEGER, last_sync_result TEXT, starts_bbs INTEGER NULL, last_via TEXT NULL, "
            'bbs_call TEXT NULL)',
          );
          raw.execute(
            'CREATE TABLE messages (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, connection_id INTEGER NOT NULL '
            'REFERENCES connections (id) ON DELETE CASCADE, bbs_number INTEGER NOT NULL, type TEXT NOT NULL, '
            'from_call TEXT NOT NULL, to_call TEXT NOT NULL, at TEXT NULL, subject TEXT NOT NULL, date INTEGER NOT NULL, '
            'size INTEGER NULL, bid TEXT NULL, body TEXT NULL, routing TEXT NULL, read INTEGER NOT NULL DEFAULT 0, '
            'starred INTEGER NOT NULL DEFAULT 0, pending_kill INTEGER NOT NULL DEFAULT 0, last_listed_at INTEGER NOT NULL, '
            'UNIQUE (connection_id, bbs_number))',
          );
          raw.execute(
            "INSERT INTO connections (name, bbs_type, port_kind, login_name) VALUES ('GB7RDG', 'bpq', 'fbb', 'tf')",
          );
          raw.execute(
            "INSERT INTO messages (connection_id, bbs_number, type, from_call, to_call, subject, date, "
            "last_listed_at) VALUES (1, 42, 'personal', 'M9TWM', 'M0LTE', 'Antenna', 0, 0)",
          );
          raw.execute('PRAGMA user_version = 11');
        },
      ),
    );
    addTearDown(old.close);
    final c = await old.select(old.connections).getSingle();
    expect([c.name, c.loginName, c.linkKind, c.isRadio], ['GB7RDG', 'tf', 'tcp', false]);
    expect(
      [c.bleDeviceId, c.kissHost, c.kissPort, c.bbsCallsign, c.digipeaters, c.connectCommand],
      [null, null, null, null, null, null],
    );
    expect((await old.select(old.messages).getSingle()).subject, 'Antenna');
  });
}
