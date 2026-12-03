import AppKit
import SwiftUI
import TaskDeckCore

// A pane's own note (PaneNoteRules): the section above the task note in the
// notes column, and the small mark on a tab or pane header whose pane has a
// note. Nothing here reads the model — NotesColumn, the tab strip and the
// pane header feed it — so it can be rendered on its own.

enum PaneNoteLayout {
    /// The section's label row (chevron, title, pane name).
    static let rowHeight: CGFloat = 24
    /// The editor's text inset, tighter than the task note's 8 × 6.
    static let inset = NSSize(width: 8, height: 4)
    /// The editor's font size before the UI scale; the task note's is 13.
    static let fontSize: CGFloat = 12
    /// The tallest the editor grows before it scrolls: 220 pt, or 30 % of a
    /// short column.
    static let capHeight: CGFloat = 220
    static let capShare: CGFloat = 0.3

    /// The whole section: the row, the editor while expanded, the 1 pt rule
    /// under it.
    static func sectionHeight(editor: CGFloat, expanded: Bool) -> CGFloat {
        rowHeight + (expanded ? editor : 0) + 1
    }

    /// The editor's height for `text` in a column `width` wide: what its text
    /// view lays out (same attributes, inset and line-fragment padding — an
    /// offscreen TextKit 1 layout matches the view's TextKit 2 one to half a
    /// point, wrapping included), at least one line, at most the cap, past
    /// which it scrolls.
    static func editorHeight(text: String, width: CGFloat, fontSize: CGFloat,
                             columnHeight: CGFloat) -> CGFloat {
        let one = measure(" ", width: width, fontSize: fontSize)
        let cap = max(one, min(capHeight, columnHeight * capShare))
        return min(max(one, measure(text, width: width, fontSize: fontSize)), cap)
    }

    private struct Key: Hashable {
        let text: String
        let width: CGFloat
        let fontSize: CGFloat
    }
    /// The notes column re-renders on every keystroke in either note; a short
    /// note is laid out once per (text, width, size). Main thread only (view
    /// bodies), like `Theme.Fonts`' cache.
    nonisolated(unsafe) private static var cache: [Key: CGFloat] = [:]

    private static func measure(_ text: String, width: CGFloat, fontSize: CGFloat) -> CGFloat {
        let key = Key(text: text, width: width, fontSize: fontSize)
        if let hit = cache[key] { return hit }
        let storage = NSTextStorage(string: text.isEmpty ? " " : text,
                                    attributes: MarkdownNotesEditor.textAttributes(fontSize: fontSize))
        let container = NSTextContainer(size: NSSize(width: max(1, width - inset.width * 2),
                                                     height: .greatestFiniteMagnitude))
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        // The extra line fragment is the empty last line after a newline.
        let used = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
        let height = ceil(used) + inset.height * 2
        if cache.count > 32 { cache.removeAll() }
        cache[key] = height
        return height
    }
}

/// The pane's note above the task note: a label row naming the pane (click to
/// fold or unfold), then an editor that grows with the text up to its cap.
/// Typing writes through `onEdit` on every keystroke, as the task note does;
/// the machine state saves itself 0.5 s after the last one.
struct PaneNoteSection: View {
    /// The pane's spec id: each pane gets an editor of its own (undo stack,
    /// scroll position), while the row and its fold state stay put.
    let paneID: String
    /// A tab in tab mode (分頁備註); otherwise a pane in split mode or a side
    /// pane (終端備註).
    let isTab: Bool
    /// The pane's name on show (`PaneLabelRules.displayTitle`).
    let paneName: String
    let text: String
    let onEdit: (String) -> Void
    @Binding var expanded: Bool
    /// From `PaneNoteLayout.editorHeight`; the caller budgets the column with
    /// `PaneNoteLayout.sectionHeight`, which this body is exactly.
    let editorHeight: CGFloat
    let fontSize: CGFloat
    /// A pending 編輯備註… for this pane: unfolds the section and takes the
    /// keyboard.
    let focusSerial: UInt64?
    let onFocus: () -> Void
    /// Commit the pane notes (their time stamps): the editor let go of the
    /// keyboard, the column turned to another pane, or the section went away.
    var onCommit: () -> Void = {}

