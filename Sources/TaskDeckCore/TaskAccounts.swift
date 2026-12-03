import Foundation

/// The AI accounts a task shows (James 2026-12-03): every account its open AI
/// conversations run, instead of one account set by hand — and he can still
/// pin the list (`TaskMachineState.pinnedTeams`, 固定顯示 … 恢復自動).
///
/// Why not the old guess: on 2026-11-04 an inferred chip showed accounts none
/// of a task's terminals ran (7 tasks wrong), because it read session files
/// and hook signals — wrong whenever claude was started by hand in a shell
/// pane, or a task switched accounts — so the chip became manual. This rule
/// reads neither. A tab counts only while an AI CLI is open in it: a process
/// fact from the activity sampler (`PaneActivity.kind == .ai`, every 2 s), so
/// an ended conversation or a plain shell never counts, and a pane-sessions
/// record (rewritten only when a pane's session id changes, so days old after
/// a resume) plays no part. The tab's account, first that applies: its own
/// label (`teamLabel`; an explicit 不標明 leaves it out), an AI pane's launch
/// team, what its live CLI runs (CLAUDE_CONFIG_DIR → `AccountRules.team`).
/// Unknown is left out, never guessed.
public enum TaskAccountRules {
    /// One account the task shows, with the tabs that use it.
    public struct Account: Equatable, Sendable {
        public let team: String
        /// Pane spec ids in tab order whose open conversation runs this
        /// account; empty for a pinned account no tab runs right now.
        public let panes: [String]

        public init(team: String, panes: [String]) {
            self.team = team
            self.panes = panes
        }
    }

    public struct Display: Equatable, Sendable {
        public let accounts: [Account]
        /// The list was picked by hand and stays until 恢復自動.
        public let pinned: Bool

        public init(accounts: [Account], pinned: Bool) {
            self.accounts = accounts
            self.pinned = pinned
        }

        public static let empty = Display(accounts: [], pinned: false)
        public var teams: [String] { accounts.map(\.team) }
    }

    /// The account one tab counts for, or nil: only while an AI conversation
    /// is open in it (`aiOpen`); then its label, an AI pane's team, else what
    /// its CLI runs (`running`).
    public static func account(_ spec: PaneSpec, aiOpen: Bool, running: String?) -> String? {
        guard aiOpen else { return nil }
        if let label = spec.teamLabel { return label.isEmpty ? nil : label }
        if spec.kind == "ai", let team = spec.team, !team.isEmpty { return team }
        guard let running, !running.isEmpty else { return nil }
        return running
    }

    /// The task's panes in tab order: the grid's layout order, then any pane
    /// outside it (side panes) in spec order.
    public static func tabOrder(_ machine: TaskMachineState) -> [PaneSpec] {
        let grid = TerminalTabRules.order(machine.layout)
        var byID: [String: PaneSpec] = [:]
        for spec in machine.panes where byID[spec.id] == nil { byID[spec.id] = spec }
        let inGrid = Set(grid)
        return grid.compactMap { byID[$0] } + machine.panes.filter { !inGrid.contains($0.id) }
    }

    /// Automatic: every account in use, first seen first, each with its tabs.
    public static func auto(_ machine: TaskMachineState, aiOpen: (String) -> Bool,
                            running: (String) -> String?) -> [Account] {
        var order: [String] = []
        var panes: [String: [String]] = [:]
        for spec in tabOrder(machine) {
            guard let team = account(spec, aiOpen: aiOpen(spec.id), running: running(spec.id)) else { continue }
            if panes[team] == nil { order.append(team) }
            panes[team, default: []].append(spec.id)
        }
        return order.map { Account(team: $0, panes: panes[$0] ?? []) }
    }

    /// What the task shows: the pinned list — each with the live tabs that
    /// use it — or the automatic one.
    public static func display(_ machine: TaskMachineState, aiOpen: (String) -> Bool,
                               running: (String) -> String?) -> Display {
        let live = auto(machine, aiOpen: aiOpen, running: running)
        guard let pinned = machine.pinnedTeams else { return Display(accounts: live, pinned: false) }
        var seen = Set<String>()
        let accounts = pinned.filter { seen.insert($0).inserted }.map { team in
            Account(team: team, panes: live.first { $0.team == team }?.panes ?? [])
        }
        return Display(accounts: accounts, pinned: true)
    }

    /// A header chip: the short alias the tab chips use, ×N when several tabs
    /// run it ("eng", "claude ×2").
    public static func chip(_ account: Account) -> String {
        let alias = AccountRules.shortAlias(account.team)
        return account.panes.count > 1 ? "\(alias) ×\(account.panes.count)" : alias
    }

    /// The sidebar's one chip: the aliases joined with 「·」 ("eng·ext2·claude"),
    /// cut to `maxCharacters` with "…" (never on a dangling 「·」). nil = no
    /// account.
    public static func joined(_ display: Display, maxCharacters: Int = 18) -> String? {
        guard !display.accounts.isEmpty, maxCharacters > 0 else { return nil }
        let text = display.accounts.map { AccountRules.shortAlias($0.team) }.joined(separator: "·")
        guard text.count > maxCharacters else { return text }
        var cut = String(text.prefix(maxCharacters))
        while cut.last == "·" { cut.removeLast() }
        return cut + "…"
    }

    /// The tooltip: each account (full name) and the tabs that use it.
    public static func help(_ display: Display, tabName: (String) -> String) -> String {
        var lines = [display.pinned ? "固定顯示的帳號（右鍵 → 恢復自動，改回跟著分頁）：" : "開著的 AI 對話用的帳號（跟著分頁）："]
        for account in display.accounts {
            let tabs = account.panes.map(tabName)
            let count = account.panes.count > 1 ? " ×\(account.panes.count)" : ""
            lines.append("· \(account.team)\(count)：" + (tabs.isEmpty ? "目前沒有分頁在跑" : tabs.joined(separator: "、")))
        }
        if !display.pinned { lines.append("右鍵可固定顯示") }
        return lines.joined(separator: "\n")
    }

    /// A lane header's 「N 帳號」: the accounts across its tasks.
    public static func distinctCount(_ displays: [Display]) -> Int {
        Set(displays.flatMap(\.teams)).count
    }

    /// What the chips read of a machine state — compared to tell a change
    /// that can move them or their tooltip (a label, a pane or its name, the
    /// layout, the pin) from one that cannot (a note, the tab on show).
    public struct Inputs: Equatable, Sendable {
        let panes: [String]
        let layout: LayoutNode?
        let pinned: [String]?
    }

    public static func inputs(_ machine: TaskMachineState) -> Inputs {
        Inputs(panes: machine.panes.map {
                   [$0.id, $0.kind, $0.team ?? "\u{0}", $0.teamLabel ?? "\u{0}", $0.location ?? "\u{0}",
                    PaneLabelRules.displayTitle($0)].joined(separator: "\u{1}")
               },
               layout: machine.layout, pinned: machine.pinnedTeams)
    }
}
