import Foundation

/// Session-local join between Canon's confirmed files and the system catalog.
/// Raw object notifications only establish ordering. A row needs a real filename.
final class CanonCaptureCatalog {
  struct File: Equatable {
    let handle: UInt32
    let parent: UInt32?
    let name: String
    let format: String
    let byteLength: Int64?
  }

  struct SystemFile {
    let id: String
    let handle: UInt32
    let parent: UInt32
    let name: String
  }

  struct Row {
    let id: String
    let index: Int?
    let capture: File?
    let sequence: Int
  }

  private struct Key: Hashable {
    let handle: UInt32
    let name: String
    init(_ handle: UInt32, _ name: String) {
      self.handle = handle
      self.name = name.lowercased()
    }
  }

  private final class Capture {
    var file: File
    var id: String?
    init(_ file: File) { self.file = file }
  }

  private final class Notification {
    let sequence: Int
    var files: [String: Capture] = [:]
    init(_ sequence: Int) { self.sequence = sequence }
  }

  private var notifications: [UInt32: Notification] = [:]
  private var sequence = 0
  private(set) var count = 0

  func note(_ handle: UInt32) {
    guard handle != 0, handle != .max, notifications[handle] == nil, notifications.count < 100_000 else { return }
    sequence += 1
    notifications[handle] = Notification(sequence)
  }

  func record(_ file: File) -> Bool {
    guard let notification = notifications[file.handle] else { return false }
    let name = file.name.lowercased()
    if let capture = notification.files[name] {
      guard capture.file != file else { return false }
      capture.file = file
    } else {
      guard count < 100_000 else { return false }
      notification.files[name] = Capture(file)
      count += 1
    }
    return true
  }

  func remove(_ handle: UInt32) {
    if let removed = notifications.removeValue(forKey: handle) { count -= removed.files.count }
  }

  /// A late ICC wrapper takes over previews and EXIF without changing a row's ID.
  /// Keep distinct sidecars and same-named photos in different folders.
  func merge(_ system: [SystemFile]) -> [Row] {
    var rows = system.enumerated().map { index, item in
      Row(id: item.id, index: index, capture: nil, sequence: 0)
    }
    guard count > 0 else { return rows }
    let candidates = Dictionary(grouping: system.indices) { Key(system[$0].handle, system[$0].name) }
    let systemIDs = Set(system.map(\.id))
    for (handle, notification) in notifications {
      for capture in notification.files.values {
        let file = capture.file
        let matches = (candidates[Key(handle, file.name)] ?? []).filter { i in
          let parent = system[i].parent
          return parent == 0 || parent == .max || file.parent == nil || file.parent == parent
        }
        // Multiple indistinguishable ICC rows already represent this file.
        guard matches.count <= 1 else { continue }
        let index = matches.first
        let systemID = index.map { system[$0].id }
        let id: String
        if let previous = capture.id, previous == systemID || !systemIDs.contains(previous) {
          id = previous
        } else {
          id = systemID ?? UUID().uuidString
          capture.id = id
        }
        let row = Row(id: id, index: index, capture: file, sequence: notification.sequence)
        if let index { rows[index] = row } else { rows.append(row) }
      }
    }
    return rows.sorted {
      if $0.sequence != $1.sequence { return $0.sequence > $1.sequence }
      if let a = $0.index, let b = $1.index { return a < b }
      if $0.index != nil || $1.index != nil { return $0.index != nil }
      return $0.id < $1.id
    }
  }
}
