// Lane: surfaces
// SPDX-License-Identifier: GPL-3.0-or-later
//
// A wait with an end. `AVAudioSession.setActive` and the synthesizer are system calls that sometimes never come back,
// and cancelling a task does not interrupt them, so the caller stops waiting instead and the call finishes on its own.

import Foundation

/// The result of `operation`, or nil when it has not finished after `limit`. The operation is not cancelled.
func withDeadline<T: Sendable>(_ limit: Duration, _ operation: @escaping @Sendable () async -> T) async -> T? {
    let (first, continuation) = AsyncStream.makeStream(of: Optional<T>.self, bufferingPolicy: .bufferingOldest(1))
    Task {
        continuation.yield(await operation())
        continuation.finish()
    }
    let timer = Task {
        try? await Task.sleep(for: limit)
        continuation.yield(nil)
        continuation.finish()
    }
    defer { timer.cancel() }
    for await result in first { return result }
    return nil
}
