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
  private var devices: [ObjectIdentifier: USBDeviceEntry] = [:]
  private var ambiguous = Set<String>()
  private var discoveries: [FlutterResult] = []
  private var sink: FlutterEventSink?
  private var session: USBCameraSession?
  // Until an outstanding open/close completes, do not reopen that same SDK object.
  private var closing: [ObjectIdentifier: USBCameraSession] = [:]

  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = USBCameraBrowser()
    let methods = FlutterMethodChannel(name: "pixellink/ios_camera", binaryMessenger: registrar.messenger())
    let events = FlutterEventChannel(name: "pixellink/ios_camera/events", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(plugin, channel: methods)
    registrar.publish(plugin)
    events.setStreamHandler(plugin)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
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
    switch call.method {
    case "discover":
      discover(result)
    case "dispose":
      shutdown()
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
      guard session == nil, closing[ObjectIdentifier(entry.camera)] == nil else {
        result(cameraError("busy", "相机会话正在使用或关闭中")); return
      }
      let next = USBCameraSession(owner: self, entry: entry, token: token, result: result)
      session = next
      next.start()
    case "disconnect":
      if let active = session, active.token == token {
        end(active, reason: "manual", error: cameraError("disconnected", "已手动断开 USB 相机"), close: true)
      }
      result(nil)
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
      emit("log", ["message": "ImageCaptureCore 已启动 USB 只读发现"])
    }
    for device in scanner.devices ?? [] { add(device) }
  }

  private func shutdown() {
    if let active = session {
      end(active, reason: "manual", error: cameraError("disconnected", "USB 工作区已关闭"), close: true)
    }
    browser?.delegate = nil
    browser?.stop()
    browser = nil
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
    guard let entry = devices.removeValue(forKey: key) else { return }
    if let active = session, active.entry.camera === device {
      end(active, reason: "removed", error: cameraError("disconnected", "USB 相机已拔出"), close: false)
    }
    if let old = closing.removeValue(forKey: key) { old.abandon() }
    emit("deviceRemoved", ["device": entry.info])
  }

  func end(_ active: USBCameraSession, reason: String, error: FlutterError, close: Bool) {
    guard session === active else { return }
    session = nil
    emit("disconnected", ["session": active.token, "reason": reason, "code": error.code, "device": active.entry.info,
                          "message": error.message ?? "相机会话已结束"])
    if close { closing[ObjectIdentifier(active.entry.camera)] = active }
    active.invalidate(error, close: close)
  }

  func retired(_ active: USBCameraSession) {
    let key = ObjectIdentifier(active.entry.camera)
    if closing[key] === active { closing.removeValue(forKey: key) }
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

  func deviceBrowserDidResumeOperations(_ browser: ICDeviceBrowser) {
    cameraMain {
      guard self.browser === browser else { return }
      self.emit("log", ["message": "iOS 已恢复外接相机通信"])
      self.session?.catalogChanged()
    }
  }
}
