import Flutter
import UIKit
import UniformTypeIdentifiers

/// iOS 原生桥：打开系统「文件」App 的目录（UIDocumentPicker），
/// 参考 puretone 的做法 —— 选择文件夹 asCopy:false / 选择音频 asCopy:true，
/// 选中的音频统一复制进 App 沙盒的 Documents/Imported 目录，之后随时可读可播。
@main
@objc class AppDelegate: FlutterAppDelegate, UIDocumentPickerDelegate {
  private static let audioExtensions: Set<String> = [
    "mp3", "flac", "wav", "m4a", "aac", "ogg", "opus", "ape",
    "dsf", "dff", "wma", "aiff", "aif", "alac", "mka",
  ]

  private var pendingPickerResult: FlutterResult?
  private var pendingPickerMode: String = "folder"

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: "melodic/local_files",
        binaryMessenger: controller.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(FlutterError(code: "no_delegate", message: nil, details: nil))
          return
        }
        switch call.method {
        case "pickFolder":
          self.presentPicker(mode: "folder", result: result)
        case "pickFiles":
          self.presentPicker(mode: "files", result: result)
        case "browseDownloads":
          self.presentPicker(mode: "browse", result: result)
        case "listImported":
          result(self.listImported())
        case "deleteImported":
          self.deleteImported(call, result: result)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // MARK: - 目录 / 文件选择

  private func importedDir() -> URL {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    let dir = docs.appendingPathComponent("Imported", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func topViewController() -> UIViewController? {
    var top = window?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }

  private func presentPicker(mode: String, result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      if self.pendingPickerResult != nil {
        result(FlutterError(code: "busy", message: "正在打开文件选择器", details: nil))
        return
      }
      self.pendingPickerResult = result
      self.pendingPickerMode = mode
      let picker: UIDocumentPickerViewController
      switch mode {
      case "folder":
        picker = UIDocumentPickerViewController(
          forOpeningContentTypes: [UTType.folder], asCopy: false)
        picker.allowsMultipleSelection = false
      case "files":
        picker = UIDocumentPickerViewController(
          forOpeningContentTypes: [UTType.audio], asCopy: true)
        picker.allowsMultipleSelection = true
      default:
        // 仅浏览：打开「文件」App 的下载目录，看已下载的文件（不导入）。
        picker = UIDocumentPickerViewController(
          forOpeningContentTypes: [UTType.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let downloads = docs.appendingPathComponent("downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        picker.directoryURL = downloads
      }
      picker.delegate = self
      self.topViewController()?.present(picker, animated: true)
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard let result = pendingPickerResult else { return }
    pendingPickerResult = nil
    let payload: [String: Any] = ["cancelled": true, "files": []]
    result(payload)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pendingPickerResult else { return }
    pendingPickerResult = nil
    let mode = pendingPickerMode
    if mode == "browse" {
      // 只是打开目录看看，不当导入处理。
      let payload: [String: Any] = ["cancelled": true, "files": []]
      result(payload)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let dir = self.importedDir()
      var files: [[String: Any]] = []
      for url in urls {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        if exists && isDir.boolValue {
          files.append(contentsOf: self.copyAudioFiles(from: url, into: dir))
        } else if let entry = self.copyFile(url: url, into: dir) {
          files.append(entry)
        }
      }
      DispatchQueue.main.async {
        let payload: [String: Any] = ["cancelled": false, "files": files]
        result(payload)
      }
    }
  }

  // MARK: - 复制 / 列出 / 删除

  private func copyAudioFiles(from folder: URL, into dir: URL) -> [[String: Any]] {
    var out: [[String: Any]] = []
    guard let enumerator = FileManager.default.enumerator(
      at: folder,
      includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
      options: [.skipsHiddenFiles]
    ) else { return out }
    for case let file as URL in enumerator {
      guard AppDelegate.audioExtensions.contains(file.pathExtension.lowercased()) else { continue }
      if let entry = copyFile(url: file, into: dir) {
        out.append(entry)
      }
    }
    return out
  }

  private func copyFile(url: URL, into dir: URL) -> [String: Any]? {
    let fm = FileManager.default
    let target = dir.appendingPathComponent(url.lastPathComponent)
    if target.path == url.path {
      return fileEntry(url)
    }
    do {
      if fm.fileExists(atPath: target.path) {
        try fm.removeItem(at: target)
      }
      try fm.copyItem(at: url, to: target)
    } catch {
      return nil
    }
    return fileEntry(target)
  }

  private func fileEntry(_ url: URL) -> [String: Any] {
    let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
      as? NSNumber)?.int64Value ?? 0
    return ["path": url.path, "name": url.lastPathComponent, "size": size]
  }

  private func listImported() -> [[String: Any]] {
    let dir = importedDir()
    var out: [[String: Any]] = []
    if let items = try? FileManager.default.contentsOfDirectory(
      at: dir,
      includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
      options: [.skipsHiddenFiles]
    ) {
      for url in items where AppDelegate.audioExtensions.contains(url.pathExtension.lowercased()) {
        out.append(fileEntry(url))
      }
    }
    return out
  }

  private func deleteImported(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
          let path = args["path"] as? String else {
      result(FlutterError(code: "bad_args", message: nil, details: nil))
      return
    }
    let dirPath = importedDir().standardizedFileURL.path
    let target = URL(fileURLWithPath: path).standardizedFileURL
    guard target.path.hasPrefix(dirPath + "/") else {
      result(FlutterError(code: "outside", message: "只能删除导入目录内的文件", details: nil))
      return
    }
    do {
      try FileManager.default.removeItem(at: target)
      result(true)
    } catch {
      result(FlutterError(code: "delete_failed", message: error.localizedDescription, details: nil))
    }
  }
}
