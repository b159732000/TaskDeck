import Foundation

/// 重新打開關掉的分頁 (James 2026-12-04: 「能不能加一個功能把過去開過、後來關掉的 tab
/// 重新打開來？如果有記錄到正確的 tab 在執行的 AI Session，就自動還原」).
///
/// What can be reopened, newest first, comes from two places:
/// - the archive this Mac keeps, `Paths.closedTabsDir/<task permanent id>.json`
///   (`Archive`): `TaskSession.closePane` — the one path that takes a pane out
///   of a task — adds every closed tab worth restoring with its whole
///   `PaneSpec` as it was (name, label, kind, account, args, cwd, side or grid,
///   its last note), the conversation it last ran and the record it left in
///   the note's 已關閉. So it is also this Mac's copy of those records: one
///   deleted from the note by mistake is still here.
/// - this Mac's 已關閉 records in the task note (`PaneLog`) that no archive
///   entry covers — tabs closed before the archive existed — read back from
///   the record (`noteRecords`): name, account, note and conversation; the
///   directory from the conversation's transcript.
/// Another Mac's records are never listed: its transcripts are on that Mac.
///
/// Reopening (`plan`) builds a new pane (a new spec id) like the old one. An
/// AI conversation is resumed only when it checks out: its transcript is under
/// the account's config dir (`<configDir>/projects/*/<sid>.jsonl`, where
/// `claude -r` finds it) and was started in the tab's directory. Otherwise the
/// same account starts a new conversation and the outcome says why
/// (`Reason`). The note's record is never changed; an archive entry is marked
/// reopened and leaves the list, and closing the tab again adds a new one.
public enum ClosedTabs {
    // MARK: - The archive (this Mac)

    /// One closed tab as this Mac keeps it.
    public struct Entry: Codable, Equatable, Sendable {
        public var id: String
        public var closedAt: Date
        /// The tab as it was when it closed, its note committed (stamped).
        public var spec: PaneSpec
        /// The conversation it last ran: its hook report, else an AI tab's
        /// launch id (`PaneLog.conversation`).
        public var conversation: PaneLog.Conversation?
        /// The record it left under the note's 已關閉, as written; nil = it
        /// left none (a command tab or a named shell the section does not list).
        public var record: String?
        /// The tab on its left when it closed (spec id); nil = it was the
        /// first tab, or a side pane. Reopening puts it back after that tab.
        public var after: String?
        /// Rebuilt from a note record when it was reopened (the tab closed
        /// before the archive existed), so the record counts as reopened.
        public var fromNote: Bool?
        public var reopenedAt: Date?
        /// The spec id of the tab it became.
        public var reopenedAs: String?

        public init(id: String = UUID().uuidString, closedAt: Date, spec: PaneSpec,
                    conversation: PaneLog.Conversation?, record: String?, after: String?,
                    fromNote: Bool? = nil, reopenedAt: Date? = nil, reopenedAs: String? = nil) {
            self.id = id
            self.closedAt = closedAt
            self.spec = spec
            self.conversation = conversation
            self.record = record
            self.after = after
            self.fromNote = fromNote
            self.reopenedAt = reopenedAt
            self.reopenedAs = reopenedAs
        }
    }

    /// A task's closed tabs on this Mac, newest first.
    public struct Archive: Codable, Equatable, Sendable {
        public var entries: [Entry]

        public init(entries: [Entry] = []) {
            self.entries = entries
        }
    }

    /// `<directory>/<task key>.json`; nil for a key that is not a plain file
    /// name (the key is the task's permanent id, a uuid).
    public static func fileURL(taskKey: String, directory: URL = Paths.closedTabsDir) -> URL? {
        guard !taskKey.isEmpty, taskKey.count <= 200, !taskKey.contains("/"),
              !taskKey.contains(":"), !taskKey.hasPrefix(".") else { return nil }
        return directory.appendingPathComponent(taskKey + ".json")
    }

    /// The task's archive: empty when it has none; nil when the file is there
    /// but cannot be read — the caller sets it aside (`setAside`) before a save
    /// would replace it.
    public static func load(taskKey: String, directory: URL = Paths.closedTabsDir) -> Archive? {
        guard let url = fileURL(taskKey: taskKey, directory: directory) else { return Archive() }
        guard FileManager.default.fileExists(atPath: url.path) else { return Archive() }
        guard let data = try? Data(contentsOf: url),
              let archive = try? decoder().decode(Archive.self, from: data) else { return nil }
        return archive
    }

