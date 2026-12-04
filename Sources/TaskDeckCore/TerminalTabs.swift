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

    // MARK: The × on a tab (James 2026-12-04)

    /// The × on a hovered tab closes it the way the pane ⋯ menu's 關閉 does,
    /// at once — a tab closed by mistake comes back from 已關閉 / ⇧⌘T
    /// (`ClosedTabs`), its conversation resumed. Except while something in it
    /// is at work: an AI mid-turn or at a permission prompt, a command still
    /// running. One click on a small target would cut that off, so the × asks
    /// first. An AI that finished its turn, a quiet shell: no question.
    public static func closeNeedsConfirmation(live: LiveState, activity: PaneActivityKind?) -> Bool {
        switch live {
        case .running, .permission: return true
        case .quiet, .newOutput: break
        }
        return activity == .service || activity == .command
    }

    /// A second × this soon after the last one is a double-click's tail: the
    /// next tab slid under the pointer and must not go too.
    public static let closeRepeatGuard: TimeInterval = 0.6

    public static func acceptsClose(lastClose: Date?, now: Date) -> Bool {
        guard let lastClose else { return true }
        return now.timeIntervalSince(lastClose) >= closeRepeatGuard || now < lastClose
    }
}

/// Which task a window shows — the main window's selection, or the task of a
/// popout — from the role its glass probe gave it (`WindowRoles` in the GUI).
///
/// It used to be read off `NSWindow.frameAutosaveName`, the name the probe
/// asks AppKit for. SwiftUI keeps its own autosave name on WindowGroup
/// windows ("…-AppWindow-1", the name their frames are saved under; no frame
/// was ever saved as "JamesDesk.main"), so the main window was never
/// recognised: no task was ever on screen, the tab on show never counted as
/// seen and kept 新輸出 (James 2026-12-03: 「tab 上怎麼一直顯示有新輸出？但我
/// 明明點過這個分頁依然沒有消失」), a task on screen never acked what it showed,
/// and a mainline alert fired while he was looking at the task. The autosave
/// name stays as a fallback only.
public enum WindowRoleRules {
    public static let main = "JamesDesk.main"
    public static let taskPrefix = "JamesDesk.task."

    /// The role of the popout that shows `slug`.
    public static func task(_ slug: String) -> String { taskPrefix + slug }

    /// The task a key window shows; nil = none there (settings, a sheet, a
    /// window that has no role and an autosave name SwiftUI chose).
    public static func task(role: String?, autosaveName: String, selection: String?) -> String? {
        for name in [role, autosaveName].compactMap({ $0 }) {
            if name == main { return selection }
            if name.hasPrefix(taskPrefix) {
                let slug = String(name.dropFirst(taskPrefix.count))
                return slug.isEmpty ? nil : slug
            }
        }
        return nil
    }
}

/// The tab strip's own "seen" mark (James, 2026-12-01: 「tab 點擊之後 tab 上的
/// 新輸出標籤還在」).
///
/// A tab's chip used to read only the sidebar's lifecycle ack (`ackedAI`),
/// and viewing a task deliberately never writes that — leaving 等你 is James's
/// call — so a tab he had clicked kept saying 新輸出 until he marked the whole
/// task 已讀. The strip keeps a mark of its own instead: per AI session, the
/// stamp of the newest signal that was on show in a tab. Only the strip reads
/// it. The sidebar (等你 / 已讀, the 長期運行 badge, the lane counts) never
/// does, and nothing here can write the sidebar's ack.
///
/// On show = the selected tab of a task in tab mode, while that task is on
/// screen in the key window of the active app (the main window's selection,
/// or the task's popout). A tab on show clears at once and stays clear while
/// output lands in it; a tab left behind lights 新輸出 again only for a stop
/// newer than its mark. 要授權 is never marked: seeing a permission prompt
/// does not answer it.
public enum TabSeenRules {
    /// One tab's AI signal for a refresh: the pane, the session it shows, and
    /// that session's resolved signal (state and stamp, as grouping sees it).
    public struct Tab: Equatable, Sendable {
        public let pane: String
        public let sid: String
        public let state: String
        public let ts: Date
        public init(pane: String, sid: String, state: String, ts: Date) {
            self.pane = pane
            self.sid = sid
            self.state = state
            self.ts = ts
        }
    }

    /// The tab on show of one task: its selected tab, while it is in tab mode
    /// and on screen. nil = not on screen (another app or window in front) or
    /// split mode, where no tab is on show.
    public static func shownTab(onScreen: Bool, tabMode: Bool, order: [String],
                                active: String?) -> String? {
        guard onScreen, tabMode else { return nil }
        return TerminalTabRules.selected(order: order, active: active)
    }

    /// Can the mark cover a signal in this state? Never a permission prompt
    /// (seeing it does not answer it, so 要授權 stays until the session moves
    /// on), and never a running turn, which has nothing to see yet.
    public static func markable(_ state: String) -> Bool {
        state != "permission" && state != "running"
    }

    /// The marks once a tab on show has shown `sid` in this state: the mark
    /// moves up to the signal's stamp, never back.
    public static func marking(_ seen: [String: Date], sid: String,
                               state: String, ts: Date) -> [String: Date] {
        guard markable(state), (seen[sid] ?? .distantPast) < ts else { return seen }
        var next = seen
        next[sid] = ts
        return next
    }

    /// A tab's chip: the session's signal through GroupingRules.liveState,
    /// counted as seen when the sidebar acked it (marking a task 已讀 still
    /// clears all its tabs) or when the strip's mark covers it.
    public static func liveState(state: String, ts: Date, acked: Bool,
                                 seen: Date?, now: Date) -> LiveState {
        let seenOnStrip = markable(state) && (seen ?? .distantPast) >= ts
        return GroupingRules.liveState(
            [SessionSignal(state: state, ts: ts, acked: acked || seenOnStrip)], now: now)
    }

    /// One refresh of the strip: the marks after the tab on show (if any) has
    /// been seen, and every tab's chip (pane id → state; absent = quiet).
    /// `acked` is the sidebar's ack — read, never returned. The tab on show
    /// is marked first, so a second pane showing the same session reads the
    /// new mark too.
    public static func refresh(tabs: [Tab], shown: String?, acked: [String: Date],
                               seen: [String: Date], now: Date)
        -> (seen: [String: Date], live: [String: LiveState]) {
        var marks = seen
        for tab in tabs where tab.pane == shown {
            marks = marking(marks, sid: tab.sid, state: tab.state, ts: tab.ts)
        }
        var live: [String: LiveState] = [:]
        for tab in tabs {
            let state = liveState(state: tab.state, ts: tab.ts,
                                  acked: (acked[tab.sid] ?? .distantPast) >= tab.ts,
                                  seen: marks[tab.sid], now: now)
            if state != .quiet { live[tab.pane] = state }
        }
        return (marks, live)
    }
}
