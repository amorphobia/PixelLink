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
    checkTetheredCatalog()
    print("USB catalog IDs and combined ICC/Canon shot catalog checks passed")
  }

  static func checkTetheredCatalog() {
    let catalog = CanonCaptureCatalog()
    func shot(_ number: Int, ext: String = "JPG") -> CanonCaptureCatalog.File {
      .init(handle: UInt32(0x91900062 + number * 16), parent: 8,
            name: "IMG_\(number).\(ext)", format: ext == "CR2" ? "cr2" : "jpeg", byteLength: nil)
    }
    for number in 0..<12 { catalog.note(shot(number).handle) }
    precondition(catalog.merge([]).isEmpty)
    // Metadata for the first exposure arrives late, after a two-object burst.
    for i in Array(1..<12) + [0] { precondition(catalog.record(shot(i))) }
    precondition(!catalog.record(shot(2)))
    let eos = catalog.merge([])
    precondition(eos.compactMap { $0.capture?.name } == (0..<12).reversed().map { shot($0).name })
    precondition(Set(eos.map(\.id)).count == 12)

    let newest = shot(11)
    let icc = CanonCaptureCatalog.SystemFile(id: "icc-new", handle: newest.handle, parent: 8, name: newest.name)
    let other = CanonCaptureCatalog.SystemFile(id: "other-folder", handle: newest.handle, parent: 9, name: newest.name)
    let richer = catalog.merge([other, icc])
    precondition(richer.count == 13 && richer.first?.id == eos.first?.id && richer.first?.index == 1)
    precondition(richer.last?.id == other.id && richer.last?.capture == nil)
    precondition(catalog.record(shot(11, ext: "CR2")))
    precondition(catalog.merge([icc]).count == 13)
    catalog.remove(newest.handle)
    precondition(catalog.merge([]).count == 11 && !catalog.record(newest))

    let nextSession = CanonCaptureCatalog()
    precondition(nextSession.merge([]).isEmpty)
    precondition(!nextSession.record(newest))
    nextSession.note(icc.handle)
    precondition(nextSession.record(newest))
    let iccFirst = nextSession.merge([icc])
    precondition(iccFirst.count == 1 && iccFirst[0].id == icc.id)
    precondition(nextSession.merge([])[0].id == icc.id)
  }
}
