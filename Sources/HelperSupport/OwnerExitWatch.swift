// SPDX-License-Identifier: Apache-2.0
import Darwin

/// `NOTE_EXIT` watches on a kqueue the caller owns and reads. A watch is registered only while its process is alive, so a
/// pid used again later never matches an old one.
package final class OwnerExitWatch {
    package enum Watch: Equatable, Sendable {
        case watching
        case gone
        case failed(String)
    }

    private let queue: Int32
    private var watched: Set<pid_t> = []

    package init(queue: Int32) {
        self.queue = queue
    }

    /// Asking again for a watched pid changes nothing. Nothing is watched after `gone` or `failed`.
    package func watch(_ pid: pid_t) -> Watch {
        guard !watched.contains(pid) else { return .watching }
        var change = kevent(
            ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT), data: 0, udata: nil
        )
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else {
            return errno == ESRCH ? .gone : .failed(String(cString: strerror(errno)))
        }
        watched.insert(pid)
        return .watching
    }

    /// Ends every other watch. Returns what the kernel refused, one line each; those pids are no longer watched either.
    package func keep(only owners: Set<pid_t>) -> [String] {
        var refusals: [String] = []
        for pid in watched.subtracting(owners) {
            watched.remove(pid)
            var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_DELETE), fflags: 0, data: 0, udata: nil)
            if kevent(queue, &change, 1, nil, 0, nil) != 0, errno != ESRCH, errno != ENOENT {
                refusals.append("pid=\(pid): \(String(cString: strerror(errno)))")
            }
        }
        return refusals
    }

    /// Takes an exit read off the queue. False for a pid no longer watched, whose event was already on its way.
    package func took(exitOf pid: pid_t) -> Bool {
        watched.remove(pid) != nil
    }
}
