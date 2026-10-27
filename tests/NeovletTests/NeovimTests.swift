import Darwin
import Foundation
import Testing

@testable import Neovlet

@Suite @MainActor struct NeovimTests {
  @Test func identifyValidatesSocketAndIdentity() async throws {
    let fixture = try NeovimFixture()
    defer { fixture.clean() }
    try fixture.bindSocket()
    try fixture.respond([42, fixture.endpoint.path, [43, 44]])
    let identity = try await Neovim().identify(
      endpoint: fixture.endpoint, executable: fixture.executable, timeout: 2)
    #expect(
      identity == EditorIdentity(pid: 42, endpoint: fixture.endpoint.path, terminalPIDs: [43, 44]))
    for reply: [Any] in [[42, "/other.sock", [43]], [42, fixture.endpoint.path, []]] {
      try fixture.respond(reply)
      await #expect(throws: (any Error).self) {
        _ = try await Neovim().identify(
          endpoint: fixture.endpoint, executable: fixture.executable, timeout: 2)
      }
    }
  }

  @Test func invalidSocketNeverRunsTheClient() async throws {
    let fixture = try NeovimFixture()
    defer { fixture.clean() }
    await #expect(throws: (any Error).self) {
      _ = try await Neovim().identify(
        endpoint: fixture.endpoint, executable: fixture.executable, timeout: 2)
    }
    try Data().write(to: fixture.endpoint)
    await #expect(throws: (any Error).self) {
      _ = try await Neovim().identify(
        endpoint: fixture.endpoint, executable: fixture.executable, timeout: 2)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.arguments.path))
  }

  @Test func rejectsInvalidRepliesAndClientFailures() async throws {
    let fixture = try NeovimFixture()
    defer { fixture.clean() }
    try fixture.bindSocket()
    for reply in ["not json", "[42]", "[\"wrong\", \"x\", []]"] {
      try Data(reply.utf8).write(to: fixture.output)
      await #expect(throws: (any Error).self) {
        _ = try await Neovim().identify(
          endpoint: fixture.endpoint, executable: fixture.executable, timeout: 2)
      }
    }
    try fixture.respond([42, fixture.endpoint.path, [43]])
    for (status, stderr) in [("1", ""), ("0", "failure")] {
      try Data(status.utf8).write(to: fixture.status)
      try Data(stderr.utf8).write(to: fixture.error)
      await #expect(throws: (any Error).self) {
        _ = try await Neovim().identify(
          endpoint: fixture.endpoint, executable: fixture.executable, timeout: 2)
      }
    }
  }

  @Test func receiptRequiresFirstBufferAndAllFilesAndCorrectPID() async throws {
    let fixture = try NeovimFixture()
    defer { fixture.clean() }
    let first = fixture.directory.appendingPathComponent("first")
    let second = fixture.directory.appendingPathComponent("second")
    let alias = fixture.directory.appendingPathComponent("alias")
    try Data().write(to: first)
    try Data().write(to: second)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
    let files = [alias, second, alias]
    try fixture.respond([42, [first.path, "relative"], [second.path]])
    try await Neovim().verify(
      files, endpoint: fixture.endpoint, executable: fixture.executable, pid: 42, timeout: 2)
    for reply: [Any] in [
      [42, [second.path], [first.path, second.path]],
      [42, [first.path], ["relative"]],
      [43, [first.path, second.path], []],
    ] {
      try fixture.respond(reply)
      await #expect(throws: (any Error).self) {
        try await Neovim().verify(
          files, endpoint: fixture.endpoint, executable: fixture.executable, pid: 42, timeout: 2)
      }
    }
    try fixture.respond([42, [], []])
    try await Neovim().verify(
      [], endpoint: fixture.endpoint, executable: fixture.executable, pid: 42, timeout: 2)
    await #expect(throws: (any Error).self) {
      try await Neovim().verify(
        [], endpoint: fixture.endpoint, executable: fixture.executable, pid: 43, timeout: 2)
    }
  }

  @Test func deliveryPreservesLiteralArguments() async throws {
    let fixture = try NeovimFixture()
    defer { fixture.clean() }
    let files = ["中文 '$(literal);\nfirst", "-second[1]"].map {
      fixture.directory.appendingPathComponent($0)
    }
    try await Neovim().deliver(files, endpoint: fixture.endpoint, executable: fixture.executable)
    let args = try Data(contentsOf: fixture.arguments).split(separator: 0).map {
      String(decoding: $0, as: UTF8.self)
    }
    #expect(Array(args.suffix(files.count + 1)) == ["--remote"] + files.map(\.path))
  }
}

private final class NeovimFixture {
  let directory: URL
  let endpoint: URL
  let executable: URL
  let arguments: URL
  let output: URL
  let error: URL
  let status: URL
  private var socketFD: Int32 = -1

  init() throws {
    var template = Array("/private/tmp/nvim-test.XXXXXX".utf8CString)
    guard let created = mkdtemp(&template) else {
      throw AppFailure.message("Cannot create fixture")
    }
    directory = URL(fileURLWithPath: String(cString: created), isDirectory: true)
    endpoint = directory.appendingPathComponent("rpc.sock")
    executable = directory.appendingPathComponent("client")
    arguments = directory.appendingPathComponent("arguments")
    output = directory.appendingPathComponent("output")
    error = directory.appendingPathComponent("error")
    status = directory.appendingPathComponent("status")
    let script = """
      #!/bin/sh
      printf '%s\\0' "$@" > \(CommandRunner.quote(arguments.path))
      cat \(CommandRunner.quote(output.path))
      cat \(CommandRunner.quote(error.path)) >&2
      exit "$(cat \(CommandRunner.quote(status.path)))"
      """
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    try Data().write(to: output)
    try Data().write(to: error)
    try Data("0".utf8).write(to: status)
  }

  func respond(_ value: [Any]) throws {
    try JSONSerialization.data(withJSONObject: value).write(to: output)
  }

  func bindSocket() throws {
    socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
    guard socketFD >= 0 else { throw AppFailure.message("Cannot create socket") }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let bytes = Array(endpoint.path.utf8CString).map { UInt8(bitPattern: $0) }
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
      throw AppFailure.message("Socket path too long")
    }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result == 0 else { throw AppFailure.message("Cannot bind socket") }
  }

  func clean() {
    if socketFD >= 0 { Darwin.close(socketFD) }
    try? FileManager.default.removeItem(at: directory)
  }
}
