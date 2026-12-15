import 'package:flutter/services.dart';

const _channel = MethodChannel('packetmail/app_settings');

/// Opens this app's settings page so the user can allow a refused permission.
Future<void> openAppSettings() async {
  try {
    await _channel.invokeMethod<void>('openAppSettings');
  } on PlatformException {
    // Leave the user where they are if the settings page will not open.
  } on MissingPluginException {
    // Nothing to open on a platform without the channel.
  }
}
