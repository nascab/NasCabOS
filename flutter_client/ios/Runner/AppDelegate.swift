import Flutter
import UIKit
import AVFoundation
import Photos

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var audioSessionChannel: FlutterMethodChannel?
  private var livePhotoChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // Flutter 3.35+ 的 UIScene 生命周期下，storyboard 里的 FlutterViewController 使用隐式引擎，
  // 插件与 App 级 MethodChannel 必须在这里注册，否则 Dart 侧调用会抛 MissingPluginException。
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let channel = FlutterMethodChannel(
      name: "nascab.music.audio_session",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { [weak self] (call, result) in
      self?.handleAudioSession(call: call, result: result)
    }
    audioSessionChannel = channel

    let lvpChannel = FlutterMethodChannel(
      name: "nascab.live_photo",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    lvpChannel.setMethodCallHandler { [weak self] (call, result) in
      self?.handleLivePhoto(call: call, result: result)
    }
    livePhotoChannel = lvpChannel
  }

  private func handleAudioSession(call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "activatePlayback":
      do {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.allowBluetooth, .allowBluetoothA2DP])
        try session.setActive(true, options: [])
        result(nil)
      } catch {
        result(FlutterError(code: "AUDIO_SESSION", message: error.localizedDescription, details: nil))
      }
    case "deactivatePlayback":
      do {
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        result(nil)
      } catch {
        result(FlutterError(code: "AUDIO_SESSION", message: error.localizedDescription, details: nil))
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Live Photo

  private func handleLivePhoto(call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "saveLivePhoto":
      guard
        let args = call.arguments as? [String: Any],
        let photoPath = args["photoPath"] as? String,
        let videoPath = args["videoPath"] as? String,
        !photoPath.isEmpty,
        !videoPath.isEmpty
      else {
        result(FlutterError(
          code: "LIVE_PHOTO_INVALID_ARGS",
          message: "photoPath and videoPath are required",
          details: nil
        ))
        return
      }
      saveLivePhoto(photoPath: photoPath, videoPath: videoPath, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 把静图与配对 MOV 作为同一个 Live Photo 资源写入系统相册。
  /// 两者都来自原始文件，内容标识符一致，iOS 才能识别为可播放的 Live Photo。
  private func saveLivePhoto(
    photoPath: String,
    videoPath: String,
    result: @escaping FlutterResult
  ) {
    let fm = FileManager.default
    guard fm.fileExists(atPath: photoPath), fm.fileExists(atPath: videoPath) else {
      result(FlutterError(
        code: "LIVE_PHOTO_FILE_MISSING",
        message: "photo or video file not found",
        details: nil
      ))
      return
    }

    let photoURL = URL(fileURLWithPath: photoPath)
    let videoURL = URL(fileURLWithPath: videoPath)

    let performSave = {
      PHPhotoLibrary.shared().performChanges({
        let request = PHAssetCreationRequest.forAsset()
        let options = PHAssetResourceCreationOptions()
        options.shouldMoveFile = false
        request.addResource(with: .photo, fileURL: photoURL, options: options)
        request.addResource(with: .pairedVideo, fileURL: videoURL, options: options)
      }, completionHandler: { success, error in
        DispatchQueue.main.async {
          if success {
            result(true)
          } else {
            result(FlutterError(
              code: "LIVE_PHOTO_SAVE_FAILED",
              message: error?.localizedDescription ?? "failed to save live photo",
              details: nil
            ))
          }
        }
      })
    }

    let onAuthorization: (PHAuthorizationStatus) -> Void = { status in
      DispatchQueue.main.async {
        if status == .authorized || status == .limited {
          performSave()
        } else {
          result(FlutterError(
            code: "LIVE_PHOTO_DENIED",
            message: "photo library add permission denied",
            details: nil
          ))
        }
      }
    }

    if #available(iOS 14, *) {
      PHPhotoLibrary.requestAuthorization(for: .addOnly, handler: onAuthorization)
    } else {
      PHPhotoLibrary.requestAuthorization(onAuthorization)
    }
  }

}
