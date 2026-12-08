import Foundation

/// Session uses the same monotonic time source for budgets and polling.
@MainActor protocol SessionClock {
  var now: TimeInterval { get }
  func sleep(for duration: TimeInterval) async throws
}

@MainActor struct SystemSessionClock: SessionClock {
  var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  func sleep(for duration: TimeInterval) async throws {
    try await Task.sleep(for: .seconds(duration))
  }
}

/// Tracks one operation's deadline, excluding time spent waiting for human consent.
@MainActor final class OperationBudget {
  private let clock: any SessionClock
  private(set) var deadline: TimeInterval

  init(duration: TimeInterval, clock: any SessionClock) {
    self.clock = clock
    deadline = clock.now + duration
  }

  var expired: Bool { clock.now >= deadline }

  func remaining(limit: TimeInterval) throws -> TimeInterval {
    let value = deadline - clock.now
    guard value > 0 else { throw AppFailure.timedOut }
    return min(value, limit)
  }

  func excludingTime<T>(_ operation: () async throws -> T) async rethrows -> T {
    let started = clock.now
    defer { deadline += clock.now - started }
    return try await operation()
  }
}
