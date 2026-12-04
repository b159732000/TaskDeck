import AppKit
import SwiftUI
import TaskDeckCore

// Tab mode (分頁) — the presentation pieces and the AppKit side of "hidden",
// plus a pane's own name and AI-account label (chip, inline rename field, the
// 重新命名… / 編輯備註… / AI 帳號 menu items), which the pane header shares in
// split mode. The pane's note itself is PaneNoteViews.swift.
// The rules (order, the tab on show, close / step / ⌘N; names and labels) are
// TaskDeckCore.TerminalTabRules and PaneLabelRules; TerminalGridView stacks
// the panes and TaskSession owns the state. Nothing in this file reads the
// model, so it can be rendered and exercised on its own.

/// One tab of the strip: a grid pane as its header shows it.
struct TerminalTabItem: Identifiable, Equatable {
    /// The pane's spec id.
    let id: String
    /// 1-based position; ⌘1–⌘9 reach the first nine.
    let number: Int
    /// The name on show: the user's own (`PaneSpec.customTitle`), else the
    /// pane title (`PaneLabelRules.displayTitle`).
    let title: String
    /// The pane's runtime and whether an AI CLI is open in it — the pane
    /// header's dot (`PulseDot(pane:aiOpen:)`).
    let info: PaneInfo?
    let aiOpen: Bool
    /// What the AI in it is doing, from the hook signal of the session the
    /// pane runs (`AppModel.paneLive`): a background tab that runs, owes a
    /// reply or waits on a permission prompt says so.
    let live: LiveState
    let selected: Bool
    /// The AI account the pane is marked with (a team id, nil = none) and the
    /// chip that says so (its short alias; nil when hidden because it would
    /// only repeat the name, `PaneLabelRules.chip`).
    var label: String? = nil
    var chip: String? = nil
    /// The right-click 「AI 帳號」 submenu.
    var labelChoices: [PaneLabelChoice] = []
    /// The start of the pane's own note (`PaneNoteRules.preview`); nil = no
    /// note, no mark.
    var notePreview: String? = nil
    /// The note as one line under the title (`PaneNoteRules.line`, as of the
    /// last machine-state save); nil = no note, an empty line.
    var noteLine: String? = nil
}

/// A tab's vertical layout: one row, or with note lines on the title row and
/// the note line under it. Every tab of the strip gets the same height either
/// way, note or not, so nothing moves when a note gets its first character.
enum TerminalTabLayout {
    static let rowHeight: CGFloat = 26
    static let titleRowHeight: CGFloat = 23
    static let noteLineHeight: CGFloat = 16
    static let noteFontSize: CGFloat = 10
    /// The note line starts under the dot's visible edge: PulseDot is a 7 pt
    /// dot centred in 17 pt.
    static let noteInset: CGFloat = 5
    /// The × of a hovered tab: its square, and its gap to the tab's right
    /// edge. Its room is kept in every tab, × or not, so hovering a tab never
    /// changes its width.
    static let closeSize: CGFloat = 14
    static let closeTrailing: CGFloat = 4
}

/// The strip above the stacked terminals in tab mode. A hovered tab shows an
/// × (James 2026-12-04) that closes it the way the pane ⋯ menu's 關閉 does —
/// `TaskSession.closePane`, recorded in 已關閉 and reopened from there or with
/// ⇧⌘T — asking first only while something in it is at work
/// (`TerminalTabRules.closeNeedsConfirmation`). A double-click on a tab (or
/// right-click → 重新命名…) renames it in place; right-click → AI 帳號 marks
/// the account it uses, → 編輯備註… opens its note.
struct TerminalTabStrip: View {
    let items: [TerminalTabItem]
    var scale: CGFloat = 1
    let onSelect: (String) -> Void
    /// A rename finished: (spec id, typed name, `explicit` = Return rather
    /// than a click elsewhere). An empty name means the default again.
    var onRename: (String, String, Bool) -> Void = { _, _, _ in }
    /// A rename was cancelled with Esc.
    var onRenameCancel: (String) -> Void = { _ in }
    /// A pick in the AI 帳號 menu: (spec id, team id; "" = 不標明).
    var onPickLabel: (String, String) -> Void = { _, _ in }
    /// 編輯備註…: show the tab, its note unfolded in the notes column, with the
    /// keyboard there.
    var onEditNote: (String) -> Void = { _ in }
    /// Every tab carries its note as a second line (`PaneNoteRules.previewsKey`).
    var showNoteLines = false
    /// The switch at the strip's end; nil = no switch.
    var onToggleNoteLines: (() -> Void)? = nil
    /// A hovered tab's ×: close that tab (spec id); nil = no ×.
    var onClose: ((String) -> Void)? = nil
    /// Ask before closing this tab — read at the click, so it is what the tab
    /// is doing then.
    var confirmClose: (String) -> Bool = { _ in false }
    /// Shown before the note-lines switch (the 已關閉 list).
    var accessory: AnyView? = nil
    /// The task the strip belongs to, for the dev driver (`DevPresses`).
    var devTask: String? = nil

