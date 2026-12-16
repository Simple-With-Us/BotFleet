import XCTest
@testable import CompanionCore

final class AvatarManifestTests: XCTestCase {
    func testExtractManifestFromWorkingDemo() throws {
        let url = Bundle.module.url(
            forResource: "tvface-working-demo",
            withExtension: "webp",
            subdirectory: nil
        ) ?? Bundle.module.url(forResource: "tvface-working-demo", withExtension: "webp")
        // Fixtures are flat under Fixtures/ when copied via Package resources.
        let fixtureURL: URL = {
            if let url { return url }
            let path = URL(fileURLWithPath: #file)
                .deletingLastPathComponent()
                .appendingPathComponent("Fixtures/tvface-working-demo.webp")
            return path
        }()
        let data = try Data(contentsOf: fixtureURL)
        let manifest = try XCTUnwrap(AvatarWebP.extractManifest(from: data))
        XCTAssertEqual(manifest.formatVersion, 1)
        XCTAssertGreaterThan(manifest.frame.count, 0)
        XCTAssertNotNil(manifest.states["*"] ?? manifest.states["working"])
    }

    func testPlanStepsEnterHold() throws {
        let manifest = AvatarManifest(
            formatVersion: 1,
            name: "test",
            frame: AvatarFrameInfo(width: 256, height: 256, count: 40, delayMs: 83),
            restingFrame: 0,
            states: [
                "*": AvatarState(hold: AvatarRange(from: 0, to: 9)),
                "working": AvatarState(
                    enter: AvatarRange(from: 10, to: 14),
                    hold: AvatarRange(from: 15, to: 29),
                    return: AvatarRange(from: 30, to: 39)
                ),
            ]
        )
        let steps = AvatarManifestCodec.planSteps(
            manifest: manifest,
            fromState: "idle",
            toState: "working"
        )
        XCTAssertEqual(steps.map(\.reason), [.enter, .hold])
        XCTAssertEqual(steps[0].mode, .once)
        XCTAssertEqual(steps[1].mode, .loop)
    }

    func testPackRegistryThinkingDefault() {
        XCTAssertEqual(
            TVFaceOneFilePacks.packBasename(color: "orange", state: "thinking"),
            "tvface-thinking.webp"
        )
        XCTAssertEqual(
            TVFaceOneFilePacks.packBasename(color: "blue", state: "idle"),
            "tvface-blue.webp"
        )
        XCTAssertEqual(
            TVFaceOneFilePacks.packBasename(color: "blue", state: "thinking"),
            "tvface-blue.webp"
        )
        XCTAssertEqual(
            TVFaceOneFilePacks.packBasename(color: "blue", state: "tools"),
            "tvface-blue.webp"
        )
        XCTAssertNil(TVFaceOneFilePacks.packBasename(color: "blue", state: "fleet"))
    }

    func testRejectOversizedOrMissingAVAT() {
        let plain = Data([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50])
        XCTAssertNil(AvatarWebP.extractManifest(from: plain))
    }

    func testResolveHostCompanionAndGitHub() {
        XCTAssertEqual(
            {
                if case .githubRaw = TVFaceOneFilePacks.resolveHost(companionBase: nil) { return true }
                return false
            }(),
            true
        )
        let base = URL(string: "http://127.0.0.1:8799")!
        let host = TVFaceOneFilePacks.resolveHost(companionBase: base)
        if case .companion(let url) = host {
            XCTAssertEqual(url, base)
        } else {
            XCTFail("expected companion host")
        }
        let built = TVFaceOneFilePacks.companionBase(host: "127.0.0.1", port: 8799)
        XCTAssertEqual(built?.absoluteString, "http://127.0.0.1:8799")
    }

    func testCandidateURLsPreferStateAcrossHosts() {
        let companion = URL(string: "http://127.0.0.1:8799")!
        let hosts: [TVFaceOneFilePacks.AssetHost] = [
            .companion(base: companion),
            .githubRaw,
        ]
        let urls = TVFaceOneFilePacks.candidateURLs(color: "orange", state: "thinking", hosts: hosts)
        // First two should be thinking on companion then github (same basename path).
        XCTAssertGreaterThanOrEqual(urls.count, 2)
        XCTAssertTrue(urls[0].absoluteString.contains("tvface-thinking.webp"))
        XCTAssertTrue(urls[1].absoluteString.contains("tvface-thinking.webp"))
        // Idle/default only after state is exhausted across hosts.
        let firstIdleIdx = urls.firstIndex { $0.absoluteString.contains("tvface-default.webp") }
        XCTAssertNotNil(firstIdleIdx)
        XCTAssertGreaterThanOrEqual(firstIdleIdx!, 2)
    }

    func testMultiGifOnlyStatesHaveNoBasename() {
        for state in ["fleet", "routine", "screen", "git", "webhook"] {
            XCTAssertNil(
                TVFaceOneFilePacks.packBasename(color: "white", state: state),
                state
            )
            XCTAssertNil(
                TVFaceOneFilePacks.packBasename(color: "blue", state: state),
                state
            )
            let hosts: [TVFaceOneFilePacks.AssetHost] = [.githubRaw]
            let iosStyle = TVFaceOneFilePacks.candidateURLs(
                color: "white",
                state: state,
                hosts: hosts,
                includeIdleAndDefaultFallback: false
            )
            XCTAssertTrue(iosStyle.isEmpty, "iOS must not open a pack for \(state)")
            let macStyle = TVFaceOneFilePacks.candidateURLs(
                color: "white",
                state: state,
                hosts: hosts,
                includeIdleAndDefaultFallback: true
            )
            // The one-file chain stays on the idle shell. The situation still
            // is a separate URL the Mac view tries before this chain.
            XCTAssertFalse(macStyle.isEmpty, state)
            XCTAssertTrue(
                macStyle[0].absoluteString.contains("tvface-white.webp")
                    || macStyle[0].absoluteString.contains("tvface-default.webp"),
                "Mac one-file chain stays on the idle shell, got \(macStyle[0])"
            )
            let still = TVFaceOneFilePacks.situationStillURL(color: "white", state: state)
            XCTAssertEqual(
                still?.absoluteString,
                "https://fleetlink.online/TV-Face/botfleet-skins/white/stills/\(state).png",
                state
            )
        }
    }

    func testSituationStillUsesDefaultPackForOrange() {
        for state in ["git", "fleet", "webhook", "routine", "screen"] {
            XCTAssertEqual(
                TVFaceOneFilePacks.situationStillURL(color: "orange", state: state)?.absoluteString,
                "https://fleetlink.online/TV-Face/botfleet/stills/\(state).png",
                state
            )
            XCTAssertEqual(
                TVFaceOneFilePacks.situationStillURL(color: "default", state: state)?.absoluteString,
                "https://fleetlink.online/TV-Face/botfleet/stills/\(state).png",
                state
            )
        }
        XCTAssertEqual(
            TVFaceOneFilePacks.situationStillURL(color: "blue", state: "git")?.absoluteString,
            "https://fleetlink.online/TV-Face/botfleet-skins/blue/stills/git.png"
        )
        XCTAssertNil(TVFaceOneFilePacks.situationStillURL(color: "orange", state: "thinking"))
        XCTAssertNil(TVFaceOneFilePacks.situationStillURL(color: "blue", state: "working"))
        XCTAssertNil(TVFaceOneFilePacks.situationStillURL(color: "orange", state: "tools"))
        XCTAssertNil(TVFaceOneFilePacks.situationStillURL(color: "orange", state: "idle"))
    }

    func testIosStyleCandidatesSkipIdleWhenStateMissing() {
        let companion = URL(string: "http://127.0.0.1:8799")!
        let hosts: [TVFaceOneFilePacks.AssetHost] = [
            .companion(base: companion),
            .githubRaw,
        ]
        // Thinking has a pack: state across both hosts, no idle if flag false.
        let thinking = TVFaceOneFilePacks.candidateURLs(
            color: "orange",
            state: "thinking",
            hosts: hosts,
            includeIdleAndDefaultFallback: false
        )
        XCTAssertEqual(thinking.count, 2)
        XCTAssertTrue(thinking.allSatisfy { $0.absoluteString.contains("tvface-thinking.webp") })
    }

}
