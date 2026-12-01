import AppKit
import SwiftUI
import TaskDeckCore

// Tab mode (分頁) — the presentation pieces and the AppKit side of "hidden".
// The rules (order, the tab on show, close / step / ⌘N) are
// TaskDeckCore.TerminalTabRules; TerminalGridView stacks the panes and
// TaskSession owns the state. Nothing in this file reads the model, so it can
// be rendered and exercised on its own.

/// One tab of the strip: a grid pane as its header shows it.
struct TerminalTabItem: Identifiable, Equatable {
    /// The pane's spec id.
    let id: String
    /// 1-based position; ⌘1–⌘9 reach the first nine.
    let number: Int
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
}

/// The strip above the stacked terminals in tab mode. Tabs never close from
/// here (no ✕): closing stays in the pane's ⋯ menu, one deliberate step away.
struct TerminalTabStrip: View {
    let items: [TerminalTabItem]
    var scale: CGFloat = 1
    let onSelect: (String) -> Void

    private var selectedID: String? { items.first(where: \.selected)?.id }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(items) { item in
                        TerminalTabButton(item: item, scale: scale) { onSelect(item.id) }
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
    let action: () -> Void
    @State private var hovering = false

    private var badge: TerminalTabBadge? { TerminalTabBadge(item.live) }
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                PulseDot(pane: item.info, aiOpen: item.aiOpen)
                if item.number <= 9 {
                    Text(String(item.number))
                        .font(Theme.Fonts.mono(9.5 * scale, .medium))
                        .foregroundStyle(item.selected ? Theme.text3 : Theme.text4)
                }
                Text(item.title)
                    .font(Theme.Fonts.ui(11.5 * scale, .semibold))
                    .foregroundStyle(item.selected ? Theme.text : Theme.text2)
                    .lineLimit(1)
                    .frame(maxWidth: 200 * scale, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                if let badge {
                    Text(badge.text)
                        .font(Theme.Fonts.ui(9 * scale, .semibold))
                        .foregroundStyle(badge.tint)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(badge.tint.opacity(0.14), in: Capsule())
                }
            }
            .padding(.leading, 3)
            .padding(.trailing, 10)
            .frame(height: 26 * scale)
            .background(fill, in: shape)
            .overlay(shape.stroke(stroke, lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(item.selected ? .isSelected : [])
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
        if let badge { lines.append(badge.help) }
        return lines.joined(separator: "\n")
    }

    private var accessibilityText: String {
        var parts = ["\(item.title)，第 \(item.number) 個分頁"]
        if let badge { parts.append(badge.text) }
        return parts.joined(separator: "，")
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
