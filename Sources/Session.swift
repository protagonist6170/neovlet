import Darwin
import Foundation

/// Owns open requests, settings waits, recovery, reports and termination decisions.
@MainActor final class Session {
  enum Request: Equatable {
    case activate
    case files([URL])
    var files: [URL] { if case .files(let files) = self { files } else { [] } }
  }
  enum SettingsResult { case saved, cancelled }
  enum Outcome: Equatable { case opened, focused, closed }
  struct Problem: Equatable { let detail: String }
  struct RequestReport: Equatable {
    let request: Request
    let result: RequestResult
  }
  enum RequestResult: Equatable {
    case completed(Outcome)
    case notPerformed(Problem)
    case focusFailed(confirmed: FocusFact, problem: Problem)
  }
  enum FocusFact: Equatable { case filesDelivered, sessionReady }
  struct InterruptedRequest: Equatable {
    let request: Request
    let progress: RequestProgress
  }
  enum RequestProgress: Equatable {
    case creating, delivering
    case confirmed(FocusFact)
  }
  struct StopReport: Equatable {
    let current: InterruptedRequest?
    let notProcessed: [Request]
    let problem: Problem
  }
  enum CancellationReason: Equatable { case settingsCancelled, managerQuit }
  enum RecoveryResult: Equatable {
    case forgotten
    case refused(RecoveryRefusal)
    case failed(Problem)
  }
  enum RecoveryRefusal: Equatable { case busy, editorStillRunning, endpointStillResponding }
  enum Report: Equatable {
    case request(RequestReport)
    case stopped(StopReport)
    case cancelled([Request], reason: CancellationReason)
    case recovery(RecoveryResult)
    case quitRefused
  }
  struct PresentationID: Hashable { fileprivate let value = UUID() }
  enum Event {
    case settingsRequired(Problem)
    case report(Report, presentation: PresentationID)
    case terminationSuggested
  }
  enum TerminationIntent { case automatic, userRequested }
  enum TerminationDecision: Equatable { case allow, cancel }

  typealias MonitorScheduler =
    @MainActor (@escaping @MainActor () -> Void) -> (@MainActor () -> Void)
  private enum Operation { case resolving, opening, recovering, observing }
  private enum SettingsState { case closed, required, editing }
  private enum Lifecycle { case launching, running, terminating }
  private struct Pending {
    let id = UUID()
    let request: Request
  }
  private struct OpeningRequest {
    let request: Request
    var progress: RequestProgress?

    mutating func confirmReadyForFocus() {
      progress = .confirmed(request.files.isEmpty ? .sessionReady : .filesDelivered)
    }
  }
  private struct Notification {
    let event: Event
    var settingsRevision: Int? = nil
  }

  private typealias RegistrationKey = SessionRegistration.RegistrationKey
  private typealias RegistrationTarget = SessionRegistration.RegistrationTarget
  private typealias RegistrationRemoval = SessionRegistration.RegistrationRemoval
  private typealias RegistrationCommitFailure = SessionRegistration.RegistrationCommitFailure
  private enum RegistrationReconciliation {
    case empty
    case verify(RegistrationTarget)
  }
  private enum RegistrationRemovalResult {
    case removed
    case refused(RecoveryRefusal)
  }

  private let tracking: SessionRegistration
  private let ghostty: any GhosttyAccess
  private let neovim: any NeovimAccess
  private let process: (Int32) throws -> ProcessIdentity?
  private let resolveDependencies: () async throws -> Dependencies
  private let notify: (Event) -> Void
  private let scheduleMonitor: MonitorScheduler
  private let startupTimeout: TimeInterval
  private let pollInterval: TimeInterval
  private let clock: any SessionClock
  private var queue: [Pending] = []
  private var operation: Operation?
  private var settingsState: SettingsState = .closed
  private var settingsRevision = 0
  private var lifecycle: Lifecycle = .launching
  private var presentations: Set<PresentationID> = []
  private var notifications: [Notification] = []
  private var notifying = false
  private var terminationNotificationQueued = false
  private var cancelMonitor: (@MainActor () -> Void)?

