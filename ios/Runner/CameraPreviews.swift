import Flutter
import ImageCaptureCore
import ImageIO
import UIKit

/// Serialize camera reads. A grid of thumbnails must not fan out into many
/// simultaneous USB transfers or full-resolution decodes.
final class CameraPreviews {
  private final class Request {
    let file: ICCameraFile
    let thumbnail: Bool
    var reply: FlutterResult?
    var awaitingUSB = false
    var deadline: DispatchWorkItem?
    init(_ file: ICCameraFile, _ thumbnail: Bool, _ reply: @escaping FlutterResult) {
      self.file = file
      self.thumbnail = thumbnail
      self.reply = reply
    }

    func answer(_ value: Any) {
      deadline?.cancel()
      let callback = reply
      reply = nil
      callback?(value)
    }
  }

  private let maxBytes = 16 * 1024 * 1024
  private let decoder = DispatchQueue(label: "pixellink.usb.preview", qos: .userInitiated)
  private var waiting: [Request] = []
  private var active: Request?
  var hasOutstandingRead: Bool { active?.awaitingUSB == true || !waiting.isEmpty }
  private var cancelled = false
  private var issued = 0
  private var received = 0
  private var failures = 0
  private var lastFailure: String?
  private var summary: DispatchWorkItem?
  private let log: (String) -> Void

  init(log: @escaping (String) -> Void) { self.log = log }

  func request(_ file: ICCameraFile, thumbnail: Bool, result: @escaping FlutterResult) {
    guard !cancelled else { result(cameraError("disconnected", "相机会话已结束")); return }
    guard waiting.count < 64 else { result(cameraError("busy", "应用的预览队列已满，请重试")); return }
    if let active, active.awaitingUSB, active.reply == nil {
      result(cameraError("busy", "上一笔系统预览读取仍未返回，可释放会话后重试"))
      return
    }
    let request = Request(file, thumbnail, result)
    // Include queueing time: an expired viewport must not keep the USB device
    // busy minutes after Dart has given up on those thumbnails.
    let deadline = DispatchWorkItem { [weak self, weak request] in
      guard let self, let request else { return }
      let error = cameraError("timeout", "读取相机预览超时，可重试")
      if self.active === request {
        if request.awaitingUSB {
          // The API returns no cancellation handle. Complete Flutter callers
          // but never start another physical read until the SDK replies.
          self.log("USB 预览等候 20 秒未收到系统回调，已取消后续排队请求")
          self.cancel(error, endSession: false)
        } else {
          self.finish(request, error)
        }
      } else if let index = self.waiting.firstIndex(where: { $0 === request }) {
        self.waiting.remove(at: index)
        request.answer(error)
      }
    }
    request.deadline = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: deadline)
    if thumbnail { waiting.append(request) } else { waiting.insert(request, at: 0) }
    pump()
  }

  func cancel(_ error: FlutterError, endSession: Bool) {
    cancelled = endSession
    let pending = waiting
    waiting.removeAll()
    pending.forEach { $0.answer(error) }
    let inFlight = active?.awaitingUSB == true
    if let job = active {
      job.answer(error)
      if endSession || !inFlight { active = nil }
    }
    if !pending.isEmpty || inFlight {
      let detail = inFlight ? "；1 笔已发给系统的读取仍在等待回调" : ""
      log("取消 USB 预览等待 · 移除 \(pending.count) 笔排队请求\(detail)")
    }
    if endSession || active == nil { reportBatch() }
  }

  private func pump() {
    guard !cancelled, active == nil, !waiting.isEmpty else { return }
    let job = waiting.removeFirst()
    active = job
    summary?.cancel()
    summary = nil
    thumbnail(job)
  }

  private func thumbnail(_ job: Request) {
    let pixels = job.thumbnail ? 320 : 1600
    if issued == 0 { log("开始按需读取系统缩略图 · 请求最大边 \(pixels) px") }
    issued += 1
    job.awaitingUSB = true
    job.file.requestThumbnailData(options: PLThumbnailOptions(pixels)) { [weak self, weak job] data, error in
      cameraMain {
        guard let self, let job, self.active === job else { return }
        job.awaitingUSB = false
        self.received += 1
        guard job.reply != nil else {
          self.active = nil
          self.reportBatch()
          self.pump()
          return
        }
        if let error {
          self.finish(job, cameraOperationError(error, fallback: "previewUnavailable", operation: "系统预览读取失败"))
          return
        }
        guard let data, !data.isEmpty, data.count <= self.maxBytes else {
          self.finish(job, cameraError("previewUnavailable", "相机未提供可用预览"))
          return
        }
        self.decode(data, job: job)
      }
    }
  }

  private func decode(_ data: Data, job: Request) {
    let size = job.thumbnail ? 320 : 1600
    decoder.async { [weak self, weak job] in
      let output = autoreleasepool { Self.jpegPreview(data, pixels: size) }
      cameraMain {
        guard let self, let job, self.active === job else { return }
        if let output {
          self.finish(job, FlutterStandardTypedData(bytes: output))
        } else {
          self.finish(job, cameraError("previewUnavailable", "无法解码相机预览"))
        }
      }
    }
  }

  private static func jpegPreview(_ data: Data, pixels: Int) -> Data? {
    let openOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, openOptions),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
          let width = props[kCGImagePropertyPixelWidth as String] as? Int,
          let height = props[kCGImagePropertyPixelHeight as String] as? Int,
          width > 0, height > 0, width <= 65_535, height <= 65_535,
          width * height <= 120_000_000 else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: pixels,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return UIImage(cgImage: image).jpegData(compressionQuality: 0.83)
  }

  private func finish(_ job: Request, _ answer: Any) {
    guard active === job else { return }
    active = nil
    if let error = answer as? FlutterError {
      failures += 1
      lastFailure = error.message
    }
    job.answer(answer)
    if waiting.isEmpty {
      // Coalesce consecutive cells even when Dart submits the next thumbnail
      // only after the previous completion.
      let timer = DispatchWorkItem { [weak self] in self?.reportBatch() }
      summary = timer
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: timer)
    }
    pump()
  }

  private func reportBatch() {
    summary?.cancel()
    summary = nil
    guard issued > 0 else { return }
    var text = "系统缩略图批次 · 已发起 \(issued)，已收到回调 \(received)，失败 \(failures)"
    if let lastFailure { text += " · \(lastFailure)" }
    log(text)
    issued = 0
    received = 0
    failures = 0
    lastFailure = nil
  }
}
