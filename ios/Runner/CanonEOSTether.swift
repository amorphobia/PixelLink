import Flutter
import ImageCaptureCore

/// An explicit experiment for the 600D family. All state and all ICC calls
/// run on the platform (main) thread. The command surface is deliberately
/// closed: no property write, remote release, EVF, or host transfer command.
final class CanonEOSTether {
  private enum Operation: UInt16 {
    case deviceInfo = 0x1001, remote = 0x9114, eventMode = 0x9115, getEvent = 0x9116
    case requestProperty = 0x9127
  }
  private struct Failure: Error {
    let code: String
    let message: String
    init(_ code: String, _ message: String) { self.code = code; self.message = message }
    func platform(cleanup: Bool) -> FlutterError {
      FlutterError(code: code, message: message, details: ["cleanupRequired": cleanup])
    }
  }
  private final class Pending<Value> {
    private var continuation: CheckedContinuation<Value, Error>?
    var timer: DispatchWorkItem?
    var waiting: Bool { continuation != nil }
    init(_ continuation: CheckedContinuation<Value, Error>) { self.continuation = continuation }
    func finish(_ result: Result<Value, Error>) {
      timer?.cancel()
      let caller = continuation
      continuation = nil
      caller?.resume(with: result)
    }
  }

  private weak var session: USBCameraSession?
  private let thumbnailInFlight: () -> Bool
  private var attached = true
  private var running = false
  private var active = false
  private var stopRequested = false
  // Mark before sending. An errored or timed-out send may have reached the body.
  private var remoteMayBeOn = false
  private var eventsMayBeOn = false
  private var experiment: Int?
  private var lastStopped: Int?
  private var opening: FlutterResult?
  private var stops: [FlutterResult] = []
  private var permission: Pending<Bool>?
  private var command: Pending<Data>?
  private var transaction: UInt32 = 0
  private var seen = Set<UInt32>()
  private var destination: UInt32?
  private var allowed: [UInt32]?
  private var eventLimitReached = false
  private var automaticRecoveryAttempted = false
  private var needsRestore: Bool { remoteMayBeOn || eventsMayBeOn }
  var canPreview: Bool { command == nil && (experiment == nil || (active && !stopRequested)) }

  init(session: USBCameraSession, thumbnailInFlight: @escaping () -> Bool) {
    self.session = session
    self.thumbnailInFlight = thumbnailInFlight
  }

  func start(_ id: Int, result: @escaping FlutterResult) {
    guard attached, let session, session.isReady else {
      result(Failure("disconnected", "USB 会话未就绪").platform(cleanup: false)); return
    }
    let camera = session.entry.camera
    guard camera.usbVendorID == 0x04a9, camera.usbProductID == 0x3218 else {
      result(Failure("unsupported", "实验仅面向 Canon EOS 600D / Kiss X5 / Rebel T3i").platform(cleanup: false)); return
    }
    guard experiment == nil, !running, command == nil, !needsRestore, !thumbnailInFlight() else {
      result(Failure("busy", "请等当前 USB 读取或实验清理完成").platform(cleanup: needsRestore)); return
    }
    guard id > (lastStopped ?? 0) else {
      result(Failure("stale", "联机实验编号已过期").platform(cleanup: false)); return
    }
    experiment = id
    opening = result
    running = true
    active = false
    stopRequested = false
    destination = nil
    allowed = nil
    eventLimitReached = false
    automaticRecoveryAttempted = false
    seen.removeAll()
    log("开始机身快门联机实验，检查独立控制授权")
    Task { @MainActor in await self.run() }
  }

  func stop(_ id: Int, result: @escaping FlutterResult) {
    if lastStopped == id { result(["state": "stopped"]); return }
    guard experiment == id else {
      result(Failure("stale", "该联机实验已经失效").platform(cleanup: false)); return
    }
    stops.append(result)
    stopRequested = true
    permission?.finish(.failure(Failure("cancelled", "已取消等待相机控制授权")))
    permission = nil
    if !running { automaticRecoveryAttempted = false; beginRetry() }
  }

  func stopForRelease(_ completion: @escaping (Bool) -> Void) {
    guard let id = experiment else { completion(true); return }
    stop(id) { receipt in completion(!(receipt is FlutterError)) }
  }

  func suspend() {
    guard let id = experiment, !stopRequested, let session else { return }
    let report = active
    stop(id) { [weak session] value in
      guard report, let session, session.isReady else { return }
      let error = value as? FlutterError
      session.owner?.emit("canonTetherError", [
        "session": session.token, "experiment": id, "cleanupRequired": error != nil,
        "code": error?.code ?? "suspended",
        "message": error?.message ?? "iOS 即将暂停 USB 通信，本次联机实验已结束",
      ])
    }
  }

