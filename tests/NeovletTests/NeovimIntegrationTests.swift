import Darwin
import Foundation
import Testing

@testable import Neovlet

@Suite(.enabled(if: ProcessInfo.processInfo.environment["NEOVLET_TEST_NVIM"] != nil))
@MainActor struct NeovimIntegrationTests {
  @Test func isolatedEditorIdentifiesAndReceivesFiles() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["NEOVLET_TEST_NVIM"])
    #expect(path.hasPrefix("/"))
    try #require(path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path))
    var template = Array("/private/tmp/nvim-integration.XXXXXX".utf8CString)
    let created = try #require(mkdtemp(&template))
    let directory = URL(fileURLWithPath: String(cString: created), isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    // The adapter's clients inherit the test runner's environment, so launch every
    // Neovim process through the same isolated environment before exec.
    let executable = directory.appendingPathComponent("nvim")
    let script = """
      #!/bin/sh
      export XDG_CONFIG_HOME=\(CommandRunner.quote(directory.appendingPathComponent("config").path))
      export XDG_DATA_HOME=\(CommandRunner.quote(directory.appendingPathComponent("data").path))
      export XDG_STATE_HOME=\(CommandRunner.quote(directory.appendingPathComponent("state").path))
      export XDG_CACHE_HOME=\(CommandRunner.quote(directory.appendingPathComponent("cache").path))
      export NVIM_LOG_FILE=\(CommandRunner.quote(directory.appendingPathComponent("nvim.log").path))
      exec \(CommandRunner.quote(path)) "$@"
      """
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let version = try await CommandRunner().run([executable.path, "--version"])
    let firstLine = version.output.split(separator: "\n").first ?? ""
    let versionParts = firstLine.split(separator: " ").last?.dropFirst().split(separator: ".") ?? []
    try #require(version.status == 0 && firstLine.hasPrefix("NVIM v") && versionParts.count >= 2)
    let major = try #require(Int(versionParts[0]))
    let minor = try #require(Int(versionParts[1]))
    try #require(major > 0 || minor >= 11)

    let endpoint = directory.appendingPathComponent("rpc.sock")
    let initial = directory.appendingPathComponent("initial 中文.txt")
    let later = directory.appendingPathComponent("later '$(literal);\nfile.txt")
    let other = directory.appendingPathComponent("other.txt")
    let alias = directory.appendingPathComponent("alias.txt")
    try Data("initial content\n".utf8).write(to: initial)
    try Data("later content\n".utf8).write(to: later)
    try Data("other content\n".utf8).write(to: other)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: later)
    var master: Int32 = -1
    var slave: Int32 = -1
    try #require(openpty(&master, &slave, nil, nil, nil) == 0)
    defer { Darwin.close(slave) }
    var size = winsize(ws_row: 30, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0)
    try #require(ioctl(slave, TIOCSWINSZ, &size) == 0)
    _ = fcntl(master, F_SETFL, O_NONBLOCK)
    let reader = drainTerminal(master)
    defer { reader.cancel() }
    let process = Process()
    process.executableURL = executable
    process.arguments = [
      "-u", "NONE", "-i", "NONE", "-n", "--listen", endpoint.path, "--", initial.path,
    ]
    process.currentDirectoryURL = directory
    var environment = ProcessInfo.processInfo.environment
    for name in ["XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"] {
      environment[name] = directory.appendingPathComponent(name).path
    }
    environment["TERM"] = "xterm-256color"
    process.environment = environment
    process.standardInput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
    process.standardOutput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
    process.standardError = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
    try process.run()
    var server: ProcessIdentity?
    do {
      let neovim = Neovim()
      let deadline = ProcessInfo.processInfo.systemUptime + 10
      var identity: EditorIdentity?
      while ProcessInfo.processInfo.systemUptime < deadline && process.isRunning {
        if let value = try? await neovim.identify(
          endpoint: endpoint, executable: executable, timeout: 1)
        {
          identity = value
          break
        }
        try await Task.sleep(for: .milliseconds(20))
      }
      let connected = try #require(identity, "Isolated Neovim did not become ready")
      server = try ProcessIdentity.read(connected.pid)
      try #require(server != nil)
      #expect(connected.endpoint == endpoint.path)
      #expect(!connected.terminalPIDs.isEmpty)
      try await neovim.verify(
        [initial], endpoint: endpoint, executable: executable, pid: connected.pid, timeout: 2)
      try await neovim.deliver([alias, other], endpoint: endpoint, executable: executable)
      let receiptDeadline = ProcessInfo.processInfo.systemUptime + 5
      var received = false
      while ProcessInfo.processInfo.systemUptime < receiptDeadline {
        if (try? await neovim.verify(
          [alias, other], endpoint: endpoint, executable: executable, pid: connected.pid, timeout: 1
        )) != nil {
          received = true
          break
        }
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(received)
      let after = try await neovim.identify(endpoint: endpoint, executable: executable, timeout: 2)
      #expect(after.pid == connected.pid)
      #expect(after.endpoint == connected.endpoint)
      let inspection = try await CommandRunner().run([
        executable.path, "--headless", "-u", "NONE", "-i", "NONE", "--server", endpoint.path,
        "--remote-expr",
        "json_encode([getcwd(),getbufline(bufnr(\(String(reflecting: initial.path))),1,'$')])",
      ])
      #expect(inspection.status == 0)
      let facts = try #require(
        try JSONSerialization.jsonObject(with: Data(inspection.output.utf8)) as? [Any])
      #expect(facts[0] as? String == directory.path)
      #expect(facts[1] as? [String] == ["initial content"])
    } catch {
      await stopEditor(process, server: server, executable: executable.path, endpoint: endpoint)
      throw error
    }
    await stopEditor(process, server: server, executable: executable.path, endpoint: endpoint)
  }
}

private func drainTerminal(_ descriptor: Int32) -> DispatchSourceRead {
  let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global())
  reader.setEventHandler {
    var bytes = [UInt8](repeating: 0, count: 4096)
    while Darwin.read(descriptor, &bytes, bytes.count) > 0 {}
  }
  reader.setCancelHandler { Darwin.close(descriptor) }
  reader.resume()
  return reader
}

/// Only targets the private endpoint and identities created by this test.
@MainActor private func stopEditor(
  _ process: Process, server: ProcessIdentity?, executable: String, endpoint: URL
) async {
  _ = try? await CommandRunner().run(
    [
      executable, "--headless", "-u", "NONE", "-i", "NONE", "--server", endpoint.path,
      "--remote-send", "<Esc>:qa!<CR>",
    ], timeout: 2)
  let deadline = ProcessInfo.processInfo.systemUptime + 3
  while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
    try? await Task.sleep(for: .milliseconds(20))
  }
  if let server, (try? ProcessIdentity.read(server.pid)) == server { kill(server.pid, SIGKILL) }
  if process.isRunning {
    process.terminate()
    let grace = ProcessInfo.processInfo.systemUptime + 0.5
    while process.isRunning && ProcessInfo.processInfo.systemUptime < grace { usleep(5_000) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
  }
  process.waitUntilExit()
}
