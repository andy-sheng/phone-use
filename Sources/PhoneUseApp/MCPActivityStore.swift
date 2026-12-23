import Foundation
import Combine
import PhoneUseMCP

/// Session-only history at the app's MCP boundary. Does not persist arguments or image data.
@MainActor
final class MCPActivityStore: ObservableObject {
    struct Call: Identifiable {
        enum State { case running, succeeded, failed }
        let id: UUID
        let name: String
        let device: String
        let arguments: String
        /// The arguments other than the device on one line, such as `x=120 y=340`.
        let argumentSummary: String
        let startedAt: Date
        var state: State = .running
        var elapsed: TimeInterval?
        var result = ""
    }

    @Published private(set) var calls: [Call] = []
    private let capacity: Int
    init(capacity: Int = 200) { self.capacity = max(1, capacity) }

    func clear() { calls.removeAll() }

    /// Keeps the original reply unchanged; UUIDs distinguish equal request IDs across clients.
    func handle(line: Data, operation: @Sendable (Data) async -> Data?) async -> Data? {
        guard let request = MCPServer.decode(line), request["id"] != nil,
              request["method"] as? String == "tools/call" else {
            return await operation(line)
        }
        let params = request["params"] as? [String: Any] ?? [:]
        let args = params["arguments"] as? [String: Any] ?? [:]
        // Unlock has no secret argument. Discard unknown fields even on malformed client requests.
        let displayedArguments: Any
        switch params["name"] as? String {
        case "unlock_device":
            displayedArguments = args.filter { $0.key == "device" }
        case "install_app" where args["url"] != nil:
            // Signed build links can contain credentials in either the query or the path.
            var summary = args
            summary["url"] = (args["url"] as? String).flatMap { URL(string: $0)?.host } ?? L("Download link")
            displayedArguments = summary
        default:
            displayedArguments = params["arguments"] ?? [:]
        }
        let token = UUID()
        let start = ProcessInfo.processInfo.systemUptime
        calls.insert(Call(id: token, name: Self.bounded(params["name"] as? String ?? L("Unknown tool"), limit: 200),
                          device: Self.bounded(args["device"] as? String ?? L("Automatic device"), limit: 300),
                          arguments: Self.json(displayedArguments),
                          argumentSummary: Self.inlineSummary(displayedArguments), startedAt: Date()), at: 0)
        if calls.count > capacity { calls.removeLast(calls.count - capacity) }

        let reply = await operation(line)
        // A cleared or evicted call must not reappear when its reply arrives.
        if let index = calls.firstIndex(where: { $0.id == token }) {
            let message = reply.flatMap(MCPServer.decode)
            let result = message?["result"] as? [String: Any]
            let failed = message == nil || message?["error"] != nil || result == nil || result?["isError"] as? Bool == true
            calls[index].state = failed ? .failed : .succeeded
            calls[index].elapsed = ProcessInfo.processInfo.systemUptime - start
            calls[index].result = Self.summary(message)
        }
        return reply
    }

    private static func summary(_ message: [String: Any]?) -> String {
        guard let message else { return L("The call ended without a valid response.") }
        if let error = message["error"] { return json(error) }
        guard let result = message["result"] as? [String: Any] else { return L("The response has no tool result.") }
        var parts: [String] = []
        var remaining = 12_000
        for item in result["content"] as? [[String: Any]] ?? [] {
            guard remaining > 0 else { parts.append(L("… (result truncated)")); break }
            let part: String
            switch item["type"] as? String {
            case "text": part = bounded(item["text"] as? String ?? "", limit: remaining)
            case "image": part = L("[Screenshot · \(item["mimeType"] as? String ?? "image")]")
            default: part = "[\(item["type"] as? String ?? L("Content"))]"
            }
            parts.append(part)
            remaining -= part.count
        }
        return parts.isEmpty ? L("The call finished without a text result.") : parts.joined(separator: "\n")
    }

    private static func inlineSummary(_ value: Any) -> String {
        let text: String
        if let arguments = value as? [String: Any] {
            text = arguments.filter { $0.key != "device" }
                .sorted { $0.key < $1.key }
                .map { key, value in "\(key)=\((value as? String) ?? compactJSON(value))" }
                .joined(separator: " ")
        } else {
            text = compactJSON(value)
        }
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > 300 ? line.prefix(300) + "…" : line
    }

    private static func compactJSON(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value,
                                                     options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "…" }
        return text
    }

    private static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else { return L("The arguments cannot be shown") }
        return bounded(text, limit: 8_000)
    }

    private static func bounded(_ text: String, limit: Int) -> String {
        let prefix = text.prefix(limit)
        return prefix.endIndex == text.endIndex ? text : String(prefix) + "\n" + L("… (truncated)")
    }
}
