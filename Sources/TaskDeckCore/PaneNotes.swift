import Foundation

/// A pane's own note (James, 2026-12-03): every terminal of a task — every
/// tab in tab mode — gets a note of its own, apart from the task's note.
///
/// Stored in the pane spec (`PaneSpec.note`), machine-local like the pane's
/// name and AI-account label, so it goes wherever the spec goes: renaming the
/// pane or changing its label or account keeps it, and closing the pane drops
/// it with the spec. It is never written into the task's markdown note in the
/// vault (whose only structure stays the session manifest) and never reaches
/// the daemon (PaneSpec is not on the wire).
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
