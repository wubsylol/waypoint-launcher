import Foundation
import Testing
@testable import WaypointCore

@Test func cascFetchesAheadWhileWritingAndStopsAtTheBufferLimit() async throws {
    let thirdFetch = DispatchSemaphore(value: 0)
    let fourthFetch = DispatchSemaphore(value: 0)
    var written: [Int] = []

    try await CASCInstaller.downloadAndWrite([1, 2, 3, 4], concurrency: 1) { batch in
        if batch == 3 { thirdFetch.signal() }
        if batch == 4 { fourthFetch.signal() }
        return batch
    } write: { batch in
        if batch == 1 {
            #expect(thirdFetch.wait(timeout: .now() + .seconds(2)) == .success)
            #expect(fourthFetch.wait(timeout: .now() + .milliseconds(50)) == .timedOut)
        }
        written.append(batch)
    }

    #expect(written == [1, 2, 3, 4])
}

@Test func cascWriteFailureCancelsItsFetches() async throws {
    enum Failure: Error { case disk }
    let secondFetch = DispatchSemaphore(value: 0)
    let cancelled = AsyncStream<Void>.makeStream()

    await #expect(throws: Failure.disk) {
        try await CASCInstaller.downloadAndWrite([1, 2], concurrency: 1) { batch in
            if batch == 2 {
                secondFetch.signal()
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    cancelled.continuation.yield(())
                    throw error
                }
            }
            return batch
        } write: { _ in
            #expect(secondFetch.wait(timeout: .now() + .seconds(2)) == .success)
            throw Failure.disk
        }
    }

    cancelled.continuation.finish()
    var events = cancelled.stream.makeAsyncIterator()
    #expect(await events.next() != nil)
}
