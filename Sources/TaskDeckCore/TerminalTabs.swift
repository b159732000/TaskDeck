import Foundation

/// Tab mode for a task's terminal grid (James, 2026-12-01: 「jamesdesk 能不能
/// 除了現在的分割畫面展示 session，也支持在同個任務裡面用 tab 切換不同
/// shell？」).
///
/// A task shows its grid terminals either as the split tree (分割, the
/// original look) or one at a time behind a tab strip (分頁). The mode and the
/// tab on show live in the machine state (`TaskMachineState.viewMode` /
/// `.activeTab`). Tab mode never edits the layout tree, so going back to split
/// shows exactly the old layout, and side panes (the notes column) are never
/// tabs. Everything here is a pure function of the layout and the stored ids;
/// the GUI's tab strip, its menu commands and TaskSession read it.
public enum TerminalTabRules {
    /// `TaskMachineState.viewMode` of a task in tab mode. nil — or any other
    /// value — is split.
    public static let tabsMode = "tabs"

    /// The tabs in layout order: depth-first, first child before second —
    /// left→right, top→bottom, the way the split grid reads.
    public static func order(_ layout: LayoutNode?) -> [String] {
        guard let layout else { return [] }
        return LayoutOps.paneIDs(layout)
    }

    /// The tab on show: the stored one while it is still a tab. A stale id
    /// (its pane closed, the layout changed elsewhere) or none falls back to
    /// the first tab; nil only when there are no tabs.
    public static func selected(order: [String], active: String?) -> String? {
        if let active, order.contains(active) { return active }
        return order.first
    }

    /// Entering tab mode: the pane last focused in split mode, else the first
    /// tab. A side pane was never a tab, so it counts as "none".
    public static func entry(order: [String], lastFocused: String?) -> String? {
        selected(order: order, active: lastFocused)
    }

    /// The tab that takes over when `closing` goes away: its right-hand
    /// neighbour, else the left one. nil when it was the only tab, or not a
    /// tab at all.
    public static func neighbour(order: [String], closing: String) -> String? {
        guard let index = order.firstIndex(of: closing) else { return nil }
        if index + 1 < order.count { return order[index + 1] }
        return index > 0 ? order[index - 1] : nil
    }

    /// ⇧⌘] (+1) / ⇧⌘[ (−1): the tab `offset` steps from the one on show,
    /// wrapping around at both ends. `current` is the stored id; a stale one
    /// counts from the tab actually shown (the first).
    public static func step(order: [String], from current: String?, by offset: Int) -> String? {
        guard let shown = selected(order: order, active: current),
              let index = order.firstIndex(of: shown) else { return nil }
        let count = order.count
        return order[((index + offset) % count + count) % count]
    }

    /// ⌘1–⌘9: the tab at that 1-based position; nil past the last tab.
    public static func tab(order: [String], number: Int) -> String? {
        guard number >= 1, number <= order.count else { return nil }
        return order[number - 1]
    }
}
