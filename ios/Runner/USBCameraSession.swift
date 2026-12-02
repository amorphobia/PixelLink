import Flutter
import ImageCaptureCore
import ImageIO
import UIKit

/// A distinct delegate per open protects the next session from queued callbacks.
final class USBCameraSession: NSObject, ICCameraDeviceDelegate {
  weak var owner: USBCameraBrowser?
  let entry: USBDeviceEntry
  let token: Int
  weak var scanner: ICDeviceBrowser?
  let monitor: Int?
  private(set) var manualRelease = false
  private var opening: FlutterResult?
  private var openPending = true
  private var opened = false
  private var complete = false
  private var ended = false
  private var closeOperation: UUID?
  private var closeDeadline: DispatchWorkItem?
  private var releaseWaiters: [FlutterResult] = []
  private var releaseUnconfirmed = false
  private var retired = false
  private var sawClose = false
  private var lastDeviceError: (signature: String, uptime: TimeInterval)?
  private var openDeadline: DispatchWorkItem?
  private var catalogNotice: DispatchWorkItem?
  private var rows: [[String: Any]]?
  private var files: [String: ICCameraFile] = [:]
  private var canonHandles: [String: UInt32] = [:]
  private let captures = CanonCaptureCatalog()
  private struct SystemRecord {
    let date: Date
    let name: String
    let file: ICCameraFile
    var info: [String: Any]
    var id = ""
  }
  private var systemRecords: [SystemRecord]?
  private let catalogIDs = CameraCatalogIDs()
  private let dates = ISO8601DateFormatter()
  private lazy var previews = CameraPreviews { [weak self] message in
    guard let self else { return }
    self.owner?.emit("log", ["session": self.token, "message": message])
  }
  private var canon: CanonEOSTether?
  private var restoringCanon = false
  var isReady: Bool { opened && complete && !ended }

  init(owner: USBCameraBrowser, entry: USBDeviceEntry, token: Int, scanner: ICDeviceBrowser?,
       monitor: Int?, result: @escaping FlutterResult) {
    self.owner = owner
    self.entry = entry
    self.token = token
    self.scanner = scanner
    self.monitor = monitor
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
    guard openPending, !retired else { return }
    openPending = false
    if let error {
      if ended {
        settle("notOpen", note: "打开相机会话未成功 · \(cameraErrorCode(error))")
        return
      }
      owner?.end(self, reason: "error", error: cameraOperationError(error, fallback: "openFailed", operation: "打开相机会话失败"), close: false)
      return
    }
    opened = true
    if ended {
      // A late success after an open timeout is still a real new session.
      // Always submit a close even if hasOpenSession has not caught up yet.
      releaseUnconfirmed = false
      awaitClose()
      return
    }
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

  func waitForRelease(_ result: @escaping FlutterResult) {
    if !manualRelease, openPending { owner?.releaseLog(self, "已收到手动释放请求，等待系统返回打开结果") }
    manualRelease = true
    releaseWaiters.append(result)
    if ended { awaitClose() }
  }

  func invalidate(_ error: FlutterError, close: Bool, reason: String) {
    ended = true
    openDeadline?.cancel()
    catalogNotice?.cancel()
    // Keep the ICC-in-flight marker until its actual callback while a tether
    // experiment may still need the same transport for mode restoration.
    previews.cancel(error, endSession: canon == nil)
    rows = nil
    systemRecords = nil
    canonHandles.removeAll()
    files.removeAll()
    let reply = opening
    opening = nil
    reply?(error)
    if close, let canon {
      restoringCanon = true
      canon.stopForRelease { [weak self] restored in
        guard let self, !self.retired else { return }
        if !restored { self.owner?.releaseLog(self, "关闭 USB 会话前未能确认全部 EOS 模式复原") }
        canon.detach()
        self.canon = nil
        self.previews.cancel(error, endSession: true)
        self.restoringCanon = false
        self.awaitClose()
      }
    } else if close {
      awaitClose()
    } else if reason == "removed" {
      removed()
    } else if sawClose {
      settle("closed", note: "ImageCaptureCore 已确认会话关闭")
    } else {
      settle("notOpen", note: "ImageCaptureCore 工作区已结束，未取得成功关闭回执")
    }
  }

  /// If a read or an open is still in flight, an app-side timeout says nothing
  /// about the camera. Keep the reservation on that camera until a real
  /// callback, observed no-session state, or physical removal resolves it.
  private func awaitClose() {
    guard !retired, !restoringCanon else { return }
    if releaseUnconfirmed, !openPending, !entry.camera.hasOpenSession {
      settle("notOpen", note: "ImageCaptureCore 当前报告没有已开会话，未收到成功关闭回执")
      return
    }
    if closeDeadline == nil {
      let timer = DispatchWorkItem { [weak self] in
        guard let self else { return }
        let note = "15 秒内未收到 ImageCaptureCore 关闭确认，可重试释放或拔下数据线"
        self.settle(nil, note: note, error: cameraError("timeout", note))
      }
      closeDeadline = timer
      DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timer)
    }
    guard !openPending, closeOperation == nil else { return }
    let operation = UUID()
    closeOperation = operation
    owner?.releaseLog(self, "已请求 ImageCaptureCore 关闭会话")
    entry.camera.requestCloseSession(options: nil) { [weak self] error in
      cameraMain {
        guard let self, self.closeOperation == operation else { return }
        self.closed(error)
      }
    }
  }

