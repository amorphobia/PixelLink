import Foundation

/// Correlates two complete ICC snapshots within one open PTP session.
final class CameraCatalogIDs {
  struct Item {
    let object: ObjectIdentifier
    let handle: UInt32
    let parentHandle: UInt32
    let name: String
  }

  private struct FileKey: Hashable {
    let handle: UInt32
    let parent: UInt32
    let name: String

    init?(_ item: Item) {
      guard item.handle != 0, item.handle != UInt32.max else { return nil }
      handle = item.handle
      parent = item.parentHandle == UInt32.max ? 0 : item.parentHandle
      name = item.name
    }
  }

  private var previous: [(object: ObjectIdentifier, key: FileKey?, id: String)] = []

  func assign(_ items: [Item]) -> [String] {
    // Reserve every surviving wrapper's ID before matching rebuilt wrappers.
    // Distinct rows can share a vendor handle, e.g. a JPEG and RAW pair.
    let objects = Set(items.map(\.object))
    var retained: [ObjectIdentifier: String] = [:]
    var reusable: [FileKey: [String]] = [:]
    for photo in previous.reversed() {
      if objects.contains(photo.object) {
        retained[photo.object] = photo.id
      } else if let key = photo.key {
        reusable[key, default: []].append(photo.id)
      }
    }
    previous.removeAll(keepingCapacity: true)
    return items.map { item in
      let key = FileKey(item)
      let id: String
      if let existing = retained[item.object] {
        id = existing
      } else if let key, let existing = reusable[key]?.popLast() {
        id = existing
      } else {
        id = UUID().uuidString
      }
      previous.append((item.object, key, id))
      return id
    }
  }
}