  /// Called on a physical detach, an unsolicited session close, or once a
  /// best-effort restoration attempt has finished before closing the session.
  func detach() {
    guard attached else { return }
    if needsRestore { log("会话结束，未取得全部 EOS 模式复原回执") }
    attached = false
    stopRequested = true
    let lost = Failure("disconnected", "设备已移除或会话结束，无法继续验证机身模式")
    permission?.finish(.failure(lost))
    permission = nil
    command?.finish(.failure(lost))
    command = nil
    let start = opening
    opening = nil
    start?(lost.platform(cleanup: needsRestore))
    let replies = stops
    stops.removeAll()
    replies.forEach { $0(lost.platform(cleanup: needsRestore)) }
  }

  private func beginRetry() {
    running = true
    Task { @MainActor in
      await self.finish(issue: nil, wasActive: false, recoveryNotice: self.stops.isEmpty)
    }
  }

  private func emit(_ type: String, _ values: [String: Any]) {
    guard let session, let experiment else { return }
    var fields = values
    fields["session"] = session.token
    fields["experiment"] = experiment
    session.owner?.emit(type, fields)
  }
  private func log(_ message: String) { emit("log", ["message": message]) }

  private func checkIntent() throws {
    guard attached, !stopRequested else { throw Failure("cancelled", "联机实验已请求停止") }
  }

  @MainActor private func run() async {
    var issue: Failure?
    do {
      try checkIntent()
      try await authorize()
      try checkIntent()
      guard let camera = session?.entry.camera, PLCanSendPTP(camera) else {
        throw Failure("unsupported", "控制授权后，ImageCaptureCore 仍未报告可发送 PTP 命令")
      }
      log("控制授权已取得 · 支持 PTP · ICC 机身快门能力标记 \(PLCanUseBodyShutter(camera) ? "有" : "无")")
      let info = try await send(.deviceInfo)
      let operations: Set<UInt16>
      do { operations = try CanonEOSWire.deviceOperations(info) }
      catch { throw Failure("invalidResponse", "GetDeviceInfo 操作列表无效 · 数据 \(Self.bufferSummary(info))") }
      let required: [Operation] = [.remote, .eventMode, .getEvent]
      let missing = required.filter { !operations.contains($0.rawValue) }
      if !missing.isEmpty {
        let codes = missing.map { String(format: "0x%04X", $0.rawValue) }.joined(separator: ", ")
        throw Failure("unsupported", "GetDeviceInfo 未报告 \(codes)，未切换 EOS 模式")
      }
      try checkIntent()
      remoteMayBeOn = true
      _ = try await send(.remote, [1])
      try checkIntent()
      eventsMayBeOn = true
      _ = try await send(.eventMode, [1])
      try checkIntent()
      // D11C is the EOS capture destination. The camera may provide its
      // current value before (or without) an enumeration of alternatives.
      var drained = false
      for attempt in 0..<8 {
        try checkIntent()
        let knewDestination = destination != nil
        let initial = try await readEvents()
        try inspect(initial, publish: false)
        // Suppress initial queued events, including multi-packet backlogs.
        if knewDestination, initial.addedObjects.isEmpty { drained = true; break }
        if destination == nil, attempt == 0, operations.contains(Operation.requestProperty.rawValue) {
          try checkIntent()
          _ = try await send(.requestProperty, [0xd11c])
        }
        try await Task.sleep(nanoseconds: 180_000_000)
      }
      try checkIntent()
      guard let destination else { throw Failure("unverifiedCard", "相机未报告实际拍摄目标，停止实验") }
      guard drained else { throw Failure("baselineBusy", "初始 EOS 对象事件仍在到达，未开始机身快门验证") }
      try verifyCard()
      active = true
      let reply = opening
      opening = nil
      log("EOS 模式已应答 · 相机报告存储卡目标 \(destination) · 尚需实际按机身快门核对")
      reply?(["state": "active"])
      var busySince: TimeInterval?
      while !stopRequested && attached {
        try await Task.sleep(nanoseconds: busySince == nil ? 850_000_000 : 1_800_000_000)
        if stopRequested || !attached { break }
        if eventLimitReached { throw Failure("eventLimit", "本次实验对象数量超过上限") }
        if thumbnailInFlight() { continue }
        do {
          try inspect(try await readEvents(), publish: true)
          if busySince != nil { log("EOS 事件读取恢复"); busySince = nil }
        } catch let error as Failure where error.code == "busy" {
          // A body may briefly reject event reads during an exposure/card
          // write. Back off read-only polling without issuing a second exposure.
          let now = ProcessInfo.processInfo.systemUptime
          if busySince == nil { log(error.message + " · 暂缓轮询"); busySince = now }
          if now - (busySince ?? now) >= 65 { throw error }
        }
      }
    } catch {
      issue = (error as? Failure) ?? Failure("invalidResponse", "EOS 返回的数据无效，无法继续验证")
    }
    if attached { await finish(issue: issue, wasActive: active, recoveryNotice: false) }
  }