    /// Written whole, atomically; false = the file system refused (logged).
    @discardableResult
    public static func save(_ archive: Archive, taskKey: String,
                            directory: URL = Paths.closedTabsDir) -> Bool {
        guard let url = fileURL(taskKey: taskKey, directory: directory) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder().encode(archive).write(to: url, options: .atomic)
            return true
        } catch {
            NSLog("TaskDeck: closed-tab archive write failed for \(taskKey): \(error)")
            return false
        }
    }

    /// An archive that would not read moves aside as
    /// `<key>.corrupt-<stamp>.json`, so the next save loses nothing.
    public static func setAside(taskKey: String, directory: URL = Paths.closedTabsDir,
                                now: Date = Date()) {
        guard let url = fileURL(taskKey: taskKey, directory: directory),
              FileManager.default.fileExists(atPath: url.path) else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyMMdd-HHmmss"
        let backup = directory.appendingPathComponent("\(taskKey).corrupt-\(formatter.string(from: now)).json")
        try? FileManager.default.moveItem(at: url, to: backup)
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// A tab worth a place in the list: anything but a plain shell nobody
    /// named, labelled or wrote a note on and that ran no conversation — that
    /// one is 新終端 → Shell again.
    public static func worthKeeping(_ spec: PaneSpec, conversation: PaneLog.Conversation?) -> Bool {
        spec.kind != "shell" || conversation != nil || PaneNoteRules.hasNote(spec)
            || spec.customTitle != nil || spec.teamLabel != nil
    }

    /// The archive with the tab just closed added on top (unchanged when it
    /// is not worth keeping).
    public static func recording(_ archive: Archive, closing spec: PaneSpec,
                                 conversation: PaneLog.Conversation?, record: String?,
                                 after: String?, at date: Date,
                                 id: String = UUID().uuidString) -> Archive {
        guard worthKeeping(spec, conversation: conversation) else { return archive }
        var next = archive
        next.entries.insert(Entry(id: id, closedAt: date, spec: spec, conversation: conversation,
                                  record: record, after: after), at: 0)
        return next
    }

    // MARK: - This Mac's 已關閉 records in the note

    /// A record under this Mac's 已關閉 marker, read back.
    public struct NoteRecord: Equatable, Sendable {
        /// The tab's name (unescaped).
        public let title: String
        /// The account label in its heading; nil = none, or hidden because it
        /// repeated the name.
        public let account: String?
        public let side: Bool
        /// The close time, `yyMMddHHmm`.
        public let stamp: String
        /// The note, unquoted; nil = none.
        public let note: String?
        public let conversation: PaneLog.Conversation?
        /// The record as it stands in the note.
        public let text: String

        public init(title: String, account: String?, side: Bool, stamp: String, note: String?,
                    conversation: PaneLog.Conversation?, text: String) {
            self.title = title
            self.account = account
            self.side = side
            self.stamp = stamp
            self.note = note
            self.conversation = conversation
            self.text = text
        }
    }

    /// This Mac's 已關閉 records (`machineID`), in note order — newest first.
    /// A record that lost its `（yyMMddHHmm 關閉）` ending in an edit is not one
    /// any more; every other edit is read as far as it goes. `teams` tells an
    /// account label from the end of a tab name in a heading.
    public static func noteRecords(_ text: String, machineID: String, teams: [TeamDef]) -> [NoteRecord] {
        let lines = text.components(separatedBy: "\n")
        guard let section = PaneLog.locate(lines),
              let marker = PaneLog.closedMarkerIndex(lines, section, id: machineID) else { return [] }
        // The block runs to the next heading of level 1–3 or JamesDesk marker.
        var end = marker + 1
        while end <= section.end {
            let line = lines[end]
            if PaneLog.trimmed(line).hasPrefix(PaneLog.markerPrefix) || line.hasPrefix("# ")
                || line.hasPrefix("## ") || line.hasPrefix("### ") { break }
            end += 1
        }
        let accounts = Set(teams.map(\.id))
        var out: [NoteRecord] = []
        var start: Int?
        for index in (marker + 1) ..< max(marker + 1, end) where lines[index].hasPrefix("#### ") {
            if let start, let record = parseRecord(Array(lines[start ..< index]), accounts: accounts) {
                out.append(record)
            }
            start = index
        }
        if let start, let record = parseRecord(Array(lines[start ..< end]), accounts: accounts) {
            out.append(record)
        }
        return out
    }

    private static let closedSuffix = try! NSRegularExpression(pattern: "（(\\d{10}) 關閉）[ \\t]*$")
    private static let sessionID = try! NSRegularExpression(
        pattern: "^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|ses_[0-9A-Za-z]+)$")

    static func parseRecord(_ chunk: [String], accounts: Set<String>) -> NoteRecord? {
        var chunk = chunk
        while let last = chunk.last, PaneLog.isBlank(last) { chunk.removeLast() }
        guard let first = chunk.first, first.hasPrefix("#### ") else { return nil }
        let heading = String(first.dropFirst(5))
        let range = NSRange(heading.startIndex ..< heading.endIndex, in: heading)
        guard let match = closedSuffix.firstMatch(in: heading, range: range),
              let stampRange = Range(match.range(at: 1), in: heading),
              let suffix = Range(match.range, in: heading) else { return nil }
        var noteLines: [String] = []
        var conversation: PaneLog.Conversation?
        for line in chunk.dropFirst() {
            let trimmed = PaneLog.trimmed(line)
            if conversation == nil, trimmed.hasPrefix(PaneLog.conversationPrefix) {
                conversation = parseConversation(String(trimmed.dropFirst(PaneLog.conversationPrefix.count)))
            } else if conversation == nil, trimmed.hasPrefix(">") {
                noteLines.append(unquoted(line))
            }
        }
        var segments = String(heading[..<suffix.lowerBound]).components(separatedBy: " · ")
        var side = false
        if segments.count > 1, segments.last == PaneLog.sideMark {
            side = true
            segments.removeLast()
        }
        var account: String?
        let known = accounts.union(conversation?.team.map { [$0] } ?? [])
        if segments.count > 1, let last = segments.last, known.contains(unescaped(last)) {
            account = unescaped(last)
            segments.removeLast()
        }
        return NoteRecord(title: unescaped(segments.joined(separator: " · ")), account: account,
                          side: side, stamp: String(heading[stampRange]),
                          note: PaneLog.body(noteLines.joined(separator: "\n")),
                          conversation: conversation, text: chunk.joined(separator: "\n"))
    }

    /// `對話：<team> <sid>` / `對話：<sid>` → the conversation; nil when the id is
    /// not a session id.
    static func parseConversation(_ rest: String) -> PaneLog.Conversation? {
        let words = rest.split(whereSeparator: \.isWhitespace).map(String.init)
        let team = words.count >= 2 ? words[0] : nil
        guard let sid = words.count >= 2 ? words[1] : words.first else { return nil }
        let range = NSRange(sid.startIndex ..< sid.endIndex, in: sid)
        guard sessionID.firstMatch(in: sid, range: range) != nil else { return nil }
        return PaneLog.Conversation(team: team, sid: sid.lowercased())
    }

    /// A quoted note line as typed: `> text` → `text`, a bare `>` → "".
    static func unquoted(_ line: String) -> String {
        let text = line.drop { $0 == " " }
        if text.hasPrefix("> ") { return String(text.dropFirst(2)) }
        if text.hasPrefix(">") { return String(text.dropFirst()) }
        return String(text)
    }

    /// `PaneLog.escaped`, undone: a backslash keeps the character after it.
    static func unescaped(_ text: String) -> String {
        var out = ""
        var escaping = false
        for character in text {
            if escaping {
                out.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                out.append(character)
            }
        }
        if escaping { out.append("\\") }
        return out
    }

    // MARK: - What the list shows

    /// One closed tab that can be reopened.
    public struct Item: Equatable, Sendable, Identifiable {
        /// `key`: close minute plus the conversation (else the name).
        public let id: String
        public let title: String
        public let account: String?
        public let side: Bool
        public let stamp: String
        public let closedAt: Date?
        public let note: String?
        public let conversation: PaneLog.Conversation?
        /// Its archive entry; nil = known only from the note's record.
        public let entry: Entry?
        /// Its note record, when there is no archive entry.
        public let record: NoteRecord?

        /// The note's first line, for a row.
        public var noteLine: String? { PaneNoteRules.preview(note, maxLines: 1, maxCharacters: 90) }
    }

    /// The same tab, from the archive and from the note: the minute it closed
    /// and its conversation — or its name when it ran none.
    public static func key(stamp: String, sid: String?, title: String) -> String {
        stamp + "|" + (sid.map { "sid:" + $0.lowercased() } ?? "title:" + title)
    }

    static func key(_ entry: Entry) -> String {
        key(stamp: TaskStore.statusStamp(entry.closedAt), sid: entry.conversation?.sid,
            title: PaneLabelRules.displayTitle(entry.spec))
    }

    static func key(_ record: NoteRecord) -> String {
        key(stamp: record.stamp, sid: record.conversation?.sid, title: record.title)
    }

    static func item(_ entry: Entry) -> Item {
        Item(id: key(entry), title: PaneLabelRules.displayTitle(entry.spec),
             account: PaneLabelRules.label(entry.spec), side: entry.spec.location == "side",
             stamp: TaskStore.statusStamp(entry.closedAt), closedAt: entry.closedAt,
             note: PaneLog.body(entry.spec.note), conversation: entry.conversation,
             entry: entry, record: nil)
    }

    static func item(_ record: NoteRecord) -> Item {
        Item(id: key(record), title: record.title, account: record.account, side: record.side,
             stamp: record.stamp, closedAt: date(stamp: record.stamp), note: record.note,
             conversation: record.conversation, entry: nil, record: record)
    }

    /// `yyMMddHHmm` (`TaskStore.statusStamp`) back to a date, this Mac's time.
    public static func date(stamp: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyMMddHHmm"
        return formatter.date(from: stamp)
    }

    /// The task's closed tabs, newest first: archive entries not reopened yet,
    /// then this Mac's note records no archive entry covers (reopened or not).
    public static func items(archive: Archive, noteText: String, machineID: String,
                             teams: [TeamDef]) -> [Item] {
        var covered = Set<String>()
        var out: [Item] = []
        for entry in archive.entries {
            covered.insert(key(entry))
            if entry.reopenedAt == nil { out.append(item(entry)) }
        }
        for record in noteRecords(noteText, machineID: machineID, teams: teams) {
            guard covered.insert(key(record)).inserted else { continue }
            out.append(item(record))
        }
        // Stable: archive order (newest first) breaks a tie at the minute.
        return out.enumerated().sorted { a, b in
            let x = a.element.closedAt ?? .distantPast
            let y = b.element.closedAt ?? .distantPast
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
    }

    /// The archive once `item` is reopened as pane `specID`: its entry is
    /// marked; a tab known only from its note record gets an entry of its own
    /// (already reopened) — its record is then covered, and kept here too.
    public static func markingReopened(_ archive: Archive, item: Item, as specID: String,
                                       at date: Date, id: String = UUID().uuidString) -> Archive {
        var next = archive
        if let entry = item.entry, let index = next.entries.firstIndex(where: { $0.id == entry.id }) {
            next.entries[index].reopenedAt = date
            next.entries[index].reopenedAs = specID
            return next
        }
        guard let record = item.record else { return next }
        let entry = Entry(id: id, closedAt: item.closedAt ?? date, spec: rebuilt(record),
                          conversation: record.conversation, record: record.text, after: nil,
                          fromNote: true, reopenedAt: date, reopenedAs: specID)
        let at = next.entries.firstIndex { $0.closedAt < entry.closedAt } ?? next.entries.count
        next.entries.insert(entry, at: at)
        return next
    }

    // MARK: - Reopening

    /// A conversation's transcript on disk.
    public struct Transcript: Equatable, Sendable {
        public let path: String
        /// Where the conversation was started (its first `cwd`); nil = it
        /// says nowhere (no message yet).
        public let cwd: String?

        public init(path: String, cwd: String?) {
            self.path = path
            self.cwd = cwd
        }
    }

    /// Why a tab's conversation is not resumed.
    public enum Reason: Equatable, Sendable {
        /// An AI tab with no conversation id at all.
        case noConversation
        /// codex, opencode: JamesDesk keeps no conversation ids for them.
        case unsupported(team: String)
        /// The account is no longer in config.json.
        case unknownAccount(team: String)
        /// The record names no account, and no account here has the
        /// conversation.
        case noAccount(sid: String)
        /// Not under the account's config dir.
        case notFound(team: String, configDir: String, sid: String)
        /// Under another account's config dir.
        case otherAccount(team: String, found: String, sid: String)
        /// Started in another directory than the tab's.
        case otherDirectory(sid: String, transcript: String, tab: String)

        /// The conversation is on this Mac all the same: 續上 can still take it.
        public var recoverable: Bool {
            switch self {
            case .otherAccount, .otherDirectory: return true
            default: return false
            }
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// `<team> -r <sid>`: the tab's own conversation.
        case resume(team: String, sid: String)
        /// The same account, a new conversation (`reason`: why not the old).
        case fresh(team: String, reason: Reason)
        /// An AI tab that cannot start under its account: a plain shell.
        case shell(reason: Reason)
        /// A shell or command tab: nothing to resume.
        case plain
    }

    public struct Plan: Equatable, Sendable {
        /// The new pane (new spec id).
        public let spec: PaneSpec
        public let outcome: Outcome
        /// A new claude conversation it starts with: recorded in the note's AI
        /// Session 紀錄 before it starts, as 新終端 → AI does.
        public let freshSession: PaneLog.Conversation?

        /// What the pane types into its shell (`PaneSpec.startCommand`).
        public var command: String? { spec.startCommand }
    }

    /// The pane that reopens `item`, and whether it resumes the conversation.
    /// `transcript(configDir, sid)` finds a conversation on disk
    /// (`findTranscript`); ids are passed in so tests can pin them.
    public static func plan(_ item: Item, teams: [TeamDef], defaultCwd: String,
                            transcript: (_ configDir: String, _ sid: String) -> Transcript?,
                            newID: String = UUID().uuidString,
                            newSessionID: String = UUID().uuidString.lowercased()) -> Plan {
        var spec = item.entry?.spec ?? item.record.map(rebuilt) ?? PaneSpec(title: "shell", kind: "shell")
        spec.id = newID
        spec.sessionID = nil
        let fromNote = item.entry == nil
        let byID = Dictionary(teams.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let specTeam = spec.kind == "ai" ? spec.team : nil
        let sid = item.conversation?.sid
        var team = resumeTeam(specTeam: specTeam, conversationTeam: item.conversation?.team, teams: teams)
        if team == nil, let sid {
            // `對話：<sid>` without an account: whichever account has it.
            team = teams.first { def in
                def.kind == "claude" && def.configDir.map { transcript($0, sid) != nil } == true
            }?.id
            if team == nil {
                return Plan(spec: spec.kind == "ai" ? asShell(spec) : spec,
                            outcome: .shell(reason: .noAccount(sid: sid)), freshSession: nil)
            }
        }
        guard let team else {
            // A shell or command tab that ran no conversation.
            return Plan(spec: spec, outcome: .plain, freshSession: nil)
        }
        guard let def = byID[team] else {
            return Plan(spec: asShell(spec), outcome: .shell(reason: .unknownAccount(team: team)),
                        freshSession: nil)
        }
        // The account the tab was set to, for a new conversation.
        let freshDef = (specTeam.flatMap { byID[$0] }).flatMap { $0.kind == def.kind ? $0 : nil } ?? def
        guard def.kind == "claude", let configDir = def.configDir else {
            // codex / opencode: no conversation bookkeeping — the same CLI anew.
            let fresh = asAI(spec, team: freshDef)
            return Plan(spec: fresh, outcome: .fresh(team: freshDef.id, reason: .unsupported(team: def.id)),
                        freshSession: nil)
        }
        func fresh(_ reason: Reason) -> Plan {
            var pane = asAI(spec, team: freshDef)
            pane.sessionID = newSessionID
            return Plan(spec: pane, outcome: .fresh(team: freshDef.id, reason: reason),
                        freshSession: PaneLog.Conversation(team: freshDef.id, sid: newSessionID))
        }
        guard let sid else { return fresh(.noConversation) }
        guard let found = transcript(configDir, sid) else {
            var looked: Set<String> = [normalizedPath(configDir)]
            for other in teams where other.kind == "claude" {
                guard let dir = other.configDir, looked.insert(normalizedPath(dir)).inserted else { continue }
                if transcript(dir, sid) != nil {
                    return fresh(.otherAccount(team: def.id, found: other.id, sid: sid))
                }
            }
            return fresh(.notFound(team: def.id, configDir: configDir, sid: sid))
        }
        // The tab's directory: as it was; for a record, where the conversation
        // was started (the record does not say).
        let tabCwd = fromNote ? (found.cwd ?? defaultCwd) : (spec.cwd ?? defaultCwd)
        guard startedIn(found, directory: tabCwd) else {
            return fresh(.otherDirectory(sid: sid, transcript: found.cwd ?? projectDirectory(found),
                                         tab: Paths.expand(tabCwd)))
        }
        var pane = asAI(spec, team: def)
        pane.sessionID = sid
        if fromNote { pane.cwd = samePath(tabCwd, defaultCwd) ? nil : tabCwd }
        return Plan(spec: pane, outcome: .resume(team: def.id, sid: sid), freshSession: nil)
    }

    /// The account a conversation is resumed under: the one it was reported
    /// under, except that the tab's own account wins where both keep their
    /// conversations in one config dir (claude and claude-aigw share
    /// ~/.claude, and a report names the first of them).
    static func resumeTeam(specTeam: String?, conversationTeam: String?, teams: [TeamDef]) -> String? {
        guard let conversationTeam else { return specTeam }
        guard let specTeam, specTeam != conversationTeam else { return conversationTeam }
        let dirs = Dictionary(teams.compactMap { team in team.configDir.map { (team.id, normalizedPath($0)) } },
                              uniquingKeysWith: { first, _ in first })
        if let mine = dirs[specTeam], mine == dirs[conversationTeam] { return specTeam }
        return conversationTeam
    }

    /// The tab rebuilt from its note record: a shell with its name, label,
    /// note and place; `plan` makes it an AI tab when it ran a conversation.
    static func rebuilt(_ record: NoteRecord) -> PaneSpec {
        var spec = PaneSpec(title: "shell", kind: "shell")
        spec.customTitle = PaneLabelRules.customTitle(typed: record.title, defaultTitle: spec.title)
        spec.teamLabel = PaneLabelRules.storedLabel(picking: record.account ?? "", for: spec)
        spec.note = record.note
        spec.location = record.side ? "side" : nil
        return spec
    }

    /// `spec` as an AI tab of `team`, showing the same name. A tab launched
    /// otherwise (a shell that ran claude by hand, another account) takes the
    /// account's own args; a label set by hand stays, the default one follows
    /// the account.
    static func asAI(_ spec: PaneSpec, team: TeamDef) -> PaneSpec {
        var out = spec
        let shown = PaneLabelRules.displayTitle(spec)
        if spec.kind != "ai" || spec.team != team.id {
            out.extraArgs = team.args
            if spec.kind != "ai" { out.title = team.id }
        }
        out.kind = "ai"
        out.team = team.id
        out.command = nil
        out.sessionID = nil
        out.customTitle = PaneLabelRules.customTitle(typed: shown, defaultTitle: out.title)
        out.teamLabel = spec.teamLabel.flatMap { PaneLabelRules.storedLabel(picking: $0, for: out) }
        return out
    }

    /// `spec` as a plain shell showing the same name and label: nothing is
    /// typed into it.
    static func asShell(_ spec: PaneSpec) -> PaneSpec {
        var out = spec
        let shown = PaneLabelRules.displayTitle(spec)
        let label = PaneLabelRules.label(spec)
        out.kind = "shell"
        out.title = "shell"
        out.team = nil
        out.extraArgs = nil
        out.command = nil
        out.sessionID = nil
        out.customTitle = PaneLabelRules.customTitle(typed: shown, defaultTitle: out.title)
        out.teamLabel = PaneLabelRules.storedLabel(picking: label ?? "", for: out)
        return out
    }

    // MARK: - Transcripts

    /// The conversation's transcript under an account's config dir:
    /// `<configDir>/projects/<project>/<sid>.jsonl`, the file `claude -r` looks
    /// for (the `<sid>/` folder beside it holds sub-agent and tool sidecars,
    /// not the conversation). nil = not there.
    public static func findTranscript(configDir: String, sid: String) -> Transcript? {
        let id = sid.lowercased()
        guard !id.isEmpty, !id.contains("/"), !id.hasPrefix(".") else { return nil }
        let projects = URL(fileURLWithPath: Paths.expand(configDir), isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
        guard let folders = try? FileManager.default.contentsOfDirectory(
            at: projects, includingPropertiesForKeys: nil) else { return nil }
        for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let file = folder.appendingPathComponent(id + ".jsonl")
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { continue }
            return Transcript(path: file.path, cwd: startDirectory(file))
        }
        return nil
    }

    /// Where a conversation was started: the `cwd` of the first row that has
    /// one (Claude writes it on every message row; the rows before the first
    /// message — mode, permission mode, owner, file history — have none). Read
    /// line by line from the top, at most `limit` bytes.
    public static func startDirectory(_ url: URL, limit: Int = 8 << 20) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var buffer = Data()
        var total = 0
        while total < limit {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
            total += chunk.count
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex ..< newline])
                buffer.removeSubrange(buffer.startIndex ... newline)
                if let cwd = rowDirectory(line) { return cwd }
            }
        }
        return buffer.isEmpty ? nil : rowDirectory(buffer)
    }

    private static let cwdKey = Data("\"cwd\"".utf8)

    static func rowDirectory(_ line: Data) -> String? {
        guard line.range(of: cwdKey) != nil,
              let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let cwd = row["cwd"] as? String, !cwd.isEmpty else { return nil }
        return cwd
    }

    /// The conversation was started in `directory`: its recorded `cwd`, or —
    /// none recorded — the project folder Claude filed it under.
    static func startedIn(_ transcript: Transcript, directory: String) -> Bool {
        if let cwd = transcript.cwd { return samePath(cwd, directory) }
        return projectDirectory(transcript) == projectSlug(directory)
    }

    static func projectDirectory(_ transcript: Transcript) -> String {
        URL(fileURLWithPath: transcript.path).deletingLastPathComponent().lastPathComponent
    }

    /// Claude's project folder name for a directory: every character but an
    /// ASCII letter or digit becomes `-`.
    public static func projectSlug(_ path: String) -> String {
        String(normalizedPath(path).map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    static func normalizedPath(_ path: String) -> String {
        (Paths.expand(path) as NSString).standardizingPath
    }

    /// One directory, however spelled: `~`, `..`, a trailing slash, a
    /// symlink (/tmp → /private/tmp).
    public static func samePath(_ a: String, _ b: String) -> Bool {
        let x = normalizedPath(a)
        let y = normalizedPath(b)
        if x == y { return true }
        return URL(fileURLWithPath: x).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: y).resolvingSymlinksInPath().path
    }

    // MARK: - The conversation open in another tab

    /// A tab that holds a conversation already.
    public struct OpenTab: Equatable, Sendable {
        public let task: String
        public let specID: String
        public let title: String

        public init(task: String, specID: String, title: String) {
            self.task = task
            self.specID = specID
            self.title = title
        }
    }

    /// Every conversation a tab on this Mac holds, in any task (session id →
    /// the first such tab): an AI tab launched with it (starting the tab
    /// resumes it), or a running tab by its own report. A closed tab is never
    /// reopened onto one of these — two claudes on one conversation would
    /// write one transcript. `reported` is asked only of running tabs.
    public static func openTabs(tasks: [(slug: String, machine: TaskMachineState)],
                                reported: (String) -> String?,
                                running: (String) -> Bool) -> [String: OpenTab] {
        var out: [String: OpenTab] = [:]
        for (slug, machine) in tasks {
            for spec in machine.panes {
                let tab = OpenTab(task: slug, specID: spec.id, title: PaneLabelRules.displayTitle(spec))
                if spec.kind == "ai", let sid = spec.sessionID?.lowercased(), out[sid] == nil {
                    out[sid] = tab
                }
                if running(spec.id), let sid = reported(spec.id)?.lowercased(), out[sid] == nil {
                    out[sid] = tab
                }
            }
        }
        return out
    }

    /// The tab that holds conversation `sid` (`openTabs`).
    public static func openTab(sid: String, tasks: [(slug: String, machine: TaskMachineState)],
                               reported: (String) -> String?, running: (String) -> Bool) -> OpenTab? {
        openTabs(tasks: tasks, reported: reported, running: running)[sid.lowercased()]
    }

    // MARK: - Words

    /// The first eight characters of a session id.
    public static func short(_ sid: String) -> String { String(sid.prefix(8)) }

    /// What a row says it will do, before the click.
    public static func preview(_ outcome: Outcome) -> String {
        switch outcome {
        case let .resume(team, sid): return "接回 \(team) 對話 \(short(sid))"
        case let .fresh(team, reason): return "會開新的 \(team) 對話：\(reason.short)"
        case let .shell(reason): return "開成一般終端：\(reason.short)"
        case .plain: return "名稱、目錄、備註帶回來"
        }
    }

    /// What the reopened tab says once it is back: a short line for its
    /// header, the whole story for its tooltip; `resumed` = its conversation
    /// is the old one (or it had none to resume).
    public struct Notice: Equatable, Sendable {
        public let resumed: Bool
        public let short: String
        public let detail: String
    }

    public static func notice(_ plan: Plan) -> Notice {
        switch plan.outcome {
        case let .resume(team, sid):
            return Notice(resumed: true, short: "已接回原對話 \(short(sid))",
                          detail: "用 \(team) 接回原本的對話 \(sid)。")
        case let .fresh(team, reason):
            let new = plan.freshSession.map { "（\(short($0.sid))）" } ?? ""
            let back = reason.recoverable ? "原對話還在這台 Mac 上，「新終端 → 續上」可以接回。" : ""
            return Notice(resumed: false, short: "沒接回原對話：\(reason.short)",
                          detail: "\(reason.detail)所以用 \(team) 開了新對話\(new)。\(back)")
        case let .shell(reason):
            return Notice(resumed: false, short: "沒接回：\(reason.short)",
                          detail: "\(reason.detail)所以先開成一般終端，沒有自動啟動 AI。")
        case .plain:
            return Notice(resumed: true, short: "已重新打開",
                          detail: "名稱、目錄、備註都帶回來了。")
        }
    }
}

