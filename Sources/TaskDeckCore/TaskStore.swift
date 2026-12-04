import Foundation

/// One task = one markdown note (human-facing, may live in a synced vault)
/// + one machine-local JSON (pane specs & layout, `Paths.machineStateDir`).
public struct TaskNote: Identifiable, Equatable {
    public var id: String // slug = filename without .md
    public var title: String
    public var status: String // "active" | "done"
    public var created: String?
    public var path: URL
    /// Manual lifecycle group from frontmatter: nil = normal flow,
    /// "waiting" = parked on external feedback (colleague / CI / review),
    /// "read" = seen, no reply needed yet, "needsyou" = review it,
    /// "longrun" = 長期運行, agents running for hours (sticky, see
    /// `GroupingRules.longRunGroup`).
    public var group: String?
    /// When the task entered its manual group (frontmatter `group_since`,
    /// "yyyy-MM-dd HH:mm"; legacy key `waiting_since` still read) — drives
    /// the >72h semi-archive and >30d auto-done buckets.
    public var groupSince: String?
    /// User-typed one-line status shown under the sidebar title (frontmatter
    /// `latest`), e.g. "07201822 等 QA". Free text, single line.
    public var statusLine: String? = nil
    /// Rename-proof identity (frontmatter `id`, a uuid stamped at creation).
    /// Panes/hooks tag sessions with this so attribution survives renames.
    public var permanentID: String? = nil
    /// High-priority lane marker (frontmatter `priority`). `main` means this
    /// is one of the user's current mainline tasks and should raise a prominent
    /// alert when its AI turn finishes.
    public var priority: String? = nil
    /// When this task entered `done`. New notes use frontmatter `archived_at`;
    /// `auto_archived` is accepted for compatibility. Legacy done notes had no
    /// archive stamp, so scan() supplies the file mtime as a best-effort
    /// fallback without rewriting the user's note.
    public var archivedAt: Date? = nil
    /// On the 置頂 shelf (frontmatter `pinned: true`, see
    /// `GroupingRules.pinnedKey`). Independent of `group`: a pinned task still
    /// visits AI 執行中 / 等你 and keeps its pin through the trip.
    public var isPinned: Bool = false

    public var isMainline: Bool { priority == "main" }
}

public enum TaskSortRules {
    /// Completed tasks are newest-archived first. The id tiebreaker makes the
    /// order deterministic when two tasks are archived in the same second.
    public static func archivedNewestFirst(_ lhs: TaskNote, _ rhs: TaskNote) -> Bool {
        let left = lhs.archivedAt ?? .distantPast
        let right = rhs.archivedAt ?? .distantPast
        if left != right { return left > right }
        return lhs.id < rhs.id
    }
}

public struct PaneSpec: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var kind: String // "shell" | "ai" | "command"
    public var team: String?
    public var sessionID: String?
    public var command: String?
    public var cwd: String?
    public var autoStart: Bool
    /// Extra CLI args for AI sessions (copied from TeamDef at creation).
    public var extraArgs: String?
    /// nil = main terminal grid; "side" = small pane stacked in the notes
    /// column (kept out of the grid's split layout entirely).
    public var location: String?
    /// The user's own name for the pane, shown by its tab and header instead
    /// of `title`; nil = `title`. Display only (`PaneLabelRules`): `title`
    /// stays what the daemon was told at spawn.
    public var customTitle: String?
    /// The AI account the user marks the pane with, display only
    /// (`PaneLabelRules`): nil = the default (`team` for an AI pane launched
    /// with one, else none); "" = explicitly none; otherwise a team id. Never
    /// read by `team` / `startCommand`, the task's `primaryTeam`, the AI
    /// Session 紀錄 or the account menus.
    public var teamLabel: String?
    /// The pane's own note, free text (`PaneNoteRules`): what this terminal
    /// is for, kept beside its name and label, and absent until written; nil
    /// = none. This is the source: the task note's 分頁紀錄 section only
    /// mirrors it (`PaneLog`). It lives with the spec — a rename or a relabel
    /// keeps it; closing the pane drops it here and leaves its last version
    /// in the section's 已關閉.
    public var note: String?

    public init(id: String = UUID().uuidString, title: String, kind: String,
                team: String? = nil, sessionID: String? = nil, command: String? = nil,
                cwd: String? = nil, autoStart: Bool = false, extraArgs: String? = nil,
                location: String? = nil, customTitle: String? = nil, teamLabel: String? = nil,
                note: String? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.team = team
        self.sessionID = sessionID
        self.command = command
        self.cwd = cwd
        self.autoStart = autoStart
        self.extraArgs = extraArgs
        self.location = location
        self.customTitle = customTitle
        self.teamLabel = teamLabel
        self.note = note
    }

    /// The command typed into a fresh interactive zsh for this pane.
    /// For claude-family AI panes the same line both resumes an existing
    /// conversation and starts a new one with a pre-recorded session id
    /// (`-r` fails fast when the uuid doesn't exist yet).
    public var startCommand: String? {
        switch kind {
        case "ai":
            guard let team else { return nil }
            let base = [team, extraArgs].compactMap { $0 }.joined(separator: " ")
            if let sid = sessionID {
                return "\(base) -r \(sid) || \(base) --session-id \(sid)"
            }
            return base
        case "command":
            return command
        default:
            return nil
        }
    }
}

