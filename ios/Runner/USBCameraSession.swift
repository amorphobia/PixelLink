import Flutter
import ImageCaptureCore
import ImageIO
import UIKit

/// A distinct delegate per open protects the next session from queued callbacks.
final class USBCameraSession: NSObject, ICCameraDeviceDelegate {
  weak var owner: USBCameraBrowser?
  let entry: USBDeviceEntry
  let token: Int
  private var opening: FlutterResult?
  private var openPending = true
  private var opened = false
  private var complete = false
  private var ended = false
  private var closeRequested = false
  private var openDeadline: DispatchWorkItem?
  private var catalogNotice: DispatchWorkItem?
  private var rows: [[String: Any]]?
  private var files: [String: ICCameraFile] = [:]
  private let dates = ISO8601DateFormatter()
  private let previews = CameraPreviews()
  var isReady: Bool { opened && complete && !ended }

  init(owner: USBCameraBrowser, entry: USBDeviceEntry, token: Int, result: @escaping FlutterResult) {
    self.owner = owner
    self.entry = entry
    self.token = token
    opening = result
  }

  func start() {
    let camera = entry.camera
    camera.delegate = self
    let deadline = DispatchWorkItem { [weak self] in
      guard let self, self.opening != nil else { return }
      self.owner?.end(self, reason: "error", error: cameraError("timeout", "等待相机会话或完整存储卡目录超时"), close: true)
    }
    openDeadline = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: deadline)
    camera.requestOpenSession(options: nil) { [weak self] error in
      cameraMain { self?.didOpen(error) }
    }
  }

  private func didOpen(_ error: Error?) {
    guard openPending else { return }
    openPending = false
    if let error {
      if ended { abandon(); return }
      owner?.end(self, reason: "error", error: cameraError("openFailed", "打开相机会话失败 · \(cameraErrorCode(error))"), close: false)
      return
    }
    opened = true
    if ended { closeDevice(); return }
    owner?.emit("sessionOpened", ["session": token, "message": "相机会话已打开，等候完整目录"])
    finishIfReady()
  }

  private func finishIfReady() {
    guard isReady, let reply = opening else { return }
    opening = nil
    openDeadline?.cancel()
    owner?.emit("connected", ["session": token, "device": entry.info, "message": "存储卡目录已就绪"])
    reply(nil)
  }

  func invalidate(_ error: FlutterError, close: Bool) {
    ended = true
    openDeadline?.cancel()
    catalogNotice?.cancel()
    previews.cancel(error)
    rows = nil
    files.removeAll()
    let reply = opening
    opening = nil
    reply?(error)
    if !close {
      abandon()
    } else if !openPending {
      closeDevice()
    }
    // If opening, wait for its completion before issuing a close. Reopening
    // this very same device is blocked until it has finished closing.
  }

  private func closeDevice() {
    guard !closeRequested else { return }
    closeRequested = true
    entry.camera.requestCloseSession(options: nil) { [weak self] error in
      cameraMain {
        guard let self else { return }
        if let error {
          self.owner?.emit("log", ["message": "关闭相机会话返回 · \(cameraErrorCode(error))"])
        }
        self.abandon()
      }
    }
  }

  func abandon() {
    if entry.camera.delegate === self { entry.camera.delegate = nil }
    owner?.retired(self)
  }

  func list(_ result: FlutterResult) {
    if let rows { result(rows); return }
    let camera = entry.camera
    let roots = camera.contents ?? []
    let flat = camera.mediaFiles ?? []
    let limit = 100_000
    var visited = Set<ObjectIdentifier>()
    var records: [(date: Date, name: String, info: [String: Any])] = []
    var indexed: [String: ICCameraFile] = [:]
    let previous = Dictionary(uniqueKeysWithValues: files.map { (ObjectIdentifier($0.value), $0.key) })
    let tooLarge = cameraError("catalogTooLarge", "存储卡目录超过单次读取上限（100000 项）")
    guard roots.count <= limit, flat.count <= limit else { result(tooLarge); return }
    // Some cameras expose only a flat list. Walk both views and sidecar pairs,
    // deduplicating object identity and bounding even malformed cyclic trees.
    var pending = flat + roots
    while let item = pending.popLast() {
      let key = ObjectIdentifier(item)
      guard visited.insert(key).inserted else { continue }
      guard visited.count <= limit else { result(tooLarge); return }
      let children: [ICCameraItem]
      if let folder = item as? ICCameraFolder {
        children = folder.contents ?? []
      } else if let file = item as? ICCameraFile {
        children = file.sidecarFiles ?? []
        if let name = file.originalFilename ?? file.name, name.utf8.count <= 512, !name.isEmpty {
          let ext = (name as NSString).pathExtension.lowercased()
          if ext == "jpg" || ext == "jpeg" || ext == "cr2" {
            let id = previous[key] ?? UUID().uuidString
            indexed[id] = file
            let date = file.fileCreationDate ?? file.creationDate
            var row: [String: Any] = ["id": id, "name": name, "format": ext == "cr2" ? "cr2" : "jpeg",
                                      "byteLength": max(file.fileSize, 0)]
            if let date { row["cameraFileDate"] = dates.string(from: date) }
            // Only a real DateTimeOriginal supplies camera wall-clock components.
            // File dates already interpreted by the OS are kept separate.
            if let exif = file.metadata?[kCGImagePropertyExifDictionary as String] as? [String: Any],
               let time = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String,
               time.range(of: #"^\d{4}:\d{2}:\d{2} \d{2}:\d{2}:\d{2}$"#, options: .regularExpression) != nil {
              row["capturedAt"] = time.prefix(10).replacingOccurrences(of: ":", with: "-") + "T" + String(time.suffix(8))
            }
            records.append((date ?? .distantPast, name, row))
          }
        }
      } else {
        children = []
      }
      guard children.count <= limit, pending.count + children.count <= 3 * limit else { result(tooLarge); return }
      pending.append(contentsOf: children)
    }
    records.sort {
      if $0.date != $1.date { return $0.date > $1.date }
      if $0.name != $1.name { return $0.name > $1.name }
      return ($0.info["id"] as? String ?? "") < ($1.info["id"] as? String ?? "")
    }
    let snapshot = records.map(\.info)
    files = indexed
    rows = snapshot
    owner?.emit("log", ["session": token, "message": "USB 目录就绪 · JPEG / CR2 共 \(snapshot.count) 项"])
    result(snapshot)
  }

  func preview(id: String, thumbnail: Bool, result: @escaping FlutterResult) {
    guard let file = files[id] else { result(cameraError("previewUnavailable", "照片已移除，请刷新目录")); return }
    previews.request(file, thumbnail: thumbnail, result: result)
  }

  func catalogChanged() {
    guard isReady else { return }
    rows = nil
    guard catalogNotice == nil else { return }
    let notify = DispatchWorkItem { [weak self] in
      guard let self, self.isReady else { return }
      self.catalogNotice = nil
      self.owner?.emit("catalogChanged", ["session": self.token, "message": "相机存储卡目录已变更"])
    }
    catalogNotice = notify
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: notify)
  }

  func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
    cameraMain {
      guard device === self.entry.camera, !self.ended else { return }
      self.complete = true
      self.finishIfReady()
    }
  }

  func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
    cameraMain { if device === self.entry.camera { self.didOpen(error) } }
  }

  func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
    cameraMain {
      guard device === self.entry.camera else { return }
      if self.ended {
        if !self.openPending { self.abandon() }
        return
      }
      let msg = error.map { "相机会话已关闭 · \(cameraErrorCode($0))" } ?? "相机会话已关闭"
      self.owner?.end(self, reason: "error", error: cameraError("disconnected", msg), close: self.openPending)
    }
  }

  func didRemove(_ device: ICDevice) {
    cameraMain { if device === self.entry.camera, !self.ended { self.owner?.remove(device) } }
  }

  func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
    cameraMain { self.catalogChanged() }
  }
  func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
    cameraMain { self.catalogChanged() }
  }
  func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {
    cameraMain { self.catalogChanged() }
  }
  func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {
    cameraMain { if !self.ended { self.owner?.emit("log", ["session": self.token, "message": "相机能力已变化"]) } }
  }
  func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
    cameraMain {
      self.owner?.end(self, reason: "error", error: cameraError("permissionDenied", "设备已锁定或限制内容访问"), close: true)
    }
  }
  func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
    cameraMain { self.catalogChanged() }
  }
  // Block-based preview requests receive their own results. No raw PTP
  // commands or control authorization are issued by this browsing session.
  func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?,
                    for item: ICCameraItem, error: Error?) {}
  func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?,
                    for item: ICCameraItem, error: Error?) {}
  func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
}
