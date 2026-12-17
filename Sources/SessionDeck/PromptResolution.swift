import Foundation

/// Claude Code **abandons** a hook when the request is answered anywhere else — its own window, or the
/// terminal. It does not kill the process and does not close the socket, so `HookBridge`'s only signal for
/// dropping a card (the client going away) never fires, and the card sits in the island for the hook's whole
/// 600 s timeout. Measured 2026-12-17: hook pid 57439 held a card for 1 m 45 s while its session had already
/// written two further turns, and the island still showed the question.
///
/// The transcript is where the answer lands, whoever gave it: the tool call the prompt is gating gets a
/// `tool_result`. One signal for Allow, for Deny and for an answered question.
enum PromptResolution {
    /// `~/.claude/projects/<cwd with every slash turned into a dash>/<session>.jsonl`. The hook payload
    /// names it in `transcript_path`; this is the fallback for a payload that does not.
    static func transcriptURL(path: String?, cwd: String, sessionId: String) -> URL? {
        if let path, !path.isEmpty { return URL(fileURLWithPath: path) }
        guard !cwd.isEmpty, !sessionId.isEmpty else { return nil }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects/\(cwd.replacingOccurrences(of: "/", with: "-"))/\(sessionId).jsonl")
    }

    /// The newest call of `tool` in the real conversation, and whether its result is already in.
    /// Only `assistant` and `user` entries count: an `api-request-blob` entry replays the same ids, so
    /// reading those would let a request snapshot stand in for the conversation itself.
    static func lastCall(transcript: String, tool: String) -> (id: String, resolved: Bool)? {
        var call: String?
        var results: Set<String> = []
        for line in transcript.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = row["type"] as? String,
                  let blocks = (row["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for block in blocks {
                switch (type, block["type"] as? String) {
                case ("assistant", "tool_use"):
                    if block["name"] as? String == tool, let id = block["id"] as? String { call = id }
                case ("user", "tool_result"):
                    if let id = block["tool_use_id"] as? String { results.insert(id) }
                default:
                    break
                }
            }
        }
        guard let call else { return nil }
        return (call, results.contains(call))
    }

    /// What a scan should do with a card: `wait` while the call is still open or cannot be told apart from
    /// an older one, `watch` to latch on to the call this card is gating, `drop` once that call has an answer.
    enum Step: Equatable { case wait, watch(String), drop }

    /// The first look must find the call OPEN. A card whose newest call is already resolved the first time
    /// we look is one we cannot distinguish from an earlier call of the same tool, so it is never dropped
    /// on that evidence — the cost of guessing wrong is a live question vanishing from under the user.
    static func step(watched: String?, call: (id: String, resolved: Bool)?) -> Step {
        guard let call else { return .wait }
        guard let watched else { return call.resolved ? .wait : .watch(call.id) }
        return watched == call.id && call.resolved ? .drop : .wait
    }

    /// The last 64 KB. The call being gated is the newest thing in the file, and a transcript runs to
    /// megabytes. The window can open mid-line, so the first partial line is dropped rather than parsed.
    static func tail(of url: URL, bytes: UInt64 = 64 * 1024) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let truncated = size > bytes
        try? handle.seek(toOffset: truncated ? size - bytes : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard truncated, let newline = text.firstIndex(of: "\n") else { return text }
        return String(text[text.index(after: newline)...])
    }
}