  init(
    store: any SessionStoring, ghostty: any GhosttyAccess, neovim: any NeovimAccess,
    resolveDependencies: @escaping () async throws -> Dependencies,
    process: @escaping (Int32) throws -> ProcessIdentity? = ProcessIdentity.read,
    startupTimeout: TimeInterval = 15, pollInterval: TimeInterval = 0.15,
    clock: any SessionClock = SystemSessionClock(),
    scheduleMonitor: @escaping MonitorScheduler = Session.scheduleTimer,
    notify: @escaping (Event) -> Void
  ) {
    self.tracking = SessionRegistration(store: store, process: process)
    self.ghostty = ghostty
    self.neovim = neovim
    self.resolveDependencies = resolveDependencies
    self.process = process
    self.startupTimeout = startupTimeout
    self.pollInterval = pollInterval
    self.clock = clock
    self.scheduleMonitor = scheduleMonitor
    self.notify = notify
  }

  /// Launch readiness enables processing and monitoring, but is never an activation request.
  func applicationReady() {
    guard lifecycle == .launching else { return }
    lifecycle = .running
    do { try tracking.loadInitialRegistration() } catch {
      tracking.markVerification(error)
      stopRequests(problem: problem(error))
    }
    cancelMonitor = scheduleMonitor { [weak self] in self?.observeExit() }
    advance()
  }

  func submit(_ request: Request) {
    guard lifecycle != .terminating else { return }
    do { try Self.validate(request) } catch {
      report(.request(RequestReport(request: request, result: .notPerformed(problem(error)))))
      return
    }
    queue.append(Pending(request: request))
    advance()
  }

  func settingsOpened() {
    guard lifecycle != .terminating, settingsState != .editing else { return }
    settingsState = .editing
    settingsRevision += 1
  }

  func settingsClosed(_ result: SettingsResult) {
    guard lifecycle != .terminating, settingsState != .closed else { return }
    settingsState = .closed
    settingsRevision += 1
    if case .cancelled = result { cancelRequests(reason: .settingsCancelled) }
    advance()
  }

  /// Reports reserve their own presentation. Explicit confirmation dialogs reserve one here.
  func presentationOpened() -> PresentationID {
    let id = PresentationID()
    presentations.insert(id)
    return id
  }

  func presentationClosed(_ id: PresentationID) {
    guard presentations.remove(id) != nil else { return }
    advance()
  }

  func requestTermination(_ intent: TerminationIntent) -> TerminationDecision {
    if lifecycle == .terminating { return .allow }
    switch intent {
    case .automatic:
      guard canTerminateAutomatically else { return .cancel }
    case .userRequested:
      guard operation == nil else {
        report(.quitRefused)
        return .cancel
      }
    }
    lifecycle = .terminating
    settingsRevision += 1
    cancelMonitor?()
    cancelMonitor = nil
    cancelRequests(reason: .managerQuit)
    return .allow
  }

  private var canTerminateAutomatically: Bool {
    lifecycle == .running && operation == nil && queue.isEmpty && tracking.registrationIsEmpty
      && settingsState == .closed && presentations.isEmpty
  }

  /// Called only after state commits. The one operation slot remains occupied across awaits.
  private func advance() {
    guard lifecycle == .running else { return }
    if operation == nil, settingsState == .closed, presentations.isEmpty, !queue.isEmpty {
      operation = .resolving
      Task { await processNext() }
    } else if canTerminateAutomatically, !terminationNotificationQueued {
      terminationNotificationQueued = true
      enqueue(.terminationSuggested)
    }
  }

