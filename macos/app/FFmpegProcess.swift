// SPDX-License-Identifier: BSD-3-Clause
import Foundation

/// An ffmpeg child process reading raw video on its stdin and raw audio on
/// fd 3. The write ends of both pipes go to the capture engine.
final class FFmpegProcess {
    let pid: pid_t
    /// Write ends, handed to gvs_record_start (which then owns them).
    let videoFD: Int32
    let audioFD: Int32

    private let lock = NSLock()
    private var stderrText = Data()
    private var exitStatus: Int32?
    private let stderrHandle: FileHandle

    static let searchPaths = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg",
                              "/opt/local/bin/ffmpeg", "/usr/bin/ffmpeg"]

    static func locate() -> String? {
        searchPaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct SpawnError: LocalizedError {
        let errorDescription: String?
    }

    init(path: String, arguments: [String]) throws {
        var vp: [Int32] = [-1, -1], ap: [Int32] = [-1, -1], ep: [Int32] = [-1, -1]
        guard pipe(&vp) == 0, pipe(&ap) == 0, pipe(&ep) == 0 else {
            throw SpawnError(errorDescription: "Could not create pipes: \(String(cString: strerror(errno)))")
        }
        // Keep the child's ends clear of 0...3 so the dup2s below never
        // overwrite one another.
        func high(_ fd: Int32) -> Int32 {
            let n = fcntl(fd, F_DUPFD_CLOEXEC, 10)
            close(fd)
            return n
        }
        let childVideo = high(vp[0]), childAudio = high(ap[0]), childErr = high(ep[1])
        for fd in [vp[1], ap[1], ep[0]] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        // A write to a pipe whose reader died fails with EPIPE instead of
        // killing the app.
        _ = fcntl(vp[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(ap[1], F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, childVideo, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, childErr, 2)
        posix_spawn_file_actions_adddup2(&actions, childAudio, 3)

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // only the descriptors set up above are inherited; SIGPIPE back to default
        var sigs: sigset_t = 1 << (UInt32(SIGPIPE) - 1)
        posix_spawnattr_setsigdefault(&attr, &sigs)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))

        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }

        var child: pid_t = 0
        let rc = posix_spawn(&child, path, &actions, &attr, argv, environ)
        close(childVideo)
        close(childAudio)
        close(childErr)
        if rc != 0 {
            close(vp[1]); close(ap[1]); close(ep[0])
            throw SpawnError(errorDescription: "Could not start ffmpeg: \(String(cString: strerror(rc)))")
        }
        pid = child
        videoFD = vp[1]
        audioFD = ap[1]

        stderrHandle = FileHandle(fileDescriptor: ep[0], closeOnDealloc: true)
        stderrHandle.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self = self else { return }
            if d.isEmpty {
                h.readabilityHandler = nil
                return
            }
            self.lock.lock()
            self.stderrText.append(d)
            if self.stderrText.count > 16384 {
                self.stderrText.removeFirst(self.stderrText.count - 8192)
            }
            self.lock.unlock()
        }
    }

    /// The last few lines ffmpeg printed (errors only: it runs with -loglevel error).
    var errorOutput: String {
        lock.lock(); defer { lock.unlock() }
        let s = String(decoding: stderrText, as: UTF8.self)
        return s.split(separator: "\n").suffix(6).joined(separator: "\n")
    }

    var hasExited: Bool {
        lock.lock(); defer { lock.unlock() }
        if exitStatus != nil { return true }
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid {
            exitStatus = status
            return true
        }
        return false
    }

    /// Blocks until ffmpeg exits. Returns its exit code (128+signal if killed).
    func waitForExit() -> Int32 {
        lock.lock()
        if let s = exitStatus { lock.unlock(); return Self.code(s) }
        lock.unlock()
        var status: Int32 = 0
        var r: pid_t
        repeat { r = waitpid(pid, &status, 0) } while r < 0 && errno == EINTR
        lock.lock(); defer { lock.unlock() }
        // r < 0 (ECHILD): hasExited reaped it in the meantime
        if exitStatus == nil { exitStatus = r == pid ? status : 0 }
        return Self.code(exitStatus!)
    }

    func signal(_ sig: Int32) {
        lock.lock(); defer { lock.unlock() }
        if exitStatus == nil { kill(pid, sig) }
    }

    private static func code(_ status: Int32) -> Int32 {
        let sig = status & 0x7f
        return sig == 0 ? (status >> 8) & 0xff : 128 + sig
    }
}
