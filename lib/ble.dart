import 'package:universal_ble/universal_ble.dart';

/// Why a Bluetooth scan could not start.
enum BleProblem {
  /// Bluetooth is off or unavailable.
  off,

  /// The user has not allowed Bluetooth access.
  denied,

  /// Anything else, for example a scan failure.
  failed,
}

/// Turns a scan failure from the plugin into one of the cases the picker
/// explains in plain words.
BleProblem classifyBleProblem(Object error) {
  if (error is UniversalBleException) {
    switch (error.code) {
      case UniversalBleErrorCode.bluetoothNotEnabled:
      case UniversalBleErrorCode.bluetoothNotAvailable:
        return BleProblem.off;
      case UniversalBleErrorCode.bluetoothUnauthorized:
      case UniversalBleErrorCode.bluetoothNotAllowed:
      case UniversalBleErrorCode.accessDenied:
      case UniversalBleErrorCode.insufficientAuthorization:
        return BleProblem.denied;
      default:
        return BleProblem.failed;
    }
  }
  return BleProblem.failed;
}
