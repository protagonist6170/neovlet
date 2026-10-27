import Foundation
import Testing

@testable import Neovlet

/// A manually advanced clock; cancellation removes a pending sleep even across actor hops.
@MainActor final class ManualSessionClock: SessionClock {
  private struct Waiter {
    let deadline: TimeInterval
    let continuation: CheckedContinuation<Void, any Error>
  }
  private(set) var now: TimeInterval = 0
  private var waiters: [UUID: Waiter] = [:]
  var waitingCount: Int { waiters.count }

  func sleep(for duration: TimeInterval) async throws {
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
        } else {
          waiters[id] = Waiter(deadline: now + duration, continuation: continuation)
        }
      }
    } onCancel: {
      Task { @MainActor in self.cancel(id) }
    }
  }

  func advance(by duration: TimeInterval) {
    precondition(duration >= 0)
    now += duration
    for (id, waiter) in waiters where waiter.deadline <= now {
      waiters.removeValue(forKey: id)
      waiter.continuation.resume()
    }
  }

  private func cancel(_ id: UUID) {
    waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
  }
}

@Suite @MainActor struct OperationBudgetTests {
  @Test func remainingTimeAndExactDeadline() throws {
    let clock = ManualSessionClock()
    let budget = OperationBudget(duration: 5, clock: clock)
    #expect(try budget.remaining(limit: 2) == 2)
    clock.advance(by: 4)
    #expect(try budget.remaining(limit: 2) == 1)
    #expect(!budget.expired)
    clock.advance(by: 1)
    #expect(budget.expired)
    #expect(throws: AppFailure.self) { _ = try budget.remaining(limit: 2) }
  }

  @Test func failedAndSuccessfulConsentDoNotSpendBudget() async throws {
    let clock = ManualSessionClock()
    let budget = OperationBudget(duration: 5, clock: clock)
    clock.advance(by: 1)
    await budget.excludingTime { clock.advance(by: 20) }
    #expect(try budget.remaining(limit: 10) == 4)
    await #expect(throws: AppFailure.self) {
      try await budget.excludingTime {
        clock.advance(by: 30)
        throw AppFailure.timedOut
      }
    }
    #expect(try budget.remaining(limit: 10) == 4)
  }

  @Test func cancelledClockWaitIsRemoved() async throws {
    let clock = ManualSessionClock()
    let waiting = Task { try await clock.sleep(for: 5) }
    try await eventually { clock.waitingCount == 1 }
    waiting.cancel()
    await #expect(throws: CancellationError.self) { try await waiting.value }
    #expect(clock.waitingCount == 0)
  }
}
