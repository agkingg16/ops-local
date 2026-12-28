import Darwin
import Foundation

private struct FixtureError: Error {}

/// A one-shot HTTP server with an ephemeral port bound to the local IPv4 address.
private final class Stub: @unchecked Sendable {
  private let listener: Int32
  let port: Int

  init() throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw FixtureError() }
    var initialized = false
    defer { if !initialized { close(fd) } }
    var assigned = sockaddr_in()
    assigned.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    assigned.sin_family = sa_family_t(AF_INET)
    assigned.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &assigned) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
    }
    guard bound == 0, listen(fd, 4) == 0 else { throw FixtureError() }
    let named = withUnsafeMutablePointer(to: &assigned) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
    }
    guard named == 0 else { throw FixtureError() }
    listener = fd
    port = Int(UInt16(bigEndian: assigned.sin_port))
    initialized = true
  }

  deinit { close(listener) }

  func hasConnection() -> Bool {
    var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    return poll(&ready, 1, 0) == 1
  }

  func serve(status: String, headers: [String] = [], body: Data) throws -> Data {
    var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    guard poll(&ready, 1, 5000) == 1 else { throw FixtureError() }
    let client = accept(listener, nil, nil)
    guard client >= 0 else { throw FixtureError() }
    defer { close(client) }
    var suppress: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &suppress, socklen_t(MemoryLayout<Int32>.size))
    var request = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    let separator = Data("\r\n\r\n".utf8)
    var fullRequest = false
    while request.count < 32000 {
      var available = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
      guard poll(&available, 1, 5000) == 1 else { throw FixtureError() }
      let count = recv(client, &buffer, buffer.count, 0)
      guard count > 0 else { throw FixtureError() }
      request.append(contentsOf: buffer.prefix(count))
      if let boundary = request.range(of: separator) {
        let header = String(decoding: request[..<boundary.lowerBound], as: UTF8.self)
        guard let length = header.components(separatedBy: "\r\n").compactMap({ field -> Int? in
          guard field.lowercased().hasPrefix("content-length:") else { return nil }
          return Int(field.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
        }).first else { throw FixtureError() }
        if request.count >= boundary.upperBound + length {
          fullRequest = true
          break
        }
      }
    }
    guard fullRequest else { throw FixtureError() }
    let reply = ["HTTP/1.1 \(status)", "Connection: close", "Content-Type: application/json",
      "Content-Length: \(body.count)"] + headers
    var data = Data((reply.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    data.append(body)
    data.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        let count = send(client, bytes.baseAddress?.advanced(by: offset), bytes.count - offset, 0)
        // The client can reject an oversized response as soon as it sees its headers.
        if count <= 0 { break }
        offset += count
      }
    }
    return request
  }
}

@main
enum LocalChatChecks {
  static func exercise(
    status: String = "200 OK",
    headers: [String] = [],
    body: Data,
    expectedError: LocalChat.Failure? = nil
  ) async throws -> Data {
    let stub = try Stub()
    let client = try LocalChat(port: stub.port, model: "local/example:latest")
    let server = Task.detached { try stub.serve(status: status, headers: headers, body: body) }
    do {
      let reply = try await client.send("Synthetic question 🌱")
      precondition(expectedError == nil && reply == "Synthetic answer")
    } catch let error as LocalChat.Failure {
      precondition(error == expectedError, "Unexpected error category for \(status): \(error), expected \(String(describing: expectedError))")
    }
    return try await server.value
  }

  static func main() async throws {
    for port in [0, -1, 65536] {
      do { _ = try LocalChat(port: port, model: "fixture"); fatalError("Port accepted") }
      catch LocalChat.Failure.port {}
    }
    for model in ["", "a b", "https://elsewhere", "a/../b", "a/sk-Bogus", "a\n"] {
      do { _ = try LocalChat(port: 12345, model: model); fatalError("Model accepted") }
      catch LocalChat.Failure.model {}
    }
    let unsent = try LocalChat(port: 1, model: "fixture")
    for prompt in ["  ", String(repeating: "é", count: 4097)] {
      do { _ = try await unsent.send(prompt); fatalError("Prompt accepted") }
      catch LocalChat.Failure.prompt {}
    }
    let reply = Data(#"{"choices":[{"message":{"role":"assistant","content":"Synthetic answer","reasoning_content":"private fixture"}}]}"#.utf8)
    let request = try await exercise(body: reply)
    let split = request.range(of: Data("\r\n\r\n".utf8))!
    let head = String(decoding: request[..<split.lowerBound], as: UTF8.self)
    precondition(head.hasPrefix("POST /v1/chat/completions HTTP/1.1\r\n"))
    precondition(!head.lowercased().contains("\r\nauthorization:"))
    precondition(!head.lowercased().contains("\r\ncookie:"))
    let json = try JSONSerialization.jsonObject(with: request[split.upperBound...]) as! [String: Any]
    precondition(Set(json.keys) == ["model", "messages", "stream"])
    precondition(json["model"] as? String == "local/example:latest")
    precondition(json["stream"] as? Bool == false)
    precondition(json["messages"] as? [[String: String]] == [["role": "user", "content": "Synthetic question 🌱"]])

    let redirectTarget = try Stub()
    _ = try await exercise(status: "307 Temporary Redirect",
      headers: ["Location: http://127.0.0.1:\(redirectTarget.port)/v1/chat/completions"],
      body: Data(), expectedError: .rejected)
    precondition(!redirectTarget.hasConnection())
    _ = try await exercise(
      status: "401 Unauthorized", headers: ["WWW-Authenticate: Basic realm=\"fixture\""],
      body: Data(), expectedError: .rejected)
    _ = try await exercise(body: Data(repeating: 32, count: (1 << 20) + 1), expectedError: .tooLarge)
    for text in ["<think>private fixture</think>", "<|channel|>analysis", ""] {
      let invalid = try JSONSerialization.data(withJSONObject: [
        "choices": [["message": ["role": "assistant", "content": text]]],
      ])
      _ = try await exercise(body: invalid, expectedError: .response)
    }
    print("Local chat passed loopback transport, payload, redirects, bounds and visible-text checks.")
  }
}
