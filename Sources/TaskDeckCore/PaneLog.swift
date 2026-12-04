import Foundation

/// 分頁紀錄 (James 2026-12-04: 「jamesdesk tabs 的備注等等紀錄還是要放到筆記裡，這樣
/// 可以看出一個任務拆成每個 tab 都分別做到哪裡，完工時關掉 tab 依然可以知道有過這個 tab
/// 處理過這些事」): one section at the end of the task's markdown note, kept by
/// JamesDesk, that lists the task's tabs — name, account label, note, and the
/// conversation an AI tab ran — and keeps a permanent record of every tab that
/// was closed.
///
///     ## 分頁紀錄
///     <!-- JamesDesk 維護：… -->
///
///     <!-- JamesDesk 進行中 開始 mac:7f3a91c2 -->
///     ### 進行中 · James MBP14
///     #### 換角併發 & 小遊戲接入 Christmas 頁 · claude-ext2
///     > 2612031745 扣費檢查已上線，併發 all in 中
///
///     對話：claude-ext2 89f24795-8c23-4ac0-b369-843b3f34c629
///     <!-- JamesDesk 進行中 結束 -->
///     ### 已關閉 · James MBP14
///     <!-- JamesDesk 已關閉 mac:7f3a91c2：新的紀錄加在這行下面 -->
///     #### 舊分頁 · claude-eng（2612041030 關閉）
///     > 最後的備註
///
///     對話：claude-eng 1234…
///
///     <!-- JamesDesk 分頁紀錄 結束 -->
///
/// Rules:
/// - Every Mac writes only its own blocks, found by the `mac:` id in their
///   markers (`Machine.id`, from the hardware, so a renamed Mac keeps its
///   blocks). 進行中 is rewritten from that Mac's machine state; 已關閉 only ever
///   gets a new record inserted right under its marker, newest first — a record
///   once written is never changed or removed by the app, so James can edit or
///   delete it in Obsidian. Another Mac's blocks are never touched, so two Macs
///   syncing the vault through git change disjoint lines.
/// - Notes are copied verbatim as blockquotes: a note line can then never be
///   taken for the note's own structure — a heading, a `---` rule, a manifest
///   bullet, the `## 狀態` log — by TaskStore, ResourceOps or Obsidian.
/// - Everything outside the section is never changed, byte for byte. A note
///   gets the section only once a tab has a note or a tab was closed; it is
///   appended at the end of the note.
/// - The task note editor never shows the section (`editorSplit`): typing there
///   can neither change nor revert it; `spliceEditorEdit` puts it back where it
///   was. Writes merge a section that moved on disk — another Mac's blocks
///   arriving, a record edited in Obsidian — instead of overwriting it
///   (`flush`).
public enum PaneLog {
    // MARK: - The words in the note

    public static let heading = "## 分頁紀錄"
    public static let notice = "<!-- JamesDesk 維護：「進行中」會自動更新，要改請在 JamesDesk 的分頁備註裡改；「已關閉」是關分頁時留下的紀錄，可以直接改。每台 Mac 各記各的。 -->"
    public static let endMarker = "<!-- JamesDesk 分頁紀錄 結束 -->"
    public static let liveEndMarker = "<!-- JamesDesk 進行中 結束 -->"
    public static let liveTitle = "進行中"
    public static let closedTitle = "已關閉"
    public static let conversationPrefix = "對話："
    public static let sideMark = "側欄"

    static let markerPrefix = "<!-- JamesDesk"
    static let noticePrefix = "<!-- JamesDesk 維護"
    static let liveBeginPrefix = "<!-- JamesDesk 進行中 開始 "
    static let closedPrefix = "<!-- JamesDesk 已關閉 "

    public static func liveBegin(_ id: String) -> String { "\(liveBeginPrefix)mac:\(id) -->" }
    public static func closedMarker(_ id: String) -> String {
        "\(closedPrefix)mac:\(id)：新的紀錄加在這行下面 -->"
    }

    /// The Mac a block belongs to: `id` finds its blocks (stable — derived from
    /// the hardware), `name` is what its headings say (the computer name).
    public struct Machine: Equatable, Sendable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    /// The AI conversation a tab ran: the account to resume it with and its id.
    /// Codable: a closed tab's archive keeps it (`ClosedTabs.Entry`).
    public struct Conversation: Equatable, Sendable, Codable {
        public let team: String?
        public let sid: String

