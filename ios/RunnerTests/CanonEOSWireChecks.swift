import Foundation

// Compiled alongside the production decoder on the macOS build runner.
// Fixtures are synthetic wire packets, independent of ImageCaptureCore.
@main
enum CanonEOSWireChecks {
  private static func mustReject(_ block: () throws -> Void) {
    do { try block() } catch { return }
    fatalError("Accepted a malformed Canon PTP packet")
  }

  private static func objectMetadataChecks() throws {
    // PTP 0x1008 and 0x100a take a single object handle, with no outbound data.
    for opcode: UInt16 in [0x1008, 0x100a] {
      let packet = CanonEOSWire.command(opcode, parameters: [0x12345678], transaction: 2)
      precondition(packet == Data([16, 0, 0, 0, 1, 0, UInt8(opcode & 0xff), 0x10, 2, 0, 0, 0, 0x78, 0x56, 0x34, 0x12]))
    }

    func ptpString(_ string: String) -> Data {
      var data = Data([UInt8(string.utf16.count + 1)])
      for unit in string.utf16 { data.append(contentsOf: [UInt8(unit & 0xff), UInt8(unit >> 8)]) }
      data.append(contentsOf: [0, 0])
      return data
    }
    var fixed = Data(repeating: 0, count: 52)
    fixed.replaceSubrange(0..<6, with: [1, 0, 2, 0, 0x03, 0xb1])
    fixed.replaceSubrange(8..<18, with: [0x78, 0x56, 0x34, 0x12, 1, 0x38, 0xff, 0x03, 0, 0])
    fixed.replaceSubrange(38..<42, with: [0x67, 0x45, 0x23, 0x01])
    let valid = fixed + ptpString("相机_0001.CR2") + ptpString("20261202T235959.1Z") + Data([0, 0])
    let info = try CanonEOSWire.objectInfo(valid, handle: 0x12345678)
    precondition(info.name == "相机_0001.CR2" && info.handle == 0x12345678 && info.photoFormat == "cr2")
    precondition(info.byteLength == 0x12345678 && info.storageID == 0x20001 && info.parentHandle == 0x01234567)
    precondition(info.thumbFormat == 0x3801 && info.thumbByteLength == 1023 && info.captureDate == "20261202T235959.1Z")
    let unknownDates = try CanonEOSWire.objectInfo(fixed + ptpString("A.CR2"), handle: 3)
    precondition(unknownDates.captureDate == nil)
    let traversal = try CanonEOSWire.objectInfo(fixed + ptpString("../A.CR2"), handle: 3)
    precondition(traversal.name == nil && traversal.photoFormat == nil)
    let mismatch = try CanonEOSWire.objectInfo(fixed + ptpString("A.JPG"), handle: 3)
    precondition(mismatch.photoFormat == nil)
    var directory = fixed
    directory.replaceSubrange(4..<6, with: [1, 0x30])
    let folder = try CanonEOSWire.objectInfo(directory + ptpString("A.CR2"), handle: 3)
    precondition(folder.photoFormat == nil)
    precondition(!info.mayAcquirePhotoName && !mismatch.mayAcquirePhotoName && !folder.mayAcquirePhotoName)
    for code: UInt16 in [0, 0x3000, 0x3800, 0x3801, 0x3808, 0xb101, 0xb103, 0x3001, 0xb104] {
      var provisional = fixed
      provisional.replaceSubrange(4..<6, with: [UInt8(code & 0xff), UInt8(code >> 8)])
      let missing = try CanonEOSWire.objectInfo(provisional + Data([0]), handle: 3)
      let noExtension = try CanonEOSWire.objectInfo(provisional + ptpString("IMG_0003"), handle: 3)
      let movie = try CanonEOSWire.objectInfo(provisional + ptpString("IMG_0003.MOV"), handle: 3)
      let maybePhoto = code != 0x3001 && code != 0xb104
      precondition(missing.mayAcquirePhotoName == maybePhoto && noExtension.mayAcquirePhotoName == maybePhoto)
      precondition(!movie.mayAcquirePhotoName)
    }
    mustReject { _ = try CanonEOSWire.objectInfo(valid, handle: 0) }
    mustReject { _ = try CanonEOSWire.objectInfo(valid, handle: .max) }
    mustReject { _ = try CanonEOSWire.objectInfo(fixed, handle: 1) }
    mustReject { _ = try CanonEOSWire.objectInfo(fixed + Data([0xff, 97, 0]), handle: 1) }
    mustReject { _ = try CanonEOSWire.objectInfo(fixed + Data([1, 97, 0]), handle: 1) }
    mustReject { _ = try CanonEOSWire.objectInfo(fixed + Data([2, 0, 0xd8, 0, 0]), handle: 1) }
    mustReject { _ = try CanonEOSWire.objectInfo(valid + Data([0]), handle: 1) }

    // A real 1x1 grayscale JPEG, independently encoded with ImageMagick.
    let jpeg = Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAAv/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AL//Z")!
    let decoded = try CanonEOSWire.thumbnailJPEG(jpeg)
    precondition(decoded == jpeg)
    mustReject { _ = try CanonEOSWire.thumbnailJPEG(jpeg.dropLast()) }
    var oversizedFrame = jpeg
    let sof = jpeg.range(of: Data([0xff, 0xc0]))!.lowerBound
    oversizedFrame[sof + 7] = 0xff
    mustReject { _ = try CanonEOSWire.thumbnailJPEG(oversizedFrame) }
    var truncatedSegment = jpeg
    truncatedSegment[4] = 0xff
    mustReject { _ = try CanonEOSWire.thumbnailJPEG(truncatedSegment) }
    mustReject { _ = try CanonEOSWire.thumbnailJPEG(valid) }
    mustReject { _ = try CanonEOSWire.thumbnailJPEG(Data(repeating: 0, count: 4 * 1024 * 1024 + 1)) }
  }

