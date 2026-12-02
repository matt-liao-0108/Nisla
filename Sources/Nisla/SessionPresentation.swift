import Foundation

/// Classify provenance, never titles or message text: a user may name a normal
/// conversation "Guardian review". Unknown metadata remains visible.
enum SessionProvenance {
    static func classify(_ metadata: [String: Any]) -> (kind: CodexSessionKind?, parent: String?) {
        let source = metadata["source"] ?? metadata["thread_source"] ?? metadata["threadSource"]
        let subagent = (source as? [String: Any])?["subagent"] as? [String: Any]
        let spawn = subagent?["thread_spawn"] as? [String: Any]
        let parent = (metadata["parent_thread_id"] ?? metadata["parentThreadId"] ?? spawn?["parent_thread_id"]) as? String
        let parentID = parent.flatMap { $0.isEmpty ? nil : $0 }
        if let source = source as? [String: Any], let subagent = source["subagent"] {
            let kind = (subagent as? [String: Any])?["other"] as? String ?? subagent as? String
            return (kind == "guardian" || kind == "review" ? .review : .subagent, parentID)
        }
        if let source = source as? String {
            if ["guardian", "review", "subagent_review"].contains(source) { return (.review, parentID) }
            if source == "subagent" || source.hasPrefix("subagent_") { return (.subagent, parentID) }
        }
        return (parentID == nil ? nil : .subagent, parentID)
    }

    static func read(_ url: URL) -> (kind: CodexSessionKind?, parent: String?) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return (nil, nil) }
        defer { try? file.close() }
        var data = Data()
        // Only read the first metadata record, bounded even for malformed logs.
        while data.count < 2_097_152, let chunk = try? file.read(upToCount: 65_536), !chunk.isEmpty {
            data.append(chunk)
            if let newline = data.firstIndex(of: 10) { data = Data(data[..<newline]); break }
        }
        guard let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              row["type"] as? String == "session_meta", let metadata = row["payload"] as? [String: Any] else { return (nil, nil) }
        return classify(metadata)
    }

    static func enriched(_ session: CodexSession, local: [CodexSession]) -> CodexSession {
        guard let known = local.first(where: { $0.id == session.id }) else { return session }
        var value = session
        value.internalKind = value.internalKind ?? known.internalKind
        value.parentThreadID = value.parentThreadID ?? known.parentThreadID
        value.sourcePath = value.sourcePath ?? known.sourcePath
        return value
    }
}

/// Presentation only. A model's "allow" result is never an approval action.
struct ReviewSummary: Equatable {
    let risk: String
    let authorization: String
    let outcome: String
    let rationale: String
    static func parse(_ text: String) -> Self? {
        guard text.utf8.count <= 262_144, let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let risk = value["risk_level"] as? String, ["low", "medium", "high", "unknown"].contains(risk),
              let authorization = value["user_authorization"] as? String,
              ["low", "medium", "high", "unknown"].contains(authorization),
              let outcome = value["outcome"] as? String, ["allow", "deny", "ask", "reject"].contains(outcome),
              let rationale = value["rationale"] as? String else { return nil }
        return Self(risk: risk, authorization: authorization, outcome: outcome, rationale: rationale)
    }
    var riskLabel: String { switch risk { case "low": "低风险"; case "medium": "中风险"; case "high": "高风险"; default: "风险未知" } }
    var outcomeLabel: String { switch outcome { case "allow": "允许"; case "deny", "reject": "拒绝"; default: "需确认" } }
    var authorizationLabel: String { switch authorization { case "low": "授权依据较弱"; case "medium": "部分授权"; case "high": "授权明确"; default: "授权未知" } }
}

/// Local metadata only. The database is optional and opened read-only; older
/// installations continue to use the JSONL scan when its schema is unavailable.
enum CodexSessionCatalog {
    static func merge(local: [CodexSession], remote: [CodexSession]) -> [CodexSession] {
        var values = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for session in remote {
            if let known = values[session.id] {
                var merged = SessionProvenance.enriched(session, local: [known])
                if !known.title.isEmpty { merged = CodexSession(id: merged.id, title: known.title,
                    project: known.project == "本机会话" || known.project.isEmpty ? merged.project : known.project,
                    modifiedAt: known.modifiedAt, isRunning: merged.isRunning,
                    sourcePath: merged.sourcePath, internalKind: merged.internalKind, parentThreadID: merged.parentThreadID) }
                values[session.id] = merged
            } else { values[session.id] = session }
        }
        return values.values.sorted { $0.modifiedAt == $1.modifiedAt ? $0.id < $1.id : $0.modifiedAt > $1.modifiedAt }
    }

    static func matches(_ session: CodexSession, query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || [session.title, session.project, session.id].contains { $0.localizedCaseInsensitiveContains(term) }
    }

    static func read(home: URL) -> [CodexSession] {
        let root = home.appendingPathComponent(".codex")
        let databases = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("state_") && $0.pathExtension == "sqlite" }
            .sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
        for database in databases {
          for titleExpression in ["COALESCE(NULLIF(name, ''), title)", "title"] {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            process.arguments = ["-readonly", "-json", database.path,
                "SELECT id, substr(\(titleExpression),1,512) AS title, cwd, updated_at, source, rollout_path FROM threads WHERE archived = 0 ORDER BY updated_at DESC LIMIT 1000;"]
            process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { continue }
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: deadline)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit(); deadline.cancel()
            guard process.terminationStatus == 0,
                  let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { continue }
            return rows.compactMap { row in
                guard let id = row["id"] as? String else { return nil }
                var metadata = row
                if let source = row["source"] as? String, let bytes = source.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: bytes) { metadata["source"] = object }
                let provenance = SessionProvenance.classify(metadata)
                return CodexSession(id: id, title: row["title"] as? String ?? "Codex 会话",
                    project: row["cwd"] as? String ?? "", modifiedAt: Date(timeIntervalSince1970: (row["updated_at"] as? NSNumber)?.doubleValue ?? 0),
                    isRunning: false, sourcePath: row["rollout_path"] as? String,
                    internalKind: provenance.kind, parentThreadID: provenance.parent)
            }
          }
        }
        return []
    }
}