        public init(team: String?, sid: String) {
            self.team = team
            self.sid = sid
        }
    }

    /// One tab as the section lists it.
    public struct Entry: Equatable, Sendable {
        /// The name on its tab (`PaneLabelRules.displayTitle`).
        public let title: String
        /// The account label on its tab (`PaneLabelRules.label`); nil when it
        /// has none or the label would only repeat the name.
        public let account: String?
        /// A side pane (the notes column), never a tab.
        public let side: Bool
        /// The note verbatim minus blank lines at its ends; nil = no note.
        public let note: String?
        public let conversation: Conversation?

        public init(title: String, account: String?, side: Bool, note: String?,
                    conversation: Conversation?) {
            self.title = title
            self.account = account
            self.side = side
            self.note = note
            self.conversation = conversation
        }
    }

    // MARK: - Entries

    /// The tab's entry, or nil when there is nothing to say about it: a tab is
    /// listed (and recorded when closed) when it has a note or is an AI tab —
    /// launched as one, or one whose terminal reported a conversation (claude
    /// started by hand in a shell tab). A plain shell tab without a note is not.
    public static func entry(_ spec: PaneSpec, conversation: Conversation?) -> Entry? {
        let note = body(spec.note)
        guard note != nil || conversation != nil || spec.kind == "ai" else { return nil }
        let title = PaneLabelRules.displayTitle(spec)
        var account = PaneLabelRules.label(spec)
        if let shown = account, title == shown || title == AccountRules.shortAlias(shown) { account = nil }
        return Entry(title: title, account: account, side: spec.location == "side", note: note,
                     conversation: conversation)
    }

    /// The task's tabs in tab order — the grid's layout order — then any pane
    /// outside the layout (side panes) in spec order; tabs with nothing to say
    /// left out.
    public static func entries(_ machine: TaskMachineState,
                               conversation: (PaneSpec) -> Conversation?) -> [Entry] {
        let grid = TerminalTabRules.order(machine.layout)
        var byID: [String: PaneSpec] = [:]
        for spec in machine.panes where byID[spec.id] == nil { byID[spec.id] = spec }
        let inGrid = Set(grid)
        let ordered = grid.compactMap { byID[$0] } + machine.panes.filter { !inGrid.contains($0.id) }
        return ordered.compactMap { entry($0, conversation: conversation($0)) }
    }

    /// The conversation a tab ran: the session its terminal last reported
    /// (`PaneSessionFiles` — what really ran there, `/clear` and `/resume`
    /// included) under the account of the config dir it ran with; else the
    /// session an AI pane was launched with.
    public static func conversation(_ spec: PaneSpec, report: PaneSessionFiles.Record?,
                                    teams: [TeamDef]) -> Conversation? {
        if let report {
            let team = AccountRules.team(configDir: report.configDir, teams: teams)
                ?? (spec.kind == "ai" ? spec.team : nil)
                ?? PaneLabelRules.label(spec)
            return Conversation(team: team, sid: report.sid)
        }
        if spec.kind == "ai", let sid = spec.sessionID, !sid.isEmpty {
            return Conversation(team: spec.team, sid: sid.lowercased())
        }
        return nil
    }