    /// The tab whose name is being edited.
    @State private var renaming: String?
    /// The last × that closed a tab: a double-click's second click lands on
    /// the tab that slid under the pointer, and must neither close nor
    /// rename it.
    @State private var lastClose: Date?

    private var selectedID: String? { items.first(where: \.selected)?.id }

    private var closedJustNow: Bool {
        !TerminalTabRules.acceptsClose(lastClose: lastClose, now: Date())
    }

    var body: some View {
        HStack(spacing: 6) {
            tabs
            if let accessory { accessory }
            if let onToggleNoteLines {
                TabNoteLinesToggle(isOn: showNoteLines, scale: scale, action: onToggleNoteLines)
            }
        }
    }

    private func close(_ id: String, with action: (String) -> Void) {
        let now = Date()
        guard TerminalTabRules.acceptsClose(lastClose: lastClose, now: now) else { return }
        lastClose = now
        if renaming == id { renaming = nil }
        action(id)
    }

    private var tabs: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(items) { item in
                        TerminalTabButton(
                            item: item, scale: scale, editing: renaming == item.id,
                            showNoteLine: showNoteLines,
                            onSelect: { onSelect(item.id) },
                            onBeginRename: { if !closedJustNow { renaming = item.id } },
                            onRename: { text, explicit in
                                if renaming == item.id { renaming = nil }
                                onRename(item.id, text, explicit)
                            },
                            onRenameCancel: {
                                if renaming == item.id { renaming = nil }
                                onRenameCancel(item.id)
                            },
                            onPickLabel: { onPickLabel(item.id, $0) },
                            onEditNote: { onEditNote(item.id) },
                            onClose: onClose.map { action in { close(item.id, with: action) } },
                            confirmClose: { confirmClose(item.id) },
                            devTask: devTask)
                            .id(item.id)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
            }
            // A horizontal ScrollView is vertically greedy: in the grid's
            // VStack it would split the height with the terminals.
            .fixedSize(horizontal: false, vertical: true)
            // Keep the tab on show in view when ⇧⌘[ / ⇧⌘] / ⌘N moves past
            // the visible part of a long strip. No animation.
            .onAppear { if let id = selectedID { proxy.scrollTo(id) } }
            .onChange(of: selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }
}

private struct TerminalTabButton: View {
    let item: TerminalTabItem
    let scale: CGFloat
    let editing: Bool
    /// Note lines on: the tab is two rows tall, note or not.
    let showNoteLine: Bool
    let onSelect: () -> Void
    let onBeginRename: () -> Void
    let onRename: (String, Bool) -> Void
    let onRenameCancel: () -> Void
    let onPickLabel: (String) -> Void
    let onEditNote: () -> Void
    /// The ×; nil = the strip has none.
    let onClose: (() -> Void)?
    let confirmClose: () -> Bool
    /// The task, for the dev driver (`DevPresses`).
    let devTask: String?
    @State private var hovering = false
    @State private var hoveringClose = false
    /// The × asked "close it anyway?" (something in the tab is at work).
    @State private var askingClose = false

