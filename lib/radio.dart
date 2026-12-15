import 'dart:async';

import 'package:ax25_ble/ax25_ble.dart';
import 'package:mail_core/mail_core.dart';
import 'package:modem_host/modem_host.dart';
import 'package:modem_host/tcp.dart';
import 'package:universal_ble/universal_ble.dart';

/// What kind of radio link to open, and the settings it needs.
class RadioLinkSpec {
  const RadioLinkSpec({required this.kind, this.bleDeviceId, this.kissHost, this.kissPort});

  final LinkKind kind;
  final String? bleDeviceId;
  final String? kissHost;
  final int? kissPort;
}

/// Opens a [ByteLink] for [spec]. Tests swap it for a fake link.
typedef ByteLinkOpener = Future<ByteLink> Function(RadioLinkSpec spec);

/// A BLE central backed by the phone's Bluetooth stack.
BleBackend newBleCentral() => UniversalBleCentral();

/// The label shown for a radio link, for example "TD-BL-1" or "192.168.1.20:8001".
String radioLinkLabel(LinkKind kind, {String? kissHost, int? kissPort}) => switch (kind) {
  LinkKind.tdbl1 => 'TD-BL-1',
  LinkKind.bleKiss => 'KISS over BLE',
  LinkKind.kissTcp =>
    kissHost == null || kissHost.isEmpty || kissPort == null ? 'KISS over TCP' : '$kissHost:$kissPort',
  LinkKind.tcp => 'Network',
};

/// The link label for a stored radio [connection].
String connectionRadioLabel(Connection connection) =>
    radioLinkLabel(connection.linkKindValue, kissHost: connection.kissHost, kissPort: connection.kissPort);

/// Opens the link described by [spec] using [ble] for the three radio links.
Future<ByteLink> openByteLink(RadioLinkSpec spec, {required BleBackend ble, Clock? clock}) async {
  switch (spec.kind) {
    case LinkKind.tdbl1:
      return TdBl1ByteLink.connect(ble, deviceId: _nonEmpty(spec.bleDeviceId), clock: clock);
    case LinkKind.bleKiss:
      final chosen = _nonEmpty(spec.bleDeviceId);
      return KissBleByteLink.connect(chosen == null ? ble : _ChosenBleBackend(ble, chosen), clock: clock);
    case LinkKind.kissTcp:
      final host = spec.kissHost;
      final port = spec.kissPort;
      if (host == null || host.isEmpty || port == null) {
        throw ArgumentError('A KISS over TCP link needs a host and port.');
      }
      return TcpByteLink.connect(host, port, clock: clock);
    case LinkKind.tcp:
      throw ArgumentError.value(spec.kind, 'kind', 'is not a radio link');
  }
}

String? _nonEmpty(String? text) {
  final s = text?.trim() ?? '';
  return s.isEmpty ? null : s;
}

/// Forwards to a real central, but gives a KISS-over-BLE link the chosen
/// device directly instead of letting its scan pick the first one it sees.
class _ChosenBleBackend implements BleBackend {
  _ChosenBleBackend(this._inner, this._deviceId);

  final BleBackend _inner;
  final String _deviceId;
  final _scan = StreamController<BleScannedDevice>.broadcast();

  @override
  Stream<BleScannedDevice> get scanResults => _scan.stream;

  @override
  Future<void> startScan({List<String> withServices = const <String>[], String? namePrefix}) async {
    if (!_scan.isClosed) {
      _scan.add(BleScannedDevice(deviceId: _deviceId, serviceUuids: const <String>[kissBleServiceUuid]));
    }
  }

  @override
  Future<void> stopScan() async {
    if (!_scan.isClosed) await _scan.close();
  }

  @override
  Future<BlePeripheral> connect(String deviceId, {Duration timeout = const Duration(seconds: 10)}) =>
      _inner.connect(_deviceId, timeout: timeout);
}

/// Translates link setup failures into the problems mail_core explains in
/// plain words. Returns null when [error] should be left as it is.
///
/// A timeout is a radio no-answer only on the Bluetooth links. On KISS over
/// TCP it stays a timeout so `describeConnectionProblem` names the host.
Exception? radioSetupProblem(Object error, {LinkKind? kind}) {
  if (error is RadioLinkException) return error;
  if (error is UniversalBleException) {
    switch (error.code) {
      case UniversalBleErrorCode.bluetoothNotEnabled:
      case UniversalBleErrorCode.bluetoothNotAvailable:
        return RadioLinkException(RadioProblem.bluetoothOff, error.message);
      case UniversalBleErrorCode.bluetoothUnauthorized:
      case UniversalBleErrorCode.bluetoothNotAllowed:
      case UniversalBleErrorCode.accessDenied:
      case UniversalBleErrorCode.insufficientAuthorization:
        return RadioLinkException(RadioProblem.bluetoothDenied, error.message);
      default:
        return RadioLinkException(RadioProblem.noAnswer, error.message);
    }
  }
  if (error is BleLinkException) return RadioLinkException(RadioProblem.noAnswer, error.message);
  if (error is TimeoutException && kind != null && kind.isRadio && kind != LinkKind.kissTcp) {
    return RadioLinkException(RadioProblem.noAnswer, '$error');
  }
  return null;
}

/// Opens a radio transport over the link in [spec], with a [KissModem] and
/// mail_core's [Ax25Transport]. Validation happens before the link is opened.
Future<Ax25Transport> openRadioTransport({
  required RadioLinkSpec spec,
  required String localCallsign,
  required String bbsCallsign,
  String? digipeaters,
  String? connectCommand,
  required BleBackend ble,
  ByteLinkOpener? openLink,
  Duration timeout = const Duration(seconds: 30),
  Clock? clock,
}) async {
  final local = parseRadioCallsign(localCallsign);
  final remote = parseRadioCallsign(bbsCallsign);
  final via = parseDigipeaterPath(digipeaters);
  validateConnectCommand(connectCommand);
  final command = connectCommand == null || connectCommand.isEmpty ? null : connectCommand;

  ByteLink link;
  try {
    link = await (openLink ?? (s) => openByteLink(s, ble: ble, clock: clock))(spec);
  } on Object catch (error) {
    final mapped = radioSetupProblem(error, kind: spec.kind);
    if (mapped != null) throw mapped;
    rethrow;
  }
  final modem = KissModem(link: link, clock: clock, configuration: const KissConfiguration(datagramRoom: 4096));
  return connectAx25(
    modem: modem,
    local: local,
    remote: remote,
    via: via,
    connectCommand: command,
    timeout: timeout,
    clock: clock,
  );
}