    /// A note as the section writes it: verbatim, minus blank lines before its
    /// first line and after its last. nil = nothing worth writing.
    public static func body(_ note: String?) -> String? {
        guard let note else { return nil }
        var lines = note.components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.removeLast()
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: - Rendering

    static func entryLines(_ entry: Entry, closedAt: String?) -> [String] {
        var heading = "#### " + escaped(entry.title)
        if let account = entry.account { heading += " · " + escaped(account) }
        if entry.side { heading += " · " + sideMark }
        if let closedAt { heading += "（\(closedAt) 關閉）" }
        var lines = [heading]
        if let note = entry.note {
            lines += note.components(separatedBy: "\n").map { $0.isEmpty ? ">" : "> " + $0 }
        }
        if let conversation = entry.conversation {
            // A blank line first: right under a quote it would be read as
            // part of it.
            if entry.note != nil { lines.append("") }
            lines.append(conversationPrefix
                + [conversation.team, conversation.sid].compactMap { $0 }.joined(separator: " "))
        }
        return lines
    }

    /// This Mac's 進行中 block, markers included.
    static func liveBlock(_ machine: Machine, _ entries: [Entry]) -> [String] {
        var lines = [liveBegin(machine.id), "### \(liveTitle) · \(escaped(machine.name))"]
        for (index, entry) in entries.enumerated() {
            if index > 0 { lines.append("") }
            lines += entryLines(entry, closedAt: nil)
        }
        lines.append(liveEndMarker)
        return lines
    }

    /// The record a closed tab leaves (heading with the close time, the last
    /// note, the conversation), as it is inserted under 已關閉.
    public static func closedRecord(_ entry: Entry, at date: Date) -> String {
        entryLines(entry, closedAt: TaskStore.statusStamp(date)).joined(separator: "\n")
    }

    static func closedBlock(_ machine: Machine, record: [String]) -> [String] {
        ["### \(closedTitle) · \(escaped(machine.name))", closedMarker(machine.id)] + record
    }

    /// A tab name, account or computer name in a heading, shown as typed:
    /// newlines become spaces, and every character Markdown or Obsidian would
    /// read as markup — emphasis, links, tags, highlights, comments, block
    /// ids, maths — is backslash-escaped. Notes are never escaped: they are
    /// copied verbatim (quoted).
    public static func escaped(_ text: String) -> String {
        let flat = text.components(separatedBy: .newlines).joined(separator: " ")
        var out = ""
        for character in flat {
            if markup.contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    private static let markup: Set<Character> =
        ["\\", "`", "*", "_", "[", "]", "#", "<", ">", "|", "~", "=", "%", "^", "$"]

    // MARK: - Finding the section

    struct Section {
        /// The heading line.
        var start: Int
        /// The last line, inclusive: the end marker, or (marker deleted by
        /// hand) the last non-blank line before the next `#` / `##` heading or
        /// the end of the note.
        var end: Int
        var hasEndMarker: Bool
    }

    static func isBlank(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).isEmpty
    }

    static func trimmed(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespaces)
    }

    /// The section: a `## 分頁紀錄` line followed by JamesDesk's notice — or,
    /// if the notice was deleted by hand, by any JamesDesk marker before the
    /// next `#` / `##` heading. A `## 分頁紀錄` typed by hand is not it.
    static func locate(_ lines: [String]) -> Section? {
        let candidates = lines.indices.filter { trimmed(lines[$0]) == heading }
        func nextHeading(after index: Int) -> Int? {
            lines[(index + 1)...].firstIndex { $0.hasPrefix("# ") || $0.hasPrefix("## ") }
        }
        let start = candidates.first { index in
            lines[(index + 1)...].first { !isBlank($0) }.map { trimmed($0).hasPrefix(noticePrefix) } ?? false
        } ?? candidates.first { index in
            let stop = nextHeading(after: index) ?? lines.count
            return lines[(index + 1) ..< stop].contains { trimmed($0).hasPrefix(markerPrefix) }
        }
        guard let start else { return nil }
        if let end = lines[(start + 1)...].firstIndex(where: { trimmed($0) == endMarker }) {
            return Section(start: start, end: end, hasEndMarker: true)
        }
        var end = (nextHeading(after: start) ?? lines.count) - 1
        while end > start, isBlank(lines[end]) { end -= 1 }
        return Section(start: start, end: end, hasEndMarker: false)
    }

    /// The `mac:` id in a marker line.
    static func markerID(_ line: String) -> String? {
        guard let range = line.range(of: "mac:") else { return nil }
        let id = line[range.upperBound...].prefix {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
        }
        return id.isEmpty ? nil : String(id)
    }

    /// This Mac's 進行中 block, markers included. Without its end marker (deleted
    /// by hand) it runs to the next heading of level 1–3 or JamesDesk marker.
    static func liveRange(_ lines: [String], _ section: Section, id: String) -> ClosedRange<Int>? {
        guard section.end > section.start,
              let begin = ((section.start + 1) ... section.end).first(where: {
                  trimmed(lines[$0]).hasPrefix(liveBeginPrefix) && markerID(lines[$0]) == id
              }) else { return nil }
        var index = begin + 1
        while index <= section.end {
            let line = trimmed(lines[index])
            if line == liveEndMarker { return begin ... index }
            let ownHeading = index == begin + 1 && lines[index].hasPrefix("### ")
            if line.hasPrefix(markerPrefix) || lines[index].hasPrefix("# ")
                || lines[index].hasPrefix("## ") || (lines[index].hasPrefix("### ") && !ownHeading) {
                break
            }
            index += 1
        }
        var end = index - 1
        while end > begin, isBlank(lines[end]) { end -= 1 }
        return begin ... end
    }

    /// This Mac's 已關閉 marker line.
    static func closedMarkerIndex(_ lines: [String], _ section: Section, id: String) -> Int? {
        guard section.end > section.start else { return nil }
        return ((section.start + 1) ... section.end).first {
            trimmed(lines[$0]).hasPrefix(closedPrefix) && markerID(lines[$0]) == id
        }
    }

    /// Anything in the section besides its heading, notice, end marker, blank
    /// lines and (`excluding`) this Mac's 進行中 block: closed records, other
    /// Macs' blocks, text typed by hand.
    static func hasOtherContent(_ lines: [String], _ section: Section,
                                excluding live: ClosedRange<Int>?) -> Bool {
        guard section.end > section.start else { return false }
        for index in (section.start + 1) ... section.end {
            if let live, live.contains(index) { continue }
            let line = trimmed(lines[index])
            if line.isEmpty || line.hasPrefix(noticePrefix) || line == endMarker { continue }
            return true
        }
        return false
    }

    // MARK: - Editing the section

    /// Insert `block` before line `index`, with one blank line between it and
    /// its neighbours.
    static func insertBlock(_ lines: inout [String], _ block: [String], at index: Int) {
        var insertion = block
        if index > 0, !isBlank(lines[index - 1]) { insertion.insert("", at: 0) }
        if index < lines.count, !isBlank(lines[index]) { insertion.append("") }
        lines.insert(contentsOf: insertion, at: index)
    }

    /// Remove lines `range`, and one of the blank lines it leaves side by side.
    static func removeBlock(_ lines: inout [String], _ range: ClosedRange<Int>) {
        lines.removeSubrange(range)
        let at = range.lowerBound
        if at > 0, at < lines.count, isBlank(lines[at - 1]), isBlank(lines[at]) {
            lines.remove(at: at)
        }
    }

    /// Put the end marker back after a section that lost it.
    static func repairEndMarker(_ lines: inout [String]) {
        guard let section = locate(lines), !section.hasEndMarker else { return }
        insertBlock(&lines, [endMarker], at: section.end + 1)
    }

    /// What creating the section appends to a note: a blank line between the
    /// note's last line and the heading, nothing removed.
    static func padding(_ text: String) -> String {
        if text.isEmpty || text.hasSuffix("\n\n") { return "" }
        return text.hasSuffix("\n") ? "\n" : "\n\n"
    }

    static func appendSection(_ text: String, blocks: [[String]]) -> String {
        var lines = [heading, notice]
        for block in blocks { lines += [""] + block }
        lines += ["", endMarker]
        return text + padding(text) + lines.joined(separator: "\n") + "\n"
    }

    /// The note without the section: the editor's view, with the line break
    /// the section was standing on kept.
    static func removingSection(_ split: EditorSplit) -> String {
        if split.after.isEmpty {
            return split.before.isEmpty || split.before.hasSuffix("\n") ? split.before : split.before + "\n"
        }
        return split.before.isEmpty ? split.after : split.before + "\n" + split.after
    }

    /// Bring this Mac's 進行中 block in step with its tabs (`live`, from
    /// `entries`). Creates the section when none exists and a tab has a note;
    /// removes the block when there is no tab to list, and the whole section
    /// when nothing would be left in it but this Mac's block and no tab has a
    /// note any more. Every other line of the note — other Macs' blocks and
    /// every 已關閉 record included — stays as it is.
    public static func apply(_ text: String, machine: Machine, live: [Entry]) -> String {
        let hasNote = live.contains { $0.note != nil }
        var lines = text.components(separatedBy: "\n")
        guard let section = locate(lines) else {
            return hasNote ? appendSection(text, blocks: [liveBlock(machine, live)]) : text
        }
        let current = liveRange(lines, section, id: machine.id)
        if !hasNote, !hasOtherContent(lines, section, excluding: current) {
            return editorSplit(text).map(removingSection) ?? text
        }
        if live.isEmpty {
            guard let current else { return text }
            removeBlock(&lines, current)
        } else {
            let block = liveBlock(machine, live)
            if let current {
                guard Array(lines[current]) != block else { return text }
                lines.replaceSubrange(current, with: block)
            } else if let closed = closedHeadingIndex(lines, section, id: machine.id) {
                // Straight above this Mac's 已關閉, no blank line between: one
                // Mac's blocks are one run of lines (see `addClosed`).
                var insertion = block
                if closed > 0, !isBlank(lines[closed - 1]) { insertion.insert("", at: 0) }
                lines.insert(contentsOf: insertion, at: closed)
            } else {
                insertBlock(&lines, block, at: section.hasEndMarker ? section.end : section.end + 1)
            }
        }
        repairEndMarker(&lines)
        return lines.joined(separator: "\n")
    }

    /// The first line of this Mac's 已關閉 block: its heading, or the marker
    /// when the heading was deleted by hand.
    static func closedHeadingIndex(_ lines: [String], _ section: Section, id: String) -> Int? {
        guard let marker = closedMarkerIndex(lines, section, id: id) else { return nil }
        return marker > section.start + 1 && lines[marker - 1].hasPrefix("### ") ? marker - 1 : marker
    }

    /// Record a closed tab (`closedRecord`) under this Mac's 已關閉 marker, newest
    /// first. Creates the 已關閉 block — straight under this Mac's 進行中 end
    /// marker, no blank line between — and the section when missing. Nothing
    /// already in the note moves or changes.
    ///
    /// One Mac's blocks are one run of lines, and each insertion lands between
    /// two lines that are not blank: two Macs syncing the vault through git
    /// then change lines with an unchanged line between them, which git merges
    /// without a conflict (a blank line on either edge would let its diff slide
    /// an insertion against the other Mac's block).
    public static func addClosed(_ text: String, machine: Machine, record: String) -> String {
        let recordLines = record.components(separatedBy: "\n")
        var lines = text.components(separatedBy: "\n")
        guard let section = locate(lines) else {
            return appendSection(text, blocks: [closedBlock(machine, record: recordLines)])
        }
        if let marker = closedMarkerIndex(lines, section, id: machine.id) {
            var insertion = recordLines
            if marker + 1 < lines.count, !isBlank(lines[marker + 1]) { insertion.append("") }
            lines.insert(contentsOf: insertion, at: marker + 1)
        } else if let live = liveRange(lines, section, id: machine.id) {
            var insertion = closedBlock(machine, record: recordLines)
            let at = live.upperBound + 1
            if at < lines.count, !isBlank(lines[at]) { insertion.append("") }
            lines.insert(contentsOf: insertion, at: at)
        } else {
            insertBlock(&lines, closedBlock(machine, record: recordLines),
                        at: section.hasEndMarker ? section.end : section.end + 1)
        }
        repairEndMarker(&lines)
        return lines.joined(separator: "\n")
    }

    /// The record is in the note's section (a closed record waiting to be
    /// written is not written twice).
    public static func containsClosed(_ text: String, record: String) -> Bool {
        editorSplit(text)?.section.contains(record) ?? false
    }

    // MARK: - The task note editor

    /// A note cut around its section for the task note editor, which shows
    /// `view` = `before` + `after` and never the section. `separator` is the
    /// line break before the heading (with the blank line, when there is one).
    /// `before` + `separator` + `section` + `after` is the note, byte for byte.
    public struct EditorSplit: Equatable, Sendable {
        public let before: String
        public let separator: String
        /// From the heading to the end of its last line, plus the line break
        /// after it when the note goes on.
        public let section: String
        public let after: String
        public let hasEndMarker: Bool

        public var view: String { before + after }
    }

    public static func editorSplit(_ text: String) -> EditorSplit? {
        let lines = text.components(separatedBy: "\n")
        guard let section = locate(lines) else { return nil }
        let before: String
        let separator: String
        if section.start == 0 {
            (before, separator) = ("", "")
        } else if section.start >= 2, lines[section.start - 1].isEmpty {
            (before, separator) = (lines[0 ..< (section.start - 1)].joined(separator: "\n"), "\n\n")
        } else {
            (before, separator) = (lines[0 ..< section.start].joined(separator: "\n"), "\n")
        }
        let goesOn = section.end < lines.count - 1
        let body = lines[section.start ... section.end].joined(separator: "\n") + (goesOn ? "\n" : "")
        let after = goesOn ? lines[(section.end + 1)...].joined(separator: "\n") : ""
        return EditorSplit(before: before, separator: separator, section: body, after: after,
                           hasEndMarker: section.hasEndMarker)
    }

    /// What the editor shows of a note (the note itself when it has no
    /// section).
    public static func editorView(_ text: String) -> String {
        editorSplit(text)?.view ?? text
    }

    /// The section to read in the app (the editor leaves it out): without the
    /// markers (HTML comments, which Obsidian hides too) and doubled blank
    /// lines. nil = no section.
    public static func readable(_ text: String) -> String? {
        guard let section = editorSplit(text)?.section else { return nil }
        var out: [String] = []
        for line in section.components(separatedBy: "\n") {
            if trimmed(line).hasPrefix("<!--") { continue }
            if isBlank(line), out.last.map(isBlank) ?? true { continue }
            out.append(line)
        }
        while let last = out.last, isBlank(last) { out.removeLast() }
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }

    /// The note after an edit in the editor: `newView` with the section put
    /// back between the same text it stood between. Where the edit touches
    /// the section's place, typing at its edge stays above it (the end of the
    /// note stays the end of the note); a replacement that spans it puts the
    /// section after the replacement. The section itself is the one in `text`
    /// — whatever the editor holds can never change or revert it.
    /// `editorView(spliceEditorEdit(text, newView: v)) == v` for every `v`.
    public static func spliceEditorEdit(_ text: String, newView: String) -> String {
        guard let split = editorSplit(text) else { return newView }
        let oldView = split.view
        guard newView != oldView else { return text }
        let old = Array(oldView.utf8)
        let new = Array(newView.utf8)
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, new.count) - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let cut = split.before.utf8.count
        var at: Int
        if cut >= old.count - suffix {
            at = cut + new.count - old.count
        } else if cut <= prefix {
            at = cut
        } else {
            at = new.count - suffix
        }
        // Never between the bytes of one character.
        while at > 0, at < new.count, new[at] & 0xC0 == 0x80 { at -= 1 }
        let before = String(decoding: new[0 ..< at], as: UTF8.self)
        let after = String(decoding: new[at...], as: UTF8.self)
        var section = split.section
        if !split.hasEndMarker {
            // The edges are explicit again before text lands next to them.
            var lines = section.components(separatedBy: "\n")
            if lines.last == "" { lines.removeLast() }
            section = (lines + ["", endMarker]).joined(separator: "\n") + "\n"
        }
        if !section.hasSuffix("\n"), !after.isEmpty { section += "\n" }
        return before + (before.isEmpty ? "" : "\n\n") + section + after
    }

