import Foundation

/// Owns registration evidence and durable commit decisions, without scheduling session work.
@MainActor final class SessionRegistration {
  private enum RegistrationBaseline {
    case loaded(Registration)
    case committed(Registration)
    var record: Registration {
      switch self {
      case .loaded(let record), .committed(let record): record
      }
    }
  }
  private struct RegistrationEvidence {
    var baseline: RegistrationBaseline?
    var candidate: Registration?
    var records: [Registration] { [baseline?.record, candidate].compactMap { $0 } }
  }
  private enum RegistrationStep {
    case preparing, starting, terminalCreated, editorIdentified, associationVerified
  }
  private enum RegistrationIssue {
    case unreadable(String)
    case saveUnconfirmed(RegistrationStep, String)
    case removalUnconfirmed(String)
    case conflict(RegistrationConflict)
    case verification(String)
  }
  private enum RegistrationState {
    case unloaded, empty
    case tracked(RegistrationBaseline)
    case needsVerification(RegistrationEvidence, issue: RegistrationIssue)
  }
  struct RegistrationKey: Equatable {
    let id: UUID
    let endpoint: URL
    let dependencies: Dependencies
    init(_ record: Registration) {
      id = record.id
      endpoint = record.endpoint
      dependencies = record.dependencies
    }
  }
  struct RegistrationTarget {
    let record: Registration
    fileprivate init(record: Registration) { self.record = record }
  }
  enum RegistrationAdvance {
    case starting(ghostty: ProcessIdentity)
    case terminalCreated(OwnedTerminal)
    case editorIdentified(ProcessIdentity)
    case associationVerified(OwnedTerminal)
  }
  enum RegistrationRemoval { case finishedSession, userConfirmed }
  /// Must escape readiness polling before it can retry or clean up a partially saved record.
  struct RegistrationCommitFailure: Error, LocalizedError {
    let underlying: any Error
    var errorDescription: String? { underlying.localizedDescription }
  }

  private let store: any SessionStoring
  private let process: (Int32) throws -> ProcessIdentity?

  init(store: any SessionStoring, process: @escaping (Int32) throws -> ProcessIdentity?) {
    self.store = store
    self.process = process
  }

  private var registrationState: RegistrationState = .unloaded
  private var evidence: RegistrationEvidence {
    switch registrationState {
    case .unloaded, .empty: RegistrationEvidence()
    case .tracked(let baseline): RegistrationEvidence(baseline: baseline)
    case .needsVerification(let evidence, _): evidence
    }
  }
  private var registrationClues: [Registration] {
    var records = evidence.records
    if case .needsVerification(_, .conflict(let conflict)) = registrationState {
      records += conflict.records
    }
    return records.reduce(into: []) { unique, record in
      if !unique.contains(record) { unique.append(record) }
    }
  }
  /// Only the baseline is published. A candidate is never a runnable session.
  var registration: Registration? { evidence.baseline?.record }
  var requiresVerification: Bool {
    if case .needsVerification = registrationState { true } else { false }
  }
  var canObserveExit: Bool {
    switch registrationState {
    case .tracked: true
    case .needsVerification(let evidence, .verification): evidence.candidate == nil
    default: false
    }
  }
  var registrationIsEmpty: Bool {
    if case .empty = registrationState { true } else { false }
  }
  var publishedTarget: RegistrationTarget? {
    registration.map { RegistrationTarget(record: $0) }
  }

  /// Reconciliation never treats an unreadable record as confirmed absence.
  func reconciliationTarget() throws -> RegistrationTarget? {
    let disk = try readRegistration()
    guard let target = try verificationTarget(reading: disk) else {
      if requiresVerification {
        throw AppFailure.message("缺少可核验的会话身份，请检查旧会话后使用恢复。")
      }
      registrationState = .empty
      return nil
    }
    return target
  }

  func removalTarget(_ mode: RegistrationRemoval) throws -> RegistrationTarget? {
    let disk: Registration?
    switch mode {
    case .finishedSession: disk = try readRegistration()
    case .userConfirmed: disk = try? store.load()
    }
    return try verificationTarget(reading: disk)
  }

  func loadInitialRegistration() throws {
    do {
      if let record = try store.load() {
        registrationState = .tracked(.loaded(record))
      } else {
        registrationState = .empty
      }
    } catch {
      registrationState = .needsVerification(
        evidence, issue: .unreadable(error.localizedDescription))
      throw error
    }
  }

