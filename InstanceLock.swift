import Darwin
import Foundation

// Acquire before starting AppKit, including when both launches happen at once.
// Keep the same inode across launches. The kernel releases the lock on exit,
// even after a crash. A leftover empty file is not a held lock.
func claimInstance(in directory: URL) throws -> Bool {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let path = directory.appendingPathComponent("instance.lock").path
    let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let code = errno
        if code == EINTR { continue }
        close(fd)
        if code == EWOULDBLOCK { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    // Intentionally leave this descriptor open for the process lifetime.
    return true
}
