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

    func testSubstitutionBeforeProtectionLeavesBothTheTargetAndTheUnlinkedAvatarUntouched() throws {
        try withCache { cache in
            let name = avatarName()
            let original = cache.directory.appendingPathComponent(name)
            let moved = cache.container.appendingPathComponent("moved")
            let target = cache.container.appendingPathComponent("outside")
            let sentinel = Data("private fixture".utf8)
            try sentinel.write(to: target)
            let previous = try manager.attributesOfItem(atPath: target.path)
            let saved = cache.writeVerified(Data("avatar".utf8), to: name) {
                do {
                    try manager.moveItem(at: original, to: moved)
                    try manager.createSymbolicLink(at: original, withDestinationURL: target)
                } catch { XCTFail("Could not substitute the cache entry: \(error)") }
            }
            XCTAssertFalse(saved)
            XCTAssertTrue(try Data(contentsOf: moved).isEmpty)
            XCTAssertEqual(try Data(contentsOf: target), sentinel)
            XCTAssertNoThrow(try manager.destinationOfSymbolicLink(atPath: original.path))
            let after = try manager.attributesOfItem(atPath: target.path)
            XCTAssertEqual(previous[.posixPermissions] as? NSNumber, after[.posixPermissions] as? NSNumber)
            #if os(iOS) && !targetEnvironment(simulator)
            XCTAssertEqual(previous[.protectionKey] as? FileProtectionType, after[.protectionKey] as? FileProtectionType)
            #endif
        }
    }

    func testVerifiedWriteCreatesOnlyNewVerifiedEntries() throws {
        try withCache { cache in
            let marker = cache.directory.appendingPathComponent(ActivityAvatarFile.markerName)
            XCTAssertTrue(cache.writeVerified(bytes, to: ActivityAvatarFile.markerName))
            #if os(iOS) && !targetEnvironment(simulator)
            let markerPath = cache.directory.appendingPathComponent(ActivityAvatarFile.markerName).path
            let attributes = try manager.attributesOfItem(atPath: markerPath)
            XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
            #endif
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

    #if canImport(CryptoKit)
    func testPushedApprovalCacheCannotReadAnotherCardAndExpires() throws {
        try withCache { selected in
            let pending = PushedActivityAvatarFile(container: selected.container)
            let now = Date(timeIntervalSinceReferenceDate: 700_000_000)
            func key(pairing: String? = "mac-device", bot: String = "bot", thread: String = "thread",
                     request: String? = "request", message: String? = "message", permission: Bool = true,
                     since: Date? = nil) -> PushedActivityAvatarKey? {
                PushedActivityAvatarKey(pairingID: pairing, botID: bot, threadID: thread, requestID: request,
                                       messageID: message, isPermission: permission, since: since ?? now)
            }
            let original = try XCTUnwrap(key())
            let reference = try XCTUnwrap(pending.store(bytes, for: original, savedPairingID: "saved-mac", now: now))
            XCTAssertEqual(pending.read(reference, for: original, limit: 64, now: now), bytes)
            for other in [key(pairing: "linux-device"), key(bot: "other"), key(thread: "other"),
                          key(request: "other"), key(message: "other"), key(permission: false),
                          key(since: now.addingTimeInterval(1))] {
                XCTAssertNil(pending.read(reference, for: try XCTUnwrap(other), limit: 64, now: now))
            }
            XCTAssertNil(key(pairing: "local:saved-mac"))
            XCTAssertNil(key(request: nil))
            XCTAssertNil(key(message: nil))
            XCTAssertNil(pending.read(reference, for: original, limit: 64, now: now.addingTimeInterval(-6)))
            let expiry = now.addingTimeInterval(PushedActivityAvatarKey.lifetime)
            XCTAssertNil(pending.read(reference, for: original, limit: 64, now: expiry))
            XCTAssertNil(pending.store(bytes, for: original, savedPairingID: "saved-mac", now: expiry))
        }
    }

    func testRevokingOrReplacingMacArtworkLeavesTheSelectedCacheIntact() throws {
        try withCache { selected in
            let selectedImage = avatarName()
            XCTAssertTrue(selected.writeVerified(bytes, to: ActivityAvatarFile.markerName))
            XCTAssertTrue(selected.writeVerified(bytes, to: selectedImage))
            let pending = PushedActivityAvatarFile(container: selected.container)
            let now = Date()
            let key = try XCTUnwrap(PushedActivityAvatarKey(pairingID: "device", botID: "bot", threadID: "thread",
                                                          requestID: "request", messageID: "message", isPermission: true, since: now))
            let first = try XCTUnwrap(pending.store(bytes, for: key, savedPairingID: "original-mac", now: now))
            pending.keepOnly(savedPairingID: "original-mac")
            XCTAssertEqual(pending.read(first, for: key, limit: 64, now: now), bytes)
            pending.keepOnly(savedPairingID: "new-mac")
            XCTAssertNil(pending.read(first, for: key, limit: 64, now: now))
            let second = try XCTUnwrap(pending.store(bytes, for: key, savedPairingID: "new-mac", now: now))
            XCTAssertNotEqual(first.generation, second.generation)
            XCTAssertNil(pending.read(first, for: key, limit: 64, now: now))
            pending.revoke()
            XCTAssertNil(pending.read(second, for: key, limit: 64, now: now))
            XCTAssertEqual(selected.read(ActivityAvatarFile.markerName, limit: 256), bytes)
            XCTAssertEqual(selected.read(selectedImage, limit: 64), bytes)
        }
    }
    #endif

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
