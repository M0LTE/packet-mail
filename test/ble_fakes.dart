import 'dart:async';
import 'dart:typed_data';

import 'package:ax25_ble/ax25_ble.dart';

/// A Bluetooth central fake for picker and link wiring tests. It ignores
/// scan filters and emits everything in [devices], so the picker's own
/// filtering is tested too.
class TestBleCentral implements BleBackend {
  TestBleCentral({List<BleScannedDevice> devices = const [], List<BlePeripheral> peripherals = const []})
    : devices = List.of(devices),
      peripherals = List.of(peripherals);

  final List<BleScannedDevice> devices;
  final List<BlePeripheral> peripherals;
  final _scan = StreamController<BleScannedDevice>.broadcast();
  final List<List<String>> scanServiceFilters = [];
  final List<String?> scanNamePrefixes = [];
  final List<String> connectDeviceIds = [];
  int startScanCalls = 0;
  int stopScanCalls = 0;
  Object? startScanError;
  Object? stopScanError;
  Object? connectError;

  @override
  Stream<BleScannedDevice> get scanResults => _scan.stream;

  @override
  Future<void> startScan({List<String> withServices = const <String>[], String? namePrefix}) async {
    startScanCalls++;
    scanServiceFilters.add(List.of(withServices));
    scanNamePrefixes.add(namePrefix);
    final error = startScanError;
    if (error != null) throw error;
    for (final device in devices) {
      _scan.add(device);
    }
  }

  @override
  Future<void> stopScan() async {
    stopScanCalls++;
    final error = stopScanError;
    if (error != null) throw error;
  }

  void emitScan(BleScannedDevice device) => _scan.add(device);

  @override
  Future<BlePeripheral> connect(String deviceId, {Duration timeout = const Duration(seconds: 10)}) async {
    connectDeviceIds.add(deviceId);
    final error = connectError;
    if (error != null) throw error;
    if (peripherals.isEmpty) throw StateError('No fake peripheral queued for $deviceId.');
    final peripheral = peripherals.removeAt(0);
    return peripheral;
  }
}

class TestBlePeripheral implements BlePeripheral {
  TestBlePeripheral({this.deviceId = 'device-1', this.services = const <BleGattService>[], this.discoverError});

  @override
  final String deviceId;
  final List<BleGattService> services;
  final Object? discoverError;
  final _disconnects = StreamController<BleDisconnectEvent>.broadcast();

  @override
  Future<List<BleGattService>> discoverServices() async {
    final error = discoverError;
    if (error != null) throw error;
    return services;
  }

  @override
  Future<Stream<Uint8List>> subscribeNotifications(String serviceUuid, String characteristicUuid) async =>
      const Stream<Uint8List>.empty();

  @override
  Future<void> unsubscribeNotifications(String serviceUuid, String characteristicUuid) async {}

  @override
  Future<void> write(
    String serviceUuid,
    String characteristicUuid,
    List<int> data, {
    required bool withResponse,
  }) async {}

  @override
  Future<int> requestMtu(int expectedMtu) async => 23;

  @override
  Stream<BleDisconnectEvent> get disconnects => _disconnects.stream;

  @override
  Future<void> disconnect() async {}

  Future<void> dispose() => _disconnects.close();
}