    private var badge: TerminalTabBadge? { TerminalTabBadge(item.live) }
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous)
    }

    /// The title row's height: the tab's own, or its first row with note lines.
    private var titleHeight: CGFloat {
        showNoteLine ? TerminalTabLayout.titleRowHeight : TerminalTabLayout.rowHeight
    }

    var body: some View {
        Group {
            if editing {
                // No Button around the field while it edits: the clicks are
                // the text field's.
                tab
            } else {
                Button(action: click) { tab }
                    .buttonStyle(.plain)
            }
        }
        // The tab's own tooltip and VoiceOver label — not the ×'s, which has
        // its own.
        .help(help)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(item.selected ? .isSelected : [])
        // Over the tab, not inside its Button: a click on the × is the ×'s,
        // and with the × hidden the click goes through to the tab.
        .overlay(alignment: .topTrailing) {
            closeButton
                .padding(.trailing, TerminalTabLayout.closeTrailing * scale)
                .padding(.top, (titleHeight - TerminalTabLayout.closeSize) / 2 * scale)
        }
        .onHover { hovering = $0 }
        .contextMenu {
            PaneNameMenuItems(choices: item.labelChoices,
                              onRename: onBeginRename, onEditNote: onEditNote,
                              onPickLabel: onPickLabel)
        }
    }

    /// The first click shows the tab; the second click of a double-click
    /// renames it, the way a Finder name does. Read from the click itself so
    /// a double-click selects once and never queues a second keyboard hand-off
    /// that would pull focus out of the name field.
    private func click() {
        if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
            onBeginRename()
        } else {
            onSelect()
        }
    }

    /// The × of a hovered tab: always laid out (its room is in the title row),
    /// shown and clickable only on hover — and for VoiceOver, which reaches it
    /// any time. A tab being renamed has none.
    @ViewBuilder private var closeButton: some View {
        if let onClose {
            let shown = (hovering || askingClose) && !editing
            let press = { if confirmClose() { askingClose = true } else { onClose() } }
            Button(action: press) {
                Image(systemName: "xmark")
                    .font(.system(size: 7.5 * scale, weight: .bold))
                    .foregroundStyle(hoveringClose ? Theme.text : Theme.text3)
                    .frame(width: TerminalTabLayout.closeSize * scale,
                           height: TerminalTabLayout.closeSize * scale)
                    .background(Circle().fill(Color.white.opacity(hoveringClose ? 0.14 : 0)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(shown)
            .onHover { hoveringClose = $0 }
            .help("關閉這個分頁（關掉的分頁可以從「已關閉」或 ⇧⌘T 重新打開，AI 對話會接回）")
            .accessibilityLabel("關閉分頁「\(item.title)」")
            .devPressTarget("關閉分頁「\(item.title)」", task: devTask, action: press)
            .popover(isPresented: $askingClose, arrowEdge: .bottom) { closeConfirmation(onClose) }
        }
    }

    /// Something in the tab is at work: say what closing does, close only on
    /// a second, deliberate click. Esc keeps it.
    private func closeConfirmation(_ close: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("「\(item.title)」還在跑")
                .font(Theme.Fonts.ui(12.5, .semibold))
                .foregroundStyle(Theme.text)
            Text("關掉會中斷它正在做的事。之後可以從「已關閉」或 ⇧⌘T 重新打開，AI 對話會接回原本那段，但這一輪做到一半的會停掉。")
                .font(Theme.Fonts.ui(11))
                .foregroundStyle(Theme.text2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button("不關") { askingClose = false }
                    .keyboardShortcut(.cancelAction)
                Button("關閉分頁", role: .destructive) {
                    askingClose = false
                    close()
                }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 300)
    }

    private var tab: some View {
        titleRow
            .frame(height: titleHeight * scale)
            // The note line's height is reserved in every tab while lines are
            // on, so a note's first character or its last never resizes a
            // tab. Drawn over that space, it takes the width the title row
            // gives the tab and cuts its tail there; it never widens the tab.
            .padding(.bottom, showNoteLine ? TerminalTabLayout.noteLineHeight * scale : 0)
            .overlay(alignment: .bottomLeading) {
                if showNoteLine, let line = item.noteLine {
                    Text(line)
                        .font(Theme.Fonts.ui(TerminalTabLayout.noteFontSize * scale))
                        .foregroundStyle(item.selected ? Theme.text2 : Theme.text3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, TerminalTabLayout.noteInset)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: TerminalTabLayout.noteLineHeight * scale, alignment: .top)
                }
            }
            .padding(.leading, 3)
            .padding(.trailing, onClose == nil ? 10 : TerminalTabLayout.closeTrailing * scale)
            .background(fill, in: shape)
            .overlay(shape.stroke(stroke, lineWidth: 1))
            .contentShape(shape)
    }

    private var titleRow: some View {
        HStack(spacing: 5) {
            PulseDot(pane: item.info, aiOpen: item.aiOpen)
            if item.number <= 9 {
                Text(String(item.number))
                    .font(Theme.Fonts.mono(9.5 * scale, .medium))
                    .foregroundStyle(item.selected ? Theme.text3 : Theme.text4)
            }
            if editing {
                PaneTitleField(initial: item.title,
                               font: Theme.Fonts.ui(11.5 * scale, .semibold),
                               width: 150 * scale,
                               onCommit: onRename, onCancel: onRenameCancel)
            } else {
                Text(item.title)
                    .font(Theme.Fonts.ui(11.5 * scale, .semibold))
                    .foregroundStyle(item.selected ? Theme.text : Theme.text2)
                    .lineLimit(1)
                    .frame(maxWidth: 200 * scale, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                // With note lines on, the line says it — and a mark coming
                // and going would change the tab's width.
                if !showNoteLine, let note = item.notePreview {
                    PaneNoteMark(preview: note, scale: scale, selected: item.selected)
                }
            }
            if let chip = item.chip {
                PaneLabelChip(text: chip, team: item.label ?? chip, scale: scale)
            }
            if let badge {
                Text(badge.text)
                    .font(Theme.Fonts.ui(9 * scale, .semibold))
                    .foregroundStyle(badge.tint)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(badge.tint.opacity(0.14), in: Capsule())
            }
            // The ×'s room (the × itself is an overlay over it).
            if onClose != nil {
                Color.clear.frame(width: TerminalTabLayout.closeSize * scale, height: 1)
            }
        }
    }

    /// The tab on show is the one accent-tinted surface, like a selected
    /// sidebar row; the rest are faint chips that brighten on hover.
    private var fill: Color {
        if item.selected { return Theme.accent.opacity(0.17) }
        return Color.white.opacity(hovering ? 0.065 : 0.03)
    }

    /// A background tab that needs you (要授權 / 新輸出) also gets its
    /// badge colour as the outline, so it reads from across the strip.
    private var stroke: Color {
        if item.selected { return Theme.accent.opacity(0.55) }
        if let badge, item.live != .running { return badge.tint.opacity(0.5) }
        return Theme.border
    }

    private var help: String {
        let position = item.number <= 9
            ? "第 \(item.number) 個分頁（⌘\(item.number)）"
            : "第 \(item.number) 個分頁"
        var lines = ["\(item.title) — \(position)"]
        if let note = item.notePreview { lines.append("備註：\(note)") }
        if let label = item.label { lines.append("標明的 AI 帳號：\(label)") }
        if let badge { lines.append(badge.help) }
        lines.append(onClose == nil
            ? "雙擊改名；右鍵可改名、編輯備註、標明 AI 帳號"
            : "雙擊改名；右鍵可改名、編輯備註、標明 AI 帳號；右端的 × 關閉")
        return lines.joined(separator: "\n")
    }

    private var accessibilityText: String {
        var parts = ["\(item.title)，第 \(item.number) 個分頁"]
        if showNoteLine, let line = item.noteLine {
            parts.append("備註：\(line)")
        } else if item.notePreview != nil {
            parts.append("有備註")
        }
        if let label = item.label { parts.append("AI 帳號 \(label)") }
        if let badge { parts.append(badge.text) }
        return parts.joined(separator: "，")
    }
}

// MARK: - A pane's own name and AI-account label (tab and pane header)

/// One row of a pane's 「AI 帳號」 menu (tab right-click, pane ⋯): a
/// configured team, or 不標明 (`id` ""). Display only — see PaneLabelRules.
struct PaneLabelChoice: Identifiable, Equatable {
    /// The team id; "" = 不標明.
    let id: String
    let title: String
    /// The pane's current label (✓).
    let checked: Bool
    /// The account the AI CLI in the pane actually runs right now — the
    /// account menus' 「正在跑」, a hint only.
    let running: Bool
}

/// 重新命名…, 編輯備註… and the 「AI 帳號」 submenu, shared by a tab's
/// right-click menu and the pane's ⋯ menu (which is how split mode and side
/// panes reach them).
struct PaneNameMenuItems: View {
    let choices: [PaneLabelChoice]
    let onRename: () -> Void
    /// The pane's own note, in the notes column (`TaskSession.editPaneNote`).
    let onEditNote: () -> Void
    let onPickLabel: (String) -> Void

    var body: some View {
        Button("重新命名…", action: onRename)
        Button("編輯備註…", action: onEditNote)
        Menu("AI 帳號") {
            ForEach(choices.filter { !$0.id.isEmpty }) { choice in
                Button { onPickLabel(choice.id) } label: {
                    accountMenuRow(choice.title, chosen: choice.checked, running: choice.running)
                }
            }
            if let none = choices.first(where: { $0.id.isEmpty }) {
                Divider()
                Button { onPickLabel("") } label: {
                    accountMenuRow(none.title, chosen: none.checked, running: false)
                }
            }
        }
    }
}

/// One row of an account menu (task, pane, a pane's label): ✓ on the one
/// chosen, 「正在跑」 on the one actually running.
@ViewBuilder
func accountMenuRow(_ title: String, chosen: Bool, running: Bool) -> some View {
    let text = running ? "\(title) · 正在跑" : title
    if chosen {
        Label(text, systemImage: "checkmark")
    } else {
        Text(text)
    }
}

/// A pane's AI-account label beside its name — the sidebar's account chip
/// (short alias, mono, accent capsule).
struct PaneLabelChip: View {
    let text: String
    /// The full team id, for the tooltip.
    let team: String
    var scale: CGFloat = 1

    var body: some View {
        Text(text)
            .font(Theme.Fonts.mono(9 * scale, .medium))
            .foregroundStyle(Theme.accent)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Theme.accent.opacity(0.14), in: Capsule())
            .help("標明的 AI 帳號：\(team)（只是標示，不會換掉終端裡的帳號）")
    }
}

/// Inline rename of a pane, in its tab or its header. It takes the keyboard
/// when it appears with the name selected; Return saves, Esc cancels, and a
/// click elsewhere saves too. An empty name goes back to the default — the
/// caller stores it through `PaneLabelRules.customTitle`.
struct PaneTitleField: View {
    let initial: String
    let font: Font
    let width: CGFloat
    /// (typed text, `explicit`: Return rather than focus moving away).
    let onCommit: (String, Bool) -> Void
    let onCancel: () -> Void

    @State private var text: String
    @State private var done = false
    @FocusState private var focused: Bool

    init(initial: String, font: Font, width: CGFloat,
         onCommit: @escaping (String, Bool) -> Void, onCancel: @escaping () -> Void) {
        self.initial = initial
        self.font = font
        self.width = width
        self.onCommit = onCommit
        self.onCancel = onCancel
        _text = State(initialValue: initial)
    }

    var body: some View {
        TextField("", text: $text, prompt: Text("終端名稱"))
            .textFieldStyle(.plain)
            .font(font)
            .foregroundStyle(Theme.text)
            .lineLimit(1)
            // Its full width in the tab strip (a scroll view proposes none);
            // a narrow pane header may squeeze it.
            .frame(minWidth: min(60, width), idealWidth: width, maxWidth: width)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Theme.terminalBG, in: RoundedRectangle(cornerRadius: Theme.Radius.xs / 2))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.xs / 2)
                .stroke(Theme.accent.opacity(0.55), lineWidth: 1))
            .focused($focused)
            .onSubmit { finish { onCommit(text, true) } }
            .onExitCommand { finish { onCancel() } }
            .onChange(of: focused) { _, now in
                if !now { finish { onCommit(text, false) } }
            }
            // After this update: SwiftUI applies focus on the next pass.
            .onAppear { DispatchQueue.main.async { focused = true } }
    }

    /// Exactly once: Return or Esc removes the field, which then loses focus.
    private func finish(_ action: () -> Void) {
        guard !done else { return }
        done = true
        action()
    }
}

