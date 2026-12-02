import Foundation

/// Metadata reported for a single PTP object in the current session.
struct CanonCameraObject {
  let handle: UInt32
  let name: String?
  let storageID: UInt32?
  let parentHandle: UInt32?
  let formatCode: UInt16
  let byteLength: Int64?
  var thumbFormat: UInt16?
  var thumbByteLength: Int?
  var captureDate: String? // Camera's PTP string, independent of EXIF.

  private enum ReportedType: Equatable { case unspecified, jpeg, raw, other }

  private var reportedType: ReportedType {
    switch formatCode {
    case 0, 0x3000, 0x3800: return .unspecified
    case 0x3801, 0x3808: return .jpeg
    case 0xb101, 0xb103: return .raw
    default: return .other
    }
  }

  private var fileExtension: String { ((name ?? "") as NSString).pathExtension.lowercased() }

  var photoFormat: String? {
    switch fileExtension {
    case "jpg", "jpeg": return reportedType == .unspecified || reportedType == .jpeg ? "jpeg" : nil
    case "cr2": return reportedType == .unspecified || reportedType == .raw ? "cr2" : nil
    default: return nil
    }
  }

  var mayAcquirePhotoName: Bool { reportedType != .other && fileExtension.isEmpty }
}

enum CanonCameraChange {
  case added(CanonCameraObject)
  case removed(UInt32)
}

struct CanonEOSEvents {
  var captureDestination: UInt32?
  var destinations: [UInt32]?
  var objectChanges: [CanonCameraChange] = []
  var addedObjects: [CanonCameraObject] {
    objectChanges.compactMap { if case .added(let object) = $0 { return object }; return nil }
  }
  var removedHandles: [UInt32] {
    objectChanges.compactMap { if case .removed(let handle) = $0 { return handle }; return nil }
  }
  var objectEvents: Int { objectChanges.count }
  var transferRequests = 0
}

// USB PTP containers are little-endian. Canon GetEvent returns a separate
// payload made of length-prefixed records, including records for properties
// unrelated to the shutter. Skip those by their declared length.
enum CanonEOSWire {
  enum Invalid: LocalizedError {
    case response, deviceInfo, event, objectInfo, thumbnail
    var errorDescription: String? {
      switch self {
      case .response: return "PTP 响应容器无效"
      case .deviceInfo: return "PTP 设备信息中的操作列表无效"
      case .event: return "Canon 事件数据无效"
      case .objectInfo: return "PTP 对象信息无效"
      case .thumbnail: return "相机未返回有效的 JPEG 缩略图"
      }
    }
  }

