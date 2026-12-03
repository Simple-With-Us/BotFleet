// Off-main-thread image decoding.
//
// UIImage(data:) performs PNG/JPEG decompression synchronously. Calling it
// on the main actor blocks the run loop and triggers ANR when multiple large
// images arrive at the same time. This helper wraps the decode in a detached
// task so it always runs on a cooperative background thread.
import UIKit

/// Decodes `data` into a `UIImage` on a background thread.
/// Safe to call from any actor — the decode never touches the main thread.
func decodeImage(_ data: Data) async -> UIImage? {
    await Task.detached(priority: .userInitiated) {
        UIImage(data: data)
    }.value
}