  private func processNext() async {
    defer {
      operation = nil
      advance()
    }
    guard settingsState == .closed, presentations.isEmpty, let pending = queue.first else { return }
    let revision = settingsRevision
    let reconciliation: RegistrationReconciliation
    do {
      try Self.validate(pending.request)
      reconciliation = try await reconcileRegistration()
    } catch {
      if tracking.requiresVerification {
        stopRequests(problem: problem(error))
      } else {
        queue.removeFirst()
        report(
          .request(RequestReport(request: pending.request, result: .notPerformed(problem(error)))))
      }
      return
    }
    guard preparationIsCurrent(pending, revision: revision) else { return }
    let target: RegistrationTarget?
    switch reconciliation {
    case .empty: target = nil
    case .verify(let value): target = value
    }
    let selected: Dependencies?
    if target == nil {
      do {
        selected = try await resolveDependencies()
      } catch {
        guard preparationIsCurrent(pending, revision: revision) else { return }
        settingsState = .required
        enqueue(.settingsRequired(problem(error)), settingsRevision: revision)
        return
      }
      guard preparationIsCurrent(pending, revision: revision) else { return }
    } else {
      selected = nil
    }
    do { try Self.validate(pending.request) } catch {
      queue.removeFirst()
      report(
        .request(RequestReport(request: pending.request, result: .notPerformed(problem(error)))))
      return
    }
    queue.removeFirst()
    operation = .opening
    var opening = OpeningRequest(request: pending.request)
    do {
      if let outcome = try await handle(&opening, selected, target: target) {
        report(.request(RequestReport(request: pending.request, result: .completed(outcome))))
      } else {
        // A recovered waiting terminal ended. No files were sent; choose new settings next.
        queue.insert(pending, at: 0)
      }
    } catch {
      if tracking.requiresVerification {
        let current = opening.progress.map {
          InterruptedRequest(request: opening.request, progress: $0)
        }
        if current == nil { queue.insert(pending, at: 0) }
        stopRequests(current: current, problem: problem(error))
      } else {
        let result: RequestResult
        if case .confirmed(let fact) = opening.progress {
          result = .focusFailed(confirmed: fact, problem: problem(error))
        } else {
          result = .notPerformed(problem(error))
        }
        report(.request(RequestReport(request: pending.request, result: result)))
      }
    }
  }

  private func preparationIsCurrent(_ pending: Pending, revision: Int) -> Bool {
    lifecycle == .running && settingsState == .closed && settingsRevision == revision
      && presentations.isEmpty && queue.first?.id == pending.id
  }

  private func reconcileRegistration() async throws -> RegistrationReconciliation {
    do {
      guard let target = try tracking.reconciliationTarget() else { return .empty }
      let record = target.record
      if record.phase == .preparing, record.ghostty == nil,
        record.terminalID == nil, record.editor == nil
      {
        guard case .removed = try await removeRegistration(.finishedSession) else {
          throw AppFailure.message("编辑器实例仍在运行，登记尚未清理。")
        }
        return .empty
      }
      if let editor = record.editor, try process(editor.pid) != editor {
        guard case .removed = try await removeRegistration(.finishedSession) else {
          throw AppFailure.message("编辑器实例仍在运行，登记尚未清理。")
        }
        return .empty
      }
      return .verify(target)
    } catch {
      tracking.markVerification(error)
      throw error
    }
  }

  /// A nil result retries only after a positively ended, interrupted startup was cleaned up.
  private func handle(
    _ opening: inout OpeningRequest, _ selected: Dependencies?, target: RegistrationTarget?
  ) async throws -> Outcome? {
    guard let target else {
      guard let selected else { return nil }
      return try await create(&opening, selected)
    }
    let record = target.record
    do { try await ghostty.authorize(record.dependencies) } catch {
      tracking.markVerification(error)
      throw error
    }
    do {
      if record.phase != .ready, try finishClosedStartup(target) { return nil }
    } catch {
      tracking.markVerification(error)
      throw error
    }
    let request = opening.request
    do {
      let identity = try await connect(record, record.dependencies)
      if request.files.isEmpty {
        opening.confirmReadyForFocus()
      } else {
        opening.progress = .delivering
        try await neovim.deliver(
          request.files, endpoint: record.endpoint, executable: record.dependencies.neovim)
        try await waitForReceipt(&opening, record: record, identity: identity)
      }
    } catch {
      tracking.markVerification(error)
      throw error
    }
    guard let confirmed = tracking.registration else { throw AppFailure.message("登记已消失。") }
    try await focus(confirmed, record.dependencies)
    return request.files.isEmpty ? .focused : .opened
  }

  private func problem(_ error: any Error) -> Problem {
    Problem(detail: error.localizedDescription)
  }

  private func report(_ value: Report) {
    enqueue(.report(value, presentation: presentationOpened()))
  }

