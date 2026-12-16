#if DEBUG
// Deterministic simulator screenshot surface for TV-Face crop wiring.
// Launched with `-tvface-preview`; CI captures via scripts/ios-tvface-screenshot.sh.
//
// Two paths must appear:
//   1. multi-GIF stills (fleet/git — not in one-file expand plan)
//   2. one-file WebP pack (default/orange working — expanded pack on GitHub raw)
import SwiftUI
import CompanionCore

struct TVFacePreviewHarness: View {
    var body: some View {
        NavigationStack {
            List {
                Section("One-file pack · orange working") {
                    HStack(spacing: 16) {
                        // Hits TVFaceOneFilePacks → GitHub raw tvface-default.webp.
                        TVFaceAvatar(
                            color: "orange",
                            state: .working,
                            size: 72,
                            animated: true,
                            oneFileHost: .githubRaw
                        )
                        Text("working pack")
                    }
                }
                Section("One-file pack · blue speaking") {
                    HStack(spacing: 16) {
                        TVFaceAvatar(
                            color: "blue",
                            state: .speaking,
                            size: 72,
                            animated: false,
                            oneFileHost: .githubRaw
                        )
                        Text("speaking pack")
                    }
                }
                Section("Multi-GIF fallback · white fleet") {
                    HStack(spacing: 16) {
                        // fleet is multiGifOnly — proves GIF still path.
                        TVFaceAvatar(color: "white", state: .fleet, size: 72, animated: false)
                        Text("fleet still")
                    }
                }
                Section("Multi-GIF fallback · black git") {
                    HStack(spacing: 16) {
                        TVFaceAvatar(color: "black", state: .git, size: 72, animated: false)
                        Text("git still")
                    }
                }
            }
            .navigationTitle("TV-Face Preview")
        }
    }
}
#endif
