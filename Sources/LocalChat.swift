import Combine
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

  struct Tokens: Equatable, Sendable {
    let input: Int?
    let output: Int?

    // Parse separately so unusable telemetry can never hide an otherwise valid
    // assistant reply. Never estimate absent counts from text or a reported total.
    static func reported(in data: Data) -> Tokens? {
      guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let usage = root["usage"] as? [String: Any] else { return nil }
      func count(_ key: String) throws -> Int? {
        guard let raw = usage[key] else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          ["q", "Q", "i", "I", "s", "S", "l", "L"].contains(String(cString: number.objCType)),
          let value = Int(exactly: number), value >= 0 else { throw Failure.response }
        return value
      }
      do {
        let input = try count("prompt_tokens"), output = try count("completion_tokens")
        let total = try count("total_tokens")
        guard input != nil || output != nil else { return nil }
        let sum = (input ?? 0).addingReportingOverflow(output ?? 0)
        guard !sum.overflow else { return nil }
        if let total {
          guard total >= sum.partialValue else { return nil }
          if input != nil && output != nil && sum.partialValue != total { return nil }
        }
        return Tokens(input: input, output: output)
      } catch { return nil }
    }

    static func label(_ counts: Tokens?) -> String {
      guard let counts else { return "Token counts unavailable" }
      let input = counts.input?.formatted() ?? "unavailable"
      let output = counts.output?.formatted() ?? "unavailable"
      return "Tokens · \(input) in · \(output) out"
    }
  }

  struct Reply: Sendable {
    let text: String
    let tokens: Tokens?
  }

  func send(_ message: String) async throws -> String {
    try await sendWithUsage(message).text
  }

  func sendWithUsage(_ message: String) async throws -> Reply {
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
      // Read only assistant text and optional token counts. Never fallback to raw JSON, server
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
      return Reply(text: text, tokens: Tokens.reported(in: body))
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

// No storage, prompts, answers or model identities. An opt-in applies only to
// new requests in this process. A reply arriving after a reset is ineligible.
@MainActor final class LocalModelUsage: ObservableObject {
  static let shared = LocalModelUsage()
  private struct Observation {
    let at: Date
    let tokens: LocalChat.Tokens?
  }
  @Published private(set) var session: UUID?
  @Published private var observations: [Observation] = []
  private var omittedThrough: Date?
  var enabled: Bool { session != nil }

  func setEnabled(_ active: Bool) {
    guard active != enabled else { return }
    observations.removeAll(keepingCapacity: false)
    omittedThrough = nil
    session = active ? UUID() : nil
  }

  func record(_ counts: LocalChat.Tokens?, session ticket: UUID?, at date: Date = Date()) {
    guard let ticket, ticket == session else { return }
    if observations.count == 4096 {
      let first = observations.removeFirst()
      omittedThrough = max(omittedThrough ?? .distantPast, first.at)
    }
    observations.append(Observation(at: date, tokens: counts))
  }

  static func summary(from: Date, to: Date) -> String? {
    shared.totals(from: from, to: to).map { "Local model · \($0)" }
  }

  func totals(from: Date, to: Date) -> String? {
    guard enabled, from < to else { return nil }
    var replies = 0, counted = 0, input = 0, output = 0
    let truncated = omittedThrough.map { $0 >= from } ?? false
    for item in observations where from <= item.at && item.at < to {
      replies += 1
      guard let prompt = item.tokens?.input, let completion = item.tokens?.output else { continue }
      let incoming = input.addingReportingOverflow(prompt)
      let outgoing = output.addingReportingOverflow(completion)
      guard !incoming.overflow, !outgoing.overflow,
        !incoming.partialValue.addingReportingOverflow(outgoing.partialValue).overflow
      else { return "Token totals unavailable · counts too large" }
      input = incoming.partialValue
      output = outgoing.partialValue
      counted += 1
    }
    if replies == 0 { return truncated ? "Older counts unavailable" : "No replies counted" }
    let tokens = counted == 0 ? "Token totals unavailable" :
      "\(input.formatted()) input tokens · \(output.formatted()) output"
    return "\(tokens) · \(counted)/\(replies) replies counted" + (truncated ? " · Older counts omitted" : "")
  }
}
