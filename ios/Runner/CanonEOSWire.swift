import Foundation

struct CanonEOSEvents {
  var captureDestination: UInt32?
  var destinations: [UInt32]?
  var addedObjects: [(handle: UInt32, name: String?)] = []
  var objectEvents: Int { addedObjects.count }
  var transferRequests = 0
}

// USB PTP containers are little-endian. Canon GetEvent returns a separate
// payload made of length-prefixed records, including records for properties
// unrelated to the shutter. Skip those by their declared length.
enum CanonEOSWire {
  enum Invalid: LocalizedError {
    case response, deviceInfo, event
    var errorDescription: String? {
      switch self {
      case .response: return "PTP 响应容器无效"
      case .deviceInfo: return "PTP 设备信息中的操作列表无效"
      case .event: return "Canon 事件数据无效"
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
    guard packet.count == 16 else { return nil }
    let bytes = Array(packet)
    guard u32(bytes, at: 0) == 16, u16(bytes, at: 4) == 4, u16(bytes, at: 6) == 0x4002 else { return nil }
    let handle = u32(bytes, at: 12)
    return handle == 0 || handle == UInt32.max ? nil : handle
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
        let nameOffset = u32(bytes, at: start + 4) == 0xc181 ? 40 : 44
        guard length > nameOffset else { throw Invalid.event }
        let handle = u32(bytes, at: start + 8)
        let rawName = bytes[(start + nameOffset)..<end].prefix(256)
        // A malformed filename should not become a path or a bogus file in
        // the UI. The independently reported object handle is still evidence.
        var name: String?
        if let zero = rawName.firstIndex(of: 0), zero > rawName.startIndex,
           let value = String(bytes: rawName[..<zero], encoding: .utf8),
           value.rangeOfCharacter(from: .controlCharacters) == nil,
           !value.contains("/"), !value.contains("\\") { name = value }
        if handle != 0, handle != UInt32.max { result.addedObjects.append((handle, name)) }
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