  @MainActor private func authorize() async throws {
    guard let scanner = session?.scanner else { throw Failure("disconnected", "USB 浏览器已结束") }
    if scanner.controlAuthorizationStatus == .authorized { return }
    log("请求 iOS 外接相机控制授权")
    let allowed: Bool = try await withCheckedThrowingContinuation { continuation in
      let pending = Pending(continuation)
      permission = pending
      let timeout = DispatchWorkItem { [weak self, weak pending] in
        guard let self, let pending, self.permission === pending else { return }
        self.permission = nil
        pending.finish(.failure(Failure("timeout", "等候相机控制授权超时")))
      }
      pending.timer = timeout
      DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: timeout)
      scanner.requestControlAuthorization { [weak self, weak pending] status in
        cameraMain {
          guard let self, let pending, self.permission === pending else { return }
          self.permission = nil
          pending.finish(.success(status == .authorized))
        }
      }
    }
    if !allowed { throw Failure("permissionDenied", "未取得 iOS 外接相机控制授权") }
  }

  @MainActor private func readEvents() async throws -> CanonEOSEvents {
    let data = try await send(.getEvent)
    do { return try CanonEOSWire.events(data) }
    catch { throw Failure("invalidResponse", "EOS GetEvent 数据格式无效 · \(Self.bufferSummary(data))") }
  }

  private func verifyCard() throws {
    guard let destination else { return }
    guard destination == 1 || destination == 2 else {
      throw Failure("unverifiedCard", destination == 4
        ? "相机报告仅主机存储（4），实验已中止，未改写目标"
        : "相机存储目标 \(destination) 未验证为存储卡，实验已中止")
    }
    if let allowed, !allowed.isEmpty, !allowed.contains(destination) {
      throw Failure("unverifiedCard", "相机报告的存储目标与允许值不一致，实验已中止")
    }
  }

  private func inspect(_ events: CanonEOSEvents, publish: Bool) throws {
    if let value = events.captureDestination, destination != value {
      destination = value
      log("EOS 报告拍摄目标 D11C = \(value)")
    }
    if let values = events.destinations { allowed = values }
    guard events.transferRequests == 0 else {
      throw Failure("hostTransfer", "相机请求向主机传送影像，实验已中止，未接收传输")
    }
    try verifyCard()
    var count = 0
    for object in events.addedObjects where object.handle != 0 {
      if noteObject(object.handle, name: object.name, source: "eos", publish: publish) { count += 1 }
    }
    guard !eventLimitReached else { throw Failure("eventLimit", "本次实验对象数量超过上限") }
    if count > 0 {
      log("EOS 报告 \(count) 个新增对象，等待目录及机身观察核对")
      session?.catalogChanged()
    }
  }

  func standardEvent(_ data: Data) {
    guard attached, active, !stopRequested, let handle = CanonEOSWire.objectAddedHandle(data) else { return }
    if noteObject(handle, name: nil, source: "ptp", publish: true) {
      log("PTP 0x4002 报告新增对象，等待目录及机身观察核对")
      session?.catalogChanged()
    }
  }

  private func noteObject(_ handle: UInt32, name: String?, source: String, publish: Bool) -> Bool {
    guard !seen.contains(handle) else { return false }
    guard seen.count < 100_000 else { eventLimitReached = true; return false }
    seen.insert(handle)
    guard publish, !stopRequested else { return false }
    var event: [String: Any] = ["handle": Int64(handle), "source": source]
    if let name { event["name"] = name }
    emit("canonObjectAdded", event)
    return true
  }

  @MainActor private func send(_ op: Operation, _ parameters: [UInt32] = []) async throws -> Data {
    guard attached, let camera = session?.entry.camera else { throw Failure("disconnected", "相机已移除") }
    guard command == nil, !thumbnailInFlight() else { throw Failure("busy", "上一笔 USB 请求尚未返回") }
    transaction &+= 1
    if transaction == 0 { transaction = 1 }
    let packet = CanonEOSWire.command(op.rawValue, parameters: parameters, transaction: transaction)
    let label = String(format: "0x%04X", op.rawValue)
      + (parameters.first.map { String(format: "(0x%X)", $0) } ?? "")
    return try await withCheckedThrowingContinuation { continuation in
      let pending = Pending(continuation)
      command = pending
      let timeout = DispatchWorkItem { [weak self, weak pending] in
        guard let self, let pending, self.command === pending else { return }
        // Keep the slot occupied: ICC provides no cancel handle for a send.
        pending.finish(.failure(Failure("timeout", "EOS \(label) 等候系统回执超时")))
      }
      pending.timer = timeout
      DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
      camera.requestSendPTPCommand(packet, outData: nil) { [weak self, weak pending] payload, reply, error in
        cameraMain {
          guard let self, let pending, self.command === pending, self.attached else { return }
          let late = !pending.waiting
          self.command = nil
          if let error {
            pending.finish(.failure(Failure("ptpError", "EOS \(label) · \(cameraErrorCode(error))")))
          } else {
            do {
              guard payload.count <= 4 * 1024 * 1024 else { throw Failure("invalidResponse", "EOS 数据超出上限") }
              let rc = try CanonEOSWire.response(reply, transaction: nil)
              if (try? CanonEOSWire.response(payload, transaction: nil)) != nil {
                throw Failure("invalidResponse", "EOS \(label) 返回两份响应容器，数据不明确")
              }
              guard rc == 0x2001 else {
                throw Failure(rc == 0x2019 ? "busy" : "ptpRejected", String(format: "EOS %@ 返回 PTP 0x%04X", label, rc))
              }
              if op == .remote || op == .eventMode || op == .requestProperty {
                guard payload.isEmpty else { throw Failure("invalidResponse", "EOS \(label) 意外返回了数据") }
              }
              // A validated late acknowledgement of our own reset still
              // settles that specific mode; never replay it just to get a
              // faster acknowledgement.
              if late, parameters == [0] {
                if op == .eventMode { self.eventsMayBeOn = false }
                if op == .remote { self.remoteMayBeOn = false }
              }
              if op != .getEvent { self.log("EOS \(label) 已应答 0x2001") }
              pending.finish(.success(payload))
            } catch {
              let details = "数据 \(Self.bufferSummary(payload))，回执 \(Self.bufferSummary(reply))"
              let failure = error as? Failure
              let message = failure?.message ?? "EOS \(label) 回执格式无效"
              pending.finish(.failure(Failure(failure?.code ?? "invalidResponse", message + " · " + details)))
            }
          }
          if late, !self.running, self.stopRequested, self.experiment != nil,
             !self.needsRestore || !self.automaticRecoveryAttempted {
            self.automaticRecoveryAttempted = true
            self.beginRetry()
          }
        }
      }
    }
  }

  /// Report only length and a validated generic USB PTP container type,
  /// never device-info bytes, filenames, serials or vendor event contents.
  private static func bufferSummary(_ data: Data) -> String {
    var summary = "\(data.count)B"
    if data.count >= 12 {
      let prefix = Array(data.prefix(6))
      let length = UInt32(prefix[0]) | UInt32(prefix[1]) << 8 | UInt32(prefix[2]) << 16 | UInt32(prefix[3]) << 24
      let type = UInt16(prefix[4]) | UInt16(prefix[5]) << 8
      if Int(length) == data.count, (1...4).contains(type) { summary += "/PTP 类型 \(type)" }
    }
    return summary
  }

  @MainActor private func finish(issue: Failure?, wasActive: Bool, recoveryNotice: Bool) async {
    active = false
    stopRequested = true
    var cleanupIssue: Error?
    // An active manual preview gets a short window to finish its un-cancellable
    // ICC call. No PTP mode write may race an outstanding image read.
    if needsRestore {
      for _ in 0..<15 where attached && thumbnailInFlight() {
        try? await Task.sleep(nanoseconds: 200_000_000)
      }
    }
    if eventsMayBeOn {
      do { _ = try await send(.eventMode, [0]); eventsMayBeOn = false }
      catch { cleanupIssue = error }
    }
    if remoteMayBeOn, attached {
      do { _ = try await send(.remote, [0]); remoteMayBeOn = false }
      catch { cleanupIssue = cleanupIssue ?? error }
    }
    guard attached else { return }
    let start = opening
    opening = nil
    let waiters = stops
    stops.removeAll()
    let cleanup = needsRestore
    let detail = (cleanupIssue as? Failure)?.message ?? "缺少 EOS 复原回执"
    let failed = Failure("cleanupFailed", "联机模式复原尚未确认 · \(detail)")
    let initial = issue ?? Failure("cancelled", "已取消准备联机实验")
    if cleanup || issue != nil { log(cleanup ? failed.message : initial.message) }
    if (wasActive && issue != nil && waiters.isEmpty) || recoveryNotice {
      let runtime = cleanup ? failed : (issue ?? Failure("recovered", "已收到迟到回执，EOS 模式复原完成"))
      emit("canonTetherError", ["message": runtime.message, "code": runtime.code, "cleanupRequired": cleanup])
    }
    running = false
    if !cleanup {
      log("本次 EOS 实验已结束，无待确认的模式复原操作")
      lastStopped = experiment
      experiment = nil
    }
    start?(initial.platform(cleanup: cleanup))
    for waiter in waiters {
      if cleanup { waiter(failed.platform(cleanup: true)) } else { waiter(["state": "stopped"]) }
    }
  }
}