  static func main() throws {
    let command = CanonEOSWire.command(0x9114, parameters: [1], transaction: 0x01020304)
    precondition(command == Data([16, 0, 0, 0, 1, 0, 0x14, 0x91, 4, 3, 2, 1, 1, 0, 0, 0]))
    let reply = Data([12, 0, 0, 0, 3, 0, 1, 0x20, 7, 0, 0, 0])
    let code = try CanonEOSWire.response(reply, transaction: 7)
    precondition(code == 0x2001)
    mustReject { _ = try CanonEOSWire.response(reply, transaction: 5) }
    mustReject { _ = try CanonEOSWire.response(command) }
    mustReject { _ = try CanonEOSWire.response(reply.dropLast()) }

    let added = Data([16, 0, 0, 0, 4, 0, 2, 0x40, 0xff, 0xff, 0xff, 0xff, 0x34, 0x12, 0, 0])
    precondition(CanonEOSWire.objectAddedHandle(added) == 0x1234)
    precondition(CanonEOSWire.objectAddedHandle(added.dropLast()) == nil)
    precondition(CanonEOSWire.objectAddedHandle(command) == nil)
    var removed = added
    removed[6] = 3
    precondition(CanonEOSWire.objectAddedHandle(removed) == nil)
    precondition(CanonEOSWire.objectRemovedHandle(removed) == 0x1234)
    precondition(CanonEOSWire.objectRemovedHandle(added) == nil)
    var wildcard = added
    wildcard.replaceSubrange(12..<16, with: [UInt8](repeating: 0xff, count: 4))
    precondition(CanonEOSWire.objectAddedHandle(wildcard) == nil)

    let device = Data([
      100, 0, 11, 0, 0, 0, 100, 0, 2, 67, 0, 0, 0, 0, 0,
      3, 0, 0, 0, 0x14, 0x91, 0x15, 0x91, 0x16, 0x91
    ])
    let operations = try CanonEOSWire.deviceOperations(device)
    precondition(operations == [0x9114, 0x9115, 0x9116])
    mustReject { _ = try CanonEOSWire.deviceOperations(device.dropLast()) }

    let destination = Data([16, 0, 0, 0, 0x89, 0xc1, 0, 0, 0x1c, 0xd1, 0, 0, 2, 0, 0, 0])
    let choices = Data([28, 0, 0, 0, 0x8a, 0xc1, 0, 0, 0x1c, 0xd1, 0, 0, 3, 0, 0, 0,
                        2, 0, 0, 0, 2, 0, 0, 0, 4, 0, 0, 0])
    let end = Data([8, 0, 0, 0, 0, 0, 0, 0])
    var object = Data([53, 0, 0, 0, 0x81, 0xc1, 0, 0, 0x34, 0x12, 0, 0])
    object.append(Data(repeating: 0, count: 28))
    object.replaceSubrange(12..<18, with: [1, 0, 2, 0, 1, 0x38])
    object.replaceSubrange(28..<36, with: [0x44, 0x33, 0x22, 0x11, 5, 0, 0, 0])
    object.append(contentsOf: "IMG_0001.JPG".utf8)
    object.append(0)
    let transfer = Data([12, 0, 0, 0, 0x86, 0xc1, 0, 0, 0x34, 0x12, 0, 0])
    let events = try CanonEOSWire.events(destination + choices + object + transfer + end)
    precondition(events.captureDestination == 2 && events.destinations == [2, 4])
    precondition(events.objectEvents == 1 && events.addedObjects[0].handle == 0x1234)
    precondition(events.addedObjects[0].name == "IMG_0001.JPG" && events.transferRequests == 1)
    let jpg = events.addedObjects[0]
    precondition(jpg.storageID == 0x20001 && jpg.parentHandle == 5 && jpg.formatCode == 0x3801)
    precondition(jpg.byteLength == 0x11223344 && jpg.photoFormat == "jpeg" && jpg.captureDate == nil)
    var ex64 = Data([57, 0, 0, 0, 0xa7, 0xc1, 0, 0, 0x78, 0x56, 0, 0,
                     1, 0, 3, 0, 3, 0xb1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                     0xff, 0xff, 1, 0, 0, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0])
    ex64.append(contentsOf: "IMG_0002.CR2".utf8)
    ex64.append(0)
    let deletion = Data([12, 0, 0, 0, 0x82, 0xc1, 0, 0, 0x34, 0x12, 0, 0])
    let interleaved = try CanonEOSWire.events(object + deletion + ex64 + end)
    precondition(interleaved.removedHandles == [0x1234] && interleaved.objectChanges.count == 3)
    guard case .added = interleaved.objectChanges[0], case .removed(0x1234) = interleaved.objectChanges[1],
          case .added(let raw) = interleaved.objectChanges[2] else { fatalError("Reordered EOS object events") }
    precondition(raw.handle == 0x5678 && raw.storageID == 0x30001 && raw.parentHandle == 6)
    precondition(raw.photoFormat == "cr2" && raw.name == "IMG_0002.CR2" && raw.byteLength == 0x1ffff)
    ex64[32] = 1
    let unknownSize = try CanonEOSWire.events(ex64)
    precondition(unknownSize.addedObjects[0].byteLength == nil)
    var unsafe = object
    unsafe[40] = 0x2f
    let unsafeEvent = try CanonEOSWire.events(unsafe)
    precondition(unsafeEvent.addedObjects[0].name == nil && unsafeEvent.addedObjects[0].handle == 0x1234)
    let wildcardDeletion = Data([12, 0, 0, 0, 0x82, 0xc1, 0, 0, 0xff, 0xff, 0xff, 0xff])
    let noDeletion = try CanonEOSWire.events(wildcardDeletion)
    precondition(noDeletion.objectChanges.isEmpty)
    mustReject { _ = try CanonEOSWire.events(Data([8, 0, 0, 0, 0x82, 0xc1, 0, 0])) }
    let idle = try CanonEOSWire.events(end)
    precondition(idle.objectEvents == 0 && idle.captureDestination == nil)

    mustReject { _ = try CanonEOSWire.events(Data(repeating: 0, count: 8)) }
    mustReject { _ = try CanonEOSWire.events(object.dropLast()) }
    mustReject { _ = try CanonEOSWire.events(end + destination) }
    var hugeCount = choices
    hugeCount[16] = 255
    mustReject { _ = try CanonEOSWire.events(hugeCount) }
    try objectMetadataChecks()
    print("Canon PTP command, object metadata, thumbnail and event fixtures passed")
  }
}