  private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
    var little = value.littleEndian
    withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
  }

  static func command(_ opcode: UInt16, parameters: [UInt32] = [], transaction: UInt32) -> Data {
    precondition(parameters.count <= 5)
    var data = Data()
    append(UInt32(12 + parameters.count * 4), to: &data)
    append(UInt16(1), to: &data)
    append(opcode, to: &data)
    append(transaction, to: &data)
    for parameter in parameters { append(parameter, to: &data) }
    return data
  }

  private static func u16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
    UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
  }

  private static func u32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    UInt32(u16(bytes, at: offset)) | UInt32(u16(bytes, at: offset + 2)) << 16
  }

  private static func concrete(_ value: UInt32) -> UInt32? {
    value == 0 || value == .max ? nil : value
  }

  private static func filename(_ string: String?) -> String? {
    guard let string, !string.isEmpty, string != ".", string != "..",
          string.rangeOfCharacter(from: .controlCharacters) == nil,
          !string.contains("/"), !string.contains("\\"), !string.contains(":") else { return nil }
    return string
  }

  // PTP strings use a UINT8 count of little-endian UTF-16 units including
  // the terminating NUL. An empty value may also be encoded as a zero count.
  private static func ptpString(_ bytes: [UInt8], cursor: inout Int) throws -> String? {
    guard cursor < bytes.count else { throw Invalid.objectInfo }
    let count = Int(bytes[cursor])
    cursor += 1
    guard count != 0 else { return nil }
    guard count <= (bytes.count - cursor) / 2 else { throw Invalid.objectInfo }
    let end = cursor + 2 * count
    guard u16(bytes, at: end - 2) == 0 else { throw Invalid.objectInfo }
    let units = stride(from: cursor, to: end - 2, by: 2).map { u16(bytes, at: $0) }
    cursor = end
    guard !units.contains(0) else { throw Invalid.objectInfo }
    let string = String(decoding: units, as: UTF16.self)
    guard string.utf16.elementsEqual(units) else { throw Invalid.objectInfo }
    return units.isEmpty ? nil : string
  }

  /// Data phase of standard GetObjectInfo (0x1008). The response container
  /// and the requested handle are supplied separately by ImageCaptureCore.
  static func objectInfo(_ data: Data, handle: UInt32) throws -> CanonCameraObject {
    guard concrete(handle) != nil, (53...2096).contains(data.count) else { throw Invalid.objectInfo }
    let bytes = Array(data)
    var cursor = 52
    let name = filename(try ptpString(bytes, cursor: &cursor))
    // Some devices omit trailing optional strings entirely. If a string is
    // present, all of its counted bytes and its terminator must be present.
    let date = cursor < bytes.count ? try ptpString(bytes, cursor: &cursor) : nil
    for _ in 0..<2 where cursor < bytes.count { _ = try ptpString(bytes, cursor: &cursor) }
    guard cursor == bytes.count else { throw Invalid.objectInfo }
    let thumb = u16(bytes, at: 12)
    var object = CanonCameraObject(handle: handle, name: name, storageID: concrete(u32(bytes, at: 0)),
                                  parentHandle: concrete(u32(bytes, at: 38)), formatCode: u16(bytes, at: 4),
                                  byteLength: concrete(u32(bytes, at: 8)).map(Int64.init))
    object.thumbFormat = thumb == 0 ? nil : thumb
    object.thumbByteLength = concrete(u32(bytes, at: 14)).map(Int.init)
    if let date, date.range(of: #"^[0-9]{4}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])T(?:[01][0-9]|2[0-3])[0-5][0-9][0-5][0-9](?:\.[0-9]{1,9})?(?:Z|[+-](?:[01][0-9]|2[0-3])[0-5][0-9])?\z"#, options: .regularExpression) != nil {
      object.captureDate = date
    }
    return object
  }

  /// GetThumb (0x100a) returns the thumbnail bytes directly. Inspect the
  /// JPEG header and bound its decoded dimensions before the ImageIO decoder.
  static func thumbnailJPEG(_ data: Data) throws -> Data {
    guard (16...(4 * 1024 * 1024)).contains(data.count), data.starts(with: [0xff, 0xd8]),
          data.suffix(2).elementsEqual([0xff, 0xd9]) else { throw Invalid.thumbnail }
    let bytes = Array(data)
    var cursor = 2
    var segments = 0
    var frame = false
    while cursor < bytes.count - 2 {
      segments += 1
      guard segments <= 1024, bytes[cursor] == 0xff else { throw Invalid.thumbnail }
      while cursor < bytes.count && bytes[cursor] == 0xff { cursor += 1 }
      guard cursor + 3 <= bytes.count - 2 else { throw Invalid.thumbnail }
      let marker = bytes[cursor]
      cursor += 1
      let length = Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])
      guard length >= 2, length <= bytes.count - 2 - cursor else { throw Invalid.thumbnail }
      switch marker {
      case 0xc0...0xc2: // Baseline, extended sequential, or progressive JPEG.
        guard !frame, length >= 11 else { throw Invalid.thumbnail }
        let height = Int(bytes[cursor + 3]) << 8 | Int(bytes[cursor + 4])
        let width = Int(bytes[cursor + 5]) << 8 | Int(bytes[cursor + 6])
        let components = Int(bytes[cursor + 7])
        guard (1...4).contains(components), length == 8 + 3 * components,
              (1...4096).contains(width), (1...4096).contains(height), width * height <= 8_388_608 else {
          throw Invalid.thumbnail
        }
        frame = true
      case 0xda:
        guard frame, length >= 8 else { throw Invalid.thumbnail }
        let components = Int(bytes[cursor + 2])
        guard (1...4).contains(components), length == 6 + 2 * components,
              cursor + length < bytes.count - 2 else { throw Invalid.thumbnail }
        return data
      case 0xc4, 0xdb, 0xdd, 0xe0...0xef, 0xfe:
        break // Huffman / quantization tables, restart interval, APP / comment.
      default:
        throw Invalid.thumbnail
      }
      cursor += length
    }
    throw Invalid.thumbnail
  }

  static func response(_ data: Data, transaction: UInt32? = nil) throws -> UInt16 {
    guard (12...32).contains(data.count), data.count.isMultiple(of: 4) else { throw Invalid.response }
    let bytes = Array(data)
    guard u32(bytes, at: 0) == UInt32(bytes.count), u16(bytes, at: 4) == 3 else { throw Invalid.response }
    if let transaction, transaction != u32(bytes, at: 8) { throw Invalid.response }
    let code = u16(bytes, at: 6)
    guard code >> 12 == 2 || code >> 12 == 0xa else { throw Invalid.response }
    return code
  }

  static func deviceOperations(_ data: Data) throws -> Set<UInt16> {
    guard (15...1_048_576).contains(data.count) else { throw Invalid.deviceInfo }
    let bytes = Array(data)
    // Eight fixed bytes, a counted UTF-16 vendor description, then the
    // two-byte functional mode and the UINT16 OperationsSupported array.
    let countOffset = 11 + 2 * Int(bytes[8])
    guard countOffset + 4 <= bytes.count else { throw Invalid.deviceInfo }
    let count = Int(u32(bytes, at: countOffset))
    let start = countOffset + 4
    guard count > 0, count <= 65_536, count <= (bytes.count - start) / 2 else { throw Invalid.deviceInfo }
    var operations = Set<UInt16>()
    for index in 0..<count { operations.insert(u16(bytes, at: start + 2 * index)) }
    return operations
  }

  // ICC can also forward the standard USB PTP ObjectAdded interrupt event.
  // Its single parameter is an object handle, unlike the Canon bulk records.
  static func objectAddedHandle(_ packet: Data) -> UInt32? {
    eventHandle(packet, code: 0x4002)
  }

  static func objectRemovedHandle(_ packet: Data) -> UInt32? {
    eventHandle(packet, code: 0x4003)
  }

  private static func eventHandle(_ packet: Data, code: UInt16) -> UInt32? {
    guard packet.count == 16 else { return nil }
    let bytes = Array(packet)
    guard u32(bytes, at: 0) == 16, u16(bytes, at: 4) == 4, u16(bytes, at: 6) == code else { return nil }
    return concrete(u32(bytes, at: 12))
  }

  static func events(_ data: Data) throws -> CanonEOSEvents {
    guard data.count <= 4 * 1024 * 1024 else { throw Invalid.event }
    let bytes = Array(data)
    var result = CanonEOSEvents()
    var start = 0
    var records = 0
    while start < bytes.count {
      records += 1
      guard records <= 8192, bytes.count - start >= 8 else { throw Invalid.event }
      let length = Int(u32(bytes, at: start))
      guard length >= 8, length <= bytes.count - start else { throw Invalid.event }
      let end = start + length
      switch u32(bytes, at: start + 4) {
      case 0:
        guard length == 8, end == bytes.count else { throw Invalid.event }
      case 0xc189: // PropValueChanged
        guard length >= 12 else { throw Invalid.event }
        if u32(bytes, at: start + 8) == 0xd11c {
          guard length >= 16 else { throw Invalid.event }
          result.captureDestination = u32(bytes, at: start + 12)
        }
      case 0xc18a: // AvailListChanged
        guard length >= 12 else { throw Invalid.event }
        if u32(bytes, at: start + 8) == 0xd11c {
          guard length >= 20, u32(bytes, at: start + 12) == 3 else { throw Invalid.event }
          let count = Int(u32(bytes, at: start + 16))
          guard count <= 256, count <= (length - 20) / 4 else { throw Invalid.event }
          result.destinations = (0..<count).map { u32(bytes, at: start + 20 + $0 * 4) }
        }
      case 0xc181, 0xc1a7: // ObjectAddedEx, ObjectAddedEx64
        let extended = u32(bytes, at: start + 4) == 0xc1a7
        let nameOffset = extended ? 44 : 40
        guard length > nameOffset else { throw Invalid.event }
        let rawName = bytes[(start + nameOffset)..<end].prefix(256)
        // A malformed filename should not become a path or a bogus file in
        // the UI. The independently reported object handle is still evidence.
        var name: String?
        if let zero = rawName.firstIndex(of: 0) {
          name = filename(String(bytes: rawName[..<zero], encoding: .utf8))
        }
        if let handle = concrete(u32(bytes, at: start + 8)) {
          // libgphoto2 reads the low size word for both forms. It has not
          // established the meaning of offset 32 in ObjectAddedEx64.
          let size = extended && u32(bytes, at: start + 32) != 0 ? nil : concrete(u32(bytes, at: start + 28))
          let object = CanonCameraObject(handle: handle, name: name, storageID: concrete(u32(bytes, at: start + 12)),
                                        parentHandle: concrete(u32(bytes, at: start + (extended ? 36 : 32))),
                                        formatCode: u16(bytes, at: start + 16), byteLength: size.map(Int64.init))
          result.objectChanges.append(.added(object))
        }
      case 0xc182: // EOS ObjectRemoved
        guard length >= 12 else { throw Invalid.event }
        if let handle = concrete(u32(bytes, at: start + 8)) { result.objectChanges.append(.removed(handle)) }
      case 0xc186, 0xc190, 0xc197, 0xc19b, 0xc1a2, 0xc1a9...0xc1ad, 0xc1b8, 0xc1f1:
        result.transferRequests += 1
      default:
        break
      }
      start = end
    }
    return result
  }
}
