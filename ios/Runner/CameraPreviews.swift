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
    let reply: FlutterResult
    var deadline: DispatchWorkItem?
    init(_ file: ICCameraFile, _ thumbnail: Bool, _ reply: @escaping FlutterResult) {
      self.file = file
      self.thumbnail = thumbnail
      self.reply = reply
    }
  }

  private let maxBytes = 16 * 1024 * 1024
  private let decoder = DispatchQueue(label: "pixellink.usb.preview", qos: .userInitiated)
  private var waiting: [Request] = []
  private var active: Request?
  private var cancelled = false

  func request(_ file: ICCameraFile, thumbnail: Bool, result: @escaping FlutterResult) {
    guard !cancelled else { result(cameraError("disconnected", "相机会话已结束")); return }
    guard waiting.count < 64 else { result(cameraError("busy", "等待相机预览的请求过多，请重试")); return }
    let request = Request(file, thumbnail, result)
    // Include queueing time: an expired viewport must not keep the USB device
    // busy minutes after Dart has given up on those thumbnails.
    let deadline = DispatchWorkItem { [weak self, weak request] in
      guard let self, let request else { return }
      let error = cameraError("timeout", "读取相机预览超时，可重试")
      if self.active === request {
        self.finish(request, error)
      } else if let index = self.waiting.firstIndex(where: { $0 === request }) {
        self.waiting.remove(at: index)
        request.reply(error)
      }
    }
    request.deadline = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: deadline)
    if thumbnail { waiting.append(request) } else { waiting.insert(request, at: 0) }
    pump()
  }

  func cancel(_ error: FlutterError) {
    cancelled = true
    let pending = waiting + (active.map { [$0] } ?? [])
    active = nil
    waiting.removeAll()
    for request in pending {
      request.deadline?.cancel()
      request.reply(error)
    }
  }

  private func pump() {
    guard !cancelled, active == nil, !waiting.isEmpty else { return }
    let job = waiting.removeFirst()
    active = job
    thumbnail(job)
  }

  private func thumbnail(_ job: Request) {
    let pixels = job.thumbnail ? 320 : 1600
    job.file.requestThumbnailData(options: PLThumbnailOptions(pixels)) { [weak self, weak job] data, error in
      cameraMain {
        guard let self, let job, self.active === job else { return }
        guard let data, !data.isEmpty, data.count <= self.maxBytes else {
          let detail = error.map { " · \(cameraErrorCode($0))" } ?? ""
          self.finish(job, cameraError("previewUnavailable", "相机未提供可用预览\(detail)"))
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
    job.deadline?.cancel()
    active = nil
    job.reply(answer)
    pump()
  }
}
