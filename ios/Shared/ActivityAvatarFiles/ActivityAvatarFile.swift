import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Both the widget and the app use this reader for the pairing marker and stills.
/// Pin the cache directory and reject substitutions before reading any bytes.
enum ActivityAvatarFile {
    static func read(_ url: URL, limit: Int) -> Data? {
        guard url.isFileURL, (1...65_536).contains(limit) else { return nil }
        let parent = url.deletingLastPathComponent().path
        let name = url.lastPathComponent
        guard !name.isEmpty, !name.contains("/"), !name.utf8.contains(0), !parent.utf8.contains(0) else { return nil }
        let directory = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }

        var listed = stat()
        guard fstatat(directory, name, &listed, AT_SYMLINK_NOFOLLOW) == 0,
              listed.st_mode & S_IFMT == S_IFREG, listed.st_nlink == 1,
              listed.st_size > 0, listed.st_size <= limit else { return nil }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        func isCurrentFile() -> Bool {
            var opened = stat()
            var current = stat()
            var folder = stat()
            var currentFolder = stat()
            return fstat(fd, &opened) == 0 && fstat(directory, &folder) == 0
                && lstat(parent, &currentFolder) == 0
                && currentFolder.st_dev == folder.st_dev && currentFolder.st_ino == folder.st_ino
                && fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0
                && opened.st_mode & S_IFMT == S_IFREG && opened.st_nlink == 1
                && opened.st_dev == listed.st_dev && opened.st_ino == listed.st_ino
                && opened.st_dev == current.st_dev && opened.st_ino == current.st_ino
                && opened.st_size == listed.st_size && current.st_nlink == 1
        }

        guard isCurrentFile(), let data = try? handle.read(upToCount: limit + 1),
              data.count == listed.st_size, isCurrentFile() else { return nil }
        return data
    }
}