  private func readRegistration() throws -> Registration? {
    do { return try store.load() } catch {
      // Preserve stronger unresolved commit/removal/conflict causes alongside the same evidence.
      switch registrationState {
      case .needsVerification(_, .saveUnconfirmed),
        .needsVerification(_, .removalUnconfirmed), .needsVerification(_, .conflict):
        break
      default:
        registrationState = .needsVerification(
          evidence, issue: .unreadable(error.localizedDescription))
      }
      throw error
    }
  }

  func markVerification(_ error: any Error) {
    // A later platform failure must not erase an unconfirmed commit or its candidate.
    guard !requiresVerification else { return }
    registrationState = .needsVerification(
      evidence, issue: .verification(error.localizedDescription))
  }

  /// Compares clues without publishing a merged session or treating readback as a commit.
  private func verificationTarget(reading disk: Registration?) throws -> RegistrationTarget? {
    var clues = registrationClues
    if let disk, !clues.contains(disk) { clues.append(disk) }
    // Conflict-only identities can outlive disk. They remain verification clues, never a
    // published baseline, and must agree with every other retained record below.
    guard var target = evidence.candidate ?? evidence.baseline?.record ?? disk ?? clues.first else {
      return nil
    }
    for clue in clues {
      guard RegistrationKey(clue) == RegistrationKey(target),
        clue.ghostty == nil || target.ghostty == nil || clue.ghostty == target.ghostty,
        clue.editor == nil || target.editor == nil || clue.editor == target.editor,
        clue.terminalID == nil || target.terminalID == nil || clue.terminalID == target.terminalID
      else {
        let conflict = RegistrationConflict(records: clues)
        registrationState = .needsVerification(evidence, issue: .conflict(conflict))
        throw conflict
      }
      target.ghostty = target.ghostty ?? clue.ghostty
      target.editor = target.editor ?? clue.editor
      target.terminalID = target.terminalID ?? clue.terminalID
    }
    // A preparing baseline cannot erase evidence that creation might have started.
    // The target still needs platform verification; this is not a phase-based publication.
    if target.phase == .preparing, clues.contains(where: { $0.phase != .preparing }) {
      target.phase = .starting
    }
    // Retain compatible identity clues for protection if the next platform query fails.
    // This candidate is only a verification target; no effects are authorized by it.
    if evidence.records.isEmpty, let disk {
      registrationState = .tracked(.loaded(disk))
    }
    if target != registration {
      var retained = evidence
      retained.candidate = target
      let issue: RegistrationIssue
      if case .needsVerification(_, let existing) = registrationState {
        issue = existing
      } else {
        issue = .verification("登记线索需要重新核验。")
      }
      registrationState = .needsVerification(retained, issue: issue)
    }
    return RegistrationTarget(record: target)
  }

  func beginRegistration(using selected: Dependencies) throws -> Registration {
    guard registrationIsEmpty else { throw AppFailure.message("旧会话尚未完成核验。") }
    do {
      if let disk = try readRegistration() { throw registrationConflict(with: disk) }
    } catch {
      markVerification(error)
      throw error
    }
    // Allocation has not attempted a commit and does not imply a possible terminal creation.
    let record = try store.allocate(using: selected)
    return try commitRegistration(record, step: .preparing)
  }

