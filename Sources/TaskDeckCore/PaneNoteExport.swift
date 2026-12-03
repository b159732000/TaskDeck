import Foundation

/// A read-only copy of each task's pane notes in the vault (James 2026-12-03):
/// a git backup, and the notes readable in Obsidian on his other devices.
/// JamesDesk stays the only place they are edited — `PaneSpec.note` in the
/// machine-local `tasks/<slug>.json` is the source; the copy is rewritten from
/// it and never read back.
///
/// Where: `<tasksDir>/分頁備註/<slug> · 分頁備註.md`. TaskStore.scan and the
/// vault's skills (`tasks/*.md`) read only the top level of the tasks folder,
/// so nothing in the subfolder is taken for a task. The suffix keeps the file
/// name apart from the task note's, so `[[slug]]` — here or anywhere in the
/// vault — still resolves to the note, never to the copy. The task note's
/// file and format are never touched.
///
/// Only a file carrying `notice` is ever overwritten or removed; anything
/// else at that path is left alone. Unchanged content is never rewritten, so
/// 「更新於」 is when the notes last changed. One Mac writes the copies: the
/// notes are that Mac's machine state.
public enum PaneNoteExport {
    public static let folderName = "分頁備註"
    public static let nameSuffix = " · 分頁備註"
    public static let notice = "> 由 JamesDesk 自動匯出的唯讀副本：分頁備註請在 JamesDesk 裡編輯，在這裡改的內容會被覆寫。"
    public static let updatedPrefix = "更新於 "

    public static func folder(tasksDir: URL) -> URL {
        tasksDir.appendingPathComponent(folderName, isDirectory: true)
    }

    public static func fileName(slug: String) -> String { slug + nameSuffix + ".md" }

    public static func fileURL(slug: String, tasksDir: URL) -> URL {
        folder(tasksDir: tasksDir).appendingPathComponent(fileName(slug: slug))
    }

    /// The task a file in the folder is the copy of; nil = not named like one.
    public static func slug(fileName name: String) -> String? {
        let tail = nameSuffix + ".md"
        guard name.hasSuffix(tail), name.count > tail.count else { return nil }
        return String(name.dropLast(tail.count))
    }

    // MARK: - Rendering

    /// One pane with a note, as its section shows it.
    public struct Section: Equatable, Sendable {
        public let title: String
        /// The AI account the pane is marked with, when it says more than the
        /// title (`PaneLabelRules.label`; hidden when the title is that
        /// account or its short alias).
        public let label: String?
        /// A side pane (the notes column), never a tab.
        public let side: Bool
        public let note: String

        public init(title: String, label: String?, side: Bool, note: String) {
            self.title = title
            self.label = label
            self.side = side
            self.note = note
        }
    }

    /// The panes with a note, in tab order — the grid's layout order — then
    /// any pane outside the layout (side panes) in spec order. Panes without
    /// a note are left out.
    public static func sections(_ machine: TaskMachineState) -> [Section] {
        let grid = TerminalTabRules.order(machine.layout)
        var byID: [String: PaneSpec] = [:]
        for spec in machine.panes where byID[spec.id] == nil { byID[spec.id] = spec }
        let inGrid = Set(grid)
        let ordered = grid.compactMap { byID[$0] } + machine.panes.filter { !inGrid.contains($0.id) }
        return ordered.compactMap { spec in
            guard let note = body(spec.note) else { return nil }
            let title = PaneLabelRules.displayTitle(spec)
            var label = PaneLabelRules.label(spec)
            if let shown = label, title == shown || title == AccountRules.shortAlias(shown) { label = nil }
            return Section(title: title, label: label, side: spec.location == "side", note: note)
        }
    }

    /// A note as the copy writes it: verbatim, minus blank lines before its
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

    /// The whole file; nil = no pane has a note (the copy goes away).
    public static func render(title: String, slug: String, sections: [Section],
                              updated: String) -> String? {
        guard !sections.isEmpty else { return nil }
        var out = "# \(escaped(title))\(nameSuffix)\n\n\(notice)\n\n"
        out += "任務筆記：\(noteLink(slug: slug))\n\(updatedPrefix)\(updated)\n"
        for section in sections {
            var heading = "## " + escaped(section.title)
            if let label = section.label { heading += " · " + escaped(label) }
            if section.side { heading += " · 側欄" }
            out += "\n\(heading)\n\n\(section.note)\n"
        }
        return out
    }

    /// A title or account name in a heading, shown as typed: newlines become
    /// spaces, and every character Markdown or Obsidian would read as markup —
    /// emphasis, links, tags, highlights, comments, block ids, maths — is
    /// backslash-escaped. Notes are never escaped: they are copied verbatim.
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

