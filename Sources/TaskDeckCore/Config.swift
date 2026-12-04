import Foundation

public enum Paths {
    public static var appSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TaskDeck", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// Per-machine task state (pane specs, layout). Task notes live in the
    /// user-configured tasksDir and may sync across machines; this must not.
    public static var machineStateDir: URL {
        let d = appSupport.appendingPathComponent("tasks", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    public static var configFile: URL { appSupport.appendingPathComponent("config.json") }
    public static var templateFile: URL { appSupport.appendingPathComponent("template.md") }
    public static var daemonLog: URL { appSupport.appendingPathComponent("daemon.log") }

    /// AI pane status files written by the Claude Code hook script
    /// (`Scripts/taskdeck-ai-status.sh`): one `<session-id>.json` per AI
    /// session, `{state: running|waiting|permission|ended, ts: epoch}`.
    public static var statusDir: URL {
        let d = appSupport.appendingPathComponent("status", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Which AI session each pane is running, written by the same hook
    /// script: one `<pane-spec-id>.json` per pane (`TASKDECK_PANE` is set in
    /// every pane's environment), last session wins. See `PaneSessionFiles`.
    public static var paneSessionsDir: URL {
        let d = appSupport.appendingPathComponent("pane-sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Closed tabs this Mac can reopen, one `<task permanent id>.json` per
    /// task (`ClosedTabs`). Machine-local like the pane specs it keeps; not
    /// created until a tab is closed.
    public static var closedTabsDir: URL {
        appSupport.appendingPathComponent("closed-tabs", isDirectory: true)
    }

    public static func expand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}

public struct TeamDef: Codable, Identifiable, Equatable, Sendable {
    /// Shell command or alias typed into the pane, e.g. "claude3".
    public var id: String
    public var label: String
    /// "claude": supports `--session-id <uuid>` / `-r <uuid>` resume.
    /// "other": started as-is, no automatic session bookkeeping.
    public var kind: String
    /// Extra CLI args appended at session start, e.g.
    /// "--dangerously-skip-permissions". Captured into the pane spec at
    /// creation time so restores behave identically.
    public var args: String?
    /// The CLAUDE_CONFIG_DIR this team's alias points at (e.g.
    /// "~/.claude-team3"). Lets the GUI infer AI state from the session
    /// file's mtime when hook signals are absent (sessions started before
    /// the hooks were installed), find a conversation's account to resume
    /// it, and name the account a running claude uses (`AccountRules`).
    public var configDir: String?

    public init(id: String, label: String, kind: String, args: String? = nil,
                configDir: String? = nil) {
        self.id = id
        self.label = label
        self.kind = kind
        self.args = args
        self.configDir = configDir
    }
}

/// Which configured team a running `claude` belongs to. Every claude-family
/// alias execs the same binary and differs only by the CLAUDE_CONFIG_DIR it
/// sets, so that variable in the process's environment is the account.
public enum AccountRules {
    /// Where claude keeps its account when CLAUDE_CONFIG_DIR is unset.
    public static let defaultConfigDir = "~/.claude"

    /// `configDir` nil or empty = the variable is unset (default account).
    /// nil result = no team declares that directory.
    public static func team(configDir: String?, teams: [TeamDef]) -> String? {
        let dir = configDir.flatMap { $0.isEmpty ? nil : $0 } ?? defaultConfigDir
        let wanted = normalized(dir)
        return teams.first { $0.kind == "claude" && $0.configDir.map(normalized) == wanted }?.id
    }

    private static func normalized(_ path: String) -> String {
        (Paths.expand(path) as NSString).standardizingPath
    }

    /// "claude-ext2" → "ext2": the short form chips and narrow columns use
    /// (the quota grid, a pane's account label). Any other alias is kept.
    public static func shortAlias(_ alias: String) -> String {
        alias.hasPrefix("claude-") ? String(alias.dropFirst("claude-".count)) : alias
    }
}

public struct AppConfig: Codable, Equatable {
    public var tasksDir: String
    public var defaultCwd: String
    public var teams: [TeamDef]
    public var quotaCommand: String?
    /// Login shell spawned in every pane (interactive, so user aliases and
    /// rc files load). Anything with `-il` semantics works: zsh/bash/fish.
    public var shell: String
    /// Terminal font name. When unset, installed Nerd Fonts are probed
    /// (MesloLGS NF first — powerline/PUA prompt glyphs need one), falling
    /// back to the system monospaced font.
    public var terminalFont: String?
    public var terminalFontSize: Double?
    /// Base command that launches the user's Chrome instance for task tabs
    /// (TaskDeck appends `--new-window <urls>`). Lets a dedicated debug
    /// profile (`--user-data-dir` + `--remote-debugging-port`) be the target.
    /// Unset → plain `open -na "Google Chrome" --args`.
    public var chromeCommand: String?
    /// CDP port used to read tabs back for snapshots (default 9222).
    public var chromeDebugPort: Int?
    /// Slack workspace team id (T…): turns https permalinks into slack://
    /// deep links so resources open in the app, not a browser tab.
    public var slackTeamID: String?
    /// Optional ANSI palette override: exactly 16 "#RRGGBB" strings for
    /// colors 0-15 — e.g. copied from your iTerm2 profile so both terminals
    /// render identically. Unset = built-in default palette.
    public var ansiColors: [String]?

    public init(tasksDir: String, defaultCwd: String, teams: [TeamDef],
                quotaCommand: String?, shell: String = "/bin/zsh",
                terminalFont: String? = nil, terminalFontSize: Double? = nil,
                chromeCommand: String? = nil, chromeDebugPort: Int? = nil,
                slackTeamID: String? = nil, ansiColors: [String]? = nil) {
        self.tasksDir = tasksDir
        self.defaultCwd = defaultCwd
        self.teams = teams
        self.quotaCommand = quotaCommand
        self.shell = shell
        self.terminalFont = terminalFont
        self.terminalFontSize = terminalFontSize
        self.chromeCommand = chromeCommand
        self.chromeDebugPort = chromeDebugPort
        self.slackTeamID = slackTeamID
        self.ansiColors = ansiColors
    }

    public static let fallback = AppConfig(
        tasksDir: "~/Documents/TaskDeck/tasks",
        defaultCwd: "~",
        teams: [TeamDef(id: "claude", label: "Claude", kind: "claude")],
        quotaCommand: nil
    )

    enum CodingKeys: String, CodingKey {
        case tasksDir, defaultCwd, teams, quotaCommand, shell, terminalFont, terminalFontSize
        case chromeCommand, chromeDebugPort, slackTeamID, ansiColors
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fb = AppConfig.fallback
        tasksDir = try c.decodeIfPresent(String.self, forKey: .tasksDir) ?? fb.tasksDir
        defaultCwd = try c.decodeIfPresent(String.self, forKey: .defaultCwd) ?? fb.defaultCwd
        teams = try c.decodeIfPresent([TeamDef].self, forKey: .teams) ?? fb.teams
        quotaCommand = try c.decodeIfPresent(String.self, forKey: .quotaCommand)
        shell = try c.decodeIfPresent(String.self, forKey: .shell) ?? fb.shell
        terminalFont = try c.decodeIfPresent(String.self, forKey: .terminalFont)
        terminalFontSize = try c.decodeIfPresent(Double.self, forKey: .terminalFontSize)
        chromeCommand = try c.decodeIfPresent(String.self, forKey: .chromeCommand)
        chromeDebugPort = try c.decodeIfPresent(Int.self, forKey: .chromeDebugPort)
        slackTeamID = try c.decodeIfPresent(String.self, forKey: .slackTeamID)
        ansiColors = try c.decodeIfPresent([String].self, forKey: .ansiColors)
    }

    /// Set when load() found an existing config it could not parse — the app
    /// runs on in-memory defaults, the user's file is backed up and UNTOUCHED.
    public private(set) static var lastLoadError: String?

    public static func load() -> AppConfig {
        lastLoadError = nil
        let path = Paths.configFile
        guard FileManager.default.fileExists(atPath: path.path) else {
            let c = AppConfig.fallback
            try? c.save() // first run: materialize a template to edit
            return c
        }
        if let d = try? Data(contentsOf: path),
           let c = try? JSONDecoder().decode(AppConfig.self, from: d) {
            return c
        }
        // Existing but unparsable (a JSON typo mid-edit): the old behavior
        // silently overwrote it with defaults, permanently losing teams/paths.
        // Preserve the file, keep a timestamped backup, run on defaults.
        let df = DateFormatter()
        df.dateFormat = "yyMMdd-HHmmss"
        let backup = path.deletingLastPathComponent()
            .appendingPathComponent("config.json.corrupt-\(df.string(from: Date()))")
        try? FileManager.default.copyItem(at: path, to: backup)
        lastLoadError = "config.json 解析失敗——原檔未動（另存 \(backup.lastPathComponent)），本次以預設值執行"
        NSLog("TaskDeck: %@", lastLoadError!)
        return AppConfig.fallback
    }

    public func save() throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: Paths.configFile, options: .atomic)
    }

    public var tasksDirURL: URL { URL(fileURLWithPath: Paths.expand(tasksDir)) }
    public var defaultCwdExpanded: String { Paths.expand(defaultCwd) }
}
