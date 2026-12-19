import AVFoundation
import Flutter
import MediaPlayer
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var initialBrightness: CGFloat?
  private var volumeView: MPVolumeView?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(
      name: "sourin/system_av",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "getBrightness":
        result(Double(UIScreen.main.brightness))
      case "setBrightness":
        guard let args = call.arguments as? [String: Any],
              let value = args["value"] as? Double else {
          result(false)
          return
        }
        let clamped = max(0.0, min(1.0, value))
        if self.initialBrightness == nil {
          self.initialBrightness = UIScreen.main.brightness
        }
        UIScreen.main.brightness = CGFloat(clamped)
        result(true)
      case "resetBrightness":
        if let saved = self.initialBrightness {
          UIScreen.main.brightness = saved
          self.initialBrightness = nil
        }
        result(true)
      case "getVolume":
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(true)
        result(Double(session.outputVolume))
      case "setVolume":
        guard let args = call.arguments as? [String: Any],
              let value = args["value"] as? Double else {
          result(false)
          return
        }
        let clamped = Float(max(0.0, min(1.0, value)))
        self.setSystemVolume(clamped)
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func setSystemVolume(_ value: Float) {
    DispatchQueue.main.async {
      let view = self.ensureVolumeView()
      for subview in view.subviews {
        if let slider = subview as? UISlider {
          slider.value = value
          slider.sendActions(for: .touchUpInside)
          break
        }
      }
    }
  }

  private func ensureVolumeView() -> MPVolumeView {
    if let existing = volumeView {
      if existing.superview == nil {
        attachVolumeView(existing)
      }
      return existing
    }
    let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
    view.alpha = 0.0001
    attachVolumeView(view)
    volumeView = view
    return view
  }

  private func attachVolumeView(_ view: MPVolumeView) {
    if let window = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .flatMap({ $0.windows })
      .first(where: { $0.isKeyWindow }) {
      window.addSubview(view)
    }
  }
}
