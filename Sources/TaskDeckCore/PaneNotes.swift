import Foundation

/// A pane's own note (James, 2026-12-03): every terminal of a task — every
/// tab in tab mode — gets a note of its own, apart from the task's note.
///
/// Stored in the pane spec (`PaneSpec.note`), machine-local like the pane's
/// name and AI-account label, so it goes wherever the spec goes: renaming the
/// pane or changing its label or account keeps it, and closing the pane drops
/// it with the spec. The task's markdown note mirrors it in its 分頁紀錄
/// section (`PaneLog`): 進行中 follows every edit, and a closed pane's last
/// note stays there under 已關閉. It never reaches the daemon (PaneSpec is not
/// on the wire).
///
/// The notes column shows one pane's note at a time, above the task note:
/// the tab on show in tab mode, the pane last focused in split mode
/// (`target`). A tab or pane header with a note carries a small mark whose
/// tooltip is the start of the note (`preview`).
public enum PaneNoteRules {
    /// What an edit stores: the text exactly as typed — normalising while the
    /// user types would fight the editor — and nil once it is empty, so a
    /// note typed and then cleared leaves no key behind in the JSON.
    public static func stored(_ typed: String) -> String? {
        typed.isEmpty ? nil : typed
    }

    /// Something worth a mark: a note that is more than whitespace.
    public static func hasNote(_ spec: PaneSpec) -> Bool {
        guard let note = spec.note else { return false }
        return !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The start of a note, for a tooltip or a collapsed row: its first
    /// non-blank lines (at most `maxLines`, trailing spaces dropped), cut to
    /// `maxCharacters`, with "…" when anything was left out. nil = no note
    /// worth showing.
    public static func preview(_ note: String?, maxLines: Int = 3,
                               maxCharacters: Int = 120) -> String? {
        guard let note else { return nil }
        let lines = note.components(separatedBy: .newlines)
            .map { line -> String in
                var line = Substring(line)
                while let last = line.last, last.isWhitespace { line = line.dropLast() }
                return String(line)
            }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty, maxLines > 0, maxCharacters > 0 else { return nil }
        var text = lines.prefix(maxLines).joined(separator: "\n")
        var cut = lines.count > maxLines
        if text.count > maxCharacters {
            text = String(text.prefix(maxCharacters))
            while let last = text.last, last.isWhitespace { text.removeLast() }
            cut = true
        }
        return cut ? text + "…" : text
    }

    /// What joins a note's lines on its one-line preview.
    public static let lineSeparator = " · "

    /// The line under a tab's title — and in a split-mode pane header —
    /// while note previews are on (James 2026-12-03: 「tab 下方可不可以顯示備
    /// 注？…我不用點到該 tab 也可以大概知道我上次對那個 tab 做到哪裡」): the
    /// note flattened — every line trimmed, blank lines skipped, runs of
    /// spaces inside a line made one — its lines joined with 「 · 」, and cut
    /// to `maxCharacters` with "…" so a long note is never laid out whole. The
    /// view cuts it again, with a tail ellipsis, to the width it has. nil = no
    /// note worth a line.
    public static func line(_ note: String?, maxCharacters: Int = 200) -> String? {
        guard let note, maxCharacters > 0 else { return nil }
        let lines = note.components(separatedBy: .newlines)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let text = lines.joined(separator: lineSeparator)
        guard text.count > maxCharacters else { return text }
        var cut = String(text.prefix(maxCharacters))
        // Never end on a dangling separator before the "…".
        while let last = cut.last, last.isWhitespace || last == "·" { cut.removeLast() }
        return cut + "…"
    }

    /// The time watermark on a pane's note (James 2026-12-03: 「每個 tab 的備注…
    /// 也一樣要自動加時間水印，就和整個任務的備注一樣」) — the status line's smart
    /// stamp, line by line, applied only when the note is committed (see
    /// `PaneNoteCommits`). Every non-blank line that is new, or changed since
    /// `previous` (the last committed text), gets `TaskStore.statusStamp()` and
    /// a space in front of its text — unless it already begins with a stamp
    /// (`TaskStore.statusHasStamp`: one typed by hand, or an earlier one on a
    /// line edited after it; kept as typed, like the status line's). The stamp
    /// goes after indentation and a Markdown list, task-box, quote or heading
    /// marker, so a list stays a list. Left alone: unchanged lines (the same
    /// text, ignoring surrounding whitespace, counted per occurrence — moving a
    /// line or re-indenting it is no change), blank lines, `---` / `***` rules,
    /// code fences and everything inside them.
    public static func stamped(_ text: String, previous: String?, now: Date = Date()) -> String {
        var unchanged: [String: Int] = [:]
        for line in (previous ?? "").components(separatedBy: "\n") {
            let key = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { unchanged[key, default: 0] += 1 }
        }
        let stamp = TaskStore.statusStamp(now)
        var inFence = false
        return text.components(separatedBy: "\n").map { line -> String in
            let key = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.hasPrefix("```") || key.hasPrefix("~~~") {
                inFence.toggle()
                return line
            }
            guard !inFence, !key.isEmpty else { return line }
            if let count = unchanged[key], count > 0 {
                unchanged[key] = count - 1
                return line
            }
            if key.range(of: #"^([-*_=])(\s*\1){2,}$"#, options: .regularExpression) != nil { return line }
            let (marker, body) = splitMarker(line)
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !TaskStore.statusHasStamp(body) else { return line }
            return marker + stamp + " " + body
        }.joined(separator: "\n")
    }

    /// A line's indentation plus any Markdown list (`- ` `* ` `+ ` `1. ` `1) `,
    /// with a `[ ]` / `[x]` box), quote (`> `) or heading (`## `) marker, and
    /// the text after it.
    static func splitMarker(_ line: String) -> (marker: String, body: String) {
        let pattern = #"^[ \t]*(?:(?:[-*+]|\d{1,9}[.)])[ \t]+(?:\[[ xX]\][ \t]+)?|>[ \t]*|#{1,6}[ \t]+)?"#
        guard let range = line.range(of: pattern, options: .regularExpression) else { return ("", line) }
        return (String(line[range]), String(line[range.upperBound...]))
    }

    /// Where a caret at UTF-16 `offset` in `old` belongs in `new`, when `new`
    /// is `old` with text inserted inside lines and no line added or removed —
    /// a commit's stamps: on the same line, before the same character. nil =
    /// any other change (the editor keeps its own rule for those).
    public static func insertionOffset(_ offset: Int, from old: String, to new: String) -> Int? {
        let oldLines = old.components(separatedBy: "\n")
        let newLines = new.components(separatedBy: "\n")
        guard oldLines.count == newLines.count, offset >= 0 else { return nil }
        var oldStart = 0
        var newStart = 0
        for (o, n) in zip(oldLines, newLines) {
            let a = o as NSString
            let b = n as NSString
            guard b.length >= a.length else { return nil }
            let inserted = b.length - a.length
            var common = 0
            while common < a.length, a.character(at: common) == b.character(at: common) { common += 1 }
            guard a.substring(from: common) == b.substring(from: common + inserted) else { return nil }
            if offset <= oldStart + a.length {
                let column = offset - oldStart
                return newStart + (column < common ? column : column + inserted)
            }
            oldStart += a.length + 1
            newStart += b.length + 1
        }
        return nil
    }

    /// The one switch for every tab's note line: a GUI preference in
    /// UserDefaults like the others, on until switched off.
    public static let previewsKey = "tabNotePreviews"
    public static let previewsDefault = true

    public static func previewsShown(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: previewsKey) as? Bool ?? previewsDefault
    }

    public static func setPreviewsShown(_ shown: Bool, _ defaults: UserDefaults) {
        defaults.set(shown, forKey: previewsKey)
    }

    /// The pane whose note the notes column shows. A side pane (the small
    /// terminals in the notes column, never a tab) when it was the one last
    /// focused, in either mode; otherwise in tab mode the tab on show, and in
    /// split mode the pane last focused — the first grid pane when none is
    /// (just launched) or it has gone. nil = no pane at all.
    /// `tabs` = the grid panes in layout order, `activeTab` the stored tab on
    /// show, `focused` the pane last focused (`TaskSession.focusedSpecID`).
    public static func target(tabMode: Bool, tabs: [String], activeTab: String?,
                              focused: String?, sidePanes: [String]) -> String? {
        if let focused, sidePanes.contains(focused) { return focused }
        if tabMode {
            return TerminalTabRules.selected(order: tabs, active: activeTab) ?? sidePanes.first
        }
        if let focused, tabs.contains(focused) { return focused }
        return tabs.first ?? sidePanes.first
    }
}

/// What each pane's note said when it was last committed — what "new or
/// changed" is measured against when a commit stamps it
/// (`PaneNoteRules.stamped`). It starts as the notes were loaded, so a note
/// nobody edits is never stamped after the fact. A commit happens when the
/// note editor lets go of the keyboard, the notes column turns to another
/// pane, the window stops being key or the app quits — never while typing,
/// whose per-keystroke writes (`PaneNoteRules.stored`) stay as typed.
public struct PaneNoteCommits: Sendable {
    private var committed: [String: String] = [:]

    public init(panes: [PaneSpec]) {
        for pane in panes {
            if let note = pane.note { committed[pane.id] = note }
        }
    }

    /// A pane that arrives with a note already written — a closed tab
    /// reopened (`ClosedTabs`): what it says now counts as committed, so only
    /// lines added or changed from here on are stamped, never the old ones
    /// after the fact.
    public mutating func baseline(_ id: String, note: String?) {
        committed[id] = note
    }

    /// Commit pane `id`'s note as it stands now: the stamped text to store,
    /// or nil when nothing needs writing (no edit since the last commit, or
    /// nothing to stamp). Either way it becomes the baseline.
    public mutating func commit(_ id: String, note: String?, now: Date = Date()) -> String? {
        let current = note ?? ""
        let before = committed[id] ?? ""
        guard current != before else { return nil }
        let stamped = PaneNoteRules.stamped(current, previous: before, now: now)
        committed[id] = stamped.isEmpty ? nil : stamped
        return stamped == current ? nil : stamped
    }
}
