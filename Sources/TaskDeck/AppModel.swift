import AppKit
import Foundation
import SwiftUI
import TaskDeckCore
import UserNotifications

@MainActor
final class AppModel: ObservableObject {
    private static let priorityAlertNotificationID = "taskdeck-mainline-ready"

    @Published var tasks: [TaskNote] = []
    /// The task the main window shows. Remembered across launches (every
    /// relaunch used to land on the first active task): see
    /// `LaunchSelectionRules`.
    @Published var selection: String? {
        didSet {
            guard selection != oldValue else { return }
            rememberSelection()
            // The task now on screen may be in tab mode: its tab on show
            // counts as seen. Deferred — a selection can change mid-update.
            DispatchQueue.main.async { [weak self] in self?.refreshPaneLive() }
        }
    }
    /// specID → live pane info (across all tasks).
    @Published var paneRuntime: [String: PaneInfo] = [:]
    @Published var daemonOK = false
    /// Successful socket generations. TerminalHostView keys include this so a
    /// reconnect dismantles stale subscription tokens and negotiates the new
    /// connection even when the daemon preserved the same pane IDs.
    @Published private(set) var daemonConnectionGeneration: UInt64 = 0
    /// Raw CLI table output (ANSI codes included) from `quotaCommand`.
    /// One shared fetcher for the whole app — the quota tool rate-limits,
    /// so per-task/per-window fetching would be wrong.
    @Published var quotaText = ""
    /// Parsed `--json` output of the quota CLI; empty when the command is not
    /// claude-quota (the raw table then stays the display).
    @Published var quotaAccounts: [QuotaAccount] = []
    @Published var quotaUpdatedAt: Date?
    @Published var quotaBusy = false
    /// Last refresh failed; `quotaText` still shows the previous good table.
    @Published var quotaStale = false
    /// Rename-proof task keys whose mainline completion alert has not yet
    /// been explicitly viewed. Persisted so relaunch keeps the quiet reminder,
    /// but the transient pulse / notification is never replayed on launch.
    @Published private(set) var priorityAlertKeys =
        Set(UserDefaults.standard.stringArray(forKey: "priorityAlertTaskKeys") ?? []) {
        didSet {
            UserDefaults.standard.set(priorityAlertKeys.sorted(),
                                      forKey: "priorityAlertTaskKeys")
            clearPriorityAlertSystemNotification()
            updatePriorityAlertDockBadge()
        }
    }
    /// Monotonic edge token consumed by the FPS-style vignette.
    @Published private(set) var priorityAlertPulse = 0

    let config: AppConfig
    let store: TaskStore
    /// This Mac, as the task notes' 分頁紀錄 names it (`PaneLog`): its own
    /// blocks there are found by `id`.
    let paneLogMachine: PaneLog.Machine
    /// The launch pass over every task's 分頁紀錄 reads off the main thread.
    private let paneLogQueue = DispatchQueue(label: "app.taskdeck.pane-log", qos: .utility)
    let client = DaemonClient()
    let hasITerm2 = FileManager.default.fileExists(atPath: "/Applications/iTerm.app")

    /// App-wide content zoom (⌘+/⌘-/⌘0). Scales terminal/notes/quota text.
    @Published var uiScale: Double {
        didSet { UserDefaults.standard.set(uiScale, forKey: "uiScale") }
    }

    var terminalFont: NSFont { Self.resolveTerminalFont(config, scale: uiScale) }

    /// Manual sidebar ordering (drag to reorder); slugs, persisted per machine.
    @Published var taskOrder: [String] = []

    /// specID → what that pane's terminal is running right now (process-level,
    /// sampled every couple of seconds). Separate from AI status on purpose:
    /// this says "an AI CLI is open", the hook files say "the AI is thinking".
    /// Not @Published: `sampleActivity` notifies only when what the UI shows
    /// changes (see `ActivityDisplay`).
    private(set) var paneActivity: [String: PaneActivity] = [:]
    /// slug → its long-running commands, longest first. Built with the sample
    /// (not in a view body): resolving pane → task can touch machine state, and
    /// the sidebar re-renders on every hover.
    private(set) var servicesByTask: [String: [PaneActivity]] = [:]
    /// specID / slug → the account(s) its AI CLIs are running right now (see
    /// `runningTeam`). Built with the sample for the same reason as above.
    private var runningTeamBySpec: [String: String] = [:]
    private var runningTeamsByTask: [String: Set<String>] = [:]
    private let activitySampler = PaneActivitySampler()
    private var activityTimer: Timer?
    private var activitySampleInFlight = false

    private var sessions: [String: TaskSession] = [:]
    private var dirWatcher: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var quotaTimer: Timer?
    private var statusTimer: Timer?
    private var rescanTimer: Timer?

    /// AI session states from the Claude Code hook script
    /// (`Scripts/taskdeck-ai-status.sh` → `Paths.statusDir/<session>.json`):
    /// sessionID → (running | waiting | permission | ended, written-at, plus
    /// the work a stop left pending). Read through `statusEntry`, which
    /// resolves a held stop to "background".
    private var aiStatus: [String: AIStatusEntry] = [:]
    /// Reverse index of the hook's task attribution. Building it once per
    /// status load avoids scanning every status row once for every task.
    private var hookSessionsByTask: [String: Set<String>] = [:]
    /// "已看過"：sessionID → the status timestamp the user acknowledged by
    /// clicking the badge. Entries at or before this ts stop showing; the
    /// next state change (newer ts) lights the badge again.
    private var ackedAI: [String: Date] = [:] {
        didSet {
            let raw = ackedAI.mapValues { $0.timeIntervalSince1970 }
            UserDefaults.standard.set(raw, forKey: "ackedAI")
        }
    }
    /// The tab strip's own "seen" mark: sessionID → the stamp of the newest
    /// signal that was on show in a tab (`TabSeenRules`). Only the strip
    /// reads it; looking at a tab never touches `ackedAI`, so the sidebar's
    /// 等你 / 已讀 stays James's explicit decision. Kept and pruned like
    /// `ackedAI`, so a relaunch does not re-light a chip already seen.
    private var tabSeenAI: [String: Date] = [:] {
        didSet {
            let raw = tabSeenAI.mapValues { $0.timeIntervalSince1970 }
            UserDefaults.standard.set(raw, forKey: "tabSeenAI")
        }
    }

    private var statusWatcher: DispatchSourceFileSystemObject?
    private var statusFD: Int32 = -1
    private let statusLoader = AIStatusLoader()
    private var statusReloadTask: Task<Void, Never>?
    private var statusReloadGeneration = 0
    /// True once the hook status directory has been read at least once (by the
    /// synchronous prime below or by an applied snapshot). Until then every
    /// task looks silent no matter how recently its AI ran, so nothing that
    /// judges silence may run.
    private var hasAIStatusPicture = false
    /// Prevent a cold launch's first status snapshot from being mistaken for a
    /// new completion. It may restore a persisted quiet reminder, never pulse.
    private var hasLoadedAIStatusSnapshot = false
    /// Stable-key snapshot used only for the alert edge. Unlike derivedCache
    /// (slug-keyed for the rest of the UI), this survives a rename that lands
    /// in the same refresh as AI completion.
    private var priorityAlertGroupCache: [String: SidebarGroup] = [:]

