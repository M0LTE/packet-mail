import 'dart:async';

import 'package:ax25_ble/ax25_ble.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mail_core/mail_core.dart';
import 'package:packetmail/providers.dart';

import 'ble_fakes.dart';
import 'helpers.dart';

Future<void> pumpFrames(WidgetTester tester, {int frames = 8}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

const _kit = BleScannedDevice(deviceId: 'td-1', name: 'TIDRADIO KIT');
const _other = BleScannedDevice(deviceId: 'other-1', name: 'Other');
const _kiss = BleScannedDevice(deviceId: 'kiss-1', name: 'TNC4', serviceUuids: <String>[kissBleServiceUuid]);

Future<TestApp> openAddConnection(
  WidgetTester tester,
  TestBleCentral ble, {
  Future<void> Function(TestApp app)? seed,
}) async {
  final app = TestApp()..gate = Completer();
  await tester.runAsync(() async {
    await app.store
        .into(app.store.identities)
        .insert(IdentitiesCompanion.insert(callsign: 'M0LTE', name: 'Tom', homeBbs: 'GB7RDG.#42.GBR.EURO'));
    await seed?.call(app);
  });
  await app.pump(tester, overrides: [bleBackendProvider.overrideWithValue(ble)]);
  await tapText(tester, 'Settings');
  await tapText(tester, 'Connections');
  await tester.tap(find.byTooltip('Add a connection'));
  await tester.pumpAndSettle();
  return app;
}

Future<void> enterKey(WidgetTester tester, String key, String text) async {
  final f = find.byKey(ValueKey(key));
  await tester.ensureVisible(f);
  await tester.enterText(f, text);
  await tester.pump();
}

Future<void> tapKey(WidgetTester tester, String key) async {
  final f = find.byKey(ValueKey(key));
  await tester.pump(const Duration(milliseconds: 500));
  await Scrollable.ensureVisible(tester.element(f), alignment: 0.5);
  await tester.pump();
  await tester.tap(f);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> chooseLink(WidgetTester tester, String label) async {
  await tapKey(tester, 'radio-link');
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

Future<void> openDevicePicker(WidgetTester tester) async {
  await tapKey(tester, 'ble-device');
  await pumpFrames(tester);
}

void main() {
  testWidgets('radio form validates, tests and saves a TD-BL-1 connection', (tester) async {
    final ble = TestBleCentral(devices: [_other, _kit, _kiss]);
    final app = await openAddConnection(tester, ble);
    await enter(tester, 'Name', 'Field BBS');

    // Network is the default; radio shows the radio fields and hides TCP ones.
    expect(find.text('Port kind'), findsOneWidget);
    await tapText(tester, 'Radio');
    await tester.pumpAndSettle();
    expect(find.text('Link'), findsOneWidget);
    expect(find.byKey(const ValueKey('ble-device')), findsOneWidget);
    expect(find.text('BBS callsign'), findsOneWidget);
    expect(find.text('Digipeater path'), findsOneWidget);
    expect(find.text('Command after connect'), findsOneWidget);
    expect(find.text('Connects as M0LTE from your identity.'), findsOneWidget);
    for (final hidden in ['Port kind', 'Address', 'Login name', 'Password', 'Personal mail']) {
      expect(find.text(hidden), findsNothing, reason: hidden);
    }

    // Nothing filled in: one line each.
    await tapText(tester, 'Save');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Choose a Bluetooth device.'), findsOneWidget);
    expect(find.text('Enter the BBS callsign.'), findsOneWidget);

    await enterKey(tester, 'bbs-callsign', 'gb7rdg-1');
    await enterKey(tester, 'digipeater-path', 'BAD-CALL');
    await enterKey(tester, 'connect-command', 'BBS S');
    await tapText(tester, 'Save');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Not a callsign in the digipeater path: BAD-CALL.'), findsOneWidget);
    expect(find.text('Use one word of up to 12 letters or digits, such as BBS.'), findsOneWidget);

    await enterKey(tester, 'digipeater-path', 'D1 D2 D3 D4 D5 D6 D7 D8 D9');
    await tapText(tester, 'Save');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('A path can have at most 8 digipeaters.'), findsOneWidget);

    await enterKey(tester, 'digipeater-path', ' digi1 digi2-2 ');
    await enterKey(tester, 'connect-command', 'BBS');

    // Pick the TD-BL-1 from the fake central.
    await openDevicePicker(tester);
    expect(find.text('TIDRADIO KIT'), findsOneWidget);
    expect(find.text('Other'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ble-device-td-1')));
    await pumpFrames(tester);
    final deviceField = tester.widget<TextFormField>(find.byKey(const ValueKey('ble-device')));
    expect(deviceField.controller!.text, 'TIDRADIO KIT (td-1)');

    await tapText(tester, 'Test connection');
    await app.settle(tester);
    final draft = app.tested.single;
    expect(draft.linkKind, LinkKind.tdbl1);
    expect(draft.addresses, isEmpty);
    expect(draft.loginName, 'M0LTE');
    expect(draft.bleDeviceId, 'td-1');
    expect(draft.bbsCallsign, 'GB7RDG-1');
    expect(draft.digipeaters, 'DIGI1 DIGI2-2');
    expect(draft.connectCommand, 'BBS');

    await tapText(tester, 'Save');
    await app.settle(tester);
    await tester.pumpAndSettle();
    expect(find.text('TD-BL-1, GB7RDG-1'), findsOneWidget);
    final c = (await tester.runAsync(() => app.store.select(app.store.connections).getSingle()))!;
    final addresses = (await tester.runAsync(() => app.store.addressesOf(c.id)))!;
    expect(addresses, isEmpty);
    expect(
      [c.linkKind, c.bleDeviceId, c.kissHost, c.kissPort, c.bbsCallsign, c.digipeaters, c.connectCommand, c.loginName],
      ['tdbl1', 'td-1', null, null, 'GB7RDG-1', 'DIGI1 DIGI2-2', 'BBS', 'M0LTE'],
    );
    await app.dispose(tester);
  });

  testWidgets('switching radio links shows only the relevant fields and clears the chosen device', (tester) async {
    final ble = TestBleCentral(devices: [_kit, _kiss]);
    final app = await openAddConnection(tester, ble);
    await enter(tester, 'Name', 'Kiss BBS');
    await tapText(tester, 'Radio');
    await tester.pumpAndSettle();

    // Start with TD-BL-1 and choose its device.
    await openDevicePicker(tester);
    await tester.tap(find.byKey(const ValueKey('ble-device-td-1')));
    await pumpFrames(tester);
    expect(tester.widget<TextFormField>(find.byKey(const ValueKey('ble-device'))).controller!.text,
        'TIDRADIO KIT (td-1)');

    // KISS over BLE keeps the device field but filters by service and starts empty.
    await chooseLink(tester, 'KISS over BLE');
    expect(find.byKey(const ValueKey('ble-device')), findsOneWidget);
    expect(tester.widget<TextFormField>(find.byKey(const ValueKey('ble-device'))).controller!.text, '');
    await openDevicePicker(tester);
    expect(find.text('TNC4'), findsOneWidget);
    expect(find.text('TIDRADIO KIT'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ble-device-kiss-1')));
    await pumpFrames(tester);
    expect(tester.widget<TextFormField>(find.byKey(const ValueKey('ble-device'))).controller!.text, 'TNC4 (kiss-1)');

    // KISS over TCP swaps the device field for host and port with default 8001.
    await chooseLink(tester, 'KISS over TCP');
    expect(find.byKey(const ValueKey('ble-device')), findsNothing);
    expect(find.byKey(const ValueKey('kiss-host')), findsOneWidget);
    expect(find.byKey(const ValueKey('kiss-port')), findsOneWidget);
    expect(find.widgetWithText(TextFormField, '8001'), findsOneWidget);

    await enterKey(tester, 'kiss-host', '192.168.1.20');
    await enterKey(tester, 'bbs-callsign', 'gb7rdg');
    await enterKey(tester, 'digipeater-path', 'DIGI1');
    await enterKey(tester, 'connect-command', 'BBS');
    await tapText(tester, 'Test connection');
    await app.settle(tester);
    final draft = app.tested.single;
    expect(draft.linkKind, LinkKind.kissTcp);
    expect(draft.bleDeviceId, isNull);
    expect(draft.kissHost, '192.168.1.20');
    expect(draft.kissPort, 8001);
    expect(draft.bbsCallsign, 'GB7RDG');
    expect(draft.digipeaters, 'DIGI1');
    expect(draft.loginName, 'M0LTE');

    await tapText(tester, 'Save');
    await app.settle(tester);
    await tester.pumpAndSettle();
    expect(find.text('192.168.1.20:8001, GB7RDG'), findsOneWidget);
    final c = (await tester.runAsync(() => app.store.select(app.store.connections).getSingle()))!;
    expect(
      [c.linkKind, c.bleDeviceId, c.kissHost, c.kissPort, c.bbsCallsign, c.digipeaters, c.connectCommand],
      ['kissTcp', null, '192.168.1.20', 8001, 'GB7RDG', 'DIGI1', 'BBS'],
    );
    await app.dispose(tester);
  });

  testWidgets('switching back to Network restores the TCP fields', (tester) async {
    final app = await openAddConnection(tester, TestBleCentral());
    await tapText(tester, 'Radio');
    await tester.pumpAndSettle();
    expect(find.text('BBS callsign'), findsOneWidget);
    await tapText(tester, 'Network');
    await tester.pumpAndSettle();
    expect(find.text('BBS callsign'), findsNothing);
    expect(find.text('Link'), findsNothing);
    expect(find.text('Port kind'), findsOneWidget);
    expect(find.text('Address'), findsOneWidget);
    expect(find.text('Login name'), findsOneWidget);
    expect(find.text('Password'), findsOneWidget);
    expect(find.text('Personal mail'), findsOneWidget);
    await app.dispose(tester);
  });

  testWidgets('editing a stored TD-BL-1 connection keeps lastVia and bbsCall when saved unchanged', (tester) async {
    final app = TestApp()..gate = Completer();
    late int id;
    await tester.runAsync(() async {
      await app.store
          .into(app.store.identities)
          .insert(IdentitiesCompanion.insert(callsign: 'M0LTE', name: 'Tom', homeBbs: 'GB7RDG.#42.GBR.EURO'));
      id = await app.store.into(app.store.connections).insert(
            ConnectionsCompanion.insert(
              name: 'Radio BBS',
              bbsType: 'bpq',
              portKind: 'fbb',
              loginName: 'M0LTE',
              linkKind: const Value('tdbl1'),
              bleDeviceId: const Value('td-1'),
              bbsCallsign: const Value('GB7RDG-1'),
              digipeaters: const Value('DIGI1 DIGI2-2'),
              connectCommand: const Value('BBS'),
              lastSyncAt: Value(DateTime(2026, 10, 28, 9, 12)),
              lastVia: const Value('TD-BL-1'),
              bbsCall: const Value('GB7RDG'),
            ),
          );
    });
    await app.pump(tester, overrides: [bleBackendProvider.overrideWithValue(TestBleCentral())]);
    await tapText(tester, 'Settings');
    await tapText(tester, 'Connections');
    await app.settle(tester);
    await tapText(tester, 'Radio BBS');
    await app.settle(tester);
    expect(find.text('TD-BL-1'), findsOneWidget);
    expect(tester.widget<TextFormField>(find.byKey(const ValueKey('ble-device'))).controller!.text, 'td-1');
    expect(tester.widget<TextFormField>(find.byKey(const ValueKey('bbs-callsign'))).controller!.text, 'GB7RDG-1');
    expect(tester.widget<TextFormField>(find.byKey(const ValueKey('digipeater-path'))).controller!.text,
        'DIGI1 DIGI2-2');
    expect(tester.widget<TextFormField>(find.byKey(const ValueKey('connect-command'))).controller!.text, 'BBS');

    await tapText(tester, 'Save');
    await app.settle(tester);
    await tester.pumpAndSettle();
    final c = (await tester.runAsync(
        () => (app.store.select(app.store.connections)..where((c) => c.id.equals(id))).getSingle()))!;
    expect([c.lastVia, c.bbsCall, c.bleDeviceId, c.bbsCallsign], ['TD-BL-1', 'GB7RDG', 'td-1', 'GB7RDG-1']);
    await app.dispose(tester);
  });

  testWidgets('radio connections show the link and last sync via it', (tester) async {
    final app = TestApp()..gate = Completer();
    await tester.runAsync(() async {
      await app.store
          .into(app.store.identities)
          .insert(IdentitiesCompanion.insert(callsign: 'M0LTE', name: 'Tom', homeBbs: 'GB7RDG.#42.GBR.EURO'));
      await app.store
          .into(app.store.connections)
          .insert(
            ConnectionsCompanion.insert(
              name: 'Radio BBS',
              bbsType: 'bpq',
              portKind: 'fbb',
              loginName: 'M0LTE',
              linkKind: const Value('tdbl1'),
              bleDeviceId: const Value('td-1'),
              bbsCallsign: const Value('GB7RDG-1'),
              lastSyncAt: Value(DateTime(2026, 10, 28, 9, 12)),
              lastSyncResult: const Value('No new mail.'),
            ),
          );
      await app.store
          .into(app.store.connections)
          .insert(
            ConnectionsCompanion.insert(
              name: 'Kiss BBS',
              bbsType: 'bpq',
              portKind: 'fbb',
              loginName: 'M0LTE',
              linkKind: const Value('kissTcp'),
              kissHost: const Value('192.168.1.20'),
              kissPort: const Value(8001),
              bbsCallsign: const Value('GB7RDG'),
              lastSyncAt: Value(DateTime(2026, 10, 28, 9, 12)),
              lastSyncResult: const Value('No new mail.'),
              lastVia: const Value('192.168.1.20:8001'),
            ),
          );
    });
    await app.pump(tester);
    await tapText(tester, 'Settings');
    await tapText(tester, 'Connections');
    await app.settle(tester);
    expect(find.text('TD-BL-1, GB7RDG-1'), findsOneWidget);
    // The TD-BL-1 sync had no stored lastVia, so the link is still shown.
    expect(find.text('Last sync 28 Oct 09:12 via TD-BL-1: No new mail.'), findsOneWidget);
    expect(find.text('192.168.1.20:8001, GB7RDG'), findsOneWidget);
    expect(find.text('Last sync 28 Oct 09:12 via 192.168.1.20:8001: No new mail.'), findsOneWidget);
    await app.dispose(tester);
  });
}