  private func closed(_ error: Error?) {
    guard !retired else { return }
    closeOperation = nil
    if let error {
      let failure = cameraOperationError(error, fallback: "closeFailed", operation: "ImageCaptureCore 关闭未确认")
      settle(nil, note: failure.message ?? "关闭未确认", error: failure)
    } else {
      settle("closed", note: "ImageCaptureCore 已确认关闭会话")
    }
  }

  func removed() {
    settle("removed", note: "USB 设备已实际移除，结束等待会话关闭")
  }

  func reconcileRediscovery(_ camera: ICCameraDevice, scanner current: ICDeviceBrowser?) {
    guard !retired, releaseUnconfirmed, current != nil, scanner !== current else { return }
    if camera !== entry.camera {
      settle("stale", note: "新一轮 USB 发现取得不同设备对象；作废旧对象的未确认关闭请求")
    } else if !openPending && !camera.hasOpenSession {
      settle("notOpen", note: "重新发现时 ImageCaptureCore 报告该对象已无打开的会话")
    }
  }

  private func settle(_ outcome: String?, note: String, error: FlutterError? = nil) {
    guard !retired else { return }
    closeDeadline?.cancel()
    closeDeadline = nil
    if outcome != nil {
      retired = true
      canon?.detach()
      canon = nil
      closeOperation = nil
      if entry.camera.delegate === self { entry.camera.delegate = nil }
    } else {
      releaseUnconfirmed = true
    }
    let replies = releaseWaiters
    releaseWaiters.removeAll()
    let receipt: Any = owner?.releaseResult(self, outcome: outcome, error: error, note: note)
      ?? cameraError("disconnected", "USB 工作区已释放")
    replies.forEach { $0(receipt) }
  }

  func cancelPreviews() {
    canon?.cancelObjectPreview()
    previews.cancel(cameraError("cancelled", "已取消本次 USB 预览"), endSession: false)
  }

  func startCanon(_ id: Int, result: @escaping FlutterResult) {
    cancelPreviews()
    if canon == nil {
      canon = CanonEOSTether(session: self) { [weak self] in self?.previews.hasOutstandingRead ?? true }
    }
    canon?.start(id, result: result)
  }

  func stopCanon(_ id: Int, result: @escaping FlutterResult) {
    guard let canon else { result(cameraError("stale", "当前没有 Canon 联机拍摄会话")); return }
    cancelPreviews()
    canon.stop(id, result: result)
  }

  func stopCanonForSuspension() { canon?.suspend() }

  func noteCanonHandle(_ handle: UInt32) {
    if isReady { captures.note(handle) }
  }

  func recordCanonPhoto(_ object: CanonCameraObject) {
    guard isReady, let name = object.name, let format = object.photoFormat else { return }
    let file = CanonCaptureCatalog.File(handle: object.handle, parent: object.parentHandle, name: name,
                                        format: format, byteLength: object.byteLength)
    if captures.record(file) {
      owner?.emit("log", ["session": token, "message": String(format: "已识别相机文件 %@ · 0x%08X", name, object.handle)])
      scheduleCatalogNotice()
    }
  }

  func removeCanonHandle(_ handle: UInt32) {
    guard isReady else { return }
    captures.remove(handle)
    catalogChanged()
  }

