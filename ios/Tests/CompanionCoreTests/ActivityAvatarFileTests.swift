import Foundation
import XCTest
@testable import ActivityAvatarFiles

final class ActivityAvatarFileTests: XCTestCase {
    func testReadsOnlyOneBoundedRegularFileInTheListedCacheDirectory() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = root.appendingPathComponent("avatars")
        try manager.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let entry = cache.appendingPathComponent("active.json")
        let bytes = Data("avatar".utf8)
        try bytes.write(to: entry, options: .atomic)
        XCTAssertEqual(ActivityAvatarFile.read(entry, limit: bytes.count), bytes)
        XCTAssertNil(ActivityAvatarFile.read(entry, limit: bytes.count - 1))
        XCTAssertNil(ActivityAvatarFile.read(cache, limit: 256))
        let alias = cache.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: entry)
        XCTAssertNil(ActivityAvatarFile.read(alias, limit: 256))
        let linkedDirectory = root.appendingPathComponent("linked")
        try manager.createSymbolicLink(at: linkedDirectory, withDestinationURL: cache)
        XCTAssertNil(ActivityAvatarFile.read(linkedDirectory.appendingPathComponent("active.json"), limit: 256))
        let extra = root.appendingPathComponent("other-owner")
        try manager.linkItem(at: entry, to: extra)
        XCTAssertNil(ActivityAvatarFile.read(entry, limit: 256))
        try manager.removeItem(at: extra)
        XCTAssertEqual(ActivityAvatarFile.read(entry, limit: 256), bytes)
        try Data().write(to: entry)
        XCTAssertNil(ActivityAvatarFile.read(entry, limit: 256))
    }
}