/// The live-state chip of a tab — the 長期運行 row badge's words and colours,
/// said of one terminal.
private struct TerminalTabBadge {
    let text: String
    let tint: Color
    let help: String

    init?(_ state: LiveState) {
        switch state {
        case .permission:
            (text, tint, help) = ("要授權", Theme.crit, "這個終端停在權限確認，等你處理")
        case .newOutput:
            (text, tint, help) = ("新輸出", Theme.Lane.you, "AI 停下來了，有你還沒看的輸出")
        case .running:
            (text, tint, help) = ("在跑", Theme.Lane.ai, "AI 正在跑（主對話，或它留下的背景工作）")
        case .quiet:
            return nil
        }
    }
}

/// The task header's 分割／分頁 switch, next to 新終端. One icon, lit while
/// the task is in tab mode.
struct TerminalViewModeToggle: View {
    static let icon = "rectangle.topthird.inset.filled"

    let isTabMode: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: Self.icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isTabMode ? Theme.accent : Theme.text2)
                .frame(width: 24, height: 18)
                .background(background, in: RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(isTabMode ? Theme.accent.opacity(0.55) : Theme.border,
                                lineWidth: hovering || isTabMode ? 1 : 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(isTabMode
            ? "分頁顯示中：一次看一個終端，用上方的分頁切換（⇧⌘[ ／ ⇧⌘]、⌘1–⌘9）。點一下回到分割畫面。"
            : "分割畫面：終端全部並排。點一下改成分頁——一次看一個終端，用上方的分頁切換（⇧⌘[ ／ ⇧⌘]、⌘1–⌘9）。")
        .accessibilityLabel(isTabMode ? "改回分割畫面" : "改成分頁顯示")
    }

    private var background: Color {
        if isTabMode { return Theme.accent.opacity(0.14) }
        return hovering ? Theme.paneHeaderBG : .clear
    }
}