    // MARK: - Writing the note

    /// What a save of the note writes, and whether the version on disk must be
    /// kept as a conflict copy first.
    public struct Flush: Equatable, Sendable {
        public let text: String
        public let conflictCopy: Bool
    }

    /// The note a save writes. `memory` is the app's copy (its text outside the
    /// section is what the editor holds), `disk` the file now, `base` the file
    /// as the app last read or wrote it.
    /// - The AI Session 紀錄 three-way merge as before
    ///   (`TaskStore.mergeManifestLines`).
    /// - The section: when it changed on disk since `base` (another Mac's
    ///   blocks arriving through the vault, a record edited or deleted in
    ///   Obsidian), the disk's section is taken and only this Mac's 進行中 block
    ///   put back on top (`live`; nil = leave it as on disk) — never the stale
    ///   copy in memory.
    /// - Closed records not yet written (`pending`) go in if missing.
    /// - A conflict copy only when the text OUTSIDE the section changed on disk
    ///   and would be overwritten: a section merged here loses nothing.
    public static func flush(memory: String, disk: String, base: String, machine: Machine,
                             pending: [String], live: () -> [Entry]?) -> Flush {
        var merged = TaskStore.mergeManifestLines(disk: disk, into: memory, base: base)
        if !disk.isEmpty, editorSplit(disk)?.section != editorSplit(base)?.section {
            merged = adoptSection(from: disk, into: merged)
            if let entries = live() { merged = apply(merged, machine: machine, live: entries) }
        }
        for record in pending where !containsClosed(merged, record: record) {
            merged = addClosed(merged, machine: machine, record: record)
        }
        let diskBody = editorView(disk)
        let conflict = !disk.isEmpty && diskBody != editorView(base) && diskBody != editorView(merged)
        return Flush(text: merged, conflictCopy: conflict)
    }

