import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let settingsChannel = FlutterMethodChannel(
      name: "packetmail/app_settings",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    settingsChannel.setMethodCallHandler { call, result in
      if call.method == "openAppSettings" {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
          result(FlutterError(code: "open_failed", message: "Could not open settings.", details: nil))
          return
        }
        UIApplication.shared.open(url, options: [:]) { _ in result(nil) }
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