extension ClosedTabs.Reason {
    /// A few words for a row or a header chip.
    public var short: String {
        switch self {
        case .noConversation: return "沒有記到對話"
        case let .unsupported(team): return "\(team) 不記對話 id"
        case let .unknownAccount(team): return "帳號 \(team) 不在設定裡"
        case let .noAccount(sid): return "找不到對話 \(ClosedTabs.short(sid))"
        case .notFound: return "找不到對話紀錄"
        case let .otherAccount(_, found, _): return "對話在 \(found) 帳號底下"
        case .otherDirectory: return "對話是在別的目錄開的"
        }
    }

    /// The whole reason, ending where the outcome goes on.
    public var detail: String {
        switch self {
        case .noConversation:
            return "這個分頁沒有記到對話 id，"
        case let .unsupported(team):
            return "JamesDesk 沒有記 \(team) 的對話 id，接不回原本的對話，"
        case let .unknownAccount(team):
            return "帳號 \(team) 已經不在 JamesDesk 的設定（config.json）裡，"
        case let .noAccount(sid):
            return "紀錄沒寫是哪個帳號，這台 Mac 的帳號裡也找不到對話 \(sid)，"
        case let .notFound(team, configDir, sid):
            return "\(team) 的設定目錄 \(configDir) 裡找不到對話 \(sid) 的紀錄（projects/*/\(ClosedTabs.short(sid))….jsonl），"
        case let .otherAccount(team, found, sid):
            return "對話 \(sid) 的紀錄在 \(found) 帳號底下，不在 \(team) 底下，"
        case let .otherDirectory(sid, transcript, tab):
            return "對話 \(sid) 是在 \(transcript) 開的，這個分頁的目錄是 \(tab)，"
        }
    }
}