  @discardableResult
  func advanceRegistration(_ advance: RegistrationAdvance, expecting key: RegistrationKey)
    throws -> Registration
  {
    guard var candidate = evidence.candidate ?? evidence.baseline?.record,
      RegistrationKey(candidate) == key
    else {
      let conflict = RegistrationConflict(records: evidence.records)
      registrationState = .needsVerification(evidence, issue: .conflict(conflict))
      throw conflict
    }
    let step: RegistrationStep
    switch advance {
    case .starting(let application):
      guard candidate.ghostty == nil || candidate.ghostty == application else {
        var observed = candidate
        observed.ghostty = application
        throw registrationConflict(with: observed)
      }
      candidate.ghostty = application
      candidate.phase = .starting
      step = .starting
    case .terminalCreated(let terminal), .associationVerified(let terminal):
      guard candidate.ghostty != nil,
        candidate.terminalID == nil || candidate.terminalID == terminal.id
      else {
        var observed = candidate
        observed.terminalID = terminal.id
        throw registrationConflict(with: observed)
      }
      candidate.terminalID = terminal.id
      if case .associationVerified = advance {
        guard candidate.editor != nil else { throw AppFailure.message("编辑器身份尚未确认。") }
        candidate.phase = .ready
        step = .associationVerified
      } else {
        step = .terminalCreated
      }
    case .editorIdentified(let editor):
      guard candidate.editor == nil || candidate.editor == editor else {
        var observed = candidate
        observed.editor = editor
        throw registrationConflict(with: observed)
      }
      candidate.editor = editor
      step = .editorIdentified
    }
    // Remember the newly observed identity before reading disk: even a failed read must
    // not erase a live editor or a terminal reply that the adapter has already confirmed.
    var retained = evidence
    retained.candidate = candidate
    let issue: RegistrationIssue
    if case .needsVerification(_, let existing) = registrationState {
      issue = existing
    } else {
      issue = .verification("已观察的会话身份尚未提交。")
    }
    registrationState = .needsVerification(retained, issue: issue)
    guard let target = try verificationTarget(reading: readRegistration()) else {
      throw AppFailure.message("缺少可核验的会话身份。")
    }
    return try commitRegistration(target.record, step: step)
  }

  private func commitRegistration(_ candidate: Registration, step: RegistrationStep) throws
    -> Registration
  {
    do { try store.save(candidate) } catch {
      var retained = evidence
      retained.candidate = candidate
      registrationState = .needsVerification(
        retained, issue: .saveUnconfirmed(step, error.localizedDescription))
      throw RegistrationCommitFailure(underlying: error)
    }
    registrationState = .tracked(.committed(candidate))
    return candidate
  }

  private func registrationConflict(with observed: Registration) -> RegistrationConflict {
    var records = registrationClues
    if !records.contains(observed) { records.append(observed) }
    let conflict = RegistrationConflict(records: records)
    registrationState = .needsVerification(evidence, issue: .conflict(conflict))
    return conflict
  }

  /// A new readable record is never covered by confirmation of an unreadable or older record.
  private func checkRemovalTarget(_ target: RegistrationTarget?, mode: RegistrationRemoval) throws {
    let disk: Registration?
    switch mode {
    case .finishedSession: disk = try readRegistration()
    case .userConfirmed: disk = try? store.load()
    }
    if let disk {
      guard let target else { throw registrationConflict(with: disk) }
      _ = try verificationTarget(reading: disk)
      let expected = target.record
      guard RegistrationKey(disk) == RegistrationKey(expected),
        disk.editor == nil || disk.editor == expected.editor,
        disk.ghostty == nil || disk.ghostty == expected.ghostty,
        disk.terminalID == nil || disk.terminalID == expected.terminalID
      else { throw registrationConflict(with: disk) }
    }
    if let editor = target?.record.editor, try process(editor.pid) == editor {
      throw AppFailure.message("已确认的编辑器实例仍在运行，登记尚未清理。")
    }
  }

  /// Final read and deletion do not suspend, under both the instance lock and operation slot.
  @discardableResult
  func completeRemoval(
    _ mode: RegistrationRemoval, target: RegistrationTarget?,
    closeFinishedTerminal: (Registration) throws -> Bool
  ) throws
    -> Bool
  {
    try checkRemovalTarget(target, mode: mode)
    if case .finishedSession = mode {
      guard let target else { throw AppFailure.message("缺少待清理的会话代次。") }
      // A terminal still running (including Quick Terminal protection) is not a failed unlink.
      guard try closeFinishedTerminal(target.record) else { return false }
    }
    do {
      // NSAppleScript can run a nested event loop. Check again after terminal closing.
      try checkRemovalTarget(target, mode: mode)
      switch mode {
      case .finishedSession:
        guard let target else { throw AppFailure.message("缺少待清理的会话代次。") }
        try store.clear(target.record.id)
      case .userConfirmed: try store.forget()
      }
      registrationState = .empty
      return true
    } catch {
      if let conflict = error as? RegistrationConflict {
        registrationState = .needsVerification(evidence, issue: .conflict(conflict))
      } else {
        registrationState = .needsVerification(
          evidence, issue: .removalUnconfirmed(error.localizedDescription))
      }
      throw error
    }
  }

}
