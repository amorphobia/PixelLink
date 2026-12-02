import CryptoKit
import Flutter
import ImageCaptureCore
import UIKit

/// Serialize framework callbacks and Flutter replies on the platform thread.
func cameraMain(_ work: @escaping () -> Void) {
  if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
}

func cameraError(_ code: String, _ message: String) -> FlutterError {
  FlutterError(code: code, message: message, details: nil)
}

func cameraErrorCode(_ error: Error) -> String {
  let ns = error as NSError
  return "\(ns.domain.prefix(100)) (\(ns.code))"
}

/// Classify only errors the OS actually reports. A camera's LCD can still
/// display "busy" when ImageCaptureCore has returned no such error.
func cameraOperationError(_ error: Error, fallback: String, operation: String) -> FlutterError {
  let ns = error as NSError
  if (ns.domain == ICErrorDomain && ns.code == ICReturn.Code.deviceIsBusyEnumerating.rawValue) ||
       (ns.domain == NSPOSIXErrorDomain && ns.code == Int(EBUSY)) {
    return cameraError("busy", "\(operation) · 系统报告设备忙 · \(cameraErrorCode(error))")
  }
  return cameraError(fallback, "\(operation) · \(cameraErrorCode(error))")
}

struct USBDeviceEntry {
  let camera: ICCameraDevice
  let id: String
  let reconnectable: Bool

  var info: [String: Any] {
    let reported = String((camera.name ?? "").prefix(160))
    let target = camera.usbVendorID == 0x04a9 && camera.usbProductID == 0x3218
    let model = target ? "Canon EOS Kiss X5 / EOS 600D / Rebel T3i" : (reported.isEmpty ? "USB 相机" : reported)
    return ["id": id, "model": model, "reportedModel": reported,
     "vendorId": Int(camera.usbVendorID), "productId": Int(camera.usbProductID),
     "reconnectable": reconnectable]
  }
}

final class USBCameraBrowser: NSObject, FlutterPlugin, FlutterStreamHandler, ICDeviceBrowserDelegate {
  private var browser: ICDeviceBrowser?
  private var monitor: Int?
  private var lastMonitor = 0
  private var lastStoppedMonitor: Int?
  private var subscriber: Int?
  private var devices: [ObjectIdentifier: USBDeviceEntry] = [:]
  private var ambiguous = Set<String>()
  private var discoveries: [FlutterResult] = []
  private var sink: FlutterEventSink?
  private var session: USBCameraSession?
  // Until an outstanding open/close completes, do not reopen that same SDK object.
  private var closing: [ObjectIdentifier: USBCameraSession] = [:]
  private var receipts: [(token: Int, monitor: Int?, value: [String: Any])] = []
  private var latestSessionInMonitor: Int?

  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = USBCameraBrowser()
    let methods = FlutterMethodChannel(name: "pixellink/ios_camera", binaryMessenger: registrar.messenger())
    let events = FlutterEventChannel(name: "pixellink/ios_camera/events", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(plugin, channel: methods)
    registrar.publish(plugin)
    events.setStreamHandler(plugin)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    if sink == nil, browser == nil { lastMonitor = 0 }
    subscriber = (arguments as? [String: Any])?["subscriber"] as? Int
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    if let old = (arguments as? [String: Any])?["subscriber"] as? Int, old != subscriber { return nil }
    subscriber = nil
    sink = nil
    shutdown()
    return nil
  }

