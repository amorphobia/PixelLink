import Foundation

@main
enum CameraCatalogIDChecks {
  static func main() {
    let wrappers = (0..<20).map { _ in NSObject() }
    func file(_ index: Int, _ handle: UInt32, _ name: String, _ parent: UInt32 = 8) -> CameraCatalogIDs.Item {
      .init(object: ObjectIdentifier(wrappers[index]), handle: handle, parentHandle: parent, name: name)
    }
    let catalog = CameraCatalogIDs()
    let first = catalog.assign([
      file(0, 10, "IMG_0001.JPG"), file(1, 10, "IMG_0001.CR2"),
      file(2, 11, "duplicate.JPG"), file(3, 11, "duplicate.JPG"),
      file(4, 0, "zero.JPG"), file(5, .max, "wildcard.JPG"), file(6, 12, "IMG_0002.JPG", 9)
    ])
    precondition(Set(first).count == 7)

    // Rebuilt wrappers come first. Original wrappers must still retain their
    // own IDs even when other records share the same handle, folder and name.
    let second = catalog.assign([
      file(7, 10, "IMG_0001.CR2"), file(8, 10, "IMG_0001.JPG"),
      file(9, 11, "duplicate.JPG"), file(2, 11, "duplicate.JPG"),
      file(4, 0, "zero.JPG"), file(10, .max, "wildcard.JPG"),
      file(11, 12, "IMG_0002.JPG", 10), file(12, 12, "IMG_0002.JPG", 9)
    ])
    precondition(Set(second).count == second.count)
    precondition(second[0] == first[1] && second[1] == first[0])
    precondition(second[2] == first[3] && second[3] == first[2])
    precondition(second[4] == first[4] && !first.contains(second[5]))
    precondition(!first.contains(second[6]) && second[7] == first[6])

    let third = catalog.assign([file(13, 0, "zero.JPG"), file(10, .max, "wildcard.JPG")])
    precondition(!second.contains(third[0]) && third[1] == second[5])
    precondition(catalog.assign([]).isEmpty)
    let reappeared = catalog.assign([file(8, 10, "IMG_0001.JPG")])
    precondition(!second.contains(reappeared[0]))
    print("USB catalog IDs passed replacement, collision and invalid handle fixtures")
  }
}