    init() {
        config = AppConfig.load()
        store = TaskStore(dir: config.tasksDirURL)
        paneLogMachine = MachineIdentity.current()
        if let e = AppConfig.lastLoadError { daemonNote = e } // surfaced in DaemonStatusView
        let storedScale = UserDefaults.standard.double(forKey: "uiScale")
        uiScale = storedScale == 0 ? 1.0 : min(1.6, max(0.7, storedScale))
        taskOrder = (try? JSONDecoder().decode([String].self,
                                               from: Data(contentsOf: Self.orderFile))) ?? []
        if let raw = UserDefaults.standard.dictionary(forKey: "ackedAI") as? [String: Double] {
            ackedAI = raw.mapValues { Date(timeIntervalSince1970: $0) }
        }
        if let raw = UserDefaults.standard.dictionary(forKey: "tabSeenAI") as? [String: Double] {
            tabSeenAI = raw.mapValues { Date(timeIntervalSince1970: $0) }
        }
        // Night Lane became the factory look with the redesign. Users still on
        // the old factory preset move once; a preset chosen on purpose stays,
        // and 外觀設定 still lists every preset. (init: observers do not fire.)
        if UserDefaults.standard.object(forKey: "nightLaneMigrated") == nil {
            UserDefaults.standard.set(true, forKey: "nightLaneMigrated")
            if bgPresetIndex == 0 {
                bgPresetIndex = Theme.defaultPresetIndex
                UserDefaults.standard.set(bgPresetIndex, forKey: "bgPresetIndex")
                Theme.bgPresetIndex = bgPresetIndex
            }
        }
        rescan()
        // Every task's 分頁紀錄 brought in step once (reads off the main thread),
        // then the retired 分頁備註/ copies it replaces cleared away.
        refreshPaneLogsAtLaunch()
        Task { @MainActor [weak self] in
            self?.clearPriorityAlertSystemNotification()
            self?.updatePriorityAlertDockBadge()
        }

        client.onEvent = { [weak self] m in
            Task { @MainActor in self?.handleEvent(m) }
        }
        client.onDisconnect = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Invalidate an in-flight hello/list transaction. Its nil
                // callbacks must never commit a ready generation after this
                // disconnect has already been observed.
                self.daemonEstablishSerial &+= 1
                self.daemonOK = false
                self.daemonReady = false
                self.reconnectAttempt = DaemonReconnectRules.attemptAfterDrop(
                    previous: self.reconnectAttempt,
                    uptime: self.daemonReadySince.map { Date().timeIntervalSince($0) })
                self.daemonReadySince = nil
                self.scheduleDaemonReconnect()
            }
        }

        Task { @MainActor in
            await self.establishDaemon()
            if !self.daemonReady { self.scheduleDaemonReconnect() }
            if self.selection == nil {
                self.selection = self.launchSelection()
            }
            self.refreshQuota()
        }

        watchTasksDir()
        watchStatusDir()
        scheduleAIStatusReload(includeTaskSources: true)

        quotaTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshQuota() }
        }

        // Belt-and-suspenders for AI status: the dir watcher only fires on
        // create/delete/rename, and time-based grouping rules (running
        // freshness, sink thresholds) need periodic recomputation anyway.
        // Also poll open notes for external (Obsidian) edits — a kqueue on the
        // tasks dir doesn't fire on a file's content change.
        statusTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleAIStatusReload(includeTaskSources: true)
                self?.reloadOpenNotes()
                // A tab's conversation can change without its spec changing
                // (`/clear`, claude started by hand): 進行中 follows.
                self?.refreshOpenPaneLogs()
            }
        }

        // Terminal activity is cheap to read (one process-table syscall, ~1 ms
        // for the whole machine) and changes on a human timescale, so a short
        // fixed interval beats trying to be clever about when to look.
        activityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleActivity() }
        }

        // Reload notes the instant the app regains focus (e.g. switching back
        // from Obsidian), so external edits feel live rather than ≤20s late.
        // Coming back also puts the key window's tab on show again: the strip
        // counts it as seen now, not at the next status reload.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reloadOpenNotes()
                self?.refreshPaneLive()
            }
        }
        // Moving between the main window and a task popout changes which task
        // is on screen without the app being reactivated. Whichever of the
        // two notifications comes last sees both the active app and its key
        // window, so the tab on show is marked either way.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshPaneLive() }
        }
        // Leaving a window commits its pane notes (their time stamps): the
        // note editor keeps the keyboard in a window that is not key, so its
        // own end-of-editing never comes.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                for session in self.sessions.values { session.commitPaneNotes() }
            }
        }
    }

    /// Re-read every open task's note from disk (picks up Obsidian/vault-sync
    /// edits: manually-added session ids, resources, notes).
    func reloadOpenNotes() {
        for s in sessions.values { s.reloadFromDiskIfChanged() }
    }

    /// Parsed `config.ansiColors` (16 × "#RRGGBB") or nil to keep defaults.
    var ansiPalette: [(UInt8, UInt8, UInt8)]? {
        guard let hexes = config.ansiColors, hexes.count == 16 else { return nil }
        var out: [(UInt8, UInt8, UInt8)] = []
        for h in hexes {
            let s = h.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "#", with: "")
            guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
            out.append((UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)))
        }
        return out
    }

    func zoomIn() { uiScale = min(1.6, ((uiScale + 0.1) * 10).rounded() / 10) }
    func zoomOut() { uiScale = max(0.7, ((uiScale - 0.1) * 10).rounded() / 10) }
    func zoomReset() { uiScale = 1.0 }

    /// Prompt glyphs (powerline / Nerd Font private-use area) have NO system
    /// font fallback — without a Nerd Font they render as "?". Probe the
    /// configured font, then common Nerd Fonts, then give up gracefully.
    static func resolveTerminalFont(_ config: AppConfig, scale: Double = 1.0) -> NSFont {
        let size = CGFloat(config.terminalFontSize ?? 13) * CGFloat(scale)
        var names: [String] = []
        if let f = config.terminalFont { names.append(f) }
        names += ["MesloLGS NF", "MesloLGS Nerd Font Mono", "JetBrainsMono Nerd Font Mono",
                  "Hack Nerd Font Mono", "FiraCode Nerd Font Mono"]
        for n in names {
            if let f = NSFont(name: n, size: size) { return f }
        }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func session(_ slug: String) -> TaskSession {
        if let s = sessions[slug] { return s }
        let s = TaskSession(slug: slug, app: self)
        sessions[slug] = s
        // A task already in tab mode wants its tab badges now, not at the
        // next status refresh. Deferred: this runs inside a view's body.
        if s.isTabMode {
            DispatchQueue.main.async { [weak self] in self?.refreshPaneLive() }
        }
        return s
    }

    private func handleEvent(_ m: WireMessage) {
        switch m.type {
        case "paneExited":
            // Idempotence: apply only to the pane we CURRENTLY track for that
            // spec. After a restart, the old pane's exit event must not
            // overwrite the fresh runtime entry (which left an invisible live
            // pane); after closePane it must not resurrect a ghost entry.
            if let info = m.panes?.first, paneRuntime[info.specID]?.id == info.id {
                paneRuntime[info.specID] = info
            }
        case "surfaceEvent":
            handleTerminalSurfaceEvent(m)
        default:
            break
        }
    }

    /// Canonical terminal parsing happens once in taskdeckd, so semantic side
    /// effects must also happen once here. Per-view rendering callbacks would
    /// duplicate bells and OSC-52 clipboard writes when a pane is open in two
    /// windows.
    private func handleTerminalSurfaceEvent(_ message: WireMessage) {
        switch message.surfaceEvent {
        case TerminalSurfaceEventKind.bell:
            NSSound.beep()

        case TerminalSurfaceEventKind.clipboardCopy:
            guard let bytes = message.dataBytes,
                  let text = String(bytes: bytes, encoding: .utf8) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)

        case TerminalSurfaceEventKind.notification:
            // Shell OSC notifications never trigger a permission prompt. If
            // the user already authorized JamesDesk notifications (for the
            // mainline reminder), preserve the terminal notification too.
            NSApp?.requestUserAttention(.informationalRequest)
            let notificationTitle = message.title.flatMap { $0.isEmpty ? nil : $0 }
                ?? "Terminal"
            let notificationBody = message.message ?? ""
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                guard settings.authorizationStatus == .authorized
                        || settings.authorizationStatus == .provisional else { return }
                let content = UNMutableNotificationContent()
                content.title = notificationTitle
                content.body = notificationBody
                UNUserNotificationCenter.current().add(UNNotificationRequest(
                    identifier: "taskdeck-terminal-\(UUID().uuidString)",
                    content: content,
                    trigger: nil)) { error in
                    if let error { NSLog("TaskDeck: terminal notification failed: \(error)") }
                }
            }

        default:
            // title/cwd are already carried in and applied from the surface
            // state. Progress is fanned out to each visible TerminalView.
            break
        }
    }

    /// Ordered startup handshake: connect → verify protocol version → apply
    /// the daemon's pane list → only then is `daemonReady` true and auto-start
    /// allowed. Auto-starting before reconciliation spawned duplicates of
    /// panes that were in fact alive in the daemon.
    @Published private(set) var daemonReady = false
    /// One-line connection warning surfaced in DaemonStatusView (e.g. protocol
    /// version drift after updating the GUI while an old daemon keeps running).
    @Published var daemonNote: String?
    private var readyCallbacks: [() -> Void] = []
    /// Main-actor transaction id. Reconnect clicks can overlap at await points;
    /// only the newest complete hello+list handshake may publish readiness.
    private var daemonEstablishSerial: UInt64 = 0

    func onDaemonReady(_ cb: @escaping () -> Void) {
        if daemonReady { cb() } else { readyCallbacks.append(cb) }
    }

    private func requestAsync(_ m: WireMessage) async -> WireMessage? {
        await withCheckedContinuation { cont in
            client.request(m) { cont.resume(returning: $0) }
        }
    }

    private func establishDaemon(allowSpawn: Bool = true) async {
        daemonEstablishSerial &+= 1
        let establishSerial = daemonEstablishSerial
        daemonReady = false
        let connected = await client.connectOrSpawn(allowSpawn: allowSpawn)
        guard daemonEstablishSerial == establishSerial else { return }
        daemonOK = connected
        guard connected else {
            daemonNote = "無法連線 taskdeckd"
            return
        }

        var hello = WireMessage(type: "hello")
        hello.version = Wire.version
        let reply = await requestAsync(hello)
        guard daemonEstablishSerial == establishSerial else { return }
        guard let reply, reply.type == "hello", let daemonVersion = reply.version else {
            daemonOK = false
            daemonNote = reply == nil ? "daemon 未回應握手" : "daemon 握手格式無效"
            return
        }

        let healthyNote: String?
        if daemonVersion != Wire.version {
            // Additive protocol: keep working, but surface the drift — the
            // running daemon predates this GUI. Never auto-restart it.
            healthyNote = "daemon 協定 v\(daemonVersion) ≠ GUI v\(Wire.version)——功能可能受限，請擇時重啟 daemon"
            NSLog("TaskDeck: protocol version drift daemon=\(daemonVersion) gui=\(Wire.version)")
        } else {
            healthyNote = AppConfig.lastLoadError
        }

        let listReply = await requestAsync(WireMessage(type: "list"))
        guard daemonEstablishSerial == establishSerial else { return }
        guard let listReply, listReply.type == "panes",
              let panes = listReply.panes else {
            daemonOK = false
            daemonNote = listReply == nil
                ? "daemon 未回應 pane 清單"
                : "daemon pane 清單格式無效"
            return
        }

        var map: [String: PaneInfo] = [:]
        for pane in panes { map[pane.specID] = pane }
        paneRuntime = map
        daemonNote = healthyNote
        daemonOK = true
        daemonConnectionGeneration &+= 1
        daemonReady = true
        daemonReadySince = Date()
        let cbs = readyCallbacks
        readyCallbacks.removeAll()
        for cb in cbs { cb() }
    }

    func reconnectDaemon() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        Task { @MainActor in
            await self.establishDaemon()
            if !self.daemonReady { self.scheduleDaemonReconnect() }
        }
    }

    /// taskdeckd disconnects a client that stops reading for 3 s and expects
    /// it to come back for a fresh replay. A GUI stalled that long (the Mac
    /// deep in swap, 2026-10-29 20:42) used to sit with every terminal blank
    /// until someone found the 重連 button; now it reconnects by itself.
    /// Connect-only: a daemon that is gone stays gone until 重連 (which may
    /// spawn one), so an approved daemon restart never races a respawn.
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var daemonReadySince: Date?

    private func scheduleDaemonReconnect() {
        guard reconnectTask == nil else { return }
        let delay = DaemonReconnectRules.delay(attempt: reconnectAttempt)
        reconnectAttempt += 1
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            guard !self.daemonReady else { return }
            NSLog("TaskDeck: reconnecting to taskdeckd (attempt \(self.reconnectAttempt))")
            await self.establishDaemon(allowSpawn: false)
            if !self.daemonReady { self.scheduleDaemonReconnect() }
        }
    }

    func refreshPaneList() {
        client.request(WireMessage(type: "list")) { [weak self] resp in
            Task { @MainActor in
                guard let self, let panes = resp?.panes else { return }
                var map: [String: PaneInfo] = [:]
                for p in panes { map[p.specID] = p }
                self.paneRuntime = map
            }
        }
    }

    // MARK: - Tasks

    private static var orderFile: URL {
        Paths.appSupport.appendingPathComponent("taskorder.json")
    }

    func rescan() {
        var list = store.scan()
        // Merge manual order: unseen tasks go to the front, vanished ones drop.
        let current = Set(list.map(\.id))
        taskAISessionBaseCache = taskAISessionBaseCache.filter { current.contains($0.key) }
        diskTaskSources = diskTaskSources.filter { current.contains($0.key) }
        let known = Set(taskOrder)
        let newOnes = list.map(\.id).filter { !known.contains($0) }
        let merged = newOnes + taskOrder.filter { current.contains($0) }
        if merged != taskOrder {
            taskOrder = merged
            saveOrder()
        }
        let index = Dictionary(uniqueKeysWithValues: taskOrder.enumerated().map { ($1, $0) })
        list.sort { (index[$0.id] ?? .max) < (index[$1.id] ?? .max) }
        let tasksChanged = tasks != list
        if tasksChanged { tasks = list }
        primeAIStatusIfNeeded() // the FIRST frame must not render a signal-less sidebar
        refreshDerived() // sweep below must judge on FRESH derived state
        autoArchiveSweep()
        // A rename changes the task_key → current-slug mapping while an older
        // actor load may still be in flight. Bump the reload generation now.
        if tasksChanged, statusWatcher != nil {
            scheduleAIStatusReload(after: 0.1, includeTaskSources: true)
        }
    }

    private func saveOrder() {
        try? (try? JSONEncoder().encode(taskOrder))?.write(to: Self.orderFile, options: .atomic)
    }

    /// UserDefaults: the task on show (slug) and its permanent id.
    private static let selectedTaskDefault = "selectedTask"
    private static let selectedTaskKeyDefault = "selectedTaskKey"

    private func rememberSelection() {
        let defaults = UserDefaults.standard
        guard let slug = selection else {
            defaults.removeObject(forKey: Self.selectedTaskDefault)
            defaults.removeObject(forKey: Self.selectedTaskKeyDefault)
            return
        }
        defaults.set(slug, forKey: Self.selectedTaskDefault)
        if let key = tasks.first(where: { $0.id == slug })?.permanentID, !key.isEmpty {
            defaults.set(key, forKey: Self.selectedTaskKeyDefault)
        } else {
            defaults.removeObject(forKey: Self.selectedTaskKeyDefault)
        }
    }

    /// At launch: the task selected when the GUI last ran if it still exists,
    /// else the first active one (the old behaviour).
    private func launchSelection() -> String? {
        let defaults = UserDefaults.standard
        return LaunchSelectionRules.selection(
            storedSlug: defaults.string(forKey: Self.selectedTaskDefault),
            storedKey: defaults.string(forKey: Self.selectedTaskKeyDefault),
            tasks: tasks.map { (slug: $0.id, key: $0.permanentID, active: $0.status == "active") })
    }

    func newTask() {
        let slug = store.create(named: nil)
        rescan()
        selectTask(slug)
    }

    func renameTask(_ slug: String, to newName: String) {
        sessions[slug]?.flushAll()
        guard let newSlug = store.rename(slug, to: newName) else { return }
        if let s = sessions.removeValue(forKey: slug) {
            s.renamed(to: newSlug)
            sessions[newSlug] = s
        }
        rescan()
        if selection == slug { selection = newSlug }
        // The 分頁紀錄 lives in the note, so it moved with it.
    }

    /// Read-modify-write on a CLOSED task's note. Aborts when the note exists
    /// but the read failed — transforming "" and writing it back would clobber
    /// the real note with a near-empty file.
    private func mutateNoteOnDisk(_ slug: String, _ transform: (String) -> String) {
        let text = store.read(slug)
        if text.isEmpty, FileManager.default.fileExists(atPath: store.noteURL(slug).path) {
            NSLog("TaskDeck: note mutation skipped for \(slug) — read failed")
            return
        }
        store.write(slug, transform(text))
    }

    // MARK: - Mainline priority alerts

    private func priorityAlertKey(_ task: TaskNote) -> String {
        task.permanentID ?? task.id
    }

    private func taskForPriorityAlertKey(_ key: String) -> TaskNote? {
        tasks.first { priorityAlertKey($0) == key }
    }

    /// Pending alerts in the same stable order as the sidebar.
    var priorityAlertTasks: [TaskNote] {
        tasks.filter {
            $0.status == "active"
                && $0.isMainline
                && priorityAlertKeys.contains(priorityAlertKey($0))
        }
    }

    func hasPriorityAlert(_ slug: String) -> Bool {
        guard let task = tasks.first(where: {
            $0.id == slug && $0.status == "active" && $0.isMainline
        }) else { return false }
        return priorityAlertKeys.contains(priorityAlertKey(task))
    }

    /// Selecting a task dismisses only the high-priority visual reminder. It
    /// intentionally does NOT acknowledge the AI signal or move the task out
    /// of 等你; lifecycle state remains an explicit user decision. Two
    /// exceptions, both where an ack cannot move anything — it only clears a
    /// 新輸出 mark, so looking at the task is what clears it: 長期運行, and a
    /// stop that left background work running (AI 執行中 holds the task
    /// until that work brings the AI back; only those sessions are acked).
    func selectTask(_ slug: String) {
        selection = slug
        dismissPriorityAlert(slug)
        if derivedCache[slug]?.group == .longRunning {
            ackAIStatus(slug, keepingPermission: true)
        } else if derivedCache[slug]?.unseenBackground == true {
            ackAIStatus(slug, keepingPermission: true, onlyBackground: true)
        }
    }

    /// Banner action from either the main window or a task popout: switch the
    /// main workspace to the target and bring that window forward.
    func focusPriorityTask(_ slug: String) {
        selectTask(slug)
        guard let app = NSApp else { return }
        (WindowRoles.window(WindowRoleRules.main)
            ?? app.windows.first(where: { $0.frameAutosaveName == WindowRoleRules.main }))?
            .makeKeyAndOrderFront(nil)
        app.activate()
    }

    func dismissPriorityAlert(_ slug: String) {
        guard let task = tasks.first(where: { $0.id == slug }) else { return }
        let key = priorityAlertKey(task)
        guard priorityAlertKeys.contains(key) else { return }
        priorityAlertKeys.remove(key)
    }

    /// `priority: main` lives in the note so the designation syncs across
    /// machines. Older notes also receive a permanent id here, making any
    /// pending reminder survive a later rename.
    func setMainline(_ slug: String, _ enabled: Bool) {
        func transform(_ text: String) -> String {
            var updated = text
            if enabled {
                if (TaskStore.frontmatter(updated)["id"] ?? "").isEmpty {
                    updated = TaskStore.setFrontmatterValue(
                        updated, key: "id", value: UUID().uuidString.lowercased()
                    )
                }
                return TaskStore.setFrontmatterValue(updated, key: "priority", value: "main")
            }
            return TaskStore.removeFrontmatterKey(updated, key: "priority")
        }
        if let session = sessions[slug] {
            session.noteText = transform(session.noteText)
            session.flushNote()
        } else {
            mutateNoteOnDisk(slug, transform)
        }
        if enabled {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) {
                granted, error in
                if let error {
                    NSLog("TaskDeck: notification authorization failed: \(error)")
                } else if !granted {
                    NSLog("TaskDeck: notifications not authorized; in-app mainline alert remains active")
                }
            }
        } else {
            dismissPriorityAlert(slug)
        }
        rescan()
    }

    /// 置頂 shelf marker (`pinned: true` in the note, so it syncs like
    /// `priority: main`). Pinning moves nothing while the AI runs or owes a
    /// reply — the task rests on the shelf once it is seen or quiet.
    /// Unpinning restamps `group_since` (with or without a `group`): the
    /// silence clock otherwise still counts the weeks spent on the shelf, so
    /// the task would land straight in 半封存 — and past 30 days the next
    /// sweep would auto-archive it.
    func setPinned(_ slug: String, _ enabled: Bool) {
        func transform(_ text: String) -> String {
            if enabled {
                return TaskStore.setFrontmatterValue(text, key: GroupingRules.pinnedKey, value: "true")
            }
            let updated = TaskStore.removeFrontmatterKey(text, key: GroupingRules.pinnedKey)
            return TaskStore.setFrontmatterValue(updated, key: "group_since",
                                                 value: Self.fmDate.string(from: Date()))
        }
        if let session = sessions[slug] {
            session.noteText = transform(session.noteText)
            session.flushNote()
        } else {
            mutateNoteOnDisk(slug, transform)
        }
        rescan()
    }

    private func updatePriorityAlertDockBadge() {
        guard NSApp != nil else { return }
        NSApp.dockTile.badgeLabel = priorityAlertKeys.isEmpty
            ? nil : String(priorityAlertKeys.count)
        NSApp.dockTile.display()
    }

    private func clearPriorityAlertSystemNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(
            withIdentifiers: [Self.priorityAlertNotificationID]
        )
        center.removeDeliveredNotifications(
            withIdentifiers: [Self.priorityAlertNotificationID]
        )
    }

    private func deliverPriorityAlertNotification() {
        let pending = priorityAlertTasks
        guard !pending.isEmpty, let app = NSApp else { return }
        app.requestUserAttention(.informationalRequest)

        let content = UNMutableNotificationContent()
        content.title = "★ 主線已就緒"
        if pending.count == 1, let task = pending.first {
            content.body = task.title
        } else {
            content.body = "\(pending.count) 個主線任務正在等你"
        }
        let request = UNNotificationRequest(
            identifier: Self.priorityAlertNotificationID,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error { NSLog("TaskDeck: priority notification failed: \(error)") }
        }
    }

    func archiveTask(_ slug: String) {
        sessions[slug]?.flushAll()
        for info in paneRuntime.values where paneBelongs(info, to: slug) {
            var k = WireMessage(type: "remove")
            k.paneID = info.id
            client.fire(k)
        }
        paneRuntime = paneRuntime.filter { !paneBelongs($0.value, to: slug) }
        let stamp = Self.archiveDate.string(from: Date())
        func transform(_ text: String) -> String {
            TaskStore.markArchived(text, at: stamp)
        }
        if let s = sessions[slug] {
            s.noteText = transform(s.noteText)
            s.flushNote()
        } else {
            mutateNoteOnDisk(slug, transform)
        }
        rescan()
        if selection == slug {
            selection = tasks.first(where: { $0.status == "active" && $0.id != slug })?.id
        }
    }

    func unarchiveTask(_ slug: String) {
        func transform(_ text: String) -> String { TaskStore.markActive(text) }
        if let s = sessions[slug] {
            s.noteText = transform(s.noteText)
            s.flushNote()
        } else {
            mutateNoteOnDisk(slug, transform)
        }
        rescan()
    }

    /// Delete a task outright: close its terminals, drop the machine state,
    /// move the note to the system Trash (recoverable — the note may live in
    /// a synced vault). `done` stays the archive path; this is for tasks not
    /// worth keeping at all.
    func deleteTask(_ slug: String) {
        // The note goes to the Trash whole — its 分頁紀錄 brought up to date
        // first. Its tabs are not recorded as closed: there is no note left
        // to record them in.
        sessions[slug]?.flushAll()
        // Its closed tabs (ClosedTabs) follow the note into the Trash: put the
        // note back and they can be put back too.
        let closedArchive = sessions[slug]?.closedArchiveFile
            ?? TaskStore.frontmatter(store.read(slug))["id"].flatMap { ClosedTabs.fileURL(taskKey: $0) }
        // Transaction order: trash the note FIRST. If trashing fails we abort
        // with everything intact — the old order killed the panes and deleted
        // the machine state before attempting the trash, so a failed trash
        // left a half-dead task (terminals gone, layout gone, note stranded).
        let note = store.noteURL(slug)
        if FileManager.default.fileExists(atPath: note.path) {
            do {
                try FileManager.default.trashItem(at: note, resultingItemURL: nil)
            } catch {
                NSLog("TaskDeck: trash \(slug) failed — delete aborted, nothing touched: \(error)")
                return
            }
        }
        if let closedArchive, FileManager.default.fileExists(atPath: closedArchive.path) {
            try? FileManager.default.trashItem(at: closedArchive, resultingItemURL: nil)
        }
        // Note is safely in the Trash; now clean up the rest.
        for info in paneRuntime.values where paneBelongs(info, to: slug) {
            var k = WireMessage(type: "remove")
            k.paneID = info.id
            client.fire(k)
        }
        paneRuntime = paneRuntime.filter { !paneBelongs($0.value, to: slug) }
        // Tombstone before dropping our reference: a popout window may still
        // hold this TaskSession, and its timers must not resurrect the note.
        sessions[slug]?.markDeleted()
        sessions.removeValue(forKey: slug)
        try? FileManager.default.removeItem(
            at: Paths.machineStateDir.appendingPathComponent(slug + ".json"))
        taskOrder.removeAll { $0 == slug }
        saveOrder()
        rescan()
        if selection == slug {
            selection = tasks.first(where: { $0.status == "active" })?.id
        }
    }

    /// Does this runtime pane belong to the task? Primary match is the spec id
    /// recorded in the task's machine state — pane specs are task-scoped and
    /// rename-proof. The daemon-side PaneInfo.taskID is the slug AT SPAWN TIME
    /// and goes stale on rename (archive/delete then missed every live pane);
    /// it stays only as a fallback for panes created outside the app (ctl).
    private func paneBelongs(_ info: PaneInfo, to slug: String) -> Bool {
        if let s = sessions[slug] {
            if s.machine.panes.contains(where: { $0.id == info.specID }) { return true }
        } else if store.cachedMachineState(slug).panes.contains(where: { $0.id == info.specID }) {
            return true
        }
        return info.taskID == slug
    }

    func taskHasLivePane(_ slug: String) -> Bool {
        paneRuntime.values.contains { $0.running && paneBelongs($0, to: slug) }
    }

    /// How many live terminals the delete confirmation should warn about.
    func livePaneCount(_ slug: String) -> Int {
        paneRuntime.values.filter { $0.running && paneBelongs($0, to: slug) }.count
    }

    // MARK: - Terminal activity (what each pane is running)

    /// The binaries the AI teams actually run. Every claude-family alias execs
    /// the same `claude` binary (they differ only by CLAUDE_CONFIG_DIR), so the
    /// team id is not what shows up in the process table.
    private var aiCommandNames: Set<String> {
        Set(config.teams.map { $0.kind == "claude" ? "claude" : $0.id })
    }

    /// What the UI can show of an activity sample: per pane its kind, label,
    /// pid and — for services, the only kind that shows one — the
    /// `activityDuration` text; per task its services; the dock's memory
    /// total. A raw sample differs on every tick — `runningFor` and
    /// `residentBytes` always move — and publishing on that re-rendered every
    /// view observing the model each 2 s for a change no label could show.
    private struct ActivityDisplay: Equatable {
        struct Pane: Equatable {
            let kind: PaneActivityKind
            let label: String
            let leaderPID: Int32
            let duration: String

            init(_ activity: PaneActivity) {
                kind = activity.kind
                label = activity.label
                leaderPID = activity.leaderPID
                duration = activity.kind == .service ? activityDuration(activity.runningFor) : ""
            }
        }

        let panes: [String: Pane]
        let services: [String: [Pane]]
        let memory: String
        // The account menus' 「正在跑」.
        let runningTeams: [String: String]
        let runningTeamsByTask: [String: Set<String>]

        init(panes: [String: PaneActivity], services: [String: [PaneActivity]],
             runningTeams: [String: String], runningTeamsByTask: [String: Set<String>]) {
            self.panes = panes.mapValues(Pane.init)
            self.services = services.mapValues { $0.map(Pane.init) }
            memory = activityMemory(panes.values.reduce(0) { $0 + $1.residentBytes })
            self.runningTeams = runningTeams
            self.runningTeamsByTask = runningTeamsByTask
        }
    }

    /// Store a sample, notifying observers only when the visible part changed.
    /// The raw values are always kept current for non-display readers.
    private func storeActivity(_ panes: [String: PaneActivity],
                               services: [String: [PaneActivity]],
                               runningTeams: [String: String],
                               runningTeamsByTask: [String: Set<String>]) {
        let shown = ActivityDisplay(panes: paneActivity, services: servicesByTask,
                                    runningTeams: runningTeamBySpec,
                                    runningTeamsByTask: self.runningTeamsByTask)
        if ActivityDisplay(panes: panes, services: services, runningTeams: runningTeams,
                           runningTeamsByTask: runningTeamsByTask) != shown {
            objectWillChange.send()
        }
        // A task's accounts move only when an AI CLI opens or closes in a
        // pane, or one runs another account.
        let aiBefore = Set(paneActivity.filter { $0.value.kind == .ai }.keys)
        let aiAfter = Set(panes.filter { $0.value.kind == .ai }.keys)
        let accountsMoved = aiBefore != aiAfter || runningTeamBySpec != runningTeams
        paneActivity = panes
        servicesByTask = services
        runningTeamBySpec = runningTeams
        self.runningTeamsByTask = runningTeamsByTask
        if accountsMoved { refreshTaskAccounts() }
    }

    private func sampleActivity() {
        guard !activitySampleInFlight else { return } // never queue up samples
        let live = paneRuntime.values.filter { $0.running && $0.pid > 0 }
        guard !live.isEmpty else {
            if !paneActivity.isEmpty || !servicesByTask.isEmpty || !runningTeamBySpec.isEmpty {
                storeActivity([:], services: [:], runningTeams: [:], runningTeamsByTask: [:])
            }
            return
        }
        // Two panes cannot share a pid; the uniquing keeps a stale duplicate
        // from trapping if the daemon list lags a respawn.
        let specByPID = Dictionary(live.map { ($0.pid, $0.specID) },
                                   uniquingKeysWith: { first, _ in first })
        let commands = aiCommandNames
        activitySampleInFlight = true
        Task { [weak self] in
            guard let self else { return }
            let sampled = await activitySampler.sample(shells: Array(specByPID.keys),
                                                       aiCommands: commands, now: Date())
            activitySampleInFlight = false
            var next: [String: PaneActivity] = [:]
            next.reserveCapacity(sampled.count)
            for (pid, activity) in sampled {
                if let spec = specByPID[pid] { next[spec] = activity }
            }

            var services: [String: [PaneActivity]] = [:]
            var teams: [String: String] = [:]
            var teamsByTask: [String: Set<String>] = [:]
            for info in live {
                guard let activity = next[info.specID] else { continue }
                if activity.kind == .service, let slug = slug(forPane: info) {
                    services[slug, default: []].append(activity)
                }
                if let team = runningTeam(activity) {
                    teams[info.specID] = team
                    if let slug = slug(forPane: info) { teamsByTask[slug, default: []].insert(team) }
                }
            }
            for slug in services.keys {
                services[slug]?.sort { $0.runningFor > $1.runningFor }
            }
            storeActivity(next, services: services, runningTeams: teams, runningTeamsByTask: teamsByTask)
        }
    }

    /// Which task owns this pane. The daemon's taskID is the slug at spawn time
    /// and covers everything that was not renamed since; the spec-based match
    /// behind `paneBelongs` covers the rest.
    private func slug(forPane info: PaneInfo) -> String? {
        if tasks.contains(where: { $0.id == info.taskID }) { return info.taskID }
        return tasks.first { paneBelongs(info, to: $0.id) }?.id
    }

    struct ActivityTotals: Equatable {
        var ai = 0
        var service = 0
        var idle = 0
        var command = 0
        var residentBytes: UInt64 = 0
        var panes: Int { ai + service + idle + command }
    }

    var activityTotals: ActivityTotals {
        var totals = ActivityTotals()
        for activity in paneActivity.values {
            switch activity.kind {
            case .ai: totals.ai += 1
            case .service: totals.service += 1
            case .idle: totals.idle += 1
            case .command: totals.command += 1
            }
            totals.residentBytes += activity.residentBytes
        }
        return totals
    }

    /// Long-running commands (dev server, DB, watcher) in this task's panes,
    /// longest-running first — the ones worth noticing you left behind.
    func services(_ slug: String) -> [PaneActivity] { servicesByTask[slug] ?? [] }

    /// The account the AI CLI in this pane is running right now: a claude's
    /// CLAUDE_CONFIG_DIR, or the team named like the CLI (codex, opencode).
    /// A process fact, offered only as 「正在跑」 in the account menus: the
    /// account a task or pane SHOWS is the one set by hand.
    func runningTeam(specID: String) -> String? { runningTeamBySpec[specID] }

    /// Every account running in the task's terminals right now.
    func runningTeams(_ slug: String) -> Set<String> { runningTeamsByTask[slug] ?? [] }

    /// A pane's 「AI 帳號」 menu (tab right-click, pane ⋯): every configured
    /// team with ✓ on the pane's label and 「正在跑」 on the account its AI CLI
    /// actually runs, then 不標明. The label is display only; picking one
    /// changes nothing the pane runs.
    func paneLabelChoices(_ spec: PaneSpec) -> [PaneLabelChoice] {
        let label = PaneLabelRules.label(spec)
        let running = runningTeam(specID: spec.id)
        return config.teams.map {
            PaneLabelChoice(id: $0.id, title: $0.label, checked: $0.id == label,
                            running: $0.id == running)
        } + [PaneLabelChoice(id: "", title: "不標明", checked: label == nil, running: false)]
    }

    /// For the snapshot sidecar: per active task, the account chips it shows
    /// (`TaskAccountRules`), whether they are pinned, and the accounts its
    /// terminals are running.
    func accountSnapshot() -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for t in tasks where t.status == "active" {
            let shown = taskAccounts(t.id)
            let running = runningTeams(t.id).sorted()
            guard !shown.accounts.isEmpty || shown.pinned || !running.isEmpty else { continue }
            out[t.id] = ["shown": shown.accounts.map(TaskAccountRules.chip),
                         "pinned": shown.pinned, "running": running]
        }
        return out
    }

    private func runningTeam(_ activity: PaneActivity) -> String? {
        guard activity.kind == .ai else { return nil }
        if let dir = activity.claudeConfigDir {
            return AccountRules.team(configDir: dir, teams: config.teams)
        }
        let command = activity.label.split(separator: " ").first.map(String.init) ?? activity.label
        return config.teams.first { $0.kind != "claude" && $0.id == command }?.id
    }

    /// Every service pane with the task it belongs to, for the summary tooltip.
    func serviceOverview() -> [(task: String, activity: PaneActivity)] {
        servicesByTask.flatMap { slug, activities in
            let title = tasks.first { $0.id == slug }?.title ?? slug
            return activities.map { (task: title, activity: $0) }
        }
        .sorted { $0.activity.runningFor > $1.activity.runningFor }
    }

    // MARK: - AI status badges

    /// One AI session attributable to a task, wherever it was started.
    struct TaskAISession {
        let sid: String
        let team: String?
        let cwd: String?
    }

    /// Sources independent of hook status, cached until the note or pane
    /// model actually changes. Periodic status refreshes therefore do not
    /// re-stat/re-parse every task document.
    private struct TaskAISessionBase {
        let text: String
        let machine: TaskMachineState
        let sessions: [TaskAISession]
        let seen: Set<String>
        let references: Set<String>
    }
    private var taskAISessionBaseCache: [String: TaskAISessionBase] = [:]
    /// Periodically revalidated off-main for closed tasks. Open tasks always
    /// use their TaskSession's newer in-memory note/machine values.
    private var diskTaskSources: [String: TaskAISource] = [:]

    /// All AI sessions of a task: app-created pane specs ∪ the note's manifest
    /// lines ∪ any live-signal session whose id appears ANYWHERE in the note.
    /// The last source is what catches sessions the app never registered —
    /// started by hand in a shell pane, resumed, or pasted from `/status`
    /// ("Session ID: <uuid>") below the manifest divider — as long as the id
    /// is written somewhere in the note. Deduped by session id.
    func taskAISessions(_ slug: String) -> [TaskAISession] {
        taskAISessions(slug, statusIDs: Set(aiStatus.keys))
    }

    private func taskAISessions(_ slug: String, statusIDs: Set<String>) -> [TaskAISession] {
        let diskSource = diskTaskSources[slug]
        let machine = sessions[slug]?.machine
            ?? diskSource?.machine
            ?? store.cachedMachineState(slug)
        let text = sessions[slug]?.noteText
            ?? diskSource?.text
            ?? store.cachedRead(slug)

        let base: TaskAISessionBase
        if let cached = taskAISessionBaseCache[slug],
           cached.text == text, cached.machine == machine {
            base = cached
        } else {
            var seen = Set<String>()
            var out: [TaskAISession] = []
            for pane in machine.panes where pane.kind == "ai" {
                guard let rawSID = pane.sessionID else { continue }
                let sid = rawSID.lowercased()
                guard seen.insert(sid).inserted else { continue }
                out.append(TaskAISession(sid: sid, team: pane.team, cwd: pane.cwd))
            }
            // Legacy `- team sid` and dated `- stamp team sid remark` lines. A
            // session switched back to is listed again; `seen` keeps it once.
            for record in TaskStore.sessionRecords(text) where !record.sid.hasPrefix("ses_") {
                guard seen.insert(record.sid.lowercased()).inserted else { continue }
                out.append(TaskAISession(sid: record.sid.lowercased(), team: record.team, cwd: nil))
            }
            base = TaskAISessionBase(
                text: text, machine: machine, sessions: out, seen: seen,
                references: SessionDiscovery.references(in: text)
            )
            taskAISessionBaseCache[slug] = base
        }
        var seen = base.seen
        var out = base.sessions
        // Any known session (hook status file) whose id is written anywhere in
        // the note belongs to this task, even outside the manifest. Team is
        // unknown here but a hook signal doesn't need it (only the mtime
        // fallback does), so these still drive running / 等你 grouping.
        let referencedStatusIDs = base.references.intersection(statusIDs)
        for sid in referencedStatusIDs.sorted() where seen.insert(sid).inserted {
            out.append(TaskAISession(sid: sid, team: nil, cwd: nil))
        }
        // Sessions the hook tagged with this task (pane's TASKDECK_TASK) —
        // auto-attributed no matter how they were started, even if never
        // recorded in the note or a pane spec.
        for sid in (hookSessionsByTask[slug] ?? []).sorted() where seen.insert(sid).inserted {
            out.append(TaskAISession(sid: sid, team: nil, cwd: nil))
        }
        return out
    }

    // MARK: - Accent theme

    /// Selected accent preset (hex); Theme.accent reads it through here so a
    /// change re-renders every observer.
    @Published var accentHex: Int = UserDefaults.standard.object(forKey: "accentHex") as? Int
        ?? 0x5B9DFF {
        didSet {
            UserDefaults.standard.set(accentHex, forKey: "accentHex")
            Theme.accentHexCurrent = UInt32(accentHex)
        }
    }

    /// Base-appearance knobs（外觀設定視窗）：bg 色相預設、不透明度、明暗。
    /// @Published so every Theme consumer re-renders on change; Theme reads
    /// the mirrored statics.
    @Published var bgPresetIndex: Int = UserDefaults.standard.object(forKey: "bgPresetIndex") as? Int ?? 0 {
        didSet {
            UserDefaults.standard.set(bgPresetIndex, forKey: "bgPresetIndex")
            Theme.bgPresetIndex = bgPresetIndex
        }
    }

    @Published var bgOpacityBoost: Double = UserDefaults.standard.object(forKey: "bgOpacityBoost") as? Double ?? 0 {
        didSet {
            UserDefaults.standard.set(bgOpacityBoost, forKey: "bgOpacityBoost")
            Theme.bgOpacityBoost = bgOpacityBoost
        }
    }

    @Published var bgBrightness: Double = UserDefaults.standard.object(forKey: "bgBrightness") as? Double ?? 0 {
        didSet {
            UserDefaults.standard.set(bgBrightness, forKey: "bgBrightness")
            Theme.bgBrightness = bgBrightness
        }
    }

    @Published var blurStyleIndex: Int = UserDefaults.standard.object(forKey: "blurStyleIndex") as? Int ?? 0 {
        didSet {
            UserDefaults.standard.set(blurStyleIndex, forKey: "blurStyleIndex")
            Theme.blurStyleIndex = blurStyleIndex
        }
    }

    /// Badge clicked: mark the task's CURRENT AI states as seen.
    /// `keepingPermission`: a session blocked on a permission prompt stays
    /// unacked — seeing the prompt does not answer it (the 長期運行 lane
    /// keeps showing 要授權 until the session moves on).
    /// `onlyBackground`: ack just the sessions whose stop left work running —
    /// what viewing a task does; another session's stop still owed to you
    /// keeps waiting for an explicit decision.
    func ackAIStatus(_ slug: String, keepingPermission: Bool = false,
                     onlyBackground: Bool = false) {
        let next = acking(slug, keepingPermission: keepingPermission,
                          onlyBackground: onlyBackground)
        if next != ackedAI { ackedAI = next }
        refreshDerived() // ack changes grouping (等你 → 已讀)
    }

    private func acking(_ slug: String, keepingPermission: Bool,
                        onlyBackground: Bool = false) -> [String: Date] {
        var next = ackedAI
        for s in taskAISessions(slug) {
            if let entry = statusEntry(sid: s.sid),
               !(keepingPermission && entry.state == "permission"),
               !onlyBackground || entry.state == BackgroundHoldRules.state {
                next[s.sid] = entry.ts
            }
        }
        return next
    }

    // MARK: - Sidebar grouping
    //（等你 / 進行中 / 已讀 / 等待外部 / 半封存 / 已完成）

    // aiRunning is signal-driven（AI 執行中）; idle is the default home —
    // new tasks, shell-only work, and expired signals（待開工）.
    // The grouping enum + rules now live in TaskDeckCore (selftested); this
    // keeps every `AppModel.SidebarGroup` / `.needsYou` reference working.
    typealias SidebarGroup = TaskGroup

    /// 半封存 threshold (GroupingRules.sinkAfter) then auto-archive into 已完成
    /// after a month of further silence (`autoArchiveSweep`).
    static let autoDoneAfter: TimeInterval = 30 * 24 * 3600

    private static let fmDate: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()
    private static let archiveDate: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    /// Signals older than this stop steering the sidebar either way；the
    /// real clearing mechanism is the ack（已看過）, not time.
    private static let signalWindow: TimeInterval = 7 * 24 * 3600

    /// Effective AI state for a session. The background loader combines
    /// authoritative hook signals with legacy transcript-event fallbacks; a
    /// stop that left work running resolves to "background" while that work
    /// can still bring the AI back (BackgroundHoldRules). Grouping AND acking
    /// both read this, so an ack always matches the stamp grouping compares.
    private func statusEntry(sid: String, now: Date = Date()) -> (state: String, ts: Date)? {
        guard let entry = aiStatus[sid],
              now.timeIntervalSince(entry.ts) < Self.signalWindow else { return nil }
        return BackgroundHoldRules.effective(state: entry.state, ts: entry.ts,
                                             pending: entry.pending,
                                             heartbeat: entry.heartbeat, now: now)
    }

    private func transcriptActivityRequest(
        for session: TaskAISession
    ) -> TranscriptActivityRequest? {
        guard let team = session.team,
              let dir = config.teams.first(where: { $0.id == team })?.configDir else { return nil }
        let sid = session.sid.lowercased()
        let cwdPath = Paths.expand(session.cwd ?? config.defaultCwd)
        let projectSlug = cwdPath.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ".", with: "-")
        let proj = URL(fileURLWithPath: Paths.expand(dir)).appendingPathComponent("projects/\(projectSlug)")
        return TranscriptActivityRequest(
            sid: sid,
            jsonlURL: proj.appendingPathComponent("\(sid).jsonl")
        )
    }

    private struct ResolvedAISession {
        let session: TaskAISession
        let entry: (state: String, ts: Date)
    }

    private func resolve(_ taskSessions: [TaskAISession], now: Date) -> [ResolvedAISession] {
        taskSessions.compactMap { session in
            guard let entry = statusEntry(sid: session.sid, now: now) else { return nil }
            return ResolvedAISession(session: session, entry: entry)
        }
    }

    private func signals(from resolved: [ResolvedAISession]) -> [SessionSignal] {
        resolved.map { item in
            SessionSignal(state: item.entry.state, ts: item.entry.ts,
                          acked: (ackedAI[item.session.sid] ?? .distantPast) >= item.entry.ts)
        }
    }

    /// Impure snapshot feeding the pure GroupingRules: each of the task's AI
    /// sessions resolved to its live signal (state + ts, only within the signal
    /// window) plus whether the user has acked it. One gather, reused by the
    /// classifier / attention / running checks so they can't drift apart.
    /// Sessions count wherever they live (pane spec or note manifest) and
    /// whether or not their pane still runs — finished output awaits review.
    func sessionSignals(_ slug: String) -> [SessionSignal] {
        let now = Date()
        return signals(from: resolve(taskAISessions(slug), now: now))
    }

    /// Seconds since the task last showed life (newest signal / group_since),
    /// for the sink threshold — computed from an already-gathered snapshot.
    private func quietSeconds(_ t: TaskNote, signals: [SessionSignal]) -> TimeInterval {
        var candidates = signals.map(\.ts)
        if let s = t.groupSince.flatMap({ Self.fmDate.date(from: $0) }) { candidates.append(s) }
        guard let last = candidates.max() else { return 0 }
        return Date().timeIntervalSince(last)
    }

    /// The strongest unacked "ball is in your court" signal (permission beats
    /// waiting; `since` = oldest, FIFO by how long you've been owed).
    func aiAttention(_ slug: String) -> (permission: Bool, since: Date)? {
        if let d = derivedCache[slug] { return d.attention }
        return GroupingRules.attention(sessionSignals(slug)) // cold-cache fallback
    }

    // Per-task derived display values, recomputed OFF the render path (only in
    // rescan / status-snapshot apply / ackAIStatus). View bodies read this cache, so a
    // keystroke or a sidebar hover no longer re-runs the disk-touching gather
    // for every task. The 20s status reload is the freshness backstop.
    private struct Derived {
        let group: SidebarGroup
        let attention: (permission: Bool, since: Date)?
        let live: LiveState            // the 長期運行 row badge (liveState)
        let background: BackgroundSummary? // what held sessions wait on (row chips)
        let unseenBackground: Bool     // a held stop's output not yet seen (新輸出)
        let lastActivity: Date?        // for silence(); cached so the sidebar sort
                                       // (re-run on every hover) does zero disk I/O
    }
    private var derivedCache: [String: Derived] = [:]

    @discardableResult
    private func refreshDerived(allowPriorityAlertTriggers: Bool = true) -> Bool {
        // A task on screen is being looked at: output landing there must not
        // light 新輸出 under the user's eyes (selectTask acks the same way on
        // arrival) — all of a 長期運行 task's output, and elsewhere a stop
        // that left background work running.
        if let slug = selection,
           let task = tasks.first(where: { $0.id == slug }), isCurrentlyViewing(task) {
            let next = derivedCache[slug]?.group == .longRunning
                ? acking(slug, keepingPermission: true)
                : acking(slug, keepingPermission: true, onlyBackground: true)
            if next != ackedAI { ackedAI = next }
        }
        let now = Date()
        let statusIDs = Set(aiStatus.keys)
        var cache: [String: Derived] = [:]
        cache.reserveCapacity(tasks.count)
        for t in tasks {
            let taskSessions = taskAISessions(t.id, statusIDs: statusIDs)
            let resolved = resolve(taskSessions, now: now)
            let taskSignals = signals(from: resolved)
            var when = taskSignals.map(\.ts)
            if let s = t.groupSince.flatMap({ Self.fmDate.date(from: $0) }) { when.append(s) }
            let lastActivity = when.max()
            let group = GroupingRules.classify(status: t.status, group: t.group,
                                               pinned: t.isPinned,
                                               quiet: lastActivity.map { now.timeIntervalSince($0) } ?? 0,
                                               signals: taskSignals, now: now)
            var background: BackgroundSummary?
            for item in resolved where item.entry.state == BackgroundHoldRules.state {
                let raw = aiStatus[item.session.sid]
                var summary = background ?? BackgroundSummary()
                summary.add(pending: raw?.pending, heartbeat: raw?.heartbeat,
                            stoppedAt: item.entry.ts)
                background = summary
            }
            cache[t.id] = Derived(group: group,
                                  attention: GroupingRules.attention(taskSignals),
                                  live: GroupingRules.liveState(taskSignals, now: now),
                                  background: background,
                                  unseenBackground: GroupingRules.unseenBackgroundOutput(taskSignals),
                                  lastActivity: lastActivity)
        }
        refreshPaneLive(now: now)
        refreshTaskAccounts()
        reconcilePriorityAlerts(current: cache, allowTriggers: allowPriorityAlertTriggers)
        guard !Self.derivedCachesEqual(derivedCache, cache) else { return false }
        objectWillChange.send()
        derivedCache = cache
        return true
    }

    /// Keep pending reminders honest and detect only the real rising edge.
    /// Validation also clears the reminder when a task starts running again,
    /// is untagged, completed, deleted, or otherwise leaves 等你.
    private func reconcilePriorityAlerts(current: [String: Derived],
                                         allowTriggers: Bool) {
        var currentGroups: [String: SidebarGroup] = [:]
        for task in tasks {
            if let group = current[task.id]?.group {
                currentGroups[priorityAlertKey(task)] = group
            }
        }
        defer { priorityAlertGroupCache = currentGroups }
        guard hasLoadedAIStatusSnapshot else { return }

        var next = Set(priorityAlertKeys.filter { key in
            guard let task = taskForPriorityAlertKey(key),
                  task.isMainline,
                  currentGroups[key] == .needsYou else { return false }
            return true
        })
        var newlyTriggered: [TaskNote] = []
        if allowTriggers {
            for task in tasks {
                let key = priorityAlertKey(task)
                guard let oldGroup = priorityAlertGroupCache[key],
                      let newGroup = currentGroups[key],
                      current[task.id]?.attention != nil else { continue }
                if PriorityAlertRules.shouldTrigger(
                    isMainline: task.isMainline,
                    previous: oldGroup,
                    current: newGroup,
                    isCurrentlyViewed: isCurrentlyViewing(task)
                ), next.insert(key).inserted {
                    newlyTriggered.append(task)
                }
            }
        }

        if next != priorityAlertKeys { priorityAlertKeys = next }
        guard !newlyTriggered.isEmpty else { return }
        priorityAlertPulse &+= 1
        if !(NSApp?.isActive ?? false) {
            deliverPriorityAlertNotification()
        }
    }

    /// A selected slug is only truly "being viewed" when its actual window is
    /// key. This avoids suppressing alerts while the user works in a different
    /// task popout (and recognizes a popout already showing this same task).
    private func isCurrentlyViewing(_ task: TaskNote) -> Bool {
        taskOnScreen() == task.id
    }

    /// The task on screen in the key window of the active app: the main
    /// window's selection, or the task a popout shows. nil when another app
    /// is in front or a window without a task is key (settings, a sheet).
    /// The window is told by the role its glass probe registered, not by its
    /// autosave name, which SwiftUI replaces (`WindowRoleRules`).
    func taskOnScreen() -> String? {
        guard let app = NSApp, app.isActive, let window = app.keyWindow else { return nil }
        return WindowRoleRules.task(role: WindowRoles.role(of: window),
                                    autosaveName: window.frameAutosaveName,
                                    selection: selection)
    }

    private static func derivedCachesEqual(_ lhs: [String: Derived],
                                           _ rhs: [String: Derived]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (slug, a) in lhs {
            guard let b = rhs[slug],
                  a.group == b.group,
                  a.live == b.live,
                  a.background == b.background,
                  a.unseenBackground == b.unseenBackground,
                  a.lastActivity == b.lastActivity,
                  a.attention?.permission == b.attention?.permission,
                  a.attention?.since == b.attention?.since else { return false }
        }
        return true
    }

    /// The task's machine state; in-memory for an open task, else read off
    /// disk (only off the render path).
    private func machineState(_ slug: String) -> TaskMachineState {
        sessions[slug]?.machine
            ?? diskTaskSources[slug]?.machine
            ?? store.cachedMachineState(slug)
    }

    /// The AI accounts each task shows — the sidebar chip, the header chips,
    /// a lane's 「N 帳號」 (`TaskAccountRules`, James 2026-12-03): every account
    /// its open AI conversations run, in tab order, or the list pinned by
    /// hand. It used to be one account set by hand (`primaryTeam`, now unread)
    /// after a guess from session files and hook signals went wrong on
    /// 2026-11-04 (7 tasks showed an account none of their terminals ran);
    /// this reads only the process fact the activity sampler takes every 2 s
    /// — an AI CLI open in the pane, and its CLAUDE_CONFIG_DIR — plus each
    /// tab's own label. Recomputed off the render path and published only when
    /// something shown changed. Absent = nothing to show.
    private struct AccountsEntry: Equatable {
        let display: TaskAccountRules.Display
        /// The chips' tooltip (accounts and the tabs running them), built
        /// here so a row's render touches no machine state.
        let help: String
    }
    private var accountsCache: [String: AccountsEntry] = [:]
    private var accountsRefreshQueued = false

    func taskAccounts(_ slug: String) -> TaskAccountRules.Display {
        accountsCache[slug]?.display ?? .empty
    }

    func taskAccountsHelp(_ slug: String) -> String {
        accountsCache[slug]?.help ?? ""
    }

    private func refreshTaskAccounts() {
        var next: [String: AccountsEntry] = [:]
        for task in tasks {
            let machine = machineState(task.id)
            let display = TaskAccountRules.display(
                machine,
                aiOpen: { [paneActivity] in paneActivity[$0]?.kind == .ai },
                running: { [runningTeamBySpec] in runningTeamBySpec[$0] })
            guard display != .empty else { continue }
            let names = Dictionary(machine.panes.map { ($0.id, PaneLabelRules.displayTitle($0)) },
                                   uniquingKeysWith: { first, _ in first })
            next[task.id] = AccountsEntry(display: display,
                                          help: TaskAccountRules.help(display) { names[$0] ?? "?" })
        }
        guard next != accountsCache else { return }
        objectWillChange.send()
        accountsCache = next
    }

    /// A label, a pane, the layout or the pin changed in an open task: look
    /// again after this update (never publish from inside one).
    func scheduleTaskAccountsRefresh() {
        guard !accountsRefreshQueued else { return }
        accountsRefreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            accountsRefreshQueued = false
            refreshTaskAccounts()
        }
    }

    /// 固定顯示 (`teams`, in order) or back to automatic (nil).
    func setPinnedTeams(_ slug: String, _ teams: [String]?) {
        if let session = sessions[slug] {
            session.machine.pinnedTeams = teams
            session.flushMachine()
        } else {
            // A sidebar pick for a closed task: no TaskSession (creating one
            // would auto-start its panes), so write the machine state and the
            // cached source the derived values read.
            var machine = store.machineState(slug)
            machine.pinnedTeams = teams
            store.saveMachineState(slug, machine)
            if let source = diskTaskSources[slug] {
                diskTaskSources[slug] = TaskAISource(text: source.text, machine: machine)
            }
        }
        refreshTaskAccounts()
    }

    /// A pane's name as its tab shows it, for the account tooltips and menus.
    func paneName(_ slug: String, _ specID: String) -> String {
        machineState(slug).panes.first { $0.id == specID }.map(PaneLabelRules.displayTitle) ?? "?"
    }

    /// The tab, in any task on this Mac, that holds conversation `sid`
    /// already (`ClosedTabs.openTab`): reopening a closed tab never starts a
    /// second claude on it. Reads every task's panes and their reports — on a
    /// click or when the 已關閉 list opens, never while rendering.
    func openTab(holding sid: String) -> ClosedTabs.OpenTab? {
        openTabsBySession()[sid.lowercased()]
    }

    /// Every conversation a tab holds, in one pass (the 已關閉 list's rows).
    func openTabsBySession() -> [String: ClosedTabs.OpenTab] {
        let reports = Paths.paneSessionsDir
        let states = tasks.map { (slug: $0.id, machine: machineState($0.id)) }
        return ClosedTabs.openTabs(tasks: states,
                                   reported: { PaneSessionFiles.read(directory: reports, paneID: $0)?.sid },
                                   running: { [paneRuntime] in paneRuntime[$0]?.running == true })
    }

    /// Show a tab of another task: the main window turns to that task, then
    /// to the tab.
    func reveal(_ tab: ClosedTabs.OpenTab) {
        if selection != tab.task { selectTask(tab.task) }
        let target = session(tab.task)
        DispatchQueue.main.async { target.showPane(tab.specID) }
    }

    /// What the task's held sessions — stops that left sub-agents, background
    /// commands or a scheduled wake-up running — are waiting on; nil = none.
    /// Such a task sits in AI 執行中 (BackgroundHoldRules).
    func backgroundSummary(_ slug: String) -> BackgroundSummary? { derivedCache[slug]?.background }

    /// A held stop said something the user has not looked at yet.
    func hasUnseenBackgroundOutput(_ slug: String) -> Bool {
        derivedCache[slug]?.unseenBackground ?? false
    }

    /// What the task's AI is doing right now — the badge on a 長期運行 row,
    /// where the lane itself never moves.
    func liveState(_ slug: String) -> LiveState { derivedCache[slug]?.live ?? .quiet }

    /// Per grid terminal of a task in tab mode (spec id → state; absent =
    /// quiet): what the AI in it is doing, so a background tab that runs, owes
    /// a reply or waits on a permission prompt shows it on the strip. The same
    /// signal as the sidebar, one session per pane: the session the pane last
    /// reported (`PaneSessionFiles`), else the one it was started with. Seen
    /// = the sidebar's ack OR the strip's own mark (`tabSeenAI`), which the
    /// tab on show writes (`TabSeenRules`). Only tasks in tab mode are
    /// tracked — the strip is the one reader.
    @Published private(set) var paneLive: [String: LiveState] = [:]

    /// Recomputed with the sidebar's derived values (status snapshot, rescan,
    /// ack), when a task enters tab mode, and whenever the tab on show may
    /// have changed: a tab click / ⇧⌘[ ] / ⌘1–9, closing the tab on show, a
    /// new selection, the app or a window becoming key. Each pass first marks
    /// the tab on show as seen, so output landing in it never lights it.
    func refreshPaneLive(now: Date = Date()) {
        let reports = Paths.paneSessionsDir
        let onScreen = taskOnScreen()
        var tabs: [TabSeenRules.Tab] = []
        var shown: String?
        for (slug, session) in sessions where session.isTabMode && !session.deleted {
            if let tab = TabSeenRules.shownTab(onScreen: slug == onScreen, tabMode: true,
                                               order: session.tabOrder,
                                               active: session.machine.activeTab) {
                shown = tab
            }
            for spec in session.machine.panes where spec.location != "side" {
                let reported = PaneSessionFiles.read(directory: reports, paneID: spec.id)?.sid
                guard let sid = reported ?? spec.sessionID?.lowercased(),
                      let entry = statusEntry(sid: sid, now: now) else { continue }
                tabs.append(TabSeenRules.Tab(pane: spec.id, sid: sid,
                                             state: entry.state, ts: entry.ts))
            }
        }
        let strip = TabSeenRules.refresh(tabs: tabs, shown: shown, acked: ackedAI,
                                         seen: tabSeenAI, now: now)
        if strip.seen != tabSeenAI { tabSeenAI = strip.seen }
        if strip.live != paneLive { paneLive = strip.live }
    }

    /// Cached last-activity instant — a STABLE sort key for the sidebar.
    /// (Sorting by silence() embedded a fresh now() in every comparison, so
    /// keys shifted between comparisons and near-tied rows swapped places on
    /// every hover re-sort.)
    func lastActivity(_ slug: String) -> Date? { derivedCache[slug]?.lastActivity }

    /// The account to resume a session under: which team's CLAUDE_CONFIG_DIR
    /// actually holds its conversation record. Beats the manifest's recorded
    /// team, which is only a guess at creation and wrong whenever the session
    /// was started/switched to another account by hand (平滑著色: manifest
    /// said claude, the record lived in claude-team3). The record is stored
    /// per project cwd as either `<sid>.jsonl` (older) or a `<sid>` directory
    /// (this claude version) — match both. nil = unknown. Not a display
    /// source: which account a task uses is set by hand (`taskTeam`).
    // Positive results live for the process (a conversation doesn't move
    // accounts); misses retry after a backoff. Crucially, lookup is cache-only
    // on the main actor: directory traversal happens in a detached task.
    private var teamFileCache: [String: (team: String?, at: Date)] = [:]
    private var pendingTeamFileLookups = Set<String>()
    private var queuedTeamFileLookups = Set<String>()
    private var teamFileLookupTask: Task<Void, Never>?
    private static let missingTeamRetry: TimeInterval = 5

    /// Batch cache lookup used by the resume menu. Missing ids are resolved
    /// together in the background; this function never performs file I/O.
    func cachedTeamsFromSessionFiles(_ sessionIDs: [String]) -> [String: String] {
        let ids = Set(sessionIDs.map { $0.lowercased() })
        let now = Date()
        var found: [String: String] = [:]
        var missing = Set<String>()
        for sid in ids {
            if let cached = teamFileCache[sid] {
                if let team = cached.team {
                    found[sid] = team
                    continue
                }
                if now.timeIntervalSince(cached.at) < Self.missingTeamRetry { continue }
            }
            if !pendingTeamFileLookups.contains(sid) { missing.insert(sid) }
        }
        scheduleTeamFileLookup(missing)
        return found
    }

    private func scheduleTeamFileLookup(_ sessionIDs: Set<String>) {
        guard !sessionIDs.isEmpty else { return }
        pendingTeamFileLookups.formUnion(sessionIDs)
        queuedTeamFileLookups.formUnion(sessionIDs)
        beginTeamFileLookupIfNeeded()
    }

    /// Coalesce cache misses from all task rows / pane headers / resume menus
    /// into one directory traversal. A cold launch used to start one full
    /// 100+-project scan per visible session.
    private func beginTeamFileLookupIfNeeded() {
        guard teamFileLookupTask == nil, !queuedTeamFileLookups.isEmpty else { return }
        teamFileLookupTask = Task { [weak self] in
            // Let one SwiftUI update enqueue every visible session first.
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard let self else { return }
            let sessionIDs = queuedTeamFileLookups
            queuedTeamFileLookups.removeAll()
            let roots = sessionTeamRoots()
            let resolved = await Task.detached(priority: .utility) {
                SessionDiscovery.resolveTeams(sessionIDs: sessionIDs, roots: roots)
            }.value
            let stamp = Date()
            var gainedResult = false
            for sid in sessionIDs {
                let team = resolved[sid]
                if team != nil, teamFileCache[sid]?.team != team { gainedResult = true }
                teamFileCache[sid] = (team, stamp)
                pendingTeamFileLookups.remove(sid)
            }
            teamFileLookupTask = nil
            beginTeamFileLookupIfNeeded()
            // Only the resume rows read this cache. Their content is evaluated
            // again when the menu opens, so a same-team cache warm-up does not
            // justify rebuilding the app; a newly found account does.
            if gainedResult { objectWillChange.send() }
        }
    }

    private func sessionTeamRoots() -> [SessionDiscovery.TeamRoot] {
        config.teams.compactMap { team in
            guard let dir = team.configDir else { return nil }
            return SessionDiscovery.TeamRoot(
                team: team.id,
                projects: URL(fileURLWithPath: Paths.expand(dir)).appendingPathComponent("projects")
            )
        }
    }

    /// Recent conversations on disk for `cwd`, across every team account —
    /// (team, sid, modified). Powers the pane "rebind to the real session"
    /// picker when the app's recorded session drifted from what's running.
    private var recentCache: [String: (rows: [SessionDiscovery.RecentSession], at: Date)] = [:]
    private var pendingRecentLookups = Set<String>()

    func recentSessions(cwd: String, limit: Int = 10) -> [SessionDiscovery.RecentSession] {
        let ckey = "\(cwd)#\(limit)"
        if let cached = recentCache[ckey] {
            if Date().timeIntervalSince(cached.at) >= 10 {
                scheduleRecentLookup(cwd: cwd, limit: limit, cacheKey: ckey)
            }
            return cached.rows
        }
        scheduleRecentLookup(cwd: cwd, limit: limit, cacheKey: ckey)
        return []
    }

    private func scheduleRecentLookup(cwd: String, limit: Int, cacheKey: String) {
        guard pendingRecentLookups.insert(cacheKey).inserted else { return }
        let roots = sessionTeamRoots()
        Task { [weak self] in
            let rows = await Task.detached(priority: .utility) {
                SessionDiscovery.recentSessions(cwd: cwd, roots: roots, limit: limit)
            }.value
            guard let self else { return }
            // The rebind menu shows team + id in recency order. `at` moves
            // every few seconds for any session that is writing, so comparing
            // whole rows re-rendered the app on nearly every 10 s refresh.
            func shown(_ rows: [SessionDiscovery.RecentSession]) -> [String] {
                rows.map { "\($0.team) \($0.sid)" }
            }
            let changed = recentCache[cacheKey].map { shown($0.rows) } != shown(rows)
            if changed { objectWillChange.send() }
            recentCache[cacheKey] = (rows, Date())
            pendingRecentLookups.remove(cacheKey)
        }
    }

    /// Any session actively running right now (hook-fresh within 30 min —
    /// PreToolUse re-stamps the file on every tool call, so a live turn
    /// stays fresh). While the AI is visibly working the user is engaged:
    /// stale review debts from OLDER sessions must not pin the task in
    /// 等你 (the PRO-1268 round two lesson, 260720).
    private func aiRunningNow(_ slug: String) -> Bool {
        GroupingRules.runningNow(sessionSignals(slug), now: Date())
    }

    /// Does the task have an AI stop signal the user already acknowledged
    /// (= "已讀"：看過了、還沒給下一步)?
    private func hasAckedStop(_ slug: String) -> Bool {
        GroupingRules.hasAckedStop(sessionSignals(slug))
    }

    /// Seconds since the task last showed any sign of life（hook 訊號 or
    /// entering its manual group）。nil = can't tell (treat as fresh).
    func silence(_ t: TaskNote) -> TimeInterval? {
        // Read the cached last-activity (recomputed off the render path) and
        // subtract now — cheap + always fresh. The sidebar's 已讀 sort calls
        // this per comparison on every hover; hitting disk here delayed the
        // hover highlight until the sort finished.
        if let d = derivedCache[t.id] { return d.lastActivity.map { Date().timeIntervalSince($0) } }
        var candidates = sessionSignals(t.id).map(\.ts) // cold-cache fallback
        if let s = t.groupSince.flatMap({ Self.fmDate.date(from: $0) }) { candidates.append(s) }
        return candidates.max().map { Date().timeIntervalSince($0) }
    }

    // Grouping model (260720 v3) now lives in TaskDeckCore.GroupingRules
    // (selftested); this gathers the live snapshot once and delegates.
    func sidebarGroup(_ t: TaskNote) -> SidebarGroup {
        if let d = derivedCache[t.id] { return d.group }
        // Cold-cache fallback (before the first refresh); refreshDerived caches it.
        let signals = sessionSignals(t.id)
        return GroupingRules.classify(status: t.status, group: t.group, pinned: t.isPinned,
                                      quiet: quietSeconds(t, signals: signals),
                                      signals: signals, now: Date())
    }

    /// Manual move targets (frontmatter `group`): the value to store and the
    /// section it lands in. AI 執行中 / 半封存 are live/derived (not hand-set),
    /// and 待開工 is the no-activity default you fall into, not a target.
    static let manualMoveTargets: [(label: String, value: String?, group: SidebarGroup)] = [
        ("等你（我要 review）", "needsyou", .needsYou),
        ("已讀（看過先不回）", "read", .read),
        ("等待外部（同事 / review / CI）", "waiting", .waitingExt),
        ("長期運行（sub-agent 長時間跑）", GroupingRules.longRunGroup, .longRunning),
    ]

    /// Set / clear the manual lifecycle flag ("waiting" 等待外部、"read"
    /// 已讀、"longrun" 長期運行、nil 交回自動分組). `group_since` is stamped
    /// to now so the placement competes with AI signals by recency (see
    /// sidebarGroup): it wins until the AI next does something, which then
    /// pulls the task back — except 長期運行, which only the user leaves.
    func setGroupFlag(_ slug: String, _ flag: String?) {
        func transform(_ text: String) -> String {
            if let flag {
                let stamped = TaskStore.setFrontmatterValue(text, key: "group", value: flag)
                return TaskStore.setFrontmatterValue(stamped, key: "group_since",
                                                     value: Self.fmDate.string(from: Date()))
            }
            var cleared = TaskStore.removeFrontmatterKey(text, key: "group")
            cleared = TaskStore.removeFrontmatterKey(cleared, key: "group_since")
            return TaskStore.removeFrontmatterKey(cleared, key: "waiting_since")
        }
        if let s = sessions[slug] {
            s.noteText = transform(s.noteText)
            s.flushNote()
        } else {
            mutateNoteOnDisk(slug, transform)
        }
        // Marking 已讀/等待外部 acknowledges the current AI output, so it won't
        // immediately bounce back to 等你; only a genuinely newer turn will.
        // Parking in 長期運行 acks too, so its 新輸出 badge means a newer turn
        // (a pending permission prompt stays: the badge keeps saying 要授權).
        // (等你/待開工 don't ack — they should keep showing pending signals.)
        if flag == "read" || flag == "waiting" {
            ackAIStatus(slug)
        } else if flag == GroupingRules.longRunGroup {
            ackAIStatus(slug, keepingPermission: true)
        }
        rescan()
    }

    /// 半封存超過一個月 → 自動歸入已完成，並在筆記留下可追溯的備註。
    /// Runs on every rescan; idempotent (done tasks are skipped, the
    /// annotation is stamped once via the auto_archived frontmatter key).
    private func autoArchiveSweep() {
        // Archiving rewrites the user's note and moves the task into 已完成, so
        // it must never judge on a signal-less view of the world: before the
        // status picture is loaded, a task parked months ago but worked on
        // yesterday looks like it has been silent the whole time.
        guard hasAIStatusPicture else { return }
        for t in tasks where t.status == "active" {
            guard sidebarGroup(t) == .semiArchived,
                  let quiet = silence(t), quiet > Self.autoDoneAfter else { continue }
            // A live terminal (dev server ticking along, shell mid-work) means
            // the task isn't abandoned even if no AI signal moved for a month.
            guard !taskHasLivePane(t.id) else { continue }
            var text = sessions[t.id]?.noteText ?? store.read(t.id)
            // Empty read of an existing note = failed read; writing the
            // archive annotation would clobber the note.
            if text.isEmpty, FileManager.default.fileExists(atPath: store.noteURL(t.id).path) { continue }
            guard TaskStore.frontmatter(text)["auto_archived"] == nil else { continue }
            let stamp = Self.archiveDate.string(from: Date())
            text = TaskStore.markArchived(text, at: stamp, automatic: true)
            if !text.hasSuffix("\n") { text += "\n" }
            text += "\n> 🗄 \(stamp) 系統自動封存：半封存超過 30 天無動靜，自動歸入「已完成」。\n"
            if let s = sessions[t.id] {
                s.noteText = text
                s.flushNote()
            } else {
                store.write(t.id, text)
            }
        }
    }

    /// Reorder within a hand-ordered lane（待開工、長期運行；drag）：the moved
    /// slice is written back to the front of the global preference order;
    /// everything else keeps its relative position.
    func moveLaneTasks(_ lane: [String], from: IndexSet, to: Int) {
        var slugs = lane
        slugs.move(fromOffsets: from, toOffset: to)
        taskOrder = slugs + taskOrder.filter { !slugs.contains($0) }
        saveOrder()
        rescan()
    }

    private func watchStatusDir() {
        statusFD = open(Paths.statusDir.path, O_EVTONLY)
        guard statusFD >= 0 else { return }
        setCloseOnExec(statusFD)
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: statusFD, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in
            self?.scheduleAIStatusReload(after: 0.1, includeTaskSources: false)
        }
        src.activate()
        statusWatcher = src
    }

    /// task_key (permanent frontmatter uuid) → CURRENT slug. The slug the hook
    /// recorded goes stale on rename; the uuid does not. Duplicated ids (a note
    /// copied by hand) keep the first task rather than trapping.
    private func taskKeyToSlug() -> [String: String] {
        Dictionary(tasks.compactMap { task in task.permanentID.map { ($0, task.id) } },
                   uniquingKeysWith: { first, _ in first })
    }

    /// Read the hook status files synchronously, once, before the first frame.
    ///
    /// Sidebar groups are signal-driven: with no status loaded, every task that
    /// owes the user a review falls back to its manual frontmatter flag, so 等你
    /// renders empty and its tasks sit in 待開工 / 已讀 / 等待外部 / 半封存. The
    /// loader that fills this in is async and can only resume once the main
    /// actor is free — at launch that is after the daemon handshake and the
    /// terminal restores, i.e. long enough to see and act on the wrong groups.
    /// The directory is a handful of small JSON files (all the expensive
    /// transcript work stays on the async pass), so reading it here costs a few
    /// ms and makes the first render already correct.
    private func primeAIStatusIfNeeded() {
        guard !hasAIStatusPicture else { return }
        // An unreadable directory is transient: claim no picture and let the
        // async loader (or the next rescan) establish it.
        guard let scan = AIStatusFiles.scan(directory: Paths.statusDir,
                                            keyToSlug: taskKeyToSlug(),
                                            now: Date(),
                                            signalWindow: Self.signalWindow) else { return }
        aiStatus = scan.records.mapValues(AIStatusEntry.init)
        hookSessionsByTask = scan.sessionsByTask
        hasAIStatusPicture = true
    }

    private func scheduleAIStatusReload(after delay: TimeInterval = 0,
                                        includeTaskSources: Bool) {
        statusReloadGeneration &+= 1
        let generation = statusReloadGeneration
        statusReloadTask?.cancel()
        let keyToSlug = taskKeyToSlug()
        let loader = statusLoader
        let statusDirectory = Paths.statusDir
        let statusIDs = Set(aiStatus.keys)
        let transcriptRequests = tasks.flatMap { task in
            taskAISessions(task.id, statusIDs: statusIDs).compactMap {
                transcriptActivityRequest(for: $0)
            }
        }
        let sourceRequests: [TaskAISourceRequest]?
        if includeTaskSources {
            let machineDirectory = Paths.machineStateDir
            sourceRequests = tasks.map { task in
                TaskAISourceRequest(
                    slug: task.id,
                    noteURL: store.noteURL(task.id),
                    machineURL: machineDirectory.appendingPathComponent(task.id + ".json")
                )
            }
        } else {
            sourceRequests = nil
        }
        statusReloadTask = Task { [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let snapshot = await loader.load(
                from: statusDirectory, keyToSlug: keyToSlug,
                taskSourceRequests: sourceRequests,
                transcriptRequests: transcriptRequests,
                now: Date(), signalWindow: Self.signalWindow
            )
            guard let self, !Task.isCancelled,
                  generation == statusReloadGeneration else { return }
            guard let snapshot else {
                // Preserve the last known status on transient I/O failure, but
                // still advance purely time-based grouping thresholds.
                refreshDerived()
                return
            }
            applyAIStatus(snapshot)
        }
    }

    private func applyAIStatus(_ snapshot: AIStatusSnapshot) {
        // The first loaded snapshot establishes a baseline. It may validate a
        // persisted reminder, but must not replay a completion pulse merely
        // because the app was relaunched after that completion.
        let allowPriorityAlertTriggers = hasLoadedAIStatusSnapshot
        hasLoadedAIStatusSnapshot = true
        hasAIStatusPicture = true
        // A session that ends without a new turn (pane closed, daemon
        // restarted) re-stamps its status file; an acknowledgement made
        // against the earlier stamp must survive that, or every 已讀 task in
        // the app flips back to 等你 in one go. Compared against the PREVIOUS
        // snapshot, so it must run before aiStatus is replaced.
        let previousStatus = aiStatus.mapValues { (state: $0.state, ts: $0.ts) }
        let nextStatus = snapshot.statusBySession.mapValues { (state: $0.state, ts: $0.ts) }
        let carried = AIStatusAcknowledgementRules.carryingForward(
            ackedAI, previous: previousStatus, next: nextStatus
        )
        if carried != ackedAI { ackedAI = carried }
        // The strip's seen mark rides the same rule: a tab that showed a stop
        // must not light 新輸出 just because its session then ended.
        let carriedSeen = AIStatusAcknowledgementRules.carryingForward(
            tabSeenAI, previous: previousStatus, next: nextStatus
        )
        if carriedSeen != tabSeenAI { tabSeenAI = carriedSeen }
        if aiStatus != snapshot.statusBySession {
            aiStatus = snapshot.statusBySession
        }
        if hookSessionsByTask != snapshot.sessionsByTask {
            hookSessionsByTask = snapshot.sessionsByTask
        }
        if let loadedSources = snapshot.taskSources {
            // Merge instead of replacing: a transient read/decode failure for
            // one file intentionally omits that row, preserving its last good
            // source until a later validation succeeds.
            let currentSlugs = Set(tasks.map(\.id))
            var nextSources = diskTaskSources.filter { currentSlugs.contains($0.key) }
            for (slug, source) in loadedSources where currentSlugs.contains(slug) {
                nextSources[slug] = source
            }
            if nextSources != diskTaskSources { diskTaskSources = nextSources }
        }
        // Bound the persisted dictionary by the same signal window used for
        // grouping. Do not prune by hook-file presence: legacy sessions use a
        // transcript-event fallback, and their acknowledgement must survive
        // periodic hook snapshots that naturally contain no row for them.
        let nextAcked = AIStatusAcknowledgementRules.prune(
            ackedAI, now: Date(), signalWindow: Self.signalWindow
        )
        if nextAcked != ackedAI { ackedAI = nextAcked }
        let nextSeen = AIStatusAcknowledgementRules.prune(
            tabSeenAI, now: Date(), signalWindow: Self.signalWindow
        )
        if nextSeen != tabSeenAI { tabSeenAI = nextSeen }
        refreshDerived(allowPriorityAlertTriggers: allowPriorityAlertTriggers)
    }

    func openInObsidian(_ slug: String) {
        let path = store.noteURL(slug).path
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "obsidian://open?path=\(encoded)") else { return }
        NSWorkspace.shared.open(url)
    }

    func revealNote(_ slug: String) {
        NSWorkspace.shared.activateFileViewerSelecting([store.noteURL(slug)])
    }

    /// Attach a live pane inside a fresh iTerm2 window via `taskdeckctl attach`.
    /// The pane stays daemon-owned; both views mirror the same PTY.
    func openPaneInITerm2(_ info: PaneInfo) {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let ctl = exe.deletingLastPathComponent().appendingPathComponent("taskdeckctl").path
        let script = """
        tell application "iTerm2"
            activate
            create window with default profile command "'\(ctl)' attach \(info.id)"
        end tell
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    func flushEverything() {
        for s in sessions.values { s.flushAll() }
    }

    // MARK: - 分頁紀錄 (PaneLog)

    /// Open tasks: their own sync, which skips unless a tab's entry changed.
    func refreshOpenPaneLogs() {
        for session in sessions.values { session.syncPaneLog() }
    }

    /// Once at launch, every task: the files are read off the main thread
    /// (machine state, the tabs' session reports, the note) and only tasks
    /// with a pane note or a section are worked out. A note that needs a change
    /// is then read again and written on the main thread, where every other
    /// write to it happens — through its TaskSession when one opened
    /// meanwhile. Unreadable machine state leaves that note alone. Then the
    /// retired 分頁備註/ copies go.
    private func refreshPaneLogsAtLaunch() {
        let slugs = tasks.map(\.id)
        let dir = store.dir
        let machine = paneLogMachine
        let teams = config.teams
        let reports = Paths.paneSessionsDir
        paneLogQueue.async { [weak self] in
            var changes: [(slug: String, entries: [PaneLog.Entry])] = []
            for slug in slugs {
                guard let state = PaneLog.machineState(slug: slug),
                      let text = try? String(contentsOf: dir.appendingPathComponent(slug + ".md"),
                                             encoding: .utf8),
                      !text.isEmpty,
                      state.panes.contains(where: PaneNoteRules.hasNote) || text.contains(PaneLog.heading)
                else { continue }
                let entries = PaneLog.entries(state) { spec in
                    PaneLog.conversation(spec, report: PaneSessionFiles.read(directory: reports, paneID: spec.id),
                                         teams: teams)
                }
                if PaneLog.apply(text, machine: machine, live: entries) != text { changes.append((slug, entries)) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                for change in changes {
                    if let session = self.sessions[change.slug] {
                        session.syncPaneLog(force: true)
                        continue
                    }
                    // No TaskSession: nothing else in the app writes this note
                    // or changes its tabs; read it fresh (an AI session or
                    // Obsidian may have written it since) and apply.
                    let fresh = self.store.read(change.slug)
                    guard !fresh.isEmpty else { continue }
                    let next = PaneLog.apply(fresh, machine: machine, live: change.entries)
                    if next != fresh { self.store.write(change.slug, next) }
                }
                self.retireLegacyPaneNoteCopies()
            }
        }
    }

    /// The read-only copies the section replaces (`PaneLog.LegacyCopy`): one
    /// goes to the Trash only when JamesDesk wrote it and everything it says
    /// is in its task note's section on disk; then the folder, if empty.
    private func retireLegacyPaneNoteCopies() {
        let fm = FileManager.default
        let folder = PaneLog.LegacyCopy.folder(tasksDir: store.dir)
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names.sorted() {
            guard let slug = PaneLog.LegacyCopy.slug(fileName: name) else { continue }
            let url = folder.appendingPathComponent(name)
            guard let copy = try? String(contentsOf: url, encoding: .utf8),
                  PaneLog.LegacyCopy.isCopy(copy) else { continue }
            guard PaneLog.LegacyCopy.covered(copy: copy, by: store.read(slug)) else {
                NSLog("TaskDeck: kept \(PaneLog.LegacyCopy.folderName)/\(name) — not all of it is in the task note yet")
                continue
            }
            do {
                try fm.trashItem(at: url, resultingItemURL: nil)
                NSLog("TaskDeck: \(PaneLog.LegacyCopy.folderName)/\(name) moved to the Trash — its notes are in the task note's 分頁紀錄")
            } catch {
                NSLog("TaskDeck: could not move \(PaneLog.LegacyCopy.folderName)/\(name) to the Trash: \(error)")
            }
        }
        if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
            try? fm.removeItem(at: folder)
        }
    }

    private func watchTasksDir() {
        dirFD = open(store.dir.path, O_EVTONLY)
        guard dirFD >= 0 else { return }
        setCloseOnExec(dirFD)
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: dirFD, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in self?.scheduleRescan() }
        src.activate()
        dirWatcher = src
    }

    private func scheduleRescan() {
        rescanTimer?.invalidate()
        rescanTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.rescanTimer = nil
                self?.rescan()
            }
        }
    }

    // MARK: - Quota

    /// `force` = a manual refresh: bypass the quota tool's cache so the button
    /// actually re-fetches. Auto refreshes (timer / launch) keep the
    /// configured `--max-age` so they share the cache and don't hit the API
    /// rate limit. Appending `--max-age 0` wins over any configured value.
    struct QuotaBucket: Equatable {
        let percent: Int
        let resetsAt: Date?
    }

    struct QuotaAccount: Identifiable, Equatable {
        let alias: String
        let buckets: [String: QuotaBucket]
        let error: String?
        /// The tool could not reach this account on the last pass and served
        /// its last good numbers instead (`stale_at` / `note`): the row still
        /// shows them, marked, so a dead token does not pass as live data.
        var staleSince: Date? = nil
        var note: String? = nil
        var id: String { alias }
    }

    private static let quotaISO: [ISO8601DateFormatter] = {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return [fractional, plain]
    }()

    /// claude-quota `--json`: `{"fetched_at", "accounts": [{"alias", "buckets":
    /// {name: {"percent", "resets_at"}}, "error"?}]}`. nil = not that shape.
    static func parseQuotaJSON(_ text: String) -> [QuotaAccount]? {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["accounts"] as? [[String: Any]] else { return nil }
        return rows.compactMap { row in
            guard let alias = row["alias"] as? String else { return nil }
            var buckets: [String: QuotaBucket] = [:]
            for (name, raw) in (row["buckets"] as? [String: Any]) ?? [:] {
                guard let bucket = raw as? [String: Any] else { continue }
                let percent = (bucket["percent"] as? NSNumber)?.intValue
                    ?? Int((bucket["percent"] as? String) ?? "") ?? 0
                let reset = (bucket["resets_at"] as? String).flatMap { stamp in
                    quotaISO.lazy.compactMap { $0.date(from: stamp) }.first
                }
                buckets[name] = QuotaBucket(percent: percent, resetsAt: reset)
            }
            let stale = (row["stale_at"] as? String).flatMap { stamp in
                quotaISO.lazy.compactMap { $0.date(from: stamp) }.first
            }
            return QuotaAccount(alias: alias, buckets: buckets, error: row["error"] as? String,
                                staleSince: stale, note: row["note"] as? String)
        }
    }

    func refreshQuota(force: Bool = false) {
        guard var cmd = config.quotaCommand, !cmd.isEmpty, !quotaBusy else { return }
        if force { cmd += " --max-age 0" }
        // Ask for the structured form; the footer renders its own grid from
        // it and keeps the raw text only as a fallback for other commands.
        if !cmd.contains("--json") { cmd += " --json" }
        quotaBusy = true
        Task.detached(priority: .utility) {
            // Unique per invocation: a fixed /tmp path collided across
            // instances and could serve another run's stale error text.
            let errPath = FileManager.default.temporaryDirectory
                .appendingPathComponent("taskdeck-quota-\(UUID().uuidString).err").path
            defer { try? FileManager.default.removeItem(atPath: errPath) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            // GUI apps get launchd's minimal PATH (no ~/.local/bin, no
            // /opt/homebrew/bin — where user CLIs like claude-quota live);
            // `-l` alone doesn't help when PATH is set up in .zshrc.
            p.arguments = ["-lc",
                           "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:$PATH\"; "
                               + cmd + " 2>\(errPath)"]
            let pipe = Pipe()
            p.standardOutput = pipe
            var out = ""
            var status: Int32 = -1
            do {
                try p.run()
                // Watchdog: a hung quota CLI must not pin quotaBusy=true forever
                // (which would block every later refresh until the GUI restarts).
                let watchdog = Task {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    if p.isRunning { p.terminate() }
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                watchdog.cancel()
                status = p.terminationStatus
                out = String(data: data, encoding: .utf8) ?? ""
            } catch {
                out = ""
            }
            let text = out.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalStatus = status
            await MainActor.run { [weak self] in
                guard let self else { return }
                if text.isEmpty {
                    // Keep the last good table; only explain when we never had one.
                    self.quotaStale = true
                    if self.quotaText.isEmpty {
                        let err = (try? String(contentsOfFile: errPath, encoding: .utf8))?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .suffix(300)
                        self.quotaText = "額度讀取失敗（exit \(finalStatus)）"
                            + (err.map { "\n\(String($0))" } ?? "")
                    }
                } else {
                    self.quotaText = text
                    self.quotaStale = false
                    if let accounts = Self.parseQuotaJSON(text) { self.quotaAccounts = accounts }
                }
                self.quotaUpdatedAt = Date()
                self.quotaBusy = false
            }
        }
    }
}

/// Per-task UI state: the in-memory note document, pane specs and layout.
/// Shared by every window showing the same task.
@MainActor
final class TaskSession: ObservableObject {
    private(set) var slug: String
    unowned let app: AppModel

    @Published var noteText: String {
        didSet { if !suppressSave { scheduleNoteSave() } }
    }
    /// True while applying an external (on-disk) note change, so the reload
    /// doesn't schedule a save-back.
    private var suppressSave = false

    @Published var machine: TaskMachineState {
        didSet {
            scheduleMachineSave()
            tabsMenu.sync(machine)
            // A label, a pane, the layout or the pin can move the task's
            // account chips; a note or the tab on show cannot.
            if TaskAccountRules.inputs(oldValue) != TaskAccountRules.inputs(machine) {
                app.scheduleTaskAccountsRefresh()
            }
        }
    }

    /// What the 終端 menu needs of this task (tab mode, tab count), kept apart
    /// so the menu bar rebuilds only when those change.
    let tabsMenu = TerminalTabsMenuState()

    /// Each pane's note as the one line its tab (or split-mode header) shows,
    /// `PaneNoteRules.line`: spec id → line, absent = no note. Refreshed when
    /// the machine state saves — 0.5 s after the last keystroke, the save's
    /// own beat — so the strip follows an edit as the save does, publishes
    /// only when a line changed, and never flattens a note while rendering.
    @Published private(set) var paneNoteLines: [String: String] = [:]

    private func refreshPaneNoteLines() {
        var next: [String: String] = [:]
        for spec in machine.panes {
            if let line = PaneNoteRules.line(spec.note) { next[spec.id] = line }
        }
        if next != paneNoteLines { paneNoteLines = next }
    }

    /// What each pane's note said at its last commit (`PaneNoteCommits`).
    private var noteCommits = PaneNoteCommits(panes: [])

    /// Stamp what changed in the pane notes since their last commit (the
    /// status line's smart stamp, line by line: `PaneNoteRules.stamped`). Runs
    /// when the note editor lets go of the keyboard, the notes column turns to
    /// another pane, a window stops being key, and on quit — never while
    /// typing, so the caret never moves under the user's fingers.
    func commitPaneNotes(now: Date = Date()) {
        guard !deleted else { return }
        for index in machine.panes.indices {
            let spec = machine.panes[index]
            guard let stamped = noteCommits.commit(spec.id, note: spec.note, now: now) else { continue }
            machine.panes[index].note = PaneNoteRules.stored(stamped)
        }
    }

    @Published var focusedSpecID: String?

    /// Which zone owns the "active" border: a terminal pane or the notes
    /// column（側邊欄永遠不高亮、也不改變此狀態）。
    enum FocusZone { case terminal, notes }
    @Published var focusZone: FocusZone = .terminal

    /// Every click on a pane or the notes lands here. @Published publishes
    /// even an unchanged value, which re-rendered the whole task detail in
    /// the middle of the click (and of a drag-selection), so assign only
    /// what actually changes.
    func focus(_ zone: FocusZone, spec: String? = nil) {
        if let spec, focusedSpecID != spec { focusedSpecID = spec }
        if focusZone != zone { focusZone = zone }
    }

    private var noteTimer: Timer?
    private var machineTimer: Timer?
    /// The note content we last synced with disk (loaded, saved, or reloaded).
    /// Lets flushNote detect a concurrent external edit: disk ≠ base = someone
    /// (Obsidian, vault sync) wrote since we last looked.
    private var baseText: String
    /// Tombstone: the task was deleted while this session object may still be
    /// referenced (popout window, timers). All saves become no-ops so a stray
    /// flush can't resurrect the trashed note.
    private(set) var deleted = false
    /// The initial disk read failed on an EXISTING file (permissions, vault
    /// lock, encoding). Saving would overwrite the real note with emptiness —
    /// suppress all note saves until a later reload succeeds.
    private var noteLoadFailed = false

    // 分頁紀錄 (PaneLog): the section of the note that lists this Mac's tabs
    // (進行中) and keeps a record of each one closed (已關閉).

    /// Closed-tab records not yet on disk: kept until a write lands, so a
    /// failed save or an unreadable note never loses one.
    private var pendingClosed: [String] = []
    /// The entries the section was last brought in step with; a sync with the
    /// same entries does nothing (a tab switch or a divider drag writes no note).
    private var lastPaneLogEntries: [PaneLog.Entry]?
    private var paneLogTimer: Timer?
    /// The machine state file was there but unreadable when the task opened:
    /// the stand-in empty state must never empty 進行中 (closed records still
    /// go in).
    private var paneLogBlocked = false

    // 重新打開關掉的分頁 (ClosedTabs): this Mac's archive of the task's closed
    // tabs, keyed by the task's permanent id, and what 已關閉 / ⇧⌘T list.

    private var closedArchive = ClosedTabs.Archive()
    private var closedArchiveKey: String?
    /// The archive file was there but would not read: it is set aside before
    /// the first save, never overwritten.
    private var closedArchiveUnreadable = false
    /// The closed tabs that can be reopened, newest first (`ClosedTabs.items`):
    /// archive entries not reopened yet, plus this Mac's 已關閉 records in the
    /// note that no entry covers.
    @Published private(set) var closedTabs: [ClosedTabs.Item] = []

    /// What a reopened tab says in its header — its conversation resumed, or
    /// not and why — by spec id. A success goes by itself; a miss stays until
    /// clicked away.
    struct ReopenNotice: Equatable {
        let notice: ClosedTabs.Notice
        let serial: UInt64
    }
    @Published private(set) var reopenNotices: [String: ReopenNotice] = [:]
    private var reopenNoticeSerial: UInt64 = 0

    init(slug: String, app: AppModel) {
        self.slug = slug
        self.app = app
        paneLogBlocked = FileManager.default.fileExists(
            atPath: Paths.machineStateDir.appendingPathComponent(slug + ".json").path)
            && PaneLog.machineState(slug: slug) == nil
        let loaded = app.store.read(slug)
        if loaded.isEmpty,
           FileManager.default.fileExists(atPath: app.store.noteURL(slug).path) {
            // Existing note but empty read = failed read until proven otherwise.
            noteLoadFailed = true
            NSLog("TaskDeck: note read failed for \(slug); saves suppressed until a reload succeeds")
        }
        noteText = loaded
        baseText = loaded
        machine = app.store.machineState(slug)
        noteCommits = PaneNoteCommits(panes: machine.panes)
        tabsMenu.session = self
        tabsMenu.sync(machine)
        refreshPaneNoteLines()
        // The archive is found by the permanent id the note already has; one
        // is stamped only when a tab closes (`permanentID`).
        if let key = TaskStore.frontmatter(loaded)["id"], !key.isEmpty {
            loadClosedArchive(key)
        }
        refreshClosedTabs()
        autoStartPanes()
    }

    func markDeleted() { deleted = true }

    func renamed(to newSlug: String) {
        slug = newSlug
        if let r = noteText.range(of: "(?m)^# .*$", options: .regularExpression) {
            noteText = noteText.replacingCharacters(in: r, with: "# \(newSlug)")
        }
    }

    func setNoteStatus(_ status: String) {
        noteText = TaskStore.setFrontmatterValue(noteText, key: "status", value: status)
        flushNote()
    }

    // MARK: - Persistence

    private func scheduleNoteSave() {
        noteTimer?.invalidate()
        noteTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.flushNote() }
        }
    }

    func flushNote() {
        noteTimer?.invalidate()
        noteTimer = nil
        guard !deleted, !noteLoadFailed else { return } // tombstone / failed load
        let disk = app.store.read(slug)
        // Never let a stale in-memory copy destroy session ids that something
        // else added on disk (vault sync / second instance / crash races) —
        // James lost a claude-eng id to exactly this class of race. Three-way
        // against baseText, so the user's own edits/deletions in the app are
        // respected instead of resurrected. The 分頁紀錄 section is merged the
        // same way (PaneLog.flush): a section that moved on disk — another
        // Mac's blocks, a record edited in Obsidian — is taken from disk with
        // only this Mac's 進行中 put back, and records not yet written go in.
        let flush = PaneLog.flush(memory: noteText, disk: disk, base: baseText,
                                  machine: app.paneLogMachine, pending: pendingClosed,
                                  live: { [weak self] in
                                      guard let self, !self.paneLogBlocked else { return nil }
                                      return self.paneLogEntries()
                                  })
        let merged = flush.text
        if merged != noteText { noteText = merged }
        // Concurrent-edit guard: the text outside the section moved on disk
        // since our last sync AND we hold local edits. The merges above rescue
        // session ids and the section, but the external BODY edit would be
        // silently overwritten — keep a recovery copy in the vault (visible in
        // Obsidian, not scanned as a task).
        if flush.conflictCopy {
            app.store.writeConflictCopy(slug, disk)
        }
        if disk != merged {
            if app.store.write(slug, merged) { pendingClosed.removeAll() }
        } else {
            pendingClosed.removeAll()
        }
        baseText = merged
        // A record edited, added or deleted elsewhere changes what 已關閉 lists.
        refreshClosedTabs()
    }

    /// User-typed one-line status (frontmatter `latest`), shown under the
    /// sidebar title. Free text; empty clears it.
    var latestStatus: String { TaskStore.frontmatter(noteText)["latest"] ?? "" }

    /// Full status history (newest first) from the note's `## 狀態` log.
    var statusHistory: [String] { TaskStore.statusHistory(noteText) }

    /// Record a status update. Smart timestamp: if the text already starts
    /// with a manual stamp (e.g. "2607221046 …") it's kept as-is; otherwise
    /// `statusStamp()` is prepended. Updates the sidebar `latest` and prepends
    /// a history line to `## 狀態`. Empty clears `latest` (history untouched).
    /// Re-committing the same text (blur/re-open) is a no-op, so no dup logs.
    func setLatestStatus(_ s: String) {
        let raw = s.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        let cur = TaskStore.frontmatter(noteText)["latest"] ?? ""
        if raw.isEmpty {
            guard !cur.isEmpty else { return }
            noteText = TaskStore.removeFrontmatterKey(noteText, key: "latest")
            flushNote(); app.rescan()
            return
        }
        // No-op only when the WHOLE entry (stamp included) is unchanged, so a
        // blur/re-open re-commit doesn't re-log — but editing just the stamp
        // (39→46) still goes through, which comparing stamp-stripped text wrongly blocked.
        guard raw != cur else { return }
        let entry = TaskStore.statusHasStamp(raw) ? raw : TaskStore.statusStamp() + " " + raw
        guard entry != cur else { return }
        noteText = TaskStore.setFrontmatterValue(noteText, key: "latest", value: entry)
        // Same message, only the stamp/wording changed → edit that log line in
        // place (no duplicate). A genuinely new message prepends a fresh line.
        if !cur.isEmpty, TaskStore.statusText(entry) == TaskStore.statusText(cur),
           let edited = TaskStore.replaceStatusLogEntry(noteText, old: cur, new: entry) {
            noteText = edited
        } else {
            noteText = TaskStore.prependStatusLog(noteText, entry: entry)
        }
        flushNote()
        app.rescan() // refresh the sidebar row immediately
    }

    /// Pick up edits made to the note OUTSIDE the app (Obsidian, vault sync):
    /// manually-added session ids, resource links, notes. Skipped when an
    /// in-app edit is pending so we never clobber unsaved typing; the reload
    /// itself doesn't schedule a save-back. Re-deriving noteText refreshes
    /// grouping / the 續上 list, since taskAISessions reads it.
    func reloadFromDiskIfChanged() {
        guard !deleted else { return }
        guard noteTimer == nil else { return } // pending in-app edit wins
        let disk = app.store.read(slug)
        guard !disk.isEmpty else { return }
        noteLoadFailed = false // a successful read lifts the failed-load latch
        guard disk != noteText else { baseText = disk; return }
        suppressSave = true
        noteText = disk
        suppressSave = false
        baseText = disk
        // A closed-tab record whose write failed is not in the file read
        // back: put it in again and save (rare; normally pending is empty).
        let records = pendingClosed.filter { !PaneLog.containsClosed(noteText, record: $0) }
        if !records.isEmpty {
            noteText = records.reduce(noteText) {
                PaneLog.addClosed($0, machine: app.paneLogMachine, record: $1)
            }
        }
        refreshClosedTabs()
    }

    private func scheduleMachineSave() {
        machineTimer?.invalidate()
        machineTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.flushMachine() }
        }
    }

    func flushMachine() {
        machineTimer?.invalidate()
        machineTimer = nil
        guard !deleted else { return }
        app.store.saveMachineState(slug, machine)
        refreshPaneNoteLines()
        schedulePaneLogSync()
    }

    func flushAll() {
        commitPaneNotes() // quit / rename / delete: stamp what is uncommitted first
        flushMachine()
        syncPaneLog()
        flushNote()
    }

    // MARK: - 分頁紀錄 (PaneLog)

    /// The tabs as the section lists them: names, labels, notes, and the
    /// conversation each AI tab ran (its hook report, else its launch id).
    func paneLogEntries() -> [PaneLog.Entry] {
        let teams = app.config.teams
        let reports = Paths.paneSessionsDir
        return PaneLog.entries(machine) { spec in
            PaneLog.conversation(spec, report: PaneSessionFiles.read(directory: reports, paneID: spec.id),
                                 teams: teams)
        }
    }

    /// After a machine-state save (itself 0.5 s after the last keystroke): a
    /// burst of note typing writes the task note once, as the retired vault
    /// copy did.
    private func schedulePaneLogSync() {
        paneLogTimer?.invalidate()
        paneLogTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.syncPaneLog() }
        }
    }

    /// Bring the note's 分頁紀錄 in step: closed records not yet written go in,
    /// this Mac's 進行中 follows the tabs. Nothing happens while the entries are
    /// what was last synced (unless `force`) and no record waits. Edits made
    /// elsewhere are read first — Obsidian, an AI session, the vault — unless
    /// the app holds unsaved typing of its own, so a section write never
    /// overwrites the rest of the note with a stale copy; then it saves at once.
    func syncPaneLog(force: Bool = false) {
        paneLogTimer?.invalidate()
        paneLogTimer = nil
        guard !deleted else { return }
        let entries = paneLogBlocked ? nil : paneLogEntries()
        guard force || !pendingClosed.isEmpty || entries != lastPaneLogEntries else { return }
        guard !noteLoadFailed else { return } // records wait for a note that reads
        reloadFromDiskIfChanged()
        var next = noteText
        for record in pendingClosed where !PaneLog.containsClosed(next, record: record) {
            next = PaneLog.addClosed(next, machine: app.paneLogMachine, record: record)
        }
        if let entries { next = PaneLog.apply(next, machine: app.paneLogMachine, live: entries) }
        lastPaneLogEntries = entries
        if next != noteText {
            suppressSave = true
            noteText = next
            suppressSave = false
        }
        if next != baseText || !pendingClosed.isEmpty { flushNote() }
    }

    /// What the task note editor shows: the note without its 分頁紀錄 section,
    /// which typing there can then neither change nor revert.
    var editorText: String {
        if let cached = editorViewCache, cached.note == noteText { return cached.view }
        let view = PaneLog.editorView(noteText)
        editorViewCache = (noteText, view)
        return view
    }
    private var editorViewCache: (note: String, view: String)?

    /// The section to read in the notes column's 分頁紀錄 popover; nil = the
    /// note has none.
    var paneLogSection: String? { PaneLog.readable(noteText) }

    /// An edit in the task note editor: the section goes back where it was.
    func setEditorText(_ view: String) {
        let next = PaneLog.spliceEditorEdit(noteText, newView: view)
        if next != noteText { noteText = next }
    }

    // MARK: - Panes

    func spec(_ id: String) -> PaneSpec? {
        machine.panes.first { $0.id == id }
    }

    /// Small terminals living in the notes column (out of the grid layout).
    var sidePaneIDs: [String] {
        machine.panes.filter { $0.location == "side" }.map(\.id)
    }

    func addShellPane(side: Bool = false) {
        add(PaneSpec(title: "shell", kind: "shell"), side: side)
    }

    func addAIPane(team: TeamDef, side: Bool = false) {
        var spec = PaneSpec(title: team.id, kind: "ai", team: team.id, extraArgs: team.args)
        if team.kind == "claude" {
            let sid = UUID().uuidString.lowercased()
            spec.sessionID = sid
            // A fresh id is never listed, so this only ever appends its one
            // line (`.added`), never a switch back.
            noteText = TaskStore.recordSession(noteText, team: team.id, sid: sid).text
        }
        // The task's account chips follow the pane by themselves once its AI
        // CLI is up (TaskAccountRules); nothing to seed.
        add(spec, side: side)
    }

    /// A test task's pane from the dev driver (`DevDriver`), added as 新終端
    /// adds one.
    func addDriverPane(_ spec: PaneSpec) {
        add(spec, side: spec.location == "side")
    }

    func addCommandPane(title: String, command: String, side: Bool = false) {
        add(PaneSpec(title: title.isEmpty ? command : title, kind: "command", command: command),
            side: side)
    }

    /// Session ids written anywhere in the note that map to a real on-disk
    /// conversation but aren't already an open pane — i.e. sessions the app
    /// didn't create (started by hand in a shell, pasted from `/status`,
    /// left over after a reboot). Each carries the account resolved from its
    /// file location, so resuming uses the right claude. Lets the user get
    /// back into a task's conversation the app was never told about.
    func resumableSessions() -> [(sid: String, team: String)] {
        // Open = launched with it, or running it now by its tab's own report:
        // the 分頁紀錄 writes the conversation of a tab that started claude by
        // hand into the note, and that one is not to be resumed twice.
        let reports = Paths.paneSessionsDir
        let openSids = Set(machine.panes.compactMap { $0.sessionID?.lowercased() })
            .union(machine.panes.compactMap { PaneSessionFiles.read(directory: reports, paneID: $0.id)?.sid })
        // A closed tab's conversation is reopened WITH its tab — name, note,
        // directory — from 已關閉 (`reopen`); 續上 keeps to the conversations no
        // tab holds, open or closed. Once its tab is reopened without it (not
        // found under its account, …) it is 續上's again.
        let closedSids = Set(closedTabs.compactMap { $0.conversation?.sid.lowercased() })
        let ids = SessionDiscovery.resumableReferences(
            in: noteText, openSessionIDs: openSids.union(closedSids)
        )
        let teams = app.cachedTeamsFromSessionFiles(ids)
        return ids.compactMap { sid in teams[sid].map { (sid, $0) } }
    }

    /// Open a pane that resumes an existing session under its real account
    /// (`<team> -r <sid>` succeeds because the conversation exists).
    func resumeSession(sid: String, team: String) {
        let args = app.config.teams.first(where: { $0.id == team })?.args
        add(PaneSpec(title: team, kind: "ai", team: team, sessionID: sid, extraArgs: args))
    }

    /// Point an AI pane's spec at the account/session it's ACTUALLY running,
    /// when it drifted from what the app pre-generated (user ran a different
    /// claude by hand, resumed another session, etc.). Fixes attribution so
    /// the task's group / the pane's account badge reflect reality — without
    /// restarting the live pane. Also records the id in the note manifest so
    /// it survives reboots. `sid` nil = just correct the pane's account (the
    /// badge and what a restart launches).
    func rebindPane(specID: String, team: String, sid: String?) {
        guard let i = machine.panes.firstIndex(where: { $0.id == specID }) else { return }
        machine.panes[i].team = team
        machine.panes[i].extraArgs = app.config.teams.first(where: { $0.id == team })?.args
        if let sid, !sid.isEmpty {
            machine.panes[i].sessionID = sid
            // Only an id the block doesn't mention at all, in any case (the
            // way recordSession matches): this automatic path keeps one line
            // per session, and recordSession would take an id listed above
            // the last line for a switch back and add a second one.
            let key = sid.lowercased()
            if !TaskStore.manifestLines(noteText).contains(where: { $0.lowercased().contains(key) }) {
                noteText = TaskStore.recordSession(noteText, team: team, sid: sid).text
            }
        }
    }

    // MARK: - 記到 AI Session 紀錄 (pane menu)

    /// The session the pane's hook last reported (see `PaneSessionFiles`),
    /// with its account. nil = this terminal never reported one — spawned
    /// before panes were tagged, or no Claude has run in it yet — and the
    /// caller must let the user pick rather than guess.
    func reportedSession(forPane specID: String) -> (team: String, sid: String)? {
        guard let rec = PaneSessionFiles.read(directory: Paths.paneSessionsDir, paneID: specID) else {
            return nil
        }
        let team = AccountRules.team(configDir: rec.configDir, teams: app.config.teams)
            ?? app.cachedTeamsFromSessionFiles([rec.sid])[rec.sid.lowercased()]
            ?? spec(specID)?.team
        guard let team else { return nil }
        return (team, rec.sid)
    }

    /// Pick-list for a pane whose session isn't known: the id the app
    /// launched it with (if any) first, then recent sessions in its folder.
    func sessionCandidates(forPane specID: String) -> [(team: String, sid: String, at: Date?)] {
        var out: [(team: String, sid: String, at: Date?)] = []
        var seen = Set<String>()
        if let s = spec(specID), let sid = s.sessionID?.lowercased(), let team = s.team,
           s.kind == "ai" {
            out.append((app.cachedTeamsFromSessionFiles([sid])[sid] ?? team, sid, nil))
            seen.insert(sid)
        }
        let cwd = Paths.expand(spec(specID)?.cwd ?? app.config.defaultCwd)
        for r in app.recentSessions(cwd: cwd) where seen.insert(r.sid.lowercased()).inserted {
            out.append((r.team, r.sid.lowercased(), r.at))
        }
        return out
    }

    /// Write a session into the note's AI Session list and save right away.
    @discardableResult
    func recordSession(team: String, sid: String, remark: String) -> TaskStore.SessionRecordResult {
        let (text, result) = TaskStore.recordSession(noteText, team: team, sid: sid, remark: remark)
        if text != noteText {
            noteText = text
            flushNote()
        }
        return result
    }

    /// Which way "加一個終端" splits: set by TaskDetailView from the stage
    /// size (向下 on a laptop, 向右 once the stage is ≥ 1200 pt wide).
    var preferredSplitAxis = "v"

    /// Where a new grid pane goes: next to the pane last focused (a new
    /// terminal), or back where a reopened tab was — after the tab that was on
    /// its left, or first.
    private enum Placement {
        case focused
        case after(String)
        case first
    }

    private func add(_ spec: PaneSpec, side: Bool = false, placement: Placement = .focused) {
        var spec = spec
        if side { spec.location = "side" }
        machine.panes.append(spec)
        if !side {
            // Side panes never enter the grid's split tree.
            if let layout = machine.layout {
                let first = TerminalTabRules.order(layout).first
                if case .after(let left) = placement, LayoutOps.contains(layout, left) {
                    machine.layout = LayoutOps.insertSplit(layout, target: left, axis: preferredSplitAxis,
                                                           newPane: spec.id)
                } else if case .first = placement, let first {
                    machine.layout = LayoutOps.insertSplitBefore(layout, target: first,
                                                                 axis: preferredSplitAxis, newPane: spec.id)
                } else if let f = focusedSpecID, LayoutOps.contains(layout, f) {
                    machine.layout = LayoutOps.insertSplit(layout, target: f, axis: preferredSplitAxis, newPane: spec.id)
                } else {
                    machine.layout = .split(axis: preferredSplitAxis, ratio: 0.5, a: layout, b: .pane(spec.id))
                }
            } else {
                machine.layout = .pane(spec.id)
            }
            // Tab mode: the new terminal joins the layout as always and is
            // the tab on show.
            if isTabMode { showNewTab(spec.id) }
        }
        focusedSpecID = spec.id
        // Persist BEFORE spawning: the note manifest (AI session id) and the
        // machine spec used to sit in 0.8s/0.5s save debounces while the pane
        // started immediately — a GUI crash in that window left a live
        // conversation no note or spec knew about.
        flushAll()
        startPane(spec)
    }

    func splitPane(_ target: String, axis: String) {
        let spec = PaneSpec(title: "shell", kind: "shell")
        machine.panes.append(spec)
        if let layout = machine.layout {
            machine.layout = LayoutOps.insertSplit(layout, target: target, axis: axis, newPane: spec.id)
        } else {
            machine.layout = .pane(spec.id)
        }
        if isTabMode { showNewTab(spec.id) }
        focusedSpecID = spec.id
        startPane(spec)
    }

    /// Spec IDs with an in-flight newPane request — a second click / a racing
    /// auto-start must coalesce instead of spawning a duplicate.
    private var pendingCreate: Set<String> = []

    func startPane(_ spec: PaneSpec) {
        guard app.daemonReady else { return } // wait for hello + reconciliation
        guard !pendingCreate.contains(spec.id) else { return }
        if app.paneRuntime[spec.id]?.running == true { return } // already live
        pendingCreate.insert(spec.id)
        var m = WireMessage(type: "newPane")
        m.taskID = slug
        m.specID = spec.id
        m.title = spec.title
        m.cwd = Paths.expand(spec.cwd ?? app.config.defaultCwd)
        m.shell = app.config.shell
        m.cols = 100
        m.rows = 28
        m.command = spec.startCommand
        // Rename-proof attribution: TASKDECK_TASK (slug) goes stale when the
        // task is renamed; the permanent frontmatter uuid doesn't. The status
        // hook records both; the GUI prefers the key when resolving.
        // TASKDECK_PANE lets the hook report which session runs in WHICH
        // pane (`PaneSessionFiles`) — the pane menu's 記到 AI Session 紀錄.
        m.env = ["TASKDECK_TASK_KEY": permanentID(), "TASKDECK_PANE": spec.id]
        app.client.request(m) { [weak self] resp in
            Task { @MainActor in
                guard let self else { return }
                self.pendingCreate.remove(spec.id)
                guard let info = resp?.panes?.first else { return }
                // Closed/deleted while the request was in flight → the fresh
                // pane has no home; remove it instead of leaving an invisible
                // live terminal in the daemon.
                guard self.machine.panes.contains(where: { $0.id == spec.id }) else {
                    var k = WireMessage(type: "remove")
                    k.paneID = info.id
                    self.app.client.fire(k)
                    return
                }
                self.app.paneRuntime[info.specID] = info
            }
        }
    }

    func restartPane(_ spec: PaneSpec) {
        if let info = app.paneRuntime[spec.id] {
            var k = WireMessage(type: "remove")
            k.paneID = info.id
            app.client.fire(k)
            app.paneRuntime.removeValue(forKey: spec.id)
        }
        startPane(spec)
    }

    func closePane(_ spec: PaneSpec) {
        // 分頁紀錄: what the tab was goes to 已關閉 — its name, label, last note
        // (stamped like any commit) and the conversation it ran, read before
        // its session report is removed below. A plain shell tab without a
        // note leaves no record. (The one path that takes a pane out of a
        // task: the pane ⋯ menu's 關閉, the exited bar's 關閉 and the tab's ×
        // all land here.)
        commitPaneNotes()
        let now = Date()
        var record: String?
        if let closing = self.spec(spec.id) {
            let conversation = PaneLog.conversation(
                closing, report: PaneSessionFiles.read(directory: Paths.paneSessionsDir, paneID: closing.id),
                teams: app.config.teams)
            record = PaneLog.entry(closing, conversation: conversation).map { PaneLog.closedRecord($0, at: now) }
            // 重新打開: the whole tab goes to this Mac's archive (ClosedTabs) —
            // what 已關閉 and ⇧⌘T bring back, and this Mac's copy of the record.
            let order = tabOrder
            let after = order.firstIndex(of: closing.id).flatMap { $0 > 0 ? order[$0 - 1] : nil }
            let key = permanentID()
            if key != closedArchiveKey { loadClosedArchive(key) }
            let next = ClosedTabs.recording(closedArchive, closing: closing, conversation: conversation,
                                            record: record, after: after, at: now)
            if next != closedArchive {
                closedArchive = next
                saveClosedArchive()
            }
        }
        dismissReopenNotice(spec.id)
        // Tab mode: closing the tab on show hands over to its neighbour —
        // worked out before the layout loses the pane.
        let closingShownTab = isTabMode && selectedTab == spec.id
        let neighbour = closingShownTab
            ? TerminalTabRules.neighbour(order: tabOrder, closing: spec.id) : nil
        if let info = app.paneRuntime[spec.id] {
            var k = WireMessage(type: "remove")
            k.paneID = info.id
            app.client.fire(k)
            app.paneRuntime.removeValue(forKey: spec.id)
        }
        machine.panes.removeAll { $0.id == spec.id }
        if let layout = machine.layout {
            machine.layout = LayoutOps.remove(layout, target: spec.id)
        }
        if focusedSpecID == spec.id { focusedSpecID = nil }
        if closingShownTab {
            machine.activeTab = neighbour
            if let neighbour {
                app.refreshPaneLive() // the neighbour is on show now: seen
                focus(.terminal, spec: neighbour)
                requestTerminalFocus(neighbour)
            }
        }
        // The pane's session report dies with it (spec ids are never reused).
        PaneSessionFiles.remove(directory: Paths.paneSessionsDir, paneID: spec.id)
        // Machine state and note saved together, now: the tab gone from one
        // and recorded in the other.
        flushMachine()
        if let record {
            pendingClosed.append(record)
            syncPaneLog(force: true)
        } else {
            syncPaneLog()
        }
        refreshClosedTabs()
    }

    // MARK: - 重新打開關掉的分頁 (ClosedTabs)

    private func loadClosedArchive(_ key: String) {
        closedArchiveKey = key
        if let archive = ClosedTabs.load(taskKey: key) {
            closedArchive = archive
            closedArchiveUnreadable = false
        } else {
            NSLog("TaskDeck: closed-tab archive for \(slug) unreadable — set aside at the next save")
            closedArchive = ClosedTabs.Archive()
            closedArchiveUnreadable = true
        }
    }

    private func saveClosedArchive() {
        guard let key = closedArchiveKey else { return }
        if closedArchiveUnreadable {
            ClosedTabs.setAside(taskKey: key)
            closedArchiveUnreadable = false
        }
        ClosedTabs.save(closedArchive, taskKey: key)
    }

    /// What 已關閉 lists and ⇧⌘T takes, from the archive and the note as they
    /// stand; publishes only a change.
    func refreshClosedTabs() {
        guard !deleted else { return }
        let next = ClosedTabs.items(archive: closedArchive, noteText: noteText,
                                    machineID: app.paneLogMachine.id, teams: app.config.teams)
        if next != closedTabs { closedTabs = next }
        tabsMenu.syncReopen(next.first?.title)
    }

    /// A row of the 已關閉 list: the tab it brings back, or the tab that holds
    /// its conversation already.
    struct ClosedTabRow: Identifiable {
        let item: ClosedTabs.Item
        let open: ClosedTabs.OpenTab?
        let outcome: ClosedTabs.Outcome
        var id: String { item.id }
    }

    /// The list as it would act now — a look at the transcripts on disk, so
    /// built when the list opens, not on every render.
    func closedTabRows() -> [ClosedTabRow] {
        refreshClosedTabs()
        let held = closedTabs.contains { $0.conversation != nil } ? app.openTabsBySession() : [:]
        return closedTabs.map { item in
            let open = item.conversation.flatMap { held[$0.sid.lowercased()] }
            let plan = ClosedTabs.plan(item, teams: app.config.teams, defaultCwd: app.config.defaultCwd,
                                       transcript: ClosedTabs.findTranscript)
            return ClosedTabRow(item: item, open: open, outcome: plan.outcome)
        }
    }

    /// Bring a closed tab back (已關閉's row, ⇧⌘T): a new tab with its name,
    /// label, note, directory and account where it was. Its conversation is
    /// resumed when it checks out (`ClosedTabs.plan`); otherwise the same
    /// account starts a new one, and the tab's header says why. A conversation
    /// another tab holds already is not opened twice: that tab is shown.
    func reopen(_ item: ClosedTabs.Item) {
        guard !deleted else { return }
        if let sid = item.conversation?.sid, let open = app.openTab(holding: sid) {
            reveal(open)
            return
        }
        let plan = ClosedTabs.plan(item, teams: app.config.teams, defaultCwd: app.config.defaultCwd,
                                   transcript: ClosedTabs.findTranscript)
        let spec = plan.spec
        if let fresh = plan.freshSession, let team = fresh.team {
            // A new claude conversation: its id is in the note before it starts,
            // as 新終端 → AI does.
            noteText = TaskStore.recordSession(noteText, team: team, sid: fresh.sid).text
        }
        // The note comes back as it was written; only what is typed from here
        // on gets a stamp.
        noteCommits.baseline(spec.id, note: spec.note)
        showReopenNotice(spec.id, ClosedTabs.notice(plan))
        let placement: Placement
        if let entry = item.entry, spec.location != "side" {
            placement = entry.after.map { .after($0) } ?? .first
        } else {
            placement = .focused
        }
        add(spec, side: spec.location == "side", placement: placement)
        let key = permanentID()
        if key != closedArchiveKey { loadClosedArchive(key) }
        closedArchive = ClosedTabs.markingReopened(closedArchive, item: item, as: spec.id, at: Date())
        saveClosedArchive()
        refreshClosedTabs()
    }

    /// ⇧⌘T: the tab closed last, as its 已關閉 row would.
    func reopenLastClosedTab() {
        refreshClosedTabs()
        guard let item = closedTabs.first else { return }
        reopen(item)
    }

    /// The tab that holds a conversation already: shown — its tab in tab mode
    /// — in this task, or in the main window for another task.
    func reveal(_ tab: ClosedTabs.OpenTab) {
        if tab.task == slug {
            showPane(tab.specID)
        } else {
            app.reveal(tab)
        }
    }

    private func showReopenNotice(_ specID: String, _ notice: ClosedTabs.Notice) {
        reopenNoticeSerial &+= 1
        let serial = reopenNoticeSerial
        reopenNotices[specID] = ReopenNotice(notice: notice, serial: serial)
        guard notice.resumed else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.reopenNotices[specID]?.serial == serial else { return }
            self.reopenNotices[specID] = nil
        }
    }

    func dismissReopenNotice(_ specID: String) {
        if reopenNotices[specID] != nil { reopenNotices[specID] = nil }
    }

    /// The archive file of a task about to be deleted (its note goes to the
    /// Trash, this goes with it).
    var closedArchiveFile: URL? {
        closedArchiveKey.flatMap { ClosedTabs.fileURL(taskKey: $0) }
    }

    /// The task's permanent id (frontmatter `id`, rename-proof). Stamped at
    /// creation since 260720; older notes get one lazily on first use.
    func permanentID() -> String {
        if let id = TaskStore.frontmatter(noteText)["id"], !id.isEmpty { return id }
        let id = UUID().uuidString.lowercased()
        noteText = TaskStore.setFrontmatterValue(noteText, key: "id", value: id)
        flushNote()
        return id
    }

    func toggleAutoStart(_ spec: PaneSpec) {
        guard let i = machine.panes.firstIndex(where: { $0.id == spec.id }) else { return }
        machine.panes[i].autoStart.toggle()
    }

    // MARK: - A pane's own name and AI-account label (display only)

    /// Rename a pane (its tab and header). Empty — or the default name — goes
    /// back to `title`. Display only: the daemon keeps the spawn title, and
    /// nothing about what the pane runs changes. An unchanged name writes
    /// nothing.
    func renamePane(_ specID: String, to typed: String) {
        guard let i = machine.panes.firstIndex(where: { $0.id == specID }) else { return }
        let next = PaneLabelRules.customTitle(typed: typed, defaultTitle: machine.panes[i].title)
        guard next != machine.panes[i].customTitle else { return }
        machine.panes[i].customTitle = next
    }

    /// Mark a pane with an AI account (`team` "" = 不標明). Display only:
    /// never `team`, `startCommand`, resume, the task's `primaryTeam`, the AI
    /// Session 紀錄 or the account menus. A pick that matches the default
    /// stores nothing.
    func setPaneLabel(_ specID: String, team: String) {
        guard let i = machine.panes.firstIndex(where: { $0.id == specID }) else { return }
        let next = PaneLabelRules.storedLabel(picking: team, for: machine.panes[i])
        guard next != machine.panes[i].teamLabel else { return }
        machine.panes[i].teamLabel = next
    }

    /// A header account chip: bring that pane up — its tab in tab mode, else
    /// the pane itself (split mode, a side pane) with the keyboard.
    func showPane(_ specID: String) {
        guard spec(specID) != nil else { return }
        if isTabMode, tabOrder.contains(specID) {
            selectTab(specID)
            return
        }
        focus(.terminal, spec: specID)
        requestTerminalFocus(specID)
    }

    /// Return or Esc in a rename field: the keyboard goes back to a terminal
    /// instead of nowhere once the field is gone — the tab on show when a tab
    /// was renamed (possibly a background one, from its right-click menu),
    /// else the renamed pane itself (split mode, a side pane).
    func returnKeyboardAfterRename(_ specID: String) {
        let target = isTabMode && tabOrder.contains(specID) ? selectedTab : specID
        guard let target, spec(target) != nil else { return }
        focus(.terminal, spec: target)
        requestTerminalFocus(target)
    }

    // MARK: - A pane's own note (machine-local, PaneNoteRules)

    /// The pane whose note the notes column shows: the tab on show in tab
    /// mode, the pane last focused in split mode (the first grid pane when
    /// none), a side pane whenever it was the one last focused.
    var notePaneID: String? {
        PaneNoteRules.target(tabMode: isTabMode, tabs: tabOrder, activeTab: machine.activeTab,
                             focused: focusedSpecID, sidePanes: sidePaneIDs)
    }

    /// The note as typed ("" = none, the key goes away). Saved with the rest of
    /// the machine state, 0.5 s after the last keystroke; never written into
    /// the task's markdown note.
    func setPaneNote(_ specID: String, _ text: String) {
        guard let i = machine.panes.firstIndex(where: { $0.id == specID }) else { return }
        let next = PaneNoteRules.stored(text)
        guard next != machine.panes[i].note else { return }
        machine.panes[i].note = next
    }

    /// 編輯備註… (a tab's right-click, the pane ⋯ menu, a header's note mark):
    /// show that pane's note in the notes column, unfolded, with the keyboard
    /// in it. A background tab is brought on show first — the column follows
    /// the tab on show — without handing its terminal the keyboard.
    func editPaneNote(_ specID: String) {
        guard spec(specID) != nil else { return }
        if isTabMode, tabOrder.contains(specID), selectedTab != specID {
            machine.activeTab = specID
            app.refreshPaneLive() // on show now: seen, as a tab click would
        }
        focus(.notes, spec: specID)
        paneNoteFocusSerial &+= 1
        paneNoteFocusRequest = PaneNoteFocusRequest(
            specID: specID, serial: paneNoteFocusSerial, expires: Date().addingTimeInterval(5))
    }

    /// A pending 編輯備註… — the note editor takes the keyboard once per
    /// request. It expires like a terminal's, and a terminal request (a tab
    /// switch) cancels it, so a note editor rebuilt later never takes the
    /// keyboard back from a terminal.
    struct PaneNoteFocusRequest: Equatable {
        let specID: String
        let serial: UInt64
        let expires: Date
    }
    @Published private(set) var paneNoteFocusRequest: PaneNoteFocusRequest?
    private var paneNoteFocusSerial: UInt64 = 0

    private func autoStartPanes() {
        // Gate on full reconciliation (hello + list applied): auto-starting
        // against an empty paneRuntime duplicated panes that were actually
        // alive in the daemon. If not ready yet, run once it is.
        guard app.daemonReady else {
            app.onDaemonReady { [weak self] in self?.autoStartPanes() }
            return
        }
        for spec in machine.panes where spec.autoStart && app.paneRuntime[spec.id] == nil {
            startPane(spec)
        }
    }

    // MARK: - Layout

    func ratio(at path: [Bool]) -> Double {
        machine.layout.map { LayoutOps.ratio($0, at: path) } ?? 0.5
    }

    func setRatio(path: [Bool], ratio: Double) {
        guard let layout = machine.layout else { return }
        machine.layout = LayoutOps.setRatio(layout, at: path, to: ratio)
    }

    // MARK: - Tab mode (分頁)
    //
    // The grid panes one at a time behind a tab strip instead of the split
    // tree. Per task, in the machine state (`viewMode` / `activeTab`); the
    // rules are TerminalTabRules. Tab mode reads the layout for the order and
    // never edits it: panes still join and leave the tree exactly as in split
    // mode, so going back to split shows the old layout.

    var isTabMode: Bool { machine.isTabMode }

    /// The grid panes as tabs, in layout order (side panes are never tabs).
    var tabOrder: [String] { TerminalTabRules.order(machine.layout) }

    /// The tab on show; a stale or unset `activeTab` means the first.
    var selectedTab: String? {
        TerminalTabRules.selected(order: tabOrder, active: machine.activeTab)
    }

    func toggleTabMode() { setTabMode(!isTabMode) }

    /// Entering selects the pane last focused in split mode (else the first);
    /// leaving keeps that pane focused in the split. Either way the terminal
    /// views are rebuilt once, so the keyboard is handed back to the pane on
    /// show when it was in a terminal before.
    func setTabMode(_ on: Bool) {
        guard on != isTabMode else { return }
        var next = machine
        let shown: String?
        if on {
            shown = TerminalTabRules.entry(order: tabOrder, lastFocused: focusedSpecID)
            next.viewMode = TerminalTabRules.tabsMode
            next.activeTab = shown
        } else {
            shown = selectedTab
            next.viewMode = nil
            next.activeTab = nil
        }
        machine = next
        if on { app.refreshPaneLive() }
        guard let shown else { return }
        if focusedSpecID != shown { focusedSpecID = shown }
        if focusZone == .terminal { requestTerminalFocus(shown) }
    }

    /// A tab click, ⇧⌘[ / ⇧⌘] or ⌘N: show that pane and give its terminal
    /// the keyboard (also when it was already on show — a click on the tab
    /// takes the keyboard back from the notes). The tab now on show has been
    /// seen: its 新輸出 chip goes at once (`TabSeenRules`), the sidebar's
    /// 等你 / 已讀 does not move.
    func selectTab(_ id: String) {
        guard isTabMode, tabOrder.contains(id) else { return }
        if machine.activeTab != id { machine.activeTab = id }
        app.refreshPaneLive()
        focus(.terminal, spec: id)
        requestTerminalFocus(id)
    }

    /// ⇧⌘] (+1) / ⇧⌘[ (−1), wrapping around.
    func stepTab(_ offset: Int) {
        guard isTabMode,
              let id = TerminalTabRules.step(order: tabOrder, from: machine.activeTab, by: offset)
        else { return }
        selectTab(id)
    }

    /// ⌘1–⌘9.
    func selectTab(number: Int) {
        guard isTabMode, let id = TerminalTabRules.tab(order: tabOrder, number: number) else { return }
        selectTab(id)
    }

    /// A pane just added in tab mode is the tab on show. Its terminal view
    /// appears once the daemon has spawned it; the focus request waits for it.
    private func showNewTab(_ id: String) {
        machine.activeTab = id
        requestTerminalFocus(id)
    }

    /// Ask one terminal to take the keyboard: the pane's TerminalHostView
    /// makes it first responder once per request. Requests expire, so a view
    /// rebuilt long after (a reconnect, coming back to the task) never steals
    /// the keyboard on an old switch.
    struct TerminalFocusRequest: Equatable {
        let specID: String
        let serial: UInt64
        let expires: Date
    }
    @Published private(set) var terminalFocusRequest: TerminalFocusRequest?
    private var terminalFocusSerial: UInt64 = 0

    func requestTerminalFocus(_ specID: String) {
        if paneNoteFocusRequest != nil { paneNoteFocusRequest = nil }
        terminalFocusSerial &+= 1
        terminalFocusRequest = TerminalFocusRequest(
            specID: specID, serial: terminalFocusSerial, expires: Date().addingTimeInterval(5))
    }
}

/// What the 終端 menu shows for the key window's task: tab mode and the tab
/// count. A TaskSession publishes on every keystroke in its note; this object
/// publishes only when these two change, so the menu bar (which observes it
/// through @FocusedObject) is rebuilt then and at no other time.
@MainActor
final class TerminalTabsMenuState: ObservableObject {
    @Published private(set) var isTabMode = false
    @Published private(set) var tabCount = 0
    /// The name of the tab ⇧⌘T would reopen (the one closed last); nil = none.
    @Published private(set) var reopenTitle: String?
    weak var session: TaskSession?

    func sync(_ machine: TaskMachineState) {
        let tabs = machine.isTabMode
        let count = TerminalTabRules.order(machine.layout).count
        if tabs != isTabMode { isTabMode = tabs }
        if count != tabCount { tabCount = count }
    }

    func syncReopen(_ title: String?) {
        if title != reopenTitle { reopenTitle = title }
    }
}
