import Foundation
import XCTest
@testable import ActivityAvatarFiles

final class ActivityAvatarFileTests: XCTestCase {
    private let manager = FileManager.default
    private let bytes = Data("avatar".utf8)

    func testReadsOnlyOneBoundedRegularFileInTheListedCacheDirectory() throws {
        try withCache { cache in
            let entry = cache.directory.appendingPathComponent(ActivityAvatarFile.markerName)
            try bytes.write(to: entry, options: .atomic)
            XCTAssertEqual(cache.read(entry.lastPathComponent, limit: bytes.count), bytes)
            XCTAssertNil(cache.read(entry.lastPathComponent, limit: bytes.count - 1))
            XCTAssertNil(cache.read("../active.json", limit: 256))
            let alias = cache.directory.appendingPathComponent(avatarName())
            try manager.createSymbolicLink(at: alias, withDestinationURL: entry)
            XCTAssertNil(cache.read(alias.lastPathComponent, limit: 256))
            let extra = cache.container.appendingPathComponent("linked-marker")
            try manager.linkItem(at: entry, to: extra)
            XCTAssertNil(cache.read(entry.lastPathComponent, limit: 256))
            try manager.removeItem(at: extra)
            XCTAssertEqual(cache.read(entry.lastPathComponent, limit: 256), bytes)
            try Data().write(to: entry)
            XCTAssertNil(cache.read(entry.lastPathComponent, limit: 256))
        }
    }