    /// `memory` with its section replaced by the one in `disk` (added at the end
    /// when memory has none, removed when disk has none).
    static func adoptSection(from disk: String, into memory: String) -> String {
        switch (editorSplit(disk), editorSplit(memory)) {
        case (nil, nil):
            return memory
        case (nil, let mine?):
            return removingSection(mine)
        case (let theirs?, nil):
            let section = theirs.section.hasSuffix("\n") ? theirs.section : theirs.section + "\n"
            return memory + padding(memory) + section
        case (let theirs?, let mine?):
            var section = theirs.section
            if !section.hasSuffix("\n"), !mine.after.isEmpty { section += "\n" }
            return mine.before + mine.separator + section + mine.after
        }
    }

    // MARK: - Machine state off disk

    /// A task's machine state for a pass over every task: empty when there is
    /// none, nil when the file is there but unreadable — its 進行中 block is
    /// then left as it is, never taken for "no tabs".
    public static func machineState(slug: String,
                                    directory: URL = Paths.machineStateDir) -> TaskMachineState? {
        let url = directory.appendingPathComponent(slug + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return TaskMachineState() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TaskMachineState.self, from: data)
    }

    // MARK: - The retired read-only copies (分頁備註/)

    /// Until 2026-12-04 the notes went to a read-only copy per task,
    /// `<tasksDir>/分頁備註/<slug> · 分頁備註.md`. The section replaces it; a copy
    /// is removed once everything it says is in its task note's section, and
    /// only a copy JamesDesk wrote (it carries `notice`).
    public enum LegacyCopy {
        public static let folderName = "分頁備註"
        public static let nameSuffix = " · 分頁備註"
        public static let notice = "> 由 JamesDesk 自動匯出的唯讀副本：分頁備註請在 JamesDesk 裡編輯，在這裡改的內容會被覆寫。"