/// The strip's own switch for every tab's note line, at its trailing end —
/// one global setting (`PaneNoteRules.previewsKey`; the 終端 menu has it too).
/// Lit while the lines are on.
struct TabNoteLinesToggle: View {
    let isOn: Bool
    var scale: CGFloat = 1
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "note.text")
                .font(.system(size: 10.5 * scale, weight: .medium))
                .foregroundStyle(isOn ? Theme.accent : Theme.text3)
                .frame(width: 24 * scale, height: 20 * scale)
                .background(background, in: RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(isOn ? Theme.accent.opacity(0.45) : Theme.border,
                                lineWidth: hovering || isOn ? 1 : 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(isOn
            ? "分頁備註：顯示中。每個分頁標題下方是它的備註（各行接成一行，太長的截掉；滑過分頁可看較完整的內容）；分割畫面顯示在終端標題列。點一下隱藏全部分頁的備註。"
            : "分頁備註：已隱藏。點一下在每個分頁標題下方顯示它的備註，不用點進分頁就知道上次做到哪裡。")
        .accessibilityLabel(isOn ? "隱藏分頁備註" : "顯示分頁備註")
    }

    private var background: Color {
        if isOn { return Theme.accent.opacity(0.12) }
        return hovering ? Theme.paneHeaderBG : .clear
    }
}