    func testRemovalTrimAndDeactivationLeaveOtherNamesLinksAndSubtreesInPlace() throws {
        try withCache { cache in
            let marker = cache.directory.appendingPathComponent(ActivityAvatarFile.markerName)
            let individual = cache.directory.appendingPathComponent(avatarName())
            let oldest = cache.directory.appendingPathComponent(avatarName())
            let latest = cache.directory.appendingPathComponent(avatarName())
            let hardlink = cache.directory.appendingPathComponent(avatarName())
            let symlink = cache.directory.appendingPathComponent(avatarName())
            let unexpected = cache.directory.appendingPathComponent("backup.png")
            let subtree = cache.directory.appendingPathComponent(avatarName(), isDirectory: true)
            let nested = subtree.appendingPathComponent(ActivityAvatarFile.markerName)
            let external = cache.container.appendingPathComponent("outside-cache")
            try manager.createDirectory(at: subtree, withIntermediateDirectories: false)
            for url in [marker, individual, oldest, latest, unexpected, nested, external] { try bytes.write(to: url) }
            try manager.linkItem(at: external, to: hardlink)
            try manager.createSymbolicLink(at: symlink, withDestinationURL: external)
            try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: oldest.path)

            for url in [individual, symlink, hardlink, subtree, unexpected, marker] {
                cache.removeAvatar(url.lastPathComponent)
            }
            XCTAssertFalse(manager.fileExists(atPath: individual.path))
            cache.trim(keeping: 1)
            XCTAssertFalse(manager.fileExists(atPath: oldest.path))
            XCTAssertTrue(manager.fileExists(atPath: latest.path))
            XCTAssertEqual(cache.read(ActivityAvatarFile.markerName, limit: 256), bytes)
            XCTAssertTrue(cache.deactivate())
            XCTAssertNil(cache.read(ActivityAvatarFile.markerName, limit: 256))
            XCTAssertFalse(manager.fileExists(atPath: latest.path))
            for url in [hardlink, symlink, unexpected, nested, external] {
                XCTAssertEqual(try Data(contentsOf: url), bytes)
            }
            XCTAssertTrue(cache.prepareDirectory())
        }
    }

    func testCacheAndContainerSymlinksCannotRedirectCleanup() throws {
        try withCache { cache in
            let detached = cache.container.appendingPathComponent("foreign", isDirectory: true)
            try manager.moveItem(at: cache.directory, to: detached)
            let marker = detached.appendingPathComponent(ActivityAvatarFile.markerName)
            let avatar = detached.appendingPathComponent(avatarName())
            try bytes.write(to: marker)
            try bytes.write(to: avatar)
            try manager.createSymbolicLink(at: cache.directory, withDestinationURL: detached)
            XCTAssertFalse(cache.prepareDirectory())
            XCTAssertFalse(cache.deactivate())
            cache.trim(keeping: 0)
            cache.removeAvatar(avatar.lastPathComponent)
            XCTAssertNil(cache.read(marker.lastPathComponent, limit: 256))
            XCTAssertEqual(try Data(contentsOf: marker), bytes)
            XCTAssertEqual(try Data(contentsOf: avatar), bytes)

            let nestedContainer = cache.container.appendingPathComponent("nested-container", isDirectory: true)
            try manager.createDirectory(at: nestedContainer, withIntermediateDirectories: false)
            let nestedCache = ActivityAvatarFile(container: nestedContainer)
            try manager.moveItem(at: detached, to: nestedCache.directory)
            let containerAlias = cache.container.appendingPathComponent("container-link", isDirectory: true)
            try manager.createSymbolicLink(at: containerAlias, withDestinationURL: nestedContainer)
            let aliasCache = ActivityAvatarFile(container: containerAlias)
            XCTAssertFalse(aliasCache.prepareDirectory())
            XCTAssertFalse(aliasCache.deactivate())
            aliasCache.removeAvatar(avatar.lastPathComponent)
            XCTAssertEqual(nestedCache.read(ActivityAvatarFile.markerName, limit: 256), bytes)
            XCTAssertEqual(nestedCache.read(avatar.lastPathComponent, limit: 256), bytes)
        }
    }

    func testUnsafeMarkerIsUnreadableAndLeftInPlaceDuringDeactivation() throws {
        try withCache { cache in
            let outside = cache.container.appendingPathComponent("outside-marker")
            let marker = cache.directory.appendingPathComponent(ActivityAvatarFile.markerName)
            try bytes.write(to: outside)
            try manager.createSymbolicLink(at: marker, withDestinationURL: outside)
            XCTAssertFalse(cache.deactivate())
            XCTAssertNil(cache.read(ActivityAvatarFile.markerName, limit: 256))
            XCTAssertEqual(try Data(contentsOf: outside), bytes)
            XCTAssertNoThrow(try manager.destinationOfSymbolicLink(atPath: marker.path))
            try manager.removeItem(at: marker)

            try manager.linkItem(at: outside, to: marker)
            XCTAssertFalse(cache.deactivate())
            XCTAssertNil(cache.read(ActivityAvatarFile.markerName, limit: 256))
            XCTAssertEqual(try Data(contentsOf: marker), bytes)
        }
    }

    func testVerifiedWriteCreatesOnlyNewVerifiedEntries() throws {
        try withCache { cache in
            let marker = cache.directory.appendingPathComponent(ActivityAvatarFile.markerName)
            XCTAssertTrue(cache.writeVerified(bytes, to: ActivityAvatarFile.markerName))
            XCTAssertEqual(cache.read(ActivityAvatarFile.markerName, limit: 256), bytes)
            XCTAssertEqual(try Data(contentsOf: marker), bytes)
            // An existing entry is never replaced through a listed path.
            XCTAssertFalse(cache.writeVerified(Data("replaced".utf8), to: ActivityAvatarFile.markerName))
            XCTAssertEqual(cache.read(ActivityAvatarFile.markerName, limit: 256), bytes)

            let name = avatarName()
            XCTAssertTrue(cache.writeVerified(bytes, to: name))
            XCTAssertEqual(cache.read(name, limit: 256), bytes)
            XCTAssertFalse(cache.writeVerified(Data(), to: avatarName()))
            XCTAssertFalse(cache.writeVerified(bytes, to: "backup.png"))
            XCTAssertFalse(cache.writeVerified(bytes, to: "../active.json"))

            // A symlink already occupying the name is left untouched and the
            // write fails instead of following it outside the cache.
            let outside = cache.container.appendingPathComponent("outside-write")
            let linked = cache.directory.appendingPathComponent(avatarName())
            try manager.createSymbolicLink(at: linked, withDestinationURL: outside)
            XCTAssertFalse(cache.writeVerified(bytes, to: linked.lastPathComponent))
            XCTAssertFalse(manager.fileExists(atPath: outside.path))
            XCTAssertNoThrow(try manager.destinationOfSymbolicLink(atPath: linked.path))
        }
    }

    private func withCache(_ run: (ActivityAvatarFile) throws -> Void) throws {
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let cache = ActivityAvatarFile(container: root)
        XCTAssertTrue(cache.prepareDirectory())
        try run(cache)
    }

    private func avatarName() -> String {
        "\(UUID().uuidString)-\(UUID().uuidString)-\(String(repeating: "a", count: 64)).png"
    }
}
