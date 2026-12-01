import Foundation

// Compiled alongside the production decoder on the macOS build runner.
// Fixtures are synthetic wire packets, independent of ImageCaptureCore.
@main
enum CanonEOSWireChecks {
  private static func mustReject(_ block: () throws -> Void) {
    do { try block() } catch { return }
    fatalError("Accepted a malformed Canon PTP packet")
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
    object.append(contentsOf: "IMG_0001.JPG".utf8)
    object.append(0)
    let transfer = Data([12, 0, 0, 0, 0x86, 0xc1, 0, 0, 0x34, 0x12, 0, 0])
    let events = try CanonEOSWire.events(destination + choices + object + transfer + end)
    precondition(events.captureDestination == 2 && events.destinations == [2, 4])
    precondition(events.objectEvents == 1 && events.addedObjects[0].handle == 0x1234)
    precondition(events.addedObjects[0].name == "IMG_0001.JPG" && events.transferRequests == 1)
    let idle = try CanonEOSWire.events(end)
    precondition(idle.objectEvents == 0 && idle.captureDestination == nil)

    mustReject { _ = try CanonEOSWire.events(Data(repeating: 0, count: 8)) }
    mustReject { _ = try CanonEOSWire.events(object.dropLast()) }
    mustReject { _ = try CanonEOSWire.events(end + destination) }
    var hugeCount = choices
    hugeCount[16] = 255
    mustReject { _ = try CanonEOSWire.events(hugeCount) }
    print("Canon PTP command, response, device-info and event fixtures passed")
  }
}