  private func stopRequests(current: InterruptedRequest? = nil, problem: Problem) {
    let remaining = queue.map(\.request)
    queue.removeAll()
    report(.stopped(StopReport(current: current, notProcessed: remaining, problem: problem)))
  }

  private func cancelRequests(reason: CancellationReason) {
    guard !queue.isEmpty else { return }
    let cancelled = queue.map(\.request)
    queue.removeAll()
    report(.cancelled(cancelled, reason: reason))
  }

  /// Serial delivery prevents nested modal alerts; callbacks may safely reenter Session.
  private func enqueue(_ event: Event, settingsRevision: Int? = nil) {
    notifications.append(Notification(event: event, settingsRevision: settingsRevision))
    guard !notifying else { return }
    notifying = true
    Task { [weak self] in
      guard let self else { return }
      while !notifications.isEmpty {
        let next = notifications.removeFirst()
        if let revision = next.settingsRevision,
          revision != self.settingsRevision || settingsState != .required
        {
          continue
        }
        if case .terminationSuggested = next.event {
          terminationNotificationQueued = false
          guard canTerminateAutomatically else { continue }
        }
        notify(next.event)
      }
      notifying = false
    }
  }

  private static func scheduleTimer(_ tick: @escaping @MainActor () -> Void)
    -> @MainActor () -> Void
  {
    let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
      Task { @MainActor in tick() }
    }
    return { timer.invalidate() }
  }

  private func observeExit() {
    guard lifecycle == .running, operation == nil else { return }
    // NSAppleScript may pump a nested event loop even though closeFinished is synchronous.
    operation = .observing
    defer {
      operation = nil
      advance()
    }
    do {
      // Unconfirmed commits are never retried or removed by background observation.
      guard tracking.canObserveExit else { return }
      if let record = tracking.registration, let editor = record.editor,
        try process(editor.pid) != editor
      {
        try tracking.completeRemoval(
          .finishedSession, target: tracking.publishedTarget,
          closeFinishedTerminal: closeFinishedTerminal)
      }
    } catch {
      // Preserve unknown observations; a later explicit request reports the problem.
    }
  }

  func forgetAfterUserConfirmation() {
    guard lifecycle != .terminating else { return }
    guard operation == nil, queue.isEmpty else {
      report(.recovery(.refused(.busy)))
      return
    }
    operation = .recovering
    Task {
      let result: RecoveryResult
      do { result = try await forget() } catch { result = .failed(problem(error)) }
      report(.recovery(result))
      operation = nil
      advance()
    }
  }

  private func forget() async throws -> RecoveryResult {
    switch try await removeRegistration(.userConfirmed) {
    case .removed: .forgotten
    case .refused(let reason): .refused(reason)
    }
  }

  /// Explicit recovery alone may discard an unreadable record. Known identities still protect it.
  private func removeRegistration(_ mode: RegistrationRemoval) async throws
    -> RegistrationRemovalResult
  {
    let target = try tracking.removalTarget(mode)
    if let record = target?.record {
      if let editor = record.editor {
        if try process(editor.pid) == editor { return .refused(.editorStillRunning) }
      } else if case .userConfirmed = mode,
        await neovim.responds(
          at: record.endpoint, executable: record.dependencies.neovim, timeout: 2)
      {
        return .refused(.endpointStillResponding)
      }
    }
    guard
      try tracking.completeRemoval(
        mode, target: target, closeFinishedTerminal: closeFinishedTerminal)
    else {
      throw AppFailure.message("目前无法安全关闭专用终端；请检查终端，登记尚未清理。")
    }
    return .removed
  }

  private static func validate(_ request: Request) throws {
    if case .files(let files) = request, files.isEmpty {
      throw AppFailure.message("没有收到文件。")
    }
    let invalid = request.files.filter { url in
      guard url.isFileURL else { return true }
      var info = stat()
      return stat(url.path, &info) != 0 || info.st_mode & S_IFMT != S_IFREG
        || access(url.path, R_OK) != 0
    }
    if !invalid.isEmpty {
      throw AppFailure.message(
        "整批文件尚未投递。以下项目不是可读的本地普通文件：\n"
          + invalid.map(\.path).joined(separator: "\n"))
    }
  }

  /// Preflight has no terminal side effects, so an exiting Ghostty can be prepared again safely.
  private func prepareForCreation(_ selected: Dependencies) async throws -> ProcessIdentity {
    let budget = OperationBudget(duration: startupTimeout, clock: clock)
    var lastError: any Error = AppFailure.timedOut
    while !budget.expired {
      let application = try await ghostty.prepare(selected, deadline: budget.deadline)
      guard !budget.expired else { throw AppFailure.timedOut }
      do {
        // Human consent is unbounded, including when a restart requires another permission check.
        return try await budget.excludingTime {
          try await ghostty.authorize(selected)
          guard try process(application.pid) == application else {
            throw AppFailure.message("准备期间 Ghostty 实例已改变。")
          }
          return application
        }
      } catch {
        if let failure = error as? GhosttyFailure,
          failure.code == -1743 || failure.code == -1744
        {
          throw error
        }
        lastError = error
      }
      try await sleep()
    }
    throw lastError
  }

  private func create(_ opening: inout OpeningRequest, _ selected: Dependencies) async throws
    -> Outcome
  {
    let files = opening.request.files
    let application: ProcessIdentity
    do {
      application = try await prepareForCreation(selected)
    } catch {
      throw AppFailure.message("未创建会话：\(error.localizedDescription)")
    }
    let record: Registration
    do { record = try tracking.beginRegistration(using: selected) } catch let error
      as RegistrationCommitFailure
    {
      throw error
    } catch {
      throw AppFailure.message("未创建会话：\(error.localizedDescription)")
    }
    let key = RegistrationKey(record)
    let budget = OperationBudget(duration: startupTimeout, clock: clock)
    let confirmed: RegistrationTarget
    do {
      try tracking.advanceRegistration(.starting(ghostty: application), expecting: key)
      let directory =
        files.first?.deletingLastPathComponent()
        ?? FileManager.default.homeDirectoryForCurrentUser
      var arguments = [selected.neovim.path, "--listen", record.endpoint.path]
      if !files.isEmpty { arguments += ["--"] + files.map(\.path) }
      // Ghostty adds exec when starting the configured command.
      let command = arguments.map(CommandRunner.quote).joined(separator: " ")
      let timeout = try remaining(budget, limit: 3)
      opening.progress = .creating
      _ = try await ghostty.create(
        selected, command: command, directory: directory, timeout: timeout,
        onCreated: { terminal in
          try self.tracking.advanceRegistration(.terminalCreated(terminal), expecting: key)
        })
      guard let target = try await waitForStartupReceipt(files, selected, budget: budget) else {
        return .closed
      }
      confirmed = target
    } catch {
      tracking.markVerification(error)
      throw error
    }
    opening.confirmReadyForFocus()
    do {
      try await focus(confirmed.record, selected, budget: budget)
    } catch let focusError {
      do {
        if try finishClosedStartup(confirmed) { return .closed }
      } catch {
        tracking.markVerification(error)
        throw AppFailure.message(
          "\(focusError.localizedDescription)\n会话退出核验失败：\(error.localizedDescription)")
      }
      throw focusError
    }
    return files.isEmpty ? .focused : .opened
  }

  /// Returns nil only after verifying and cleaning up an editor that exited during startup.
  private func waitForStartupReceipt(
    _ files: [URL], _ selected: Dependencies, budget: OperationBudget
  ) async throws -> RegistrationTarget? {
    var lastError: any Error = AppFailure.timedOut
    while !budget.expired {
      do {
        guard let current = tracking.registration else { throw AppFailure.message("登记已消失。") }
        let identity = try await connect(current, selected, budget: budget)
        guard let confirmed = tracking.publishedTarget else { throw AppFailure.message("登记已消失。") }
        try await neovim.verify(
          files, endpoint: current.endpoint, executable: selected.neovim, pid: identity.pid,
          timeout: remaining(budget, limit: 2))
        return confirmed
      } catch {
        if error is RegistrationCommitFailure || tracking.requiresVerification { throw error }
        if let current = tracking.publishedTarget, try finishClosedStartup(current) { return nil }
        lastError = error
      }
      try await sleep()
    }
    throw lastError
  }

  private func connect(
    _ record: Registration, _ selected: Dependencies, budget: OperationBudget? = nil
  ) async throws
    -> EditorIdentity
  {
    guard let application = record.ghostty, try process(application.pid) == application else {
      throw AppFailure.message("登记的 Ghostty 进程实例已改变或无法确认。")
    }
    let identity = try await neovim.identify(
      endpoint: record.endpoint, executable: selected.neovim, timeout: remaining(budget, limit: 2)
    )
    guard let actual = try process(identity.pid) else {
      throw AppFailure.message("Neovim RPC 进程身份改变。")
    }
    let key = RegistrationKey(record)
    // Preserve a positively identified editor even if terminal association fails next.
    try tracking.advanceRegistration(.editorIdentified(actual), expecting: key)
    guard try process(application.pid) == application else {
      throw AppFailure.message("核验期间 Ghostty 进程实例已改变。")
    }
    let terminal = try await ghostty.terminal(
      selected, id: record.terminalID, matching: identity.terminalPIDs,
      timeout: remaining(budget, limit: 2))
    _ = try remaining(budget, limit: 1)
    guard try process(application.pid) == application else {
      throw AppFailure.message("核验期间 Ghostty 进程实例已改变。")
    }
    try tracking.advanceRegistration(.associationVerified(terminal), expecting: key)
    return identity
  }

  private func waitForReceipt(
    _ opening: inout OpeningRequest, record: Registration, identity: EditorIdentity
  ) async throws {
    let budget = OperationBudget(duration: min(startupTimeout, 5), clock: clock)
    var lastError: any Error = AppFailure.timedOut
    repeat {
      do {
        try await neovim.verify(
          opening.request.files, endpoint: record.endpoint, executable: record.dependencies.neovim,
          pid: identity.pid, timeout: remaining(budget, limit: 2))
      } catch {
        lastError = error
        try await sleep()
        continue
      }
      opening.confirmReadyForFocus()
      _ = try remaining(budget, limit: 1)
      return
    } while !budget.expired
    throw lastError
  }

  private func focus(
    _ record: Registration, _ selected: Dependencies,
    budget: OperationBudget? = nil
  )
    async throws
  {
    guard let application = record.ghostty, try process(application.pid) == application,
      let terminalID = record.terminalID
    else { throw AppFailure.message("目标终端身份已失效。") }
    try await ghostty.focus(
      selected, terminalID: terminalID, timeout: remaining(budget, limit: 2))
    _ = try remaining(budget, limit: 1)
  }

  private func remaining(_ budget: OperationBudget?, limit: TimeInterval) throws -> TimeInterval {
    try budget?.remaining(limit: limit) ?? limit
  }

  private func sleep() async throws {
    try await clock.sleep(for: pollInterval)
  }

  /// No editor identity is not proof of exit; interrupted startup also needs terminal evidence.
  private func finishClosedStartup(_ target: RegistrationTarget) throws -> Bool {
    let record = target.record
    guard record.terminalID != nil else { return false }
    if let editor = record.editor {
      guard try process(editor.pid) != editor else { return false }
    }
    return try tracking.completeRemoval(
      .finishedSession, target: target, closeFinishedTerminal: closeFinishedTerminal)
  }

  private func closeFinishedTerminal(_ record: Registration) throws -> Bool {
    if record.editor == nil {
      if record.phase == .preparing, record.ghostty == nil, record.terminalID == nil { return true }
      guard record.ghostty != nil, record.terminalID != nil else {
        throw AppFailure.message("缺少启动终端或原 Ghostty 身份，不能确认会话已结束。")
      }
      var info = stat()
      if lstat(record.endpoint.path, &info) == 0 { return false }
      guard errno == ENOENT else { throw AppFailure.message("无法确认启动中的 RPC socket 是否已消失。") }
    }
    if let application = record.ghostty, try process(application.pid) == application,
      let terminalID = record.terminalID
    {
      return try ghostty.closeFinished(record.dependencies, terminalID: terminalID)
    }
    return true
  }
}
