import Foundation

/// Single-turn, text-only chat with a server chosen by the user on this Mac.
/// Never send a discovery request or treat a model ID as a URL.
struct LocalChat: Sendable {
  enum Failure: LocalizedError {
    case port, model, prompt, connection, rejected, tooLarge, response

    var errorDescription: String? {
      switch self {
      case .port: return "Enter a port from 1 to 65535."
      case .model: return "Enter a model ID from your local server, without spaces or credentials."
      case .prompt: return "Enter a message up to 8,192 bytes."
      case .connection: return "Couldn’t reach the local server. Check that it is running on this port."
      case .rejected: return "The local server rejected the request. Check the model ID and server settings."
      case .tooLarge: return "The local server response exceeded 1 MiB."
      case .response: return "The local server didn’t return a supported text reply."
      }
    }
  }

  private let endpoint: URL
  private let model: String
  private static let maxResponse = 1 << 20

  init(port: Int, model: String) throws {
    guard (1...65535).contains(port),
      let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")
    else { throw Failure.port }
    guard (1...160).contains(model.utf8.count),
      model.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._/:+\-]*\z"#, options: .regularExpression) != nil,
      model.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
        !$0.isEmpty && $0 != "." && $0 != ".."
      }),
      model.range(of: #"(?i)(?:^|[/_:])(?:sk-|gh[pousr]_|github_pat_|AIza|AKIA|xox[baprs]-)"#,
                  options: .regularExpression) == nil
    else { throw Failure.model }
    endpoint = url
    self.model = model
  }

  private struct Answer: Decodable {
    struct Choice: Decodable {
      struct Message: Decodable {
        let role: String
        let content: String
      }
      let message: Message
    }
    let choices: [Choice]
  }

  func send(_ message: String) async throws -> String {
    guard message.utf8.count <= 8192,
      !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw Failure.prompt }

    // Ephemeral and per-request. No shared cookies, persistence, proxy lookup,
    // credential challenges or redirects (even to a different local port).
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.urlCredentialStorage = nil
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.connectionProxyDictionary = [
      "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0,
      "ProxyAutoDiscoveryEnable": 0, "ExceptionsList": ["127.0.0.1"],
    ]
    config.timeoutIntervalForRequest = 90
    config.timeoutIntervalForResource = 90
    let policy = LocalChatPolicy()
    let session = URLSession(configuration: config, delegate: policy, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.httpBody = try JSONSerialization.data(withJSONObject: [
      "model": model, "messages": [["role": "user", "content": message]], "stream": false,
    ])

    do {
      try Task.checkCancellation()
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse, http.url == endpoint,
        http.statusCode == 200 else { throw Failure.rejected }
      if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"),
        encoding.lowercased() != "identity"
      { throw Failure.response }
      guard http.expectedContentLength <= Self.maxResponse else { throw Failure.tooLarge }
      var body = Data()
      for try await byte in bytes {
        guard body.count < Self.maxResponse else { throw Failure.tooLarge }
        body.append(byte)
      }
      try Task.checkCancellation()
      // Decode just the assistant content. Never fallback to raw JSON, server
      // diagnostics, separate reasoning fields or tool calls.
      guard let result = try? JSONDecoder().decode(Answer.self, from: body),
        result.choices.count == 1,
        let answer = result.choices.first?.message, answer.role == "assistant"
      else { throw Failure.response }
      let text = answer.content.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty,
        text.range(of: #"(?i)<\s*/?\s*(?:think(?:ing)?|thoughts?|reasoning|analysis|scratchpad|tool_call)\b|<\|(?:channel|analysis|reasoning|tool_call)\|>"#,
                   options: .regularExpression) == nil
      else { throw Failure.response }
      return text
    } catch let error as Failure {
      throw error
    } catch {
      if Task.isCancelled { throw CancellationError() }
      if policy.refusedAuthentication { throw Failure.rejected }
      throw Failure.connection
    }
  }
}

private final class LocalChatPolicy: NSObject, URLSessionTaskDelegate {
  private let lock = NSLock()
  private nonisolated(unsafe) var refused = false

  var refusedAuthentication: Bool { lock.withLock { refused } }

  private func rejectAuthentication(
    _ completion: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    lock.withLock { refused = true }
    completion(.cancelAuthenticationChallenge, nil)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    rejectAuthentication(completionHandler)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    rejectAuthentication(completionHandler)
  }
}
