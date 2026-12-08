import UIKit
import Flutter
import AVFoundation
import MediaPlayer
import Network
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, UIDocumentPickerDelegate {
  private var pendingPickerResult: FlutterResult?
  private var pendingPickerDirName: String = "imported"
  private var savedSystemBrightness: CGFloat?
  private let networkMonitor = NWPathMonitor()
  private var currentNetworkType: String = "wifi"
  private lazy var volumeView: MPVolumeView = {
    let v = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    v.alpha = 0.0001
    v.isUserInteractionEnabled = false
    v.showsRouteButton = false
    return v
  }()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)

    UIDevice.current.isBatteryMonitoringEnabled = true
    configureAudioSession(active: true)
    startNetworkMonitor()
    if let win = window {
      win.addSubview(volumeView)
    }

    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: "moumou/video_info",
        binaryMessenger: controller.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        self?.handleMethodCall(call, result: result)
      }
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func configureAudioSession(active: Bool) {
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
      try session.setActive(active)
    } catch {
      NSLog("[AppDelegate] AVAudioSession error: \(error)")
    }
  }

  private func startNetworkMonitor() {
    networkMonitor.pathUpdateHandler = { [weak self] path in
      if path.status != .satisfied {
        self?.currentNetworkType = "none"
      } else if path.usesInterfaceType(.wifi) {
        self?.currentNetworkType = "wifi"
      } else if path.usesInterfaceType(.cellular) {
        self?.currentNetworkType = "cellular"
      } else {
        self?.currentNetworkType = "other"
      }
    }
    networkMonitor.start(queue: DispatchQueue(label: "moumou.network.monitor"))
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]

    switch call.method {
    // ── 远程 MP4 内嵌封面提取（AVURLAsset HTTP Range，不下整片）──
    case "extractRemoteCover":
      guard let urlStr = args["url"] as? String,
            let url = URL(string: urlStr),
            let outputPath = args["outputPath"] as? String else {
        result(false)
        return
      }
      extractRemoteCover(url: url, outputPath: outputPath, result: result)

    // ── 屏幕亮度 / 系统音量 / 电量 / 网络 ──
    case "getBrightness":
      result(Double(UIScreen.main.brightness))

    case "setWindowBrightness":
      if let value = args["brightness"] as? Double {
        DispatchQueue.main.async {
          if value < 0 {
            if let original = self.savedSystemBrightness {
              UIScreen.main.brightness = original
              self.savedSystemBrightness = nil
            }
          } else {
            if self.savedSystemBrightness == nil {
              self.savedSystemBrightness = UIScreen.main.brightness
            }
            UIScreen.main.brightness = max(0.01, min(1.0, CGFloat(value)))
          }
        }
      }
      result(nil)

    case "getSystemVolume":
      result(Double(AVAudioSession.sharedInstance().outputVolume) * 100.0)

    case "setSystemVolume":
      if let value = args["volume"] as? Double {
        let clamped = Float(max(0.0, min(1.0, value / 100.0)))
        DispatchQueue.main.async {
          if self.volumeView.superview == nil, let win = self.window {
            win.addSubview(self.volumeView)
          }
          if let slider = self.volumeView.subviews.first(where: { $0 is UISlider }) as? UISlider {
            slider.setValue(clamped, animated: false)
            slider.sendActions(for: .touchUpInside)
          }
        }
      }
      result(nil)

    case "getBatteryLevel":
      let level = UIDevice.current.batteryLevel
      result(level < 0 ? 100 : Int(level * 100))

    case "getNetworkType":
      result(currentNetworkType)

    case "isAutoRotateEnabled":
      result(1)

    case "requestLocalNetworkPermission":
      result(true)

    case "startBackgroundPlayback":
      configureAudioSession(active: true)
      result(nil)

    case "stopBackgroundPlayback":
      result(nil)

    // ── 系统信息 / 目录 ──
    case "getSdkInt":
      result(0)

    case "getPrimaryAbi":
      result("arm64")

    case "getStorageRoots":
      if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
        result([docs.path])
      } else {
        result([])
      }

    case "getFontsDirectory":
      result(appSupportSubdir("fonts").path)

    case "listFontEntries":
      result(listFontEntries())

    case "clearFontsDirectory":
      clearDirectory(appSupportSubdir("fonts"))
      result(nil)

    // ── 文件选择器（外挂字幕 / 弹幕 / 音轨 / 字体）──
    case "openDocumentPicker":
      openDocumentPicker(dirName: "subtitles", result: result)

    case "openDanmakuPicker":
      openDocumentPicker(dirName: "danmaku", result: result)

    case "openAudioPicker":
      openDocumentPicker(dirName: "audio", result: result)

    case "openFontPicker":
      openDocumentPicker(dirName: "fonts", result: result)

    // ── 缓存管理 ──
    case "getCacheSizes":
      let coverSize = folderSize(cachesSubdir("webdav_covers"))
      result([
        "listThumbs": coverSize,
        "timelineThumbs": 0,
        "biliCovers": 0,
        "temp": 0
      ])

    case "clearCache":
      clearDirectory(cachesSubdir("webdav_covers"))
      result(nil)

    case "clearAllCaches":
      clearDirectory(cachesSubdir("webdav_covers"))
      result(nil)

    // ── 崩溃日志 ──
    case "getCrashLogDir":
      result(appSupportSubdir("crash_logs").path)

    case "listCrashLogs":
      let dir = appSupportSubdir("crash_logs")
      let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
      let fullPaths = files.sorted(by: >).map { dir.appendingPathComponent($0).path }
      result(fullPaths)

    case "readCrashLog":
      if let path = args["path"] as? String,
         let content = try? String(contentsOfFile: path, encoding: .utf8) {
        result(content)
      } else {
        result("")
      }

    case "deleteCrashLog":
      if let path = args["path"] as? String {
        try? FileManager.default.removeItem(atPath: path)
        result(true)
      } else {
        result(false)
      }

    case "clearCrashLogs":
      clearDirectory(appSupportSubdir("crash_logs"))
      result(true)

    case "appendDartLog":
      if let text = args["text"] as? String {
        appendCrashLog(text)
      }
      result(nil)

    // ── Android 专属接口：在 iOS 上安全返回默认值，避免 MissingPluginException ──
    case "isPipSupported", "enterPip", "mergeM4s", "openBilibiliScan":
      result(false)

    case "getVideos", "listDirectory", "getSystemFonts":
      result([])

    case "getWallpaperColors", "getDeviceCapabilities", "getVideoInfo",
         "getVideoBasicMetadata", "getMediaInfo", "takeExternalVideo",
         "resolveVideoUri", "pickWallpaperImage", "openFontDirectoryPicker",
         "saveVideoCover", "exportCrashLog", "getFontFamilyName":
      result(nil)

    case "getVideoDuration", "copyFontsFromDirectory":
      result(0)

    case "detectDolbyVision":
      result(false)

    case "setAutoPipEnabled", "cancelFsScan", "scanMediaFile", "restartApp":
      result(nil)

    default:
      result(nil)
    }
  }

  // MARK: - 远程视频内嵌封面提取（MP4 / M4V / MOV）

  private func extractRemoteCover(url: URL, outputPath: String, result: @escaping FlutterResult) {
    DispatchQueue.global(qos: .utility).async {
      let asset = AVURLAsset(url: url)

      // 1. 优先读内嵌封面元数据（B 站下载视频 / 带封面的 MP4，仅需 HTTP Range 读文件头）
      let artworkItems = AVMetadataItem.metadataItems(
        from: asset.commonMetadata,
        filteredByIdentifier: .commonIdentifierArtwork
      )
      if let data = artworkItems.first?.dataValue,
         let img = UIImage(data: data),
         let jpeg = img.jpegData(compressionQuality: 0.85) {
        do {
          try jpeg.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
          DispatchQueue.main.async { result(true) }
          return
        } catch {}
      }

      // 2. 无内嵌封面时，用 AVAssetImageGenerator 抓一帧兜底
      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: 480, height: 480)
      let times = [
        CMTime(seconds: 5.0, preferredTimescale: 600),
        CMTime(seconds: 0.0, preferredTimescale: 600)
      ]
      for t in times {
        if let cgImage = try? generator.copyCGImage(at: t, actualTime: nil) {
          let uiImage = UIImage(cgImage: cgImage)
          if let jpeg = uiImage.jpegData(compressionQuality: 0.82) {
            do {
              try jpeg.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
              DispatchQueue.main.async { result(true) }
              return
            } catch {}
          }
        }
      }
      DispatchQueue.main.async { result(false) }
    }
  }

  // MARK: - 文件选择器

  private func openDocumentPicker(dirName: String, result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      guard let root = self.window?.rootViewController else {
        result(nil)
        return
      }
      self.pendingPickerResult = result
      self.pendingPickerDirName = dirName
      let picker: UIDocumentPickerViewController
      if #available(iOS 14.0, *) {
        picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
      } else {
        picker = UIDocumentPickerViewController(documentTypes: ["public.item"], in: .import)
      }
      picker.delegate = self
      picker.allowsMultipleSelection = false
      root.present(picker, animated: true)
    }
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let src = urls.first else {
      pendingPickerResult?(nil)
      pendingPickerResult = nil
      return
    }
    let destDir = appSupportSubdir(pendingPickerDirName)
    let dest = destDir.appendingPathComponent(src.lastPathComponent)
    try? FileManager.default.removeItem(at: dest)
    do {
      try FileManager.default.copyItem(at: src, to: dest)
      pendingPickerResult?(dest.path)
    } catch {
      pendingPickerResult?(src.path)
    }
    pendingPickerResult = nil
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingPickerResult?(nil)
    pendingPickerResult = nil
  }

  // MARK: - 沙盒目录工具

  private func appSupportSubdir(_ name: String) -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let dir = base.appendingPathComponent(name, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func cachesSubdir(_ name: String) -> URL {
    let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
    let dir = base.appendingPathComponent(name, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func folderSize(_ dir: URL) -> Int64 {
    var total: Int64 = 0
    if let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
      for case let fileURL as URL in enumerator {
        if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
          total += Int64(size)
        }
      }
    }
    return total
  }

  private func clearDirectory(_ dir: URL) {
    if let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
      for item in items {
        try? FileManager.default.removeItem(at: item)
      }
    }
  }

  private func listFontEntries() -> [[String: String]] {
    let dir = appSupportSubdir("fonts")
    let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return files.map { file in
      let name = (file as NSString).deletingPathExtension
      return ["family": name, "file": file]
    }
  }

  private func appendCrashLog(_ text: String) {
    let dir = appSupportSubdir("crash_logs")
    let file = dir.appendingPathComponent("dart_runtime.log")
    if let data = (text + "\n").data(using: .utf8) {
      if FileManager.default.fileExists(atPath: file.path),
         let handle = try? FileHandle(forWritingTo: file) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
      } else {
        try? data.write(to: file, options: .atomic)
      }
    }
  }
}