        public static func folder(tasksDir: URL) -> URL {
            tasksDir.appendingPathComponent(folderName, isDirectory: true)
        }

        /// The task a file in the folder is the copy of; nil = not named like one.
        public static func slug(fileName name: String) -> String? {
            let tail = nameSuffix + ".md"
            guard name.hasSuffix(tail), name.count > tail.count else { return nil }
            return String(name.dropLast(tail.count))
        }

        /// A file carrying the notice near its top was written by JamesDesk.
        public static func isCopy(_ text: String) -> Bool {
            text.components(separatedBy: "\n").prefix(8).contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines) == notice
            }
        }

        /// The notes a copy holds: every non-blank line under its `## ` pane
        /// headings.
        static func noteLines(_ copy: String) -> [String] {
            var inPane = false
            var out: [String] = []
            for line in copy.components(separatedBy: "\n") {
                if line.hasPrefix("## ") { inPane = true; continue }
                if inPane, !isBlank(line) { out.append(line) }
            }
            return out
        }

        /// Everything the copy says is in the note's section: each of its note
        /// lines, quoted as the section quotes them. A copy with no note line is
        /// never taken for covered.
        public static func covered(copy: String, by note: String) -> Bool {
            let lines = noteLines(copy)
            guard !lines.isEmpty, let section = editorSplit(note)?.section else { return false }
            let quoted = Set(section.components(separatedBy: "\n"))
            return lines.allSatisfy { quoted.contains("> " + $0) }
        }
    }
}