    private var title: String { isTab ? "分頁備註" : "終端備註" }
    private var noun: String { isTab ? "分頁" : "終端" }

    var body: some View {
        VStack(spacing: 0) {
            row
            if expanded {
                // The hint is drawn by the text view itself, so it is gone
                // from the first 注音 symbol of a composition.
                MarkdownNotesEditor(text: Binding(get: { text }, set: onEdit),
                                    fontSize: fontSize, onFocus: onFocus,
                                    onEndEditing: onCommit,
                                    inset: PaneNoteLayout.inset, focusSerial: focusSerial,
                                    placeholder: "這個\(noun)在做什麼…")
                    .id(paneID)
                    .frame(height: editorHeight)
            }
            Rectangle().fill(Theme.border).frame(height: 1)
        }
        .background(Color.white.opacity(0.02))
        // `initial`: the request may arrive with the section itself (a task
        // just opened, its first pane).
        .onChange(of: focusSerial, initial: true) { _, serial in
            if serial != nil, !expanded { expanded = true }
        }
        // Another tab or pane on show, or the task gone from screen: the note
        // being left commits (after this update — it writes the model).
        .onChange(of: paneID) { _, _ in DispatchQueue.main.async { onCommit() } }
        .onDisappear { DispatchQueue.main.async { onCommit() } }
    }

    private var row: some View {
        HStack(spacing: 6) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(Theme.text3)
                .frame(width: 10)
            Text(title)
                .font(Theme.Fonts.ui(10.5, .semibold))
                .foregroundStyle(Theme.text2)
                .fixedSize()
            Text("·")
                .font(Theme.Fonts.ui(10.5))
                .foregroundStyle(Theme.text4)
            Text(paneName)
                .font(Theme.Fonts.ui(10.5, .medium))
                .foregroundStyle(Theme.text3)
                .lineLimit(1)
            // Folded: the note's first line, so a glance says there is one.
            if !expanded, let first = PaneNoteRules.preview(text, maxLines: 1, maxCharacters: 60) {
                Text(first)
                    .font(Theme.Fonts.ui(10.5))
                    .foregroundStyle(Theme.text4)
                    .lineLimit(1)
                    .padding(.leading, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: PaneNoteLayout.rowHeight)
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
        .help("每個\(noun)各自一則備註，存在這台 Mac，也自動記到這個任務筆記最後的「分頁紀錄」（Obsidian 看得到）。改名、改 AI 帳號都會保留；關閉這個\(noun)後，最後的備註留在「分頁紀錄」的「已關閉」。點這一列收合／展開。")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(title)，\(paneName)，\(expanded ? "已展開" : "已收合")")
    }
}

/// The task note's 分頁紀錄 section, read-only (`PaneLog.readable`): the task
/// note editor leaves it out so typing there can never change it, and this is
/// where it is read in the app. Opened from the notes column's header.
struct PaneLogPopover: View {
    let section: String
    let onOpenInObsidian: () -> Void

    private var textHeight: CGFloat {
        let lines = section.components(separatedBy: "\n").count
        return min(360, CGFloat(lines) * 15.5 + 6)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("分頁紀錄")
                .font(Theme.Fonts.display(13, .semibold))
                .foregroundStyle(Theme.text)
            Text("JamesDesk 自動維護：「進行中」跟著分頁備註更新，關掉的分頁留在「已關閉」。這裡唯讀；它在 Obsidian 筆記的最後，「已關閉」可以在那裡改。")
                .font(Theme.Fonts.ui(11))
                .foregroundStyle(Theme.text3)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(section)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.text2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: textHeight)
            HStack {
                Spacer()
                Button("在 Obsidian 開啟", action: onOpenInObsidian)
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 460)
    }
}

/// The mark on a tab or pane header whose pane has a note; the tooltip is the
/// start of the note (`PaneNoteRules.preview`).
struct PaneNoteMark: View {
    let preview: String
    var scale: CGFloat = 1
    /// On the tab on show: one step brighter, like its number.
    var selected = false

    var body: some View {
        Image(systemName: "note.text")
            .font(.system(size: 9 * scale, weight: .medium))
            .foregroundStyle(selected ? Theme.text2 : Theme.text3)
            .help("備註：\n\(preview)")
            .accessibilityLabel("有備註")
    }
}