    /// The link back to the task note: an Obsidian `[[wikilink]]`, or — when
    /// the name holds a character a wikilink cannot carry (`#` heading, `^`
    /// block, `|` alias, brackets) — a Markdown link relative to the folder.
    public static func noteLink(slug: String) -> String {
        guard slug.contains(where: { wikilinkBreakers.contains($0) }) else { return "[[\(slug)]]" }
        let unreserved = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let path = (slug + ".md").addingPercentEncoding(withAllowedCharacters: unreserved) ?? slug
        return "[\(escaped(slug))](../\(path))"
    }

    private static let wikilinkBreakers: Set<Character> = ["[", "]", "|", "#", "^"]

    /// A file carrying the notice near its top was written by JamesDesk.
    public static func isExport(_ text: String) -> Bool {
        text.components(separatedBy: "\n").prefix(8).contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines) == notice
        }
    }

    /// The same notes, whatever 「更新於」 says.
    public static func sameContent(_ a: String, _ b: String) -> Bool {
        withoutStamp(a) == withoutStamp(b)
    }

    private static func withoutStamp(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { $0.hasPrefix(updatedPrefix) }) { lines.remove(at: i) }
        return lines.joined(separator: "\n")
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    public static func stamp(_ date: Date) -> String { stampFormatter.string(from: date) }

    // MARK: - Files

    public enum Outcome: Equatable, Sendable {
        /// Written: new, or the notes changed.
        case written
        /// The copy already says this; not rewritten.
        case unchanged
        /// No note left: the copy was removed.
        case removed
        /// No note, and no copy.
        case nothing
        /// A file JamesDesk did not write sits at the path: left alone.
        case foreign
        /// The file system said no.
        case failed
    }

    /// Bring one task's copy in step with its notes: write it (atomically:
    /// a temp file, then a rename, so Obsidian never reads half a file),
    /// leave it when unchanged, or remove it once no pane has a note.
    @discardableResult
    public static func sync(slug: String, title: String, machine: TaskMachineState,
                            tasksDir: URL, now: Date = Date()) -> Outcome {
        let url = fileURL(slug: slug, tasksDir: tasksDir)
        let files = FileManager.default
        let exists = files.fileExists(atPath: url.path)
        var existing: String?
        if exists { existing = try? String(contentsOf: url, encoding: .utf8) }
        guard let text = render(title: title, slug: slug, sections: sections(machine),
                                updated: stamp(now)) else {
            guard exists else { return .nothing }
            guard let existing, isExport(existing) else { return .foreign }
            return (try? files.removeItem(at: url)) != nil ? .removed : .failed
        }
        if exists {
            guard let existing, isExport(existing) else { return .foreign }
            if sameContent(existing, text) { return .unchanged }
        }
        do {
            try files.createDirectory(at: url.deletingLastPathComponent(),
                                      withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url, options: .atomic)
            return .written
        } catch {
            return .failed
        }
    }

    /// Remove a task's copy (the task was deleted, or renamed away from this
    /// name). Only a copy JamesDesk wrote.
    @discardableResult
    public static func remove(slug: String, tasksDir: URL) -> Bool {
        let url = fileURL(slug: slug, tasksDir: tasksDir)
        guard let text = try? String(contentsOf: url, encoding: .utf8), isExport(text) else { return false }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// A task renamed: its copy under the new name, none left under the old.
    public static func rename(from old: String, to new: String, title: String,
                              machine: TaskMachineState, tasksDir: URL, now: Date = Date()) {
        sync(slug: new, title: title, machine: machine, tasksDir: tasksDir, now: now)
        if old != new { remove(slug: old, tasksDir: tasksDir) }
    }

    /// At launch, after every task was synced: remove copies of tasks that are
    /// gone (deleted or renamed while JamesDesk was not running). An empty
    /// list does nothing — a tasks folder that could not be read must not look
    /// like "no tasks".
    @discardableResult
    public static func removeOrphans(keeping slugs: Set<String>, tasksDir: URL) -> [String] {
        guard !slugs.isEmpty else { return [] }
        let dir = folder(tasksDir: tasksDir)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var removed: [String] = []
        for name in names.sorted() {
            guard let slug = slug(fileName: name), !slugs.contains(slug),
                  remove(slug: slug, tasksDir: tasksDir) else { continue }
            removed.append(slug)
        }
        return removed
    }

    /// A task's machine state as the launch sync reads it: empty when there is
    /// none, nil when the file is there but unreadable — its copy is then left
    /// as it is, never taken for "no notes".
    public static func machineState(slug: String,
                                    directory: URL = Paths.machineStateDir) -> TaskMachineState? {
        let url = directory.appendingPathComponent(slug + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return TaskMachineState() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TaskMachineState.self, from: data)
    }
}