public indirect enum LayoutNode: Codable, Equatable, Sendable {
    case pane(String) // specID
    case split(axis: String, ratio: Double, a: LayoutNode, b: LayoutNode) // axis: "h" side-by-side | "v" stacked
}

public enum LayoutOps {
    public static func contains(_ n: LayoutNode, _ id: String) -> Bool {
        switch n {
        case .pane(let p): return p == id
        case .split(_, _, let a, let b): return contains(a, id) || contains(b, id)
        }
    }

    public static func insertSplit(_ n: LayoutNode, target: String, axis: String, newPane: String) -> LayoutNode {
        switch n {
        case .pane(let p):
            return p == target ? .split(axis: axis, ratio: 0.5, a: n, b: .pane(newPane)) : n
        case .split(let ax, let r, let a, let b):
            return .split(axis: ax, ratio: r,
                          a: insertSplit(a, target: target, axis: axis, newPane: newPane),
                          b: insertSplit(b, target: target, axis: axis, newPane: newPane))
        }
    }

    /// `insertSplit`, with the new pane in the FIRST half: it comes right
    /// before `target` in layout (tab) order.
    public static func insertSplitBefore(_ n: LayoutNode, target: String, axis: String,
                                         newPane: String) -> LayoutNode {
        switch n {
        case .pane(let p):
            return p == target ? .split(axis: axis, ratio: 0.5, a: .pane(newPane), b: n) : n
        case .split(let ax, let r, let a, let b):
            return .split(axis: ax, ratio: r,
                          a: insertSplitBefore(a, target: target, axis: axis, newPane: newPane),
                          b: insertSplitBefore(b, target: target, axis: axis, newPane: newPane))
        }
    }

    public static func remove(_ n: LayoutNode, target: String) -> LayoutNode? {
        switch n {
        case .pane(let p):
            return p == target ? nil : n
        case .split(let ax, let r, let a, let b):
            let na = remove(a, target: target)
            let nb = remove(b, target: target)
            if let na, let nb { return .split(axis: ax, ratio: r, a: na, b: nb) }
            return na ?? nb
        }
    }

    public static func ratio(_ n: LayoutNode, at path: [Bool]) -> Double {
        guard case .split(_, let r, let a, let b) = n else { return 0.5 }
        if path.isEmpty { return r }
        return ratio(path[0] ? b : a, at: Array(path.dropFirst()))
    }

    public static func setRatio(_ n: LayoutNode, at path: [Bool], to newRatio: Double) -> LayoutNode {
        guard case .split(let ax, let r, let a, let b) = n else { return n }
        if path.isEmpty { return .split(axis: ax, ratio: newRatio, a: a, b: b) }
        if path[0] { return .split(axis: ax, ratio: r, a: a, b: setRatio(b, at: Array(path.dropFirst()), to: newRatio)) }
        return .split(axis: ax, ratio: r, a: setRatio(a, at: Array(path.dropFirst()), to: newRatio), b: b)
    }

    public static func paneIDs(_ n: LayoutNode) -> [String] {
        switch n {
        case .pane(let p): return [p]
        case .split(_, _, let a, let b): return paneIDs(a) + paneIDs(b)
        }
    }
}

public struct TaskMachineState: Codable, Equatable, Sendable {
    public var panes: [PaneSpec]
    public var layout: LayoutNode?
    public var primaryTeam: String?
    /// CDP window ids of the Chrome windows tied to this task (opened by
    /// "open resources" or picked at snapshot time) — snapshots preselect
    /// them and "close resource windows" targets exactly these. Best-effort:
    /// ids don't survive a Chrome restart; the picker is the fallback.
    /// (`chromeWindowID` is the pre-multi-select spelling, kept for decode
    /// compatibility.)
    public var chromeWindowID: Int?
    public var chromeWindowIDs: [Int]?
    /// How the grid shows its terminals: nil = split (分割, the original
    /// look); `TerminalTabRules.tabsMode` = one at a time behind a tab strip
    /// (分頁). Optional and absent while split, so a split task's file is
    /// exactly what it was before tab mode existed.
    public var viewMode: String?
    /// The grid pane on show in tab mode (a spec id). nil or stale = the first
    /// tab (`TerminalTabRules.selected`); cleared when the task goes back to
    /// split.
    public var activeTab: String?
    /// The AI accounts the task shows when picked by hand (固定顯示, team ids
    /// in order); nil = automatic, every account its open AI conversations run
    /// (`TaskAccountRules`). Absent until pinned, so every task starts — and an
    /// existing file decodes — automatic. `primaryTeam` above, the old manual
    /// account, is kept as written but no longer read.
    public var pinnedTeams: [String]?

