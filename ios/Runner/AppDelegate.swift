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
    engineBridge.pluginRegistry.registrar(forPlugin: "ImportLinks")?
      .addSceneDelegate(ImportLinks.shared)

    let messenger = engineBridge.applicationRegistrar.messenger()
    VpnChannel.register(messenger: messenger)
    CloudSyncChannel.register(messenger: messenger)
    WebAuthChannel.register(messenger: messenger, anchor: nil)
  }
}
