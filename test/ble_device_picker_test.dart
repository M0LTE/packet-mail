import 'package:ax25_ble/ax25_ble.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mail_core/mail_core.dart';
import 'package:packetmail/providers.dart';
import 'package:packetmail/screens/ble_device_picker.dart';
import 'package:universal_ble/universal_ble.dart';

import 'ble_fakes.dart';

Future<void> pumpFrames(WidgetTester tester, {int frames = 8}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

const _kit = BleScannedDevice(deviceId: 'td-1', name: 'TIDRADIO KIT');
const _other = BleScannedDevice(deviceId: 'other-1', name: 'Other');
const _kiss = BleScannedDevice(deviceId: 'kiss-1', name: 'TNC4', serviceUuids: <String>[kissBleServiceUuid]);

Future<void> openPicker(
  WidgetTester tester,
  TestBleCentral ble, {
  LinkKind kind = LinkKind.tdbl1,
  void Function(BleScannedDevice?)? onResult,
  Future<void> Function()? openSettings,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        bleBackendProvider.overrideWithValue(ble),
        appSettingsOpenerProvider.overrideWithValue(openSettings ?? () async {}),
      ],
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  final result = await Navigator.of(context).push<BleScannedDevice>(
                    MaterialPageRoute<BleScannedDevice>(builder: (_) => BleDevicePickerScreen(linkKind: kind)),
                  );
                  onResult?.call(result);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await pumpFrames(tester);
}

void main() {
  testWidgets('TD-BL-1 lists devices by name and returns the chosen id', (tester) async {
    final ble = TestBleCentral(devices: [_other, _kit]);
    BleScannedDevice? result;
    await openPicker(tester, ble, kind: LinkKind.tdbl1, onResult: (r) => result = r);
    expect(ble.scanNamePrefixes, [tdBl1AdvertisedName]);
    expect(ble.scanServiceFilters, [<String>[]]);
    expect(find.text('TIDRADIO KIT'), findsOneWidget);
    expect(find.text('Other'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ble-device-td-1')));
    // Picking stops the scan itself, before the route's dispose runs.
    expect(ble.stopScanCalls, 1);
    await pumpFrames(tester);

    expect(find.text('open'), findsOneWidget);
    expect(result?.deviceId, 'td-1');
  });

  testWidgets('KISS over BLE lists devices by service and returns the chosen id', (tester) async {
    final ble = TestBleCentral(devices: [_other, _kiss]);
    BleScannedDevice? result;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bleBackendProvider.overrideWithValue(ble),
          appSettingsOpenerProvider.overrideWithValue(() async {}),
        ],
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    result = await Navigator.of(context).push<BleScannedDevice>(
                      MaterialPageRoute<BleScannedDevice>(
                        builder: (_) => const BleDevicePickerScreen(linkKind: LinkKind.bleKiss),
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await pumpFrames(tester);
    expect(ble.scanServiceFilters, [
      [kissBleServiceUuid],
    ]);
    expect(ble.scanNamePrefixes, [null]);
    expect(find.text('TNC4'), findsOneWidget);
    expect(find.text('Other'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ble-device-kiss-1')));
    await pumpFrames(tester);
    expect(result?.deviceId, 'kiss-1');
  });

  testWidgets('Bluetooth off says so and Try again rescans', (tester) async {
    final ble = TestBleCentral(devices: [_kit]);
    ble.startScanError = UniversalBleException(
      code: UniversalBleErrorCode.bluetoothNotEnabled,
      message: 'Bluetooth is off',
    );
    await openPicker(tester, ble);
    expect(find.text('Bluetooth is off. Turn it on and try again.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);

    ble.startScanError = null;
    await tester.tap(find.text('Try again'));
    await pumpFrames(tester);
    expect(find.text('TIDRADIO KIT'), findsOneWidget);
    expect(ble.startScanCalls, 2);
  });

  testWidgets('permission denied says so plainly and offers settings and retry', (tester) async {
    final ble = TestBleCentral(devices: [_kit]);
    ble.startScanError = UniversalBleException(code: UniversalBleErrorCode.bluetoothUnauthorized, message: 'Denied');
    var opened = 0;
    await openPicker(tester, ble, openSettings: () async => opened++);
    expect(find.text('Packet Mail needs Bluetooth permission. Allow it in Settings and try again.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    await tester.tap(find.text('Open settings'));
    await tester.pump();
    expect(opened, 1);
  });

  testWidgets('leaving the picker mid-scan stops the scan', (tester) async {
    final ble = TestBleCentral(devices: [_kit]);
    BleScannedDevice? result;
    await openPicker(tester, ble, onResult: (r) => result = r);
    expect(find.text('TIDRADIO KIT'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await pumpFrames(tester, frames: 20);
    await tester.pump();
    expect(result, isNull);
    expect(ble.stopScanCalls, 1);
  });

  testWidgets('nothing found says so and Scan again rescans', (tester) async {
    final ble = TestBleCentral();
    await openPicker(tester, ble);
    expect(find.text('Scanning...'), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
    await tester.pump();
    expect(find.text('No devices found. Check the device is on and nearby.'), findsOneWidget);
    expect(find.text('Scan again'), findsOneWidget);
    expect(ble.stopScanCalls, greaterThan(0));

    ble.devices.add(_kit);
    await tester.tap(find.text('Scan again'));
    await pumpFrames(tester);
    expect(find.text('TIDRADIO KIT'), findsOneWidget);
    expect(ble.startScanCalls, 2);
  });
}