  func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    sink = nil
    shutdown()
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let token = args["session"] as? Int
    let requestedMonitor = args["monitor"] as? Int
    switch call.method {
    case "discover":
      if let next = requestedMonitor, next != monitor {
        guard next > lastMonitor, session == nil else {
          result(cameraError("stale", "USB 发现请求已过期")); return
        }
        stopBrowser()
        monitor = next
        lastMonitor = next
      }
      discover(result)
    case "stopMonitoring":
      if let requestedMonitor, monitor == nil, lastStoppedMonitor == requestedMonitor {
        result(["outcome": "stopped", "monitoringStopped": true]); return
      }
      guard requestedMonitor == nil || requestedMonitor == monitor else {
        result(["outcome": "stale", "monitoringStopped": false]); return
      }
      guard session == nil else {
        result(cameraError("busy", "USB 会话尚未释放")); return
      }
      stopBrowser()
      result(["outcome": "stopped", "monitoringStopped": true])
    case "dispose":
      if requestedMonitor == nil || requestedMonitor == monitor { shutdown() }
      result(nil)
    case "connect":
      guard let id = args["deviceId"] as? String, let token, token > 0 else {
        result(cameraError("invalidArguments", "缺少 USB 设备或会话标识")); return
      }
      guard let entry = devices.values.first(where: { $0.id == id }) else {
        result(cameraError("disconnected", "所选 USB 相机已移除")); return
      }
      guard browser?.contentsAuthorizationStatus == .authorized else {
        result(cameraError("permissionDenied", "未获得外接相机内容访问权限")); return
      }
      guard session == nil, !closing.values.contains(where: {
        $0.entry.camera === entry.camera || ($0.entry.reconnectable && entry.id == $0.entry.id)
      }) else {
        result(cameraError("busy", "相机会话正在使用或关闭中")); return
      }
      let next = USBCameraSession(owner: self, entry: entry, token: token, scanner: browser,
                                  monitor: monitor, result: result)
      session = next
      latestSessionInMonitor = token
      next.start()
    case "disconnect":
      guard let token else { result(cameraError("invalidArguments", "缺少 USB 会话标识")); return }
      if let active = session, active.token == token, requestedMonitor == nil || active.monitor == requestedMonitor {
        active.waitForRelease(result)
        end(active, reason: "manual", error: cameraError("disconnected", "用户请求释放 USB 相机"), close: true)
      } else if let prior = closing.values.first(where: { $0.token == token && (requestedMonitor == nil || requestedMonitor == $0.monitor) }) {
        prior.waitForRelease(result)
      } else if let receipt = receipts.last(where: { $0.token == token && (requestedMonitor == nil || $0.monitor == requestedMonitor) }) {
        // If removal preceded release, Dart may still need to call
        // stopMonitoring with the original monitor. Replaying here is passive.
        result(receipt.value)
      } else {
        result(["outcome": "stale", "monitoringStopped": false])
      }
    case "cancelPreviews":
      if let active = session, active.token == token { active.cancelPreviews() }
      result(nil)
    case "startCanonTether", "stopCanonTether":
      guard let active = session, active.isReady, active.token == token,
            let id = args["experiment"] as? Int, id > 0 else {
        result(FlutterError(code: "disconnected", message: "USB 会话或联机拍摄请求已失效",
                            details: ["cleanupRequired": false])); return
      }
      if call.method == "startCanonTether" {
        active.startCanon(id, result: result)
      } else {
        active.stopCanon(id, result: result)
      }
    case "listPhotos", "preview":
      guard let active = session, active.token == token, active.isReady else {
        result(cameraError("disconnected", "USB 相机会话未就绪或已结束")); return
      }
      if call.method == "listPhotos" {
        active.list(result)
      } else if let id = args["photoId"] as? String, let thumb = args["thumbnail"] as? Bool {
        active.preview(id: id, thumbnail: thumb, result: result)
      } else {
        result(cameraError("invalidArguments", "缺少照片标识或预览尺寸"))
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func emit(_ type: String, _ fields: [String: Any] = [:]) {
    var event = fields
    event["type"] = type
    if event["session"] == nil, event["monitor"] == nil, let monitor { event["monitor"] = monitor }
    sink?(event)
  }

  private func discover(_ result: @escaping FlutterResult) {
    let scanner = browser ?? ICDeviceBrowser()
    if browser == nil {
      browser = scanner
      scanner.delegate = self
    }
    if scanner.contentsAuthorizationStatus == .authorized {
      beginBrowsing(scanner)
      result(devices.values.map(\.info))
      return
    }
    discoveries.append(result)
    guard discoveries.count == 1 else { return }
    scanner.requestContentsAuthorization { [weak self, weak scanner] status in
      cameraMain {
        guard let self, let scanner, self.browser === scanner else { return }
        let pending = self.discoveries
        self.discoveries.removeAll()
        if status == .authorized {
          self.beginBrowsing(scanner)
          let snapshot = self.devices.values.map(\.info)
          pending.forEach { $0(snapshot) }
        } else {
          let message = status == .restricted ? "系统限制了外接相机内容访问" : "外接相机内容访问未获授权，请检查 iOS 隐私设置"
          self.emit("error", ["message": message, "code": "permissionDenied"])
          pending.forEach { $0(cameraError("permissionDenied", message)) }
        }
      }
    }
  }

  private func beginBrowsing(_ scanner: ICDeviceBrowser) {
    if !scanner.isBrowsing {
      scanner.start()
      let info = Bundle.main.infoDictionary
      let version = info?["CFBundleShortVersionString"] as? String ?? "?"
      let build = info?["CFBundleVersion"] as? String ?? "?"
      emit("log", ["message": "ImageCaptureCore 已启动 USB 只读发现 · PixelLink \(version) (\(build))"])
    }
    for device in scanner.devices ?? [] { add(device) }
  }

  private func shutdown() {
    if let active = session {
      end(active, reason: "manual", error: cameraError("disconnected", "USB 工作区已关闭"), close: true)
    }
    stopBrowser()
  }

  private func stopBrowser() {
    if let scanner = browser {
      scanner.delegate = nil
      scanner.stop()
      emit("log", ["message": "ICDeviceBrowser.stop 已返回 · 已停止 USB 设备发现"])
    }
    if let monitor { lastStoppedMonitor = monitor }
    latestSessionInMonitor = nil
    browser = nil
    monitor = nil
    devices.removeAll()
    let pending = discoveries
    discoveries.removeAll()
    pending.forEach { $0(cameraError("disconnected", "已取消 USB 设备发现")) }
  }

  private func stableID(_ camera: ICCameraDevice) -> String? {
    guard let value = camera.uuidString, let uuid = UUID(uuidString: value),
          uuid.uuidString != "00000000-0000-0000-0000-000000000000" else { return nil }
    let source = "\(camera.usbVendorID):\(camera.usbProductID):\(uuid.uuidString)"
    return "usb-" + SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  private func add(_ device: ICDevice) {
    guard let camera = device as? ICCameraDevice, PLIsUSBCamera(camera) else { return }
    let key = ObjectIdentifier(camera)
    guard devices[key] == nil else { return }
    let stable = stableID(camera)
    // A stopped browser may miss the physical removal. Once a fresh browser
    // presents a new SDK object, never retain a timed-out former delegate as
    // a permanent lock on the same stable ID. Do not claim the old close succeeded.
    for old in Array(closing.values) where old.entry.id == stable {
      old.reconcileRediscovery(camera, scanner: browser)
    }
    if let stable, let duplicate = devices.values.first(where: { $0.id == stable }) {
      ambiguous.insert(stable)
      if let active = session, active.entry.camera === duplicate.camera {
        end(active, reason: "error", error: cameraError("disconnected", "USB 设备标识重复，请手动选择相机"), close: true)
      }
      devices.removeValue(forKey: ObjectIdentifier(duplicate.camera))
      emit("deviceRemoved", ["device": duplicate.info])
      add(duplicate.camera)
      emit("log", ["message": "两台 USB 设备报告同一标识，本次需手动选择"])
    }
    let reconnectable = stable.map { !ambiguous.contains($0) } ?? false
    let id = reconnectable ? stable! : "attached-" + UUID().uuidString
    let entry = USBDeviceEntry(camera: camera, id: id, reconnectable: reconnectable)
    devices[key] = entry
    emit("deviceAdded", ["device": entry.info])
    let ids = String(format: "%04x:%04x", camera.usbVendorID, camera.usbProductID)
    let reported = String((camera.name ?? "未报告型号").prefix(160))
    emit("log", ["message": "USB 设备接入 · \(reported) · \(ids)"])
  }

  func remove(_ device: ICDevice) {
    let key = ObjectIdentifier(device)
    if let old = closing[key] { old.removed() }
    guard let entry = devices.removeValue(forKey: key) else { return }
    if let active = session, active.entry.camera === device {
      end(active, reason: "removed", error: cameraError("disconnected", "USB 相机已拔出"), close: false)
    }
    emit("deviceRemoved", ["device": entry.info])
  }

  func end(_ active: USBCameraSession, reason: String, error: FlutterError, close: Bool) {
    guard session === active else { return }
    session = nil
    if reason != "manual" {
      emit("disconnected", ["session": active.token, "reason": reason, "code": error.code, "device": active.entry.info,
                            "message": error.message ?? "相机会话已结束"])
    }
    if close { closing[ObjectIdentifier(active.entry.camera)] = active }
    active.invalidate(error, close: close, reason: reason)
  }

  /// Returns the receipt only after stopping the exact discovery instance that
  /// owned this session. Older callbacks cannot stop a newly selected backend.
  func releaseResult(_ active: USBCameraSession, outcome: String?, error: FlutterError?, note: String) -> Any {
    releaseLog(active, note)
    var stopped = active.scanner == nil || browser !== active.scanner
    if active.manualRelease { stopped = stopOwnedBrowser(active.scanner, monitor: active.monitor, token: active.token) }
    if let outcome {
      let key = ObjectIdentifier(active.entry.camera)
      if closing[key] === active { closing.removeValue(forKey: key) }
      let receipt: [String: Any] = ["outcome": outcome, "monitoringStopped": stopped]
      receipts.append((active.token, active.monitor, receipt))
      if receipts.count > 32 { receipts.removeFirst() }
      if active.manualRelease, outcome != "stale" {
        let reason = outcome == "removed" ? "removed" : "manual"
        emit("disconnected", ["session": active.token, "device": active.entry.info, "reason": reason,
                              "message": note, "code": "disconnected"])
      }
      return receipt
    }
    return error ?? cameraError("closeFailed", note)
  }

  private func stopOwnedBrowser(_ original: ICDeviceBrowser?, monitor origin: Int?, token: Int) -> Bool {
    guard let original, browser === original, monitor == origin else { return true }
    guard session == nil, latestSessionInMonitor == token else { return false }
    stopBrowser()
    return true
  }

  func releaseLog(_ active: USBCameraSession, _ note: String) {
    var fields: [String: Any] = ["message": "USB 会话 #\(active.token) · \(note)"]
    if let original = active.monitor { fields["monitor"] = original } else { fields["session"] = active.token }
    emit("log", fields)
  }

  func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
    cameraMain { if self.browser === browser { self.add(device) } }
  }

  func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
    cameraMain { if self.browser === browser { self.remove(device) } }
  }

  func deviceBrowserDidSuspendOperations(_ browser: ICDeviceBrowser) {
    cameraMain { if self.browser === browser { self.emit("log", ["message": "iOS 已暂停外接相机通信"]) } }
  }

  func deviceBrowserWillSuspendOperations(_ browser: ICDeviceBrowser) {
    cameraMain {
      if self.browser === browser { self.session?.stopCanonForSuspension() }
    }
  }

  func deviceBrowserDidResumeOperations(_ browser: ICDeviceBrowser) {
    cameraMain {
      guard self.browser === browser else { return }
      self.emit("log", ["message": "iOS 已恢复外接相机通信"])
      self.session?.catalogChanged()
    }
  }
}