  func list(_ result: FlutterResult) {
    if let rows { result(rows); return }
    if let systemRecords { merge(systemRecords, result: result); return }
    let camera = entry.camera
    let roots = camera.contents ?? []
    let flat = camera.mediaFiles ?? []
    let limit = 100_000
    var visited = Set<ObjectIdentifier>()
    var records: [SystemRecord] = []
    let usesCanonHandles = camera.usbVendorID == 0x04a9 && camera.usbProductID == 0x3218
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
            let date = file.fileCreationDate ?? file.creationDate
            var row: [String: Any] = ["name": name, "format": ext == "cr2" ? "cr2" : "jpeg",
                                      "byteLength": max(file.fileSize, 0)]
            if let date { row["cameraFileDate"] = dates.string(from: date) }
            // Only a real DateTimeOriginal supplies camera wall-clock components.
            // File dates already interpreted by the OS are kept separate.
            if let exif = file.metadata?[kCGImagePropertyExifDictionary as String] as? [String: Any],
               let time = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String,
               time.range(of: #"^\d{4}:\d{2}:\d{2} \d{2}:\d{2}:\d{2}$"#, options: .regularExpression) != nil {
              row["capturedAt"] = time.prefix(10).replacingOccurrences(of: ":", with: "-") + "T" + String(time.suffix(8))
            }
            records.append(SystemRecord(date: date ?? .distantPast, name: name, file: file, info: row))
          }
        }
      } else {
        children = []
      }
      guard children.count <= limit, pending.count + children.count <= 3 * limit else { result(tooLarge); return }
      pending.append(contentsOf: children)
    }
    let ids = catalogIDs.assign(records.map { row in
      CameraCatalogIDs.Item(object: ObjectIdentifier(row.file), handle: usesCanonHandles ? row.file.ptpObjectHandle : 0,
                            parentHandle: usesCanonHandles ? (row.file.parentFolder?.ptpObjectHandle ?? 0) : 0, name: row.name)
    })
    for (index, id) in ids.enumerated() {
      records[index].id = id
    }
    records.sort {
      if $0.date != $1.date { return $0.date > $1.date }
      if $0.name != $1.name { return $0.name > $1.name }
      return $0.id < $1.id
    }
    systemRecords = records
    merge(records, result: result)
  }

  private func merge(_ records: [SystemRecord], result: FlutterResult) {
    let combined = captures.merge(records.map {
      CanonCaptureCatalog.SystemFile(id: $0.id, handle: $0.file.ptpObjectHandle,
                                     parent: $0.file.parentFolder?.ptpObjectHandle ?? 0, name: $0.name)
    })
    guard combined.count <= 100_000 else {
      result(cameraError("catalogTooLarge", "照片目录超过 100000 项")); return
    }
    var indexed: [String: ICCameraFile] = [:]
    var handles: [String: UInt32] = [:]
    var snapshot: [[String: Any]] = []
    for row in combined {
      var info: [String: Any]
      if let object = row.capture { handles[row.id] = object.handle }
      if let index = row.index {
        let record = records[index]
        indexed[row.id] = record.file
        info = record.info
      } else if let object = row.capture {
        info = ["name": object.name, "format": object.format, "byteLength": object.byteLength ?? 0,
                "byteLengthKnown": object.byteLength != nil, "fromCanonObject": true]
      } else { continue }
      info["id"] = row.id
      snapshot.append(info)
    }
    files = indexed
    canonHandles = handles
    rows = snapshot
    owner?.emit("log", ["session": token, "message": "USB 目录 · iOS \(records.count) 项，联机识别 \(captures.count) 项，合并后 \(snapshot.count) 项"])
    result(snapshot)
  }

  func preview(id: String, thumbnail: Bool, result: @escaping FlutterResult) {
    if files[id] == nil, let handle = canonHandles[id], let canon {
      canon.previewObject(handle, result: result)
      return
    }
    guard canon?.canPreview != false else {
      result(cameraError("busy", "EOS 命令正在占用 USB，请稍后读取预览")); return
    }
    guard let file = files[id] else { result(cameraError("previewUnavailable", "照片已移除，请刷新目录")); return }
    previews.request(file, thumbnail: thumbnail, result: result)
  }

  func catalogChanged() {
    systemRecords = nil
    scheduleCatalogNotice()
  }

  private func scheduleCatalogNotice() {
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
        if !self.openPending, self.closeOperation != nil { self.closed(error) }
        return
      }
      self.sawClose = error == nil
      let msg = error.map { "相机会话已关闭 · \(cameraErrorCode($0))" } ?? "相机会话已关闭"
      self.owner?.end(self, reason: "error", error: cameraError("disconnected", msg),
                      close: self.openPending || (error != nil && self.entry.camera.hasOpenSession))
    }
  }

  func device(_ device: ICDevice, didEncounterError error: Error?) {
    cameraMain {
      guard device === self.entry.camera, !self.ended, let error else { return }
      let signature = cameraErrorCode(error)
      let now = ProcessInfo.processInfo.systemUptime
      if let previous = self.lastDeviceError, previous.signature == signature, now - previous.uptime < 5 { return }
      self.lastDeviceError = (signature, now)
      let report = cameraOperationError(error, fallback: "deviceError", operation: "ImageCaptureCore 异步设备错误")
      self.owner?.emit("log", ["session": self.token, "message": report.message ?? signature])
    }
  }

  func didRemove(_ device: ICDevice) {
    cameraMain { if device === self.entry.camera, !self.retired { self.owner?.remove(device) } }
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
  // Block-based preview and PTP requests receive their own results.
  func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?,
                    for item: ICCameraItem, error: Error?) {}
  func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?,
                    for item: ICCameraItem, error: Error?) {}
  func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
    guard eventData.count == 16 else { return }
    cameraMain {
      if self.isReady, camera === self.entry.camera { self.canon?.standardEvent(eventData) }
    }
  }
}