/// The AppKit half of a background tab. Tab mode keeps every tab's terminal
/// view built and attached, stacked in one frame, so switching is instant,
/// scrollback stays and every PTY keeps one size. Hidden means `isHidden`:
/// AppKit neither draws the view nor hit-tests it, and skips it as a key
/// view. On top of that a hidden terminal gives the keyboard up before it
/// disappears and sends nothing to its PTY.
enum TerminalStack {
    /// Show or hide one stacked terminal.
    static func setVisible(_ view: NSView, _ visible: Bool) {
        guard view.isHidden == visible else { return }
        // Resign first: typing must never land in a hidden tab, and AppKit's
        // own hand-off on hide (to the next valid key view) is not something
        // to rely on inside a SwiftUI hierarchy.
        if !visible, let window = view.window, holdsFocus(view, in: window) {
            window.makeFirstResponder(nil)
        }
        view.isHidden = !visible
        // Output kept arriving while it was hidden (the grid is current, only
        // never drawn): paint it fresh in the same pass that shows it.
        if visible { view.needsDisplay = true }
    }

    /// `view`, or something inside it, is the window's first responder.
    static func holdsFocus(_ view: NSView, in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    /// Give `view` the keyboard on the next turn of the run loop: SwiftUI
    /// calls in mid-update, and becoming first responder reports focus back
    /// into the model. Skipped if the view was hidden again meanwhile or never
    /// reached a window.
    static func focus(_ view: NSView) {
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window,
                  !view.isHiddenOrHasHiddenAncestor,
                  window.firstResponder !== view else { return }
            window.makeFirstResponder(view)
        }
    }

    /// May bytes from this terminal view go to its PTY? Not from a hidden
    /// tab: AppKit's macOS 26 mouse-moved fallback (SwiftTerm's per-window
    /// monitor) still reaches every terminal under the pointer, and would send
    /// mouse reports to a hidden TUI. The one exception is a raw-replay pane,
    /// whose answers to terminal queries only the GUI's local parser can give.
    static func acceptsInput(from view: NSView, rawTransport: Bool) -> Bool {
        rawTransport || !view.isHiddenOrHasHiddenAncestor
    }
}