    public var rememberedChromeWindows: [Int] {
        chromeWindowIDs ?? chromeWindowID.map { [$0] } ?? []
    }

    public var isTabMode: Bool { viewMode == TerminalTabRules.tabsMode }

    public init() {
        panes = []
        layout = nil
        primaryTeam = nil
        chromeWindowID = nil
        chromeWindowIDs = nil
        viewMode = nil
        activeTab = nil
        pinnedTeams = nil
    }
}

public final class TaskStore {
    public let dir: URL

    private static let archiveDateFormatters: [DateFormatter] = {
        ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"].map { format in
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = format
            return df
        }
    }()

    public init(dir: URL) {
        self.dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // MARK: - Notes

    public func scan() -> [TaskNote] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        var out: [TaskNote] = []
        for url in items where url.pathExtension == "md" {
            let slug = url.deletingPathExtension().lastPathComponent
            if slug.uppercased() == "README" { continue }
            let text = cachedRead(slug) // mtime-cached: unchanged notes cost a stat
            let fm = Self.frontmatter(text)
            let status = fm["status"] ?? "active"
            let archiveStamp = fm["archived_at"] ?? fm["auto_archived"]
            let exactArchiveDate = archiveStamp.flatMap { stamp in
                Self.archiveDateFormatters.lazy.compactMap { $0.date(from: stamp) }.first
            }
            out.append(TaskNote(id: slug,
                                title: Self.h1(text) ?? slug,
                                status: status,
                                created: fm["created"],
                                path: url,
                                group: fm["group"],
                                groupSince: fm["group_since"] ?? fm["waiting_since"],
                                statusLine: fm["latest"],
                                permanentID: fm["id"],
                                priority: fm["priority"],
                                archivedAt: exactArchiveDate
                                    ?? (status == "done" ? mtime(url) : nil),
                                isPinned: fm[GroupingRules.pinnedKey] == "true"))
        }
        out.sort { a, b in
            if a.status != b.status { return a.status == "active" }
            return (a.created ?? "") > (b.created ?? "")
        }
        return out
    }

    public func noteURL(_ slug: String) -> URL { dir.appendingPathComponent(slug + ".md") }

    public func read(_ slug: String) -> String {
        (try? String(contentsOf: noteURL(slug), encoding: .utf8)) ?? ""
    }

    // mtime-keyed caches: the 20s status sweep + every rescan used to re-read
    // and re-parse EVERY note and machine-state file from disk each pass, on
    // the main thread. A stat() per file replaces a full read when unchanged.
    private var readCache: [String: (mtime: Date, text: String)] = [:]
    private var machineCache: [String: (mtime: Date, state: TaskMachineState)] = [:]

    private func mtime(_ url: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            ?? .distantPast
    }

    /// read(), but served from cache while the file's mtime is unchanged.
    /// For aggregate/derived paths (scan, session gathering); direct edits
    /// keep using read() for an always-fresh view.
    public func cachedRead(_ slug: String) -> String {
        let m = mtime(noteURL(slug))
        if let c = readCache[slug], c.mtime == m { return c.text }
        let t = read(slug)
        readCache[slug] = (m, t)
        return t
    }

    /// machineState(), mtime-cached (same rationale as cachedRead).
    public func cachedMachineState(_ slug: String) -> TaskMachineState {
        let url = Paths.machineStateDir.appendingPathComponent(slug + ".json")
        let m = mtime(url)
        if let c = machineCache[slug], c.mtime == m { return c.state }
        let s = machineState(slug)
        machineCache[slug] = (m, s)
        return s
    }

    private func invalidateCaches(_ slug: String) {
        readCache.removeValue(forKey: slug)
        machineCache.removeValue(forKey: slug)
    }

    /// false = the file system refused (logged); the file is as it was.
    @discardableResult
    public func write(_ slug: String, _ text: String) -> Bool {
        // Atomic: the note is the source of truth and lives in a synced vault —
        // a torn/half write here would be propagated to other machines. Better
        // to keep the last good file than emit a truncated one.
        defer { invalidateCaches(slug) }
        do {
            try Data(text.utf8).write(to: noteURL(slug), options: .atomic)
            return true
        } catch {
            NSLog("TaskDeck: note write failed for \(slug): \(error)")
            return false
        }
    }

    /// Preserve an externally-edited version that would otherwise be
    /// overwritten by an in-app save (both sides changed since the last sync).
    /// Lands in `<tasksDir>/conflicts/` — inside the synced vault so it's
    /// findable in Obsidian, but not scanned as a sidebar task.
    public func writeConflictCopy(_ slug: String, _ diskText: String) {
        let df = DateFormatter()
        df.dateFormat = "yyMMdd-HHmmss"
        let d = dir.appendingPathComponent("conflicts", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let url = d.appendingPathComponent("\(slug)-\(df.string(from: Date())).md")
        do {
            try diskText.data(using: .utf8)?.write(to: url, options: .atomic)
            NSLog("TaskDeck: concurrent edit on \(slug) — external version preserved at conflicts/\(url.lastPathComponent)")
        } catch {
            NSLog("TaskDeck: FAILED to preserve conflict copy for \(slug): \(error)")
        }
    }

    public func create(named name: String?) -> String {
        var slug = sanitize(name ?? "")
        if slug.isEmpty {
            let df = DateFormatter()
            df.dateFormat = "MMdd-HHmm"
            slug = "t-" + df.string(from: Date())
        }
        var final = slug
        var n = 2
        while FileManager.default.fileExists(atPath: noteURL(final).path) {
            final = "\(slug)-\(n)"
            n += 1
        }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        var text = template(title: final, created: df.string(from: Date()))
        // Permanent identity: slugs are unique (filesystem dedupe) but
        // change on rename; the frontmatter id survives everything.
        text = Self.setFrontmatterValue(text, key: "id", value: UUID().uuidString.lowercased())
        write(final, text)
        return final
    }

    public func rename(_ slug: String, to newNameRaw: String) -> String? {
        let newSlug = sanitize(newNameRaw)
        guard !newSlug.isEmpty, newSlug != slug else { return nil }
        guard newSlug.uppercased() != "README", newSlug != "conflicts" else { return nil } // reserved
        guard !FileManager.default.fileExists(atPath: noteURL(newSlug).path) else { return nil }
        var text = read(slug)
        // An empty read of an EXISTING note = failed read; renaming would
        // recreate the note as empty. Bail out instead.
        guard !text.isEmpty || !FileManager.default.fileExists(atPath: noteURL(slug).path) else {
            NSLog("TaskDeck: rename aborted — could not read \(slug)")
            return nil
        }
        if let r = text.range(of: "(?m)^# .*$", options: .regularExpression) {
            text = text.replacingCharacters(in: r, with: "# \(newSlug)")
        }
        // If the note move fails (vault lock, permissions, sync race), do NOT
        // switch app state to a slug with no backing file — report failure.
        do { try FileManager.default.moveItem(at: noteURL(slug), to: noteURL(newSlug)) }
        catch { NSLog("TaskDeck: rename \(slug)→\(newSlug) failed: \(error)"); return nil }
        write(newSlug, text)
        let old = Paths.machineStateDir.appendingPathComponent(slug + ".json")
        let new = Paths.machineStateDir.appendingPathComponent(newSlug + ".json")
        try? FileManager.default.moveItem(at: old, to: new) // best-effort; regenerates if lost
        invalidateCaches(slug)
        invalidateCaches(newSlug)
        return newSlug
    }

    private func sanitize(_ s: String) -> String {
        s.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func template(title: String, created: String) -> String {
        if let t = try? String(contentsOf: Paths.templateFile, encoding: .utf8) {
            return t.replacingOccurrences(of: "{title}", with: title)
                .replacingOccurrences(of: "{created}", with: created)
        }
        return """
        ---
        status: active
        created: \(created)
        ---

        # \(title)

        """
    }

    // MARK: - Frontmatter & sections

    public static func frontmatter(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        let lines = text.components(separatedBy: "\n")
        guard lines.first == "---" else { return out }
        for line in lines.dropFirst() {
            if line == "---" { break }
            if let i = line.firstIndex(of: ":") {
                let k = String(line[..<i]).trimmingCharacters(in: .whitespaces)
                let v = String(line[line.index(after: i)...]).trimmingCharacters(in: .whitespaces)
                if out[k] == nil { out[k] = v }
            }
        }
        return out
    }

    public static func h1(_ text: String) -> String? {
        for line in text.components(separatedBy: "\n") where line.hasPrefix("# ") {
            return String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// Remove a frontmatter key (line) entirely. No-op when absent.
    public static func removeFrontmatterKey(_ text: String, key: String) -> String {
        guard text.hasPrefix("---\n") else { return text }
        let pattern = "(?m)^\(NSRegularExpression.escapedPattern(for: key)): .*\n"
        if let close = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 4) ..< text.endIndex),
           let line = text.range(of: pattern, options: .regularExpression,
                                 range: text.startIndex ..< close.upperBound) {
            var t = text
            t.removeSubrange(line)
            return t
        }
        return text
    }

    public static func setFrontmatterValue(_ text: String, key: String, value: String) -> String {
        // Only rewrite an existing key INSIDE the frontmatter block, never a
        // look-alike line in the free-text body (mirrors removeFrontmatterKey).
        let pattern = "(?m)^\(NSRegularExpression.escapedPattern(for: key)): .*$"
        if text.hasPrefix("---\n"),
           let close = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 4) ..< text.endIndex),
           let r = text.range(of: pattern, options: .regularExpression,
                              range: text.startIndex ..< close.upperBound) {
            return text.replacingCharacters(in: r, with: "\(key): \(value)")
        }
        if text.hasPrefix("---\n") {
            return text.replacingOccurrences(of: "---\n", with: "---\n\(key): \(value)\n", range: text.startIndex ..< text.index(text.startIndex, offsetBy: 4))
        }
        return "---\n\(key): \(value)\n---\n\n" + text
    }

    /// Canonical lifecycle mutation shared by open/closed and manual/automatic
    /// archive paths. A manual archive clears a stale automatic marker so the
    /// frontmatter keeps describing the current archive event.
    public static func markArchived(_ text: String, at stamp: String,
                                    automatic: Bool = false) -> String {
        var updated = setFrontmatterValue(text, key: "status", value: "done")
        updated = setFrontmatterValue(updated, key: "archived_at", value: stamp)
        if automatic {
            updated = setFrontmatterValue(updated, key: "auto_archived", value: stamp)
        } else {
            updated = removeFrontmatterKey(updated, key: "auto_archived")
        }
        return updated
    }

    /// Reactivate a completed task. For a formerly auto-archived task, also
    /// clear the stale parking state that made it >30d quiet; otherwise the
    /// next sweep would archive it again immediately.
    public static func markActive(_ text: String) -> String {
        let wasAutoArchived = frontmatter(text)["auto_archived"] != nil
        var updated = setFrontmatterValue(text, key: "status", value: "active")
        updated = removeFrontmatterKey(updated, key: "archived_at")
        guard wasAutoArchived else { return updated }
        updated = removeFrontmatterKey(updated, key: "auto_archived")
        updated = removeFrontmatterKey(updated, key: "group")
        updated = removeFrontmatterKey(updated, key: "group_since")
        return removeFrontmatterKey(updated, key: "waiting_since")
    }

    // MARK: - Status line & history

    /// Timestamp for an auto-stamped status entry, matching James's manual
    /// habit "YYMMDDHHmm" (e.g. 2607221046). `now` injected for testability.
    public static func statusStamp(_ now: Date = Date()) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyMMddHHmm"
        return df.string(from: now)
    }

    /// A status entry already carrying a leading timestamp token (8–14
    /// digits, like a manually typed "2607221046 …")? Then it's used as-is;
    /// otherwise the caller auto-prepends `statusStamp()`.
    public static func statusHasStamp(_ raw: String) -> Bool {
        raw.range(of: "^\\d{8,14}(\\s|$)", options: .regularExpression) != nil
    }

    /// The text of a status entry with any leading timestamp stripped — used
    /// to dedupe re-commits (same text, ignore the stamp).
    public static func statusText(_ entry: String) -> String {
        entry.replacingOccurrences(of: "^\\d{8,14}\\s+", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Prepend a status entry (newest on top) to the note's `## 狀態` log,
    /// creating the section in the structured top area (below the manifest,
    /// before free-form notes) when absent.
    public static func prependStatusLog(_ text: String, entry: String) -> String {
        let bullet = "- " + entry
        if let h = text.range(of: "(?mi)^##[ \\t]+狀態[ \\t]*$", options: .regularExpression) {
            let afterHeading = text.range(of: "\n", range: h.upperBound ..< text.endIndex)?.upperBound
                ?? text.endIndex
            var t = text
            t.insert(contentsOf: "\n" + bullet, at: afterHeading)
            return t
        }
        let anchor = ResourceOps.resourcesInsertionPoint(text)
        var t = text
        var block = "\n## 狀態\n\n\(bullet)\n"
        if anchor == t.startIndex {
            block.removeFirst()
        } else if t[t.index(before: anchor)] != "\n" {
            block = "\n" + block
        }
        t.insert(contentsOf: block, at: anchor)
        return t
    }

    /// Replace the first `- old` bullet in the `## 狀態` log with `- new` —
    /// used to edit a status in place (e.g. correcting its timestamp) instead
    /// of stacking a near-duplicate entry. Returns nil if `old` isn't a whole
    /// bullet line in the log (caller then falls back to prepending).
    public static func replaceStatusLogEntry(_ text: String, old: String, new: String) -> String? {
        guard let h = text.range(of: "(?mi)^##[ \\t]+狀態[ \\t]*$", options: .regularExpression) else {
            return nil
        }
        let start = h.upperBound
        let end = text.range(of: "(?m)^#{1,6}[ \\t]", options: .regularExpression,
                             range: start ..< text.endIndex)?.lowerBound ?? text.endIndex
        guard let r = text.range(of: "- " + old, range: start ..< end) else { return nil }
        // Whole-line match: preceded by a newline, followed by newline or EOF.
        guard r.lowerBound == text.startIndex || text[text.index(before: r.lowerBound)] == "\n",
              r.upperBound == text.endIndex || text[r.upperBound] == "\n" else { return nil }
        var t = text
        t.replaceSubrange(r, with: "- " + new)
        return t
    }

    /// All status entries from the `## 狀態` log, newest first (as stored).
    public static func statusHistory(_ text: String) -> [String] {
        guard let h = text.range(of: "(?mi)^##[ \\t]+狀態[ \\t]*$", options: .regularExpression) else {
            return []
        }
        let start = h.upperBound
        let end = text.range(of: "(?m)^#{1,6}[ \\t]", options: .regularExpression,
                             range: start ..< text.endIndex)?.lowerBound ?? text.endIndex
        return text[start ..< end]
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- ") }
            .map { String($0.dropFirst(2)) }
    }

    /// Record a session line in the note's top manifest block: right after
    /// the H1 (or frontmatter), a run of `- …` list lines closed by a `---`
    /// rule, with free-form notes below. Creates the block when absent:
    ///
    ///     # title
    ///
    ///     - claude3 6f0e…
    ///
    ///     ---
    public static func appendSessionLine(_ text: String, line: String) -> String {
        var t = text
        let anchor: String.Index
        if let h1 = t.range(of: "(?m)^# .*$", options: .regularExpression) {
            anchor = h1.upperBound
        } else if t.hasPrefix("---\n"), let close = t.range(of: "\n---\n") {
            anchor = close.upperBound
        } else {
            anchor = t.startIndex
        }
        if let divider = t.range(of: "(?m)^---[ \\t]*$", options: .regularExpression, range: anchor ..< t.endIndex) {
            let between = String(t[anchor ..< divider.lowerBound])
            let isManifest = between.split(separator: "\n", omittingEmptySubsequences: false)
                .allSatisfy {
                    let l = $0.trimmingCharacters(in: .whitespaces)
                    return l.isEmpty || l.hasPrefix("- ")
                }
            if isManifest {
                var lines = between.split(separator: "\n").map(String.init)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                lines.append(line)
                t.replaceSubrange(anchor ..< divider.lowerBound,
                                  with: "\n\n" + lines.joined(separator: "\n") + "\n\n")
                return t
            }
        }
        t.insert(contentsOf: "\n\n\(line)\n\n---\n", at: anchor)
        return t
    }

    /// The `- …` lines of the top session-manifest block (empty when the
    /// note has no block).
    public static func manifestLines(_ text: String) -> [String] {
        let anchor: String.Index
        if let h1 = text.range(of: "(?m)^# .*$", options: .regularExpression) {
            anchor = h1.upperBound
        } else if text.hasPrefix("---\n"), let close = text.range(of: "\n---\n") {
            anchor = close.upperBound
        } else {
            anchor = text.startIndex
        }
        guard let divider = text.range(of: "(?m)^---[ \\t]*$", options: .regularExpression,
                                       range: anchor ..< text.endIndex) else { return [] }
        return text[anchor ..< divider.lowerBound]
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- ") }
    }

    /// Marker the retired two-way merge guard appended to rescued lines.
    /// Never written any more; still stripped when comparing or rewriting so
    /// notes from before 261110 compare equal to their clean form.
    static let legacyRescueMarker = "←自動保留"

    /// One entry of the session-manifest block. Two shapes are accepted:
    ///
    ///     - claude3 6f0e…                         (legacy, before 261110)
    ///     - 2611101530 claude3 6f0e… 拆 PR 的討論   (dated, optional remark)
    ///
    /// `stamp` is the `yyMMddHHmm` the line was recorded (nil on legacy
    /// lines, which are never back-filled). `remark` is free text after the id.
    public struct SessionRecord: Equatable, Sendable {
        public var stamp: String?
        public var team: String
        public var sid: String
        public var remark: String

        public init(stamp: String?, team: String, sid: String, remark: String = "") {
            self.stamp = stamp
            self.team = team
            self.sid = sid
            self.remark = remark
        }

        /// The canonical `- …` line for this record.
        public var line: String {
            var parts = ["-"]
            if let stamp { parts.append(stamp) }
            parts.append(team)
            parts.append(sid)
            if !remark.isEmpty { parts.append(remark) }
            return parts.joined(separator: " ")
        }
    }

    // `- [stamp] team sid [remark]`. The id must be a whole token: a Claude
    // uuid (dashes optional) or an OpenCode `ses_…` id, so half-typed or
    // run-together lines ("- claude-ext2", "…4062- claude-ext2") don't parse.
    private static let sessionRecordRE = try! NSRegularExpression(
        pattern: "^-[ \\t]+(?:(\\d{8,14})[ \\t]+)?(\\S+)[ \\t]+"
            + "([0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}|ses_[0-9A-Za-z]+)"
            + "(?:[ \\t]+(.*))?$"
    )

    /// Parse one manifest line; nil when it isn't a session record.
    public static func parseSessionRecord(_ raw: String) -> SessionRecord? {
        let line = raw.replacingOccurrences(of: legacyRescueMarker, with: "")
            .trimmingCharacters(in: .whitespaces)
        let ns = NSRange(line.startIndex ..< line.endIndex, in: line)
        guard let m = sessionRecordRE.firstMatch(in: line, range: ns) else { return nil }
        func group(_ i: Int) -> String? {
            Range(m.range(at: i), in: line).map { String(line[$0]) }
        }
        guard let team = group(2), let sid = group(3) else { return nil }
        return SessionRecord(
            stamp: group(1), team: team, sid: sid,
            remark: (group(4) ?? "").trimmingCharacters(in: .whitespaces)
        )
    }

    /// The parsed session records of the manifest block, in note order.
    public static func sessionRecords(_ text: String) -> [SessionRecord] {
        manifestLines(text).compactMap(parseSessionRecord)
    }

    /// A new dated manifest line (remark flattened to one line).
    public static func sessionLine(team: String, sid: String, remark: String = "",
                                   at date: Date = Date()) -> String {
        SessionRecord(stamp: statusStamp(date), team: team, sid: sid,
                      remark: oneLine(remark)).line
    }

    private static func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    public enum SessionRecordResult: Equatable, Sendable {
        /// The session was not listed; a new dated line was appended.
        case added
        /// The session is the last record (the one in use); its remark was
        /// set to the new one.
        case remarkUpdated
        /// The session is the last record and there was no remark to write.
        case alreadyRecorded
        /// The session is listed only above the last record (the user moved
        /// back to it): a new dated line was appended, earlier lines untouched.
        case switchedBack
    }

    /// Where a session stands in the manifest block, which decides what
    /// recording it does (`recordSession`). The block is a timeline of
    /// account switches; its last session record is the session in use.
    public enum SessionPosition: Equatable, Sendable {
        /// Not listed.
        case notListed
        /// The last session record: the session in use.
        case latest
        /// Listed only above the last session record.
        case earlier
    }

    public static func sessionPosition(_ text: String, sid: String) -> SessionPosition {
        position(of: sid, in: manifestRecordLines(text).map { $0.record })
    }

    private static func position(of sid: String, in records: [SessionRecord]) -> SessionPosition {
        let key = sid.lowercased()
        if records.last?.sid.lowercased() == key { return .latest }
        return records.contains { $0.sid.lowercased() == key } ? .earlier : .notListed
    }

    /// Record a session in the manifest block — the "記到 AI Session 紀錄"
    /// action. The block is a timeline (when one account runs out of quota
    /// the task moves to another session, and may later move back), so:
    /// - the last record, the session in use, is never listed twice: a remark
    ///   replaces its remark (stamp and team stay as written); without one,
    ///   the note is returned unchanged;
    /// - a session listed only above it is a switch back: a new dated line is
    ///   appended at the bottom, and every earlier line, remark included,
    ///   stays as written;
    /// - a session not listed is appended.
    /// The app's automatic recording (a new AI pane, a rebind) only passes ids
    /// the block lacks, so it keeps one line per session.
    public static func recordSession(_ text: String, team: String, sid: String,
                                     remark: String = "",
                                     at date: Date = Date()) -> (text: String, result: SessionRecordResult) {
        let remark = oneLine(remark)
        let records = manifestRecordLines(text)
        let pos = position(of: sid, in: records.map { $0.record })
        if pos == .latest, let last = records.last {
            guard !remark.isEmpty else { return (text, .alreadyRecorded) }
            var record = last.record
            record.remark = remark
            var t = text
            t.replaceSubrange(last.range, with: record.line)
            return (t, .remarkUpdated)
        }
        let line = sessionLine(team: team, sid: sid, remark: remark, at: date)
        return (appendSessionLine(text, line: line), pos == .earlier ? .switchedBack : .added)
    }

    /// Every session record of the manifest block, in note order, with its
    /// line's range (whole line, no newline). Bullets that aren't session
    /// records (free notes, half-typed lines) are skipped, so the last entry
    /// is the last session record even when free text follows it.
    private static func manifestRecordLines(
        _ text: String
    ) -> [(range: Range<String.Index>, record: SessionRecord)] {
        let anchor: String.Index
        if let h1 = text.range(of: "(?m)^# .*$", options: .regularExpression) {
            anchor = h1.upperBound
        } else if text.hasPrefix("---\n"), let close = text.range(of: "\n---\n") {
            anchor = close.upperBound
        } else {
            anchor = text.startIndex
        }
        guard let divider = text.range(of: "(?m)^---[ \\t]*$", options: .regularExpression,
                                       range: anchor ..< text.endIndex) else { return [] }
        var out: [(range: Range<String.Index>, record: SessionRecord)] = []
        var lineStart = anchor
        while lineStart < divider.lowerBound {
            let lineEnd = text.range(of: "\n", range: lineStart ..< divider.lowerBound)?.lowerBound
                ?? divider.lowerBound
            let raw = String(text[lineStart ..< lineEnd])
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- "), let record = parseSessionRecord(trimmed) {
                out.append((lineStart ..< lineEnd, record))
            }
            guard lineEnd < divider.lowerBound else { break }
            lineStart = text.index(after: lineEnd)
        }
        return out
    }

    /// Session-id loss guard, three-way: before the in-memory note overwrites
    /// disk, re-append a manifest line only when it is on disk, missing from
    /// memory, AND absent from `base` (the text this window last synced with
    /// disk) — i.e. something else (vault sync from another Mac, Obsidian, a
    /// second instance) ADDED it since we last looked.
    ///
    /// A line that is in `base` but gone from memory was changed or deleted
    /// by the user in the app, and stays that way. (The old two-way guard
    /// could not tell the difference: every half-typed version of a line that
    /// an autosave had caught came back marked "←自動保留".) Idempotent.
    ///
    /// A disk record that memory already holds under another spelling is not
    /// re-added. A dated line is the same entry when memory has a line with
    /// the same session AND stamp (its remark edited elsewhere); a legacy line
    /// (no stamp) when memory lists the session at all. Matching on the
    /// session alone would swallow a switch back recorded elsewhere: the same
    /// session again under a new stamp (see `recordSession`).
    public static func mergeManifestLines(disk: String, into memory: String,
                                          base: String) -> String {
        func normalize(_ s: String) -> String {
            s.replacingOccurrences(of: legacyRescueMarker, with: "")
                .trimmingCharacters(in: .whitespaces)
        }
        let baseLines = Set(manifestLines(base).map(normalize))
        var out = memory
        for line in manifestLines(disk).map(normalize) where !baseLines.contains(line) {
            let have = manifestLines(out)
            guard !have.map(normalize).contains(line) else { continue }
            if let record = parseSessionRecord(line) {
                let sid = record.sid.lowercased()
                let represented = have.contains { raw in
                    guard let mine = parseSessionRecord(raw), mine.sid.lowercased() == sid else {
                        return false
                    }
                    return record.stamp == nil || mine.stamp == record.stamp
                }
                if represented { continue }
            }
            out = appendSessionLine(out, line: line)
        }
        return out
    }

    // MARK: - Machine state

    public func machineState(_ slug: String) -> TaskMachineState {
        let url = Paths.machineStateDir.appendingPathComponent(slug + ".json")
        guard let d = try? Data(contentsOf: url) else { return TaskMachineState() }
        if let s = try? JSONDecoder().decode(TaskMachineState.self, from: d) { return s }
        // Corrupt state file: preserve it for forensics BEFORE the next save
        // overwrites it with a fresh empty state (pane specs/layout otherwise
        // vanish untraceably).
        let df = DateFormatter()
        df.dateFormat = "yyMMdd-HHmmss"
        let backup = url.deletingPathExtension()
            .appendingPathExtension("corrupt-\(df.string(from: Date())).json")
        try? FileManager.default.copyItem(at: url, to: backup)
        NSLog("TaskDeck: machine state for \(slug) undecodable — backed up as \(backup.lastPathComponent)")
        return TaskMachineState()
    }

    public func saveMachineState(_ slug: String, _ s: TaskMachineState) {
        let url = Paths.machineStateDir.appendingPathComponent(slug + ".json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do { try (try? enc.encode(s))?.write(to: url, options: .atomic) }
        catch { NSLog("TaskDeck: machine-state write failed for \(slug): \(error)") }
        invalidateCaches(slug)
    }
}
