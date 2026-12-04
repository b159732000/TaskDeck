import AppKit
import SwiftTerm
import SwiftUI
import TaskDeckCore

/// TerminalView that composites with alpha so the glass background shows
/// through. Stock SwiftTerm reports opaque AND paints its CALayer's
/// backgroundColor once at init (setupOptions) — setting
/// `nativeBackgroundColor` later never refreshes the layer, so we force it
/// clear ourselves. Default-background cells are already drawn transparent
/// upstream; only cells with explicit ANSI backgrounds stay solid.
final class GlassTerminalView: TerminalView {
    override var isOpaque: Bool { false }
    private var redrawObservers: [NSObjectProtocol] = []
    private var focusObservers: [NSObjectProtocol] = []
    private weak var observedKeyWindow: NSWindow?
    private var focusWasActive = false
    var onFocus: (() -> Void)?
    private var applicationPagingFallback = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.backgroundColor = NSColor.clear.cgColor
        // Accept dropped files (images, etc.) like iTerm2 — the path is typed
        // into the pane so claude (or any CLI) can read it.
        registerForDraggedTypes([.fileURL])
        updateKeyWindowObservation()
        Self.installShiftReturnMonitor()

        // After sleep-wake or an app relaunch the backing store can show a
        // stale/garbled frame until a manual resize forces a repaint. Force a
        // full redraw on wake / app-active / (re)attach instead — the emulator
        // grid is intact, only the pixels are stale, so no resize needed.
        guard window != nil, redrawObservers.isEmpty else { return }
        let redraw: (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.async { self?.forceRedraw() }
        }
        let ws = NSWorkspace.shared.notificationCenter
        redrawObservers.append(ws.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: redraw))
        redrawObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: redraw))
        // Catch the replay-then-draw race right after attach.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.forceRedraw() }
    }

    deinit {
        focusObservers.forEach { NotificationCenter.default.removeObserver($0) }
        redrawObservers.forEach {
            NotificationCenter.default.removeObserver($0)
            NSWorkspace.shared.notificationCenter.removeObserver($0)
        }
    }

    private func updateKeyWindowObservation() {
        guard observedKeyWindow !== window else { return }
        focusObservers.forEach { NotificationCenter.default.removeObserver($0) }
        focusObservers.removeAll()
        focusWasActive = false
        observedKeyWindow = window
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification,
                     NSWindow.didResignKeyNotification,
                     NSWindow.didUpdateNotification] {
            focusObservers.append(NotificationCenter.default.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] notification in
                guard let self else { return }
                if notification.name == NSWindow.didResignKeyNotification {
                    self.focusWasActive = false
                } else {
                    self.reportFocusIfNeeded()
                }
            })
        }
    }

    private func reportFocusIfNeeded(explicit: Bool = false) {
        let active = window?.isKeyWindow == true && window?.firstResponder === self
        defer { focusWasActive = active }
        guard active, explicit || !focusWasActive else { return }
        onFocus?()
    }

    private func forceRedraw() {
        guard window != nil else { return }
        needsDisplay = true
    }

    /// Shift+Return inserts a newline instead of submitting the prompt.
    ///
    /// This has to be a local key-down monitor. AppKit runs the key-equivalent
    /// phase only for ⌘/⌃-modified keys, so `performKeyEquivalent` never sees
    /// Shift+Return — verified by dispatch test: ⌘← and ⌃⇧↩ arrive there,
    /// plain ↩ and ⇧↩ go straight to `keyDown`. That is why the natural-text
    /// -editing keys below work while a Shift+Return branch there could not.
    /// SwiftTerm declares `keyDown` and `doCommand(by:)` as `public` rather
    /// than `open`, so neither can be overridden from this subclass either. A
    /// local monitor runs before window dispatch and is the one hook that
    /// reliably sees the key.
    ///
    /// Deliberately independent of the kitty keyboard protocol. Claude Code
    /// enables it once at startup (`CSI > 1 u`), and while SwiftTerm does
    /// encode Shift+Return as `CSI 13;2u` once those flags are set, this view's
    /// terminal only holds them if it actually observed that byte. A truncated
    /// replay or a daemon-owned surface that never restores the input modes
    /// silently drops it back to legacy mode, where Shift+Return is encoded as
    /// a bare CR and the prompt submits. Sending LF ourselves is correct in
    /// both modes.
    private static var shiftReturnMonitor: Any?

    static func installShiftReturnMonitor() {
        guard shiftReturnMonitor == nil else { return }
        shiftReturnMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown
        ) { event in
            guard let view = event.window?.firstResponder as? GlassTerminalView,
                  // Never disturb an active IME composition.
                  !view.hasMarkedText() else { return event }
            let mods = event.modifierFlags.intersection(
                [.command, .shift, .option, .control])
            guard let sequence = TerminalInputEncoding.multilineShiftReturn(
                keyCode: event.keyCode,
                shift: mods.contains(.shift),
                command: mods.contains(.command),
                option: mods.contains(.option),
                control: mods.contains(.control)
            ) else { return event }
            view.send(sequence)
            return nil
        }
    }

    /// SwiftTerm's macOS mouseDown handles selection/mouse reporting but does
    /// not make the clicked view first responder. Without this, a pane can look
    /// selected while keyboard input still goes to notes or another terminal.
    override func mouseDown(with event: NSEvent) {
        if window?.makeFirstResponder(self) == true {
            // An explicit click should reclaim a lease even when the terminal
            // was already first responder and no window notification fires.
            reportFocusIfNeeded(explicit: true)
        }
        super.mouseDown(with: event)
    }

    /// Size the buffer to the width the replayed scrollback was produced at
    /// (the daemon's PTY size) BEFORE the view lays out to its own size.
    /// Otherwise, re-attaching on a task switch feeds the replay into a view
    /// still at its transient initial frame, so history re-wraps at the wrong
    /// column and looks garbled until a manual resize. Feeding at the true
    /// production width means the only reflow is the (usually small) step to
    /// the view's real width, done once on layout.
    func applyReplaySize(cols: Int, rows: Int) {
        guard cols > 1, rows > 1 else { return }
        terminal?.resize(cols: cols, rows: rows)
    }

    /// Apply one replay as an indivisible UI operation: size it at the PTY's
    /// production width, feed from a safe terminal-state boundary when a
    /// known OpenTUI replay was truncated, then reconcile to the NSView's
    /// current pixel size. Calling setFrameSize directly is intentional;
    /// TerminalView.resize() performs a soft reset that destroys TUI modes.
    func applyReplay(_ bytes: [UInt8], cols: Int?, rows: Int?,
                     allowMouseModeRecovery: Bool) -> (cols: Int, rows: Int) {
        if remoteSurfaceMode {
            // Native DTOs and raw VT replay are two complete representations,
            // never layers. Clear every absolute-row/view cache atomically
            // before the compatibility replay is parsed.
            resetRemoteSurfaceForRawTransport()
        }
        if let cols, let rows { applyReplaySize(cols: cols, rows: rows) }
        let plan = TerminalReplayRecovery.plan(
            for: bytes, allowMouseModeRecovery: allowMouseModeRecovery)
        applicationPagingFallback = plan.applicationPagingFallback
        let prepared = plan.prepare(bytes)
        if !prepared.isEmpty { feed(byteArray: prepared[...]) }
        setFrameSize(frame.size)
        forceRedraw()
        return terminal.getDims()
    }

    @discardableResult
    func applyRemoteSnapshot(_ snapshot: TerminalSurfaceSnapshot) throws
        -> TerminalSurfaceApplyResult {
        applicationPagingFallback = false
        let result = try applySurfaceSnapshot(snapshot)
        // Entering remote mode happens inside applySurfaceSnapshot. Re-run the
        // pixel-size calculation now so the delegate can request authority at
        // the view's real dimensions without locally reflowing the grid.
        setFrameSize(frame.size)
        forceRedraw()
        return result
    }

    @discardableResult
    func applyRemotePatch(_ patch: TerminalSurfacePatch) throws
        -> TerminalSurfaceApplyResult {
        applicationPagingFallback = false
        let result = try applySurfacePatch(patch)
        forceRedraw()
        return result
    }

    func applyRemoteProgress(state: Int, value: UInt8?) {
        _ = applyRemoteProgressReport(stateRawValue: state, progress: value)
    }

    // MARK: - File drag & drop → insert path(s)

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        hasDroppableFiles(sender) ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        hasDroppableFiles(sender) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: opts) as? [URL], !urls.isEmpty else { return false }
        // Space-joined, shell-escaped paths + a trailing space, exactly like
        // dropping a file into iTerm2; claude reads the path (images included).
        let text = urls.map { Self.shellEscape($0.path) }.joined(separator: " ") + " "
        if window?.makeFirstResponder(self) == true {
            reportFocusIfNeeded(explicit: true)
        }
        send(txt: text)
        return true
    }

    private func hasDroppableFiles(_ sender: NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    /// Backslash-escape characters the shell / prompt would otherwise split on
    /// (spaces, quotes, globs…), so a path with spaces arrives as one token.
    static func shellEscape(_ path: String) -> String {
        let special = Set(" \t\n\"'\\()[]{}$&;|<>*?!#`~")
        var out = ""
        for ch in path {
            if special.contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// Key interception for iTerm2 "natural text editing": ⌘← ^A, ⌘→ ^E,
    /// ⌘⌫ ^U. Only when this terminal is first responder — never steals keys
    /// from the notes editor.
    ///
    /// AppKit only runs the key-equivalent phase for ⌘/⌃-modified keys, so
    /// Shift+Return goes straight to `keyDown` and can never arrive here; it is
    /// handled by `installShiftReturnMonitor` instead.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if applicationPagingFallback, terminal.mouseMode != .off {
            // A full OpenTUI replay can lose the one-time alternate-screen and
            // kitty-keyboard setup. Send the legacy application sequences
            // directly instead of letting SwiftTerm scroll its empty local
            // normal buffer. Fn itself is intentionally absent from `mods`.
            if mods.isEmpty {
                let functionKey = event.charactersIgnoringModifiers?.unicodeScalars.first
                    .map { Int($0.value) }
                if event.keyCode == 116 || functionKey == NSPageUpFunctionKey {
                    send(EscapeSequences.cmdPageUp)
                    return true
                }
                if event.keyCode == 121 || functionKey == NSPageDownFunctionKey {
                    send(EscapeSequences.cmdPageDown)
                    return true
                }
            }
            // OpenCode's documented Ctrl+Option+B/F bindings are translated
            // to the same semantic Page Up/Down operation when the replay no
            // longer contains the negotiated kitty keyboard flags.
            if mods == [.control, .option],
               let key = event.charactersIgnoringModifiers?.lowercased() {
                if key == "b" { send(EscapeSequences.cmdPageUp); return true }
                if key == "f" { send(EscapeSequences.cmdPageDown); return true }
            }
        }
        if mods == .command {
            switch event.keyCode {
            case 123: send([0x01]); return true // ⌘←
            case 124: send([0x05]); return true // ⌘→
            case 51: send([0x15]); return true  // ⌘⌫
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// SwiftTerm view attached to a daemon-owned pane over the socket.
struct TerminalHostView: NSViewRepresentable {
    let paneID: String
    let client: DaemonClient
    let font: NSFont
    /// 16-color ANSI palette. Config `ansiColors` (e.g. the user's iTerm2
    /// palette, so both terminals render identically) with the surgical
    /// `Theme.terminalAnsi` as fallback.
    let palette: [(UInt8, UInt8, UInt8)]
    let allowMouseModeRecovery: Bool
    /// false = a background tab in tab mode: still attached and sized with
    /// the others, but hidden from drawing, clicks and the keyboard
    /// (`TerminalStack`).
    var visible = true
    /// This pane's pending "take the keyboard" request (a tab switch, see
    /// `TaskSession.requestTerminalFocus`). Each serial is applied once.
    var focusSerial: UInt64? = nil
    let onFocus: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TerminalView {
        let tv = GlassTerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        tv.installColors(palette.map {
            SwiftTerm.Color(red: UInt16($0.0) * 257,
                            green: UInt16($0.1) * 257,
                            blue: UInt16($0.2) * 257)
        })
        // Fork option: default-bg cells stay unpainted so the glass shows
        // through text rows, while the solid nativeBackgroundColor keeps
        // inverse-video (pasted-text standout) readable.
        tv.transparentBackground = true
        tv.nativeBackgroundColor = Theme.terminalBGNS
        tv.nativeForegroundColor = Theme.terminalFGNS
        tv.font = font
        tv.layer?.backgroundColor = NSColor.clear.cgColor
        tv.terminalDelegate = context.coordinator
        context.coordinator.updateOnFocus(onFocus)
        tv.onFocus = { [weak coordinator = context.coordinator] in
            coordinator?.didFocus()
        }
        context.coordinator.attach(tv: tv, client: client, paneID: paneID,
                                   allowMouseModeRecovery: allowMouseModeRecovery)
        TerminalStack.setVisible(tv, visible)
        context.coordinator.applyFocusRequest(focusSerial, to: tv, visible: visible)
        return tv
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {
        if nsView.font.pointSize != font.pointSize || nsView.font.fontName != font.fontName {
            nsView.font = font
        }
        // Defensive: anything upstream re-stamping the layer with the solid
        // native background would silently kill the glass.
        nsView.layer?.backgroundColor = NSColor.clear.cgColor
        context.coordinator.updateOnFocus(onFocus)
        (nsView as? GlassTerminalView)?.onFocus = { [weak coordinator = context.coordinator] in
            coordinator?.didFocus()
        }
        TerminalStack.setVisible(nsView, visible)
        context.coordinator.applyFocusRequest(focusSerial, to: nsView, visible: visible)
    }

    static func dismantleNSView(_ nsView: TerminalView, coordinator: Coordinator) {
        (nsView as? GlassTerminalView)?.onFocus = nil
        nsView.terminalDelegate = nil
        coordinator.detach()
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        private enum TransportMode: Equatable { case negotiating, surface, raw }

        private enum DecodedSurfaceUpdate {
            case snapshot(TerminalSurfaceSnapshot, TerminalSurfacePacket, UInt64)
            case patch(TerminalSurfacePatch, TerminalSurfacePacket)
        }

        private struct QueuedSurfaceUpdate {
            let update: DecodedSurfaceUpdate
            let acknowledge: () -> Void
        }

        private struct ResizeLease: Equatable {
            let token: String
            let generation: UInt64
            let ttlMS: UInt64
        }

        private weak var tv: TerminalView?
        private var client: DaemonClient?
        private var paneID = ""
        private var token: UUID?
        private var attachmentGeneration: UInt64 = 0
        private var transport: TransportMode = .negotiating
        private var presentationReady = false
        private var appOnFocus: (() -> Void)?

        // Native surface sequencing. All fields below are main-thread only;
        // decoding happens on DaemonClient's per-view serial delivery queue.
        private var paneEpoch: String?
        private var surfaceRevision: UInt64?
        private var awaitingSurfaceSnapshot = true
        private var surfaceResyncAttempts = 0
        /// Overflow generations are scoped to one DaemonClient subscription.
        /// A snapshot records which generations its socket position covers, so
        /// only a genuinely later drop forces another resync.
        private var lastSurfaceRecoveryGeneration: UInt64 = 0
        private var pendingSurfaceOverflowGeneration: UInt64?
        private var pendingSurfaceUpdates: [QueuedSurfaceUpdate] = []
        private var surfaceFlushScheduled = false
        private var pendingRemoteProgress: (state: Int, value: UInt8?, paneEpoch: String)?
        private static let pendingSurfaceUpdateCap = 128

        // Resize authority is separate from the render epoch. RIS/ED3 can
        // replace a surface snapshot without invalidating this pane lease.
        private var resizeLease: ResizeLease?
        private var resizeLeaseRequestSerial: UInt64 = 0
        private var resizeLeaseHeartbeat: Timer?
        private var wantsFocusedLease = false

        func updateOnFocus(_ handler: @escaping () -> Void) {
            appOnFocus = handler
        }

        /// The last focus request this view acted on: a re-render carrying
        /// the same request must not pull the keyboard back after the user
        /// clicked elsewhere.
        private var appliedFocusSerial: UInt64?

        func applyFocusRequest(_ serial: UInt64?, to view: NSView, visible: Bool) {
            guard visible, let serial, serial != appliedFocusSerial else { return }
            appliedFocusSerial = serial
            TerminalStack.focus(view)
        }

        func didFocus() {
            appOnFocus?()
            wantsFocusedLease = true
            if transport == .surface { requestResizeLease(claim: true) }
        }

        func attach(tv: TerminalView, client: DaemonClient, paneID: String,
                    allowMouseModeRecovery: Bool) {
            detach()
            attachmentGeneration &+= 1
            let generation = attachmentGeneration
            self.tv = tv
            self.client = client
            self.paneID = paneID
            transport = .negotiating
            presentationReady = false
            awaitingSurfaceSnapshot = true
            surfaceResyncAttempts = 0
            lastSurfaceRecoveryGeneration = 0
            pendingSurfaceOverflowGeneration = nil
            nudgeOnNextResize = true

            token = client.subscribePreferredSurface(
                paneID: paneID,
                surface: { [weak self, weak tv]
                           packet, coveredOverflowGeneration, acknowledge in
                    let decoded: Result<DecodedSurfaceUpdate, Error> = Result {
                        try Self.decodeSurface(
                            packet,
                            coveredOverflowGeneration: coveredOverflowGeneration)
                    }
                    DispatchQueue.main.async {
                        guard let self, let tv = tv as? GlassTerminalView,
                              self.attachmentGeneration == generation,
                              self.tv === tv else {
                            acknowledge()
                            return
                        }
                        switch decoded {
                        case .success(let update):
                            self.enqueueSurfaceUpdate(
                                update, acknowledge: acknowledge,
                                generation: generation)
                        case .failure(let error):
                            self.handleSurfaceDecodeFailure(
                                packet: packet, error: error, generation: generation)
                            acknowledge()
                        }
                    }
                },
                surfaceEvent: { [weak self, weak tv] message, acknowledge in
                    DispatchQueue.main.async {
                        defer { acknowledge() }
                        guard let self, let tv = tv as? GlassTerminalView,
                              self.attachmentGeneration == generation,
                              self.tv === tv,
                              self.transport != .raw,
                              let eventPaneEpoch = message.paneEpoch else { return }
                        if message.surfaceEvent == TerminalSurfaceEventKind.progress,
                           let state = message.surfaceProgressState {
                            if self.transport == .surface,
                               !self.awaitingSurfaceSnapshot,
                               eventPaneEpoch == self.paneEpoch {
                                tv.applyRemoteProgress(
                                    state: state, value: message.surfaceProgressValue)
                            } else {
                                // Snapshot and event share the delivery queue,
                                // but their main-thread blocks may straddle the
                                // scheduled surface flush. Keep the latest event
                                // until the snapshot boundary is actually applied.
                                self.pendingRemoteProgress = (
                                    state, message.surfaceProgressValue, eventPaneEpoch)
                            }
                        }
                    }
                },
                onSurfaceOverflow: { [weak self, weak tv] overflowGeneration in
                    DispatchQueue.main.async {
                        guard let self, let tv = tv as? GlassTerminalView,
                              self.attachmentGeneration == generation,
                              self.tv === tv,
                              self.transport != .raw else { return }
                        guard overflowGeneration > self.lastSurfaceRecoveryGeneration else {
                            return
                        }
                        self.pendingSurfaceOverflowGeneration = max(
                            self.pendingSurfaceOverflowGeneration ?? 0,
                            overflowGeneration)
                        if self.transport == .surface,
                           !self.awaitingSurfaceSnapshot {
                            self.requestSurfaceResync(
                                reason: "surface delivery backlog exceeded cap")
                        }
                    }
                },
                rawReplay: { [weak self, weak tv] bytes, cols, rows in
                    guard let self, let tv = tv as? GlassTerminalView,
                          self.attachmentGeneration == generation,
                          self.tv === tv else { return }
                    self.enterRawTransport(tv: tv, reason: nil)
                    let size = tv.applyReplay(
                        bytes, cols: cols, rows: rows,
                        allowMouseModeRecovery: allowMouseModeRecovery)
                    guard self.attachmentGeneration == generation else { return }
                    self.pendingSize = size
                    self.presentationReady = true
                    self.schedulePendingResize(generation: generation)
                },
                rawHandler: { [weak self, weak tv] bytes in
                    guard let self, let tv,
                          self.attachmentGeneration == generation,
                          self.tv === tv,
                          self.transport == .raw else { return }
                    tv.feed(byteArray: bytes[...])
                },
                onFallback: { [weak self, weak tv] reason in
                    guard let self, let tv = tv as? GlassTerminalView,
                          self.attachmentGeneration == generation,
                          self.tv === tv else { return }
                    self.enterRawTransport(tv: tv, reason: reason)
                })
        }

        func detach() {
            // The rows±1 redraw pair exists only in raw replay compatibility.
            // Native surfaces never locally resize or nudge the PTY.
            cancelPendingResizeRestore(restoringNow: transport == .raw)
            releaseResizeLease()
            attachmentGeneration &+= 1
            if let token, let client { client.unsubscribe(paneID: paneID, token: token) }
            token = nil
            resizeTimer?.invalidate()
            resizeTimer = nil
            pendingSize = nil
            presentationReady = false
            nudgeOnNextResize = true
            transport = .negotiating
            paneEpoch = nil
            surfaceRevision = nil
            awaitingSurfaceSnapshot = true
            surfaceResyncAttempts = 0
            lastSurfaceRecoveryGeneration = 0
            pendingSurfaceOverflowGeneration = nil
            discardPendingSurfaceUpdates()
            surfaceFlushScheduled = false
            pendingRemoteProgress = nil
            wantsFocusedLease = false
            tv = nil
            client = nil
            paneID = ""
        }

        // MARK: Native surface sequencing

        private static func decodeSurface(
            _ packet: TerminalSurfacePacket,
            coveredOverflowGeneration: UInt64
        ) throws
            -> DecodedSurfaceUpdate {
            let data = Data(packet.bytes)
            switch packet.kind {
            case .snapshot:
                let snapshot = try JSONDecoder().decode(TerminalSurfaceSnapshot.self, from: data)
                guard snapshot.formatVersion == TerminalSurfaceSnapshot.currentFormatVersion,
                      snapshot.revision == packet.revision else {
                    throw NSError(
                        domain: "TaskDeck.TerminalSurface", code: 1,
                        userInfo: [NSLocalizedDescriptionKey:
                            "snapshot envelope/revision mismatch"])
                }
                return .snapshot(snapshot, packet, coveredOverflowGeneration)
            case .patch:
                let patch = try JSONDecoder().decode(TerminalSurfacePatch.self, from: data)
                guard patch.formatVersion == TerminalSurfaceSnapshot.currentFormatVersion,
                      patch.baseRevision == packet.baseRevision,
                      patch.revision == packet.revision else {
                    throw NSError(
                        domain: "TaskDeck.TerminalSurface", code: 2,
                        userInfo: [NSLocalizedDescriptionKey:
                            "patch envelope/revision mismatch"])
                }
                return .patch(patch, packet)
            }
        }

        private func enqueueSurfaceUpdate(_ update: DecodedSurfaceUpdate,
                                          acknowledge: @escaping () -> Void,
                                          generation: UInt64) {
            guard attachmentGeneration == generation, transport != .raw else {
                acknowledge()
                return
            }
            if pendingSurfaceUpdates.count >= Self.pendingSurfaceUpdateCap {
                if transport == .surface {
                    requestSurfaceResync(reason: "surface update queue exceeded cap")
                } else if let tv = tv as? GlassTerminalView {
                    failSurface(tv: tv, reason: "initial surface update queue exceeded cap")
                }
                acknowledge()
                return
            }
            pendingSurfaceUpdates.append(QueuedSurfaceUpdate(
                update: update, acknowledge: acknowledge))
            guard !surfaceFlushScheduled else { return }
            surfaceFlushScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.flushSurfaceUpdates(generation: generation)
            }
        }

        private func flushSurfaceUpdates(generation: UInt64) {
            // detach() already acknowledged the old attachment's queued work.
            // A stale scheduled flush must not discard updates that belong to a
            // newer attachment reusing this Coordinator.
            guard attachmentGeneration == generation else { return }
            surfaceFlushScheduled = false
            let updates = pendingSurfaceUpdates
            pendingSurfaceUpdates.removeAll(keepingCapacity: true)
            for (index, queued) in updates.enumerated() {
                let shouldContinue = applySurfaceUpdate(
                    queued.update, generation: generation)
                queued.acknowledge()
                if !shouldContinue {
                    for remainder in updates.dropFirst(index + 1) {
                        remainder.acknowledge()
                    }
                    break
                }
            }
            if !pendingSurfaceUpdates.isEmpty, !surfaceFlushScheduled,
               transport != .raw {
                surfaceFlushScheduled = true
                DispatchQueue.main.async { [weak self] in
                    self?.flushSurfaceUpdates(generation: generation)
                }
            }
        }

        private func applySurfaceUpdate(_ update: DecodedSurfaceUpdate,
                                        generation: UInt64) -> Bool {
            guard attachmentGeneration == generation,
                  let tv = tv as? GlassTerminalView else { return false }
            do {
                switch update {
                case .snapshot(
                    let snapshot, let packet, let coveredOverflowGeneration
                ):
                    guard paneEpoch == nil || paneEpoch == packet.paneEpoch else {
                        failSurface(tv: tv, reason: "terminal pane lifetime changed")
                        return false
                    }
                    _ = try tv.applyRemoteSnapshot(snapshot)
                    paneEpoch = packet.paneEpoch
                    surfaceRevision = snapshot.revision
                    awaitingSurfaceSnapshot = false
                    surfaceResyncAttempts = 0
                    transport = .surface
                    presentationReady = true
                    lastSurfaceRecoveryGeneration = max(
                        lastSurfaceRecoveryGeneration,
                        coveredOverflowGeneration)
                    if let pending = pendingSurfaceOverflowGeneration,
                       pending <= coveredOverflowGeneration {
                        pendingSurfaceOverflowGeneration = nil
                    }
                    if let pending = pendingSurfaceOverflowGeneration,
                       pending > coveredOverflowGeneration {
                        // A later overflow happened after this snapshot reached
                        // the client. Do not accept the remainder of this batch;
                        // the next response snapshot is the authority boundary.
                        requestSurfaceResync(
                            reason: "surface delivery overflow after snapshot boundary")
                        return false
                    }
                    if let progress = pendingRemoteProgress,
                       progress.paneEpoch == packet.paneEpoch {
                        tv.applyRemoteProgress(
                            state: progress.state, value: progress.value)
                    }
                    pendingRemoteProgress = nil
                    requestResizeLease(claim: wantsFocusedLease)
                    return true

                case .patch(let patch, let packet):
                    guard transport == .surface, !awaitingSurfaceSnapshot else { return true }
                    guard paneEpoch == packet.paneEpoch,
                          surfaceRevision == patch.baseRevision else {
                        requestSurfaceResync(reason: "surface revision gap")
                        return false
                    }
                    _ = try tv.applyRemotePatch(patch)
                    surfaceRevision = patch.revision
                    return true
                }
            } catch {
                switch update {
                case .snapshot:
                    // Repeating an invalid initial/resync snapshot cannot heal
                    // it. Fall back atomically instead of looping forever.
                    failSurface(tv: tv, reason: "surface snapshot apply failed: \(error)")
                case .patch:
                    requestSurfaceResync(reason: "surface patch apply failed: \(error)")
                }
                return false
            }
        }

        private func handleSurfaceDecodeFailure(packet: TerminalSurfacePacket,
                                                error: Error,
                                                generation: UInt64) {
            guard attachmentGeneration == generation,
                  let tv = tv as? GlassTerminalView,
                  transport != .raw else { return }
            // Once a resync boundary is requested, every older patch is
            // superseded by the pending snapshot—including an undecodable one.
            // It must not turn a recoverable gap into a raw downgrade.
            if packet.kind == .patch, awaitingSurfaceSnapshot { return }
            if packet.kind == .patch, transport == .surface, !awaitingSurfaceSnapshot {
                requestSurfaceResync(reason: "surface patch decode failed: \(error)")
            } else {
                failSurface(tv: tv, reason: "surface snapshot decode failed: \(error)")
            }
        }

        private func requestSurfaceResync(reason: String) {
            guard transport == .surface, !awaitingSurfaceSnapshot,
                  let client, let token else { return }
            if surfaceResyncAttempts >= 2 {
                if let tv = tv as? GlassTerminalView {
                    failSurface(tv: tv, reason: "surface resync repeatedly failed: \(reason)")
                }
                return
            }
            surfaceResyncAttempts += 1
            awaitingSurfaceSnapshot = true
            discardPendingSurfaceUpdates()
            client.resyncSurface(paneID: paneID, token: token)
            NSLog("TaskDeck: requesting terminal surface resync pane=\(paneID): \(reason)")
        }

        private func enterRawTransport(tv: GlassTerminalView, reason: String?) {
            guard transport != .raw else { return }
            // Quiesce surface authority before reset. The reset can
            // synchronously report a size change through the delegate; in raw
            // mode with presentationReady=false that size is only remembered
            // until the replay boundary, never sent with the old lease.
            resizeTimer?.invalidate()
            resizeTimer = nil
            cancelPendingResizeRestore(restoringNow: false)
            presentationReady = false
            releaseResizeLease()
            transport = .raw
            if tv.remoteSurfaceMode { tv.resetRemoteSurfaceForRawTransport() }
            paneEpoch = nil
            surfaceRevision = nil
            awaitingSurfaceSnapshot = false
            lastSurfaceRecoveryGeneration = 0
            pendingSurfaceOverflowGeneration = nil
            discardPendingSurfaceUpdates()
            surfaceFlushScheduled = false
            pendingRemoteProgress = nil
            nudgeOnNextResize = true
            if let reason { NSLog("TaskDeck: pane \(paneID) using raw replay fallback: \(reason)") }
        }

        private func discardPendingSurfaceUpdates() {
            let updates = pendingSurfaceUpdates
            pendingSurfaceUpdates.removeAll(keepingCapacity: true)
            for queued in updates { queued.acknowledge() }
        }

        private func failSurface(tv: GlassTerminalView, reason: String) {
            guard transport != .raw else { return }
            // Release resize authority before the socket changes transport.
            enterRawTransport(tv: tv, reason: reason)
            client?.fallbackSurfaceToLegacy(paneID: paneID, reason: reason)
        }

        // MARK: TerminalViewDelegate

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            guard source === tv, !paneID.isEmpty,
                  TerminalStack.acceptsInput(from: source, rawTransport: transport == .raw)
            else { return }
            var m = WireMessage(type: "input")
            m.paneID = paneID
            m.setData(Array(data))
            client?.fire(m)
        }

        private var resizeTimer: Timer?
        private var pendingSize: (cols: Int, rows: Int)?
        private var nudgeOnNextResize = true

        // Legacy compatibility for old daemons or panes whose native surface
        // explicitly falls back. Native surfaces never enter this replay/nudge
        // path; keep its lifecycle isolated so it can be retired separately.
        private struct PendingResizeRestore {
            let id: UUID
            let generation: UInt64
            let paneID: String
            let cols: Int
            let rows: Int
            let client: DaemonClient
        }
        private var resizeRestoreWorkItem: DispatchWorkItem?
        private var pendingResizeRestore: PendingResizeRestore?

        private static func resizeMessage(paneID: String, cols: Int, rows: Int) -> WireMessage {
            var m = WireMessage(type: "resize")
            m.paneID = paneID
            m.cols = cols
            m.rows = rows
            return m
        }

        private func schedulePendingResize(generation: UInt64) {
            guard presentationReady else { return }
            if transport == .surface {
                scheduleSurfaceResize(generation: generation)
                return
            }
            guard transport == .raw else { return }
            // A real layout change supersedes an attach-time restore. Finish
            // that pair immediately, then debounce the newly observed size.
            cancelPendingResizeRestore(restoringNow: true)
            resizeTimer?.invalidate()
            resizeTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) {
                [weak self] _ in
                guard let self,
                      self.attachmentGeneration == generation,
                      self.presentationReady,
                      self.transport == .raw,
                      let size = self.pendingSize,
                      let client = self.client,
                      !self.paneID.isEmpty else { return }
                self.pendingSize = nil
                let paneID = self.paneID
                if self.nudgeOnNextResize {
                    self.nudgeOnNextResize = false
                    // The 70 ms observation window is intentional. A
                    // back-to-back rows-1/rows pair lets SIGWINCH coalesce;
                    // Claude can then read the already-restored dimensions,
                    // decide that nothing changed, and leave its sticky footer
                    // visually stale until selection or a manual resize.
                    let nudgeRows = size.rows > 2 ? size.rows - 1 : size.rows + 1
                    client.fire(Self.resizeMessage(
                        paneID: paneID, cols: size.cols, rows: nudgeRows))
                    self.scheduleResizeRestore(
                        generation: generation, paneID: paneID,
                        cols: size.cols, rows: size.rows, client: client)
                } else {
                    client.fire(Self.resizeMessage(
                        paneID: paneID, cols: size.cols, rows: size.rows))
                }
            }
        }

        private func scheduleSurfaceResize(generation: UInt64) {
            guard resizeLease != nil else { return }
            cancelPendingResizeRestore(restoringNow: false)
            resizeTimer?.invalidate()
            let timer = Timer(timeInterval: 0.15, repeats: false) { [weak self] _ in
                guard let self,
                      self.attachmentGeneration == generation,
                      self.transport == .surface,
                      let size = self.pendingSize,
                      let client = self.client,
                      let paneEpoch = self.paneEpoch,
                      let surfaceClientID = self.surfaceClientID,
                      let lease = self.resizeLease else { return }
                // Keep the latest desired size after sending. If another view
                // preempts this lease and this view later regains focus, it
                // must be able to restore its geometry even though no new
                // NSView sizeChanged event occurred in between.
                var message = WireMessage(type: "surfaceResize")
                message.paneID = self.paneID
                message.paneEpoch = paneEpoch
                message.surfaceClientID = surfaceClientID
                message.resizeLeaseToken = lease.token
                message.resizeLeaseGeneration = lease.generation
                message.cols = size.cols
                message.rows = size.rows
                client.fire(message)
            }
            resizeTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func scheduleResizeRestore(generation: UInt64, paneID: String,
                                           cols: Int, rows: Int, client: DaemonClient) {
            cancelPendingResizeRestore(restoringNow: true)
            let restore = PendingResizeRestore(
                id: UUID(), generation: generation, paneID: paneID,
                cols: cols, rows: rows, client: client)
            pendingResizeRestore = restore
            let restoreID = restore.id
            let workItem = DispatchWorkItem { [weak self] in
                self?.completePendingResizeRestore(id: restoreID)
            }
            resizeRestoreWorkItem = workItem
            DispatchQueue.main.asyncAfter(
                deadline: .now() + .milliseconds(70), execute: workItem)
        }

        private func completePendingResizeRestore(id: UUID) {
            guard let restore = pendingResizeRestore, restore.id == id else { return }
            resizeRestoreWorkItem = nil
            pendingResizeRestore = nil
            guard attachmentGeneration == restore.generation,
                  presentationReady,
                  transport == .raw,
                  paneID == restore.paneID,
                  client === restore.client,
                  tv != nil else { return }
            restore.client.fire(Self.resizeMessage(
                paneID: restore.paneID, cols: restore.cols, rows: restore.rows))
        }

        /// Cancel an obsolete delayed callback. When its temporary resize has
        /// already been sent, optionally enqueue the matching final size now;
        /// this preserves the PTY invariant without allowing the old callback
        /// to affect a later attachment of the same coordinator.
        private func cancelPendingResizeRestore(restoringNow: Bool) {
            resizeRestoreWorkItem?.cancel()
            resizeRestoreWorkItem = nil
            guard let restore = pendingResizeRestore else { return }
            pendingResizeRestore = nil
            guard restoringNow,
                  attachmentGeneration == restore.generation,
                  paneID == restore.paneID,
                  client === restore.client else { return }
            restore.client.fire(Self.resizeMessage(
                paneID: restore.paneID, cols: restore.cols, rows: restore.rows))
        }

        /// Debounced: live-resizing a split fires this per FRAME; forwarding
        /// each one SIGWINCHes the shell dozens of times and zsh/p10k
        /// redraws its prompt on every hit — the stacked duplicate prompt
        /// lines after a drag. Tell the PTY only the FINAL size (0.15s
        /// after the drag settles); the local view still reflows live.
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard source === tv, newCols > 1, newRows > 1 else { return }
            pendingSize = (newCols, newRows)
            guard presentationReady else { return }
            schedulePendingResize(generation: attachmentGeneration)
        }

        // MARK: Resize lease

        private var surfaceClientID: String? {
            token?.uuidString.lowercased()
        }

        private func requestResizeLease(claim: Bool) {
            guard transport == .surface,
                  let client, let paneEpoch, let surfaceClientID else { return }
            if !claim, resizeLease != nil { return }
            resizeLeaseRequestSerial &+= 1
            let requestSerial = resizeLeaseRequestSerial
            let generation = attachmentGeneration
            var message = WireMessage(type: claim ? "claimResizeLease" : "acquireResizeLease")
            message.paneID = paneID
            message.paneEpoch = paneEpoch
            message.surfaceClientID = surfaceClientID
            client.request(message) { [weak self] response in
                DispatchQueue.main.async {
                    guard let self,
                          self.attachmentGeneration == generation,
                          self.resizeLeaseRequestSerial == requestSerial,
                          self.transport == .surface,
                          self.paneEpoch == paneEpoch,
                          response?.type == "resizeLease",
                          let token = response?.resizeLeaseToken,
                          let leaseGeneration = response?.resizeLeaseGeneration,
                          let ttlMS = response?.resizeLeaseTTLMS else { return }
                    self.resizeLease = ResizeLease(
                        token: token, generation: leaseGeneration, ttlMS: ttlMS)
                    if claim { self.wantsFocusedLease = false }
                    self.startResizeLeaseHeartbeat(ttlMS: ttlMS)
                    self.schedulePendingResize(generation: generation)
                }
            }
        }

        private func startResizeLeaseHeartbeat(ttlMS: UInt64) {
            resizeLeaseHeartbeat?.invalidate()
            let interval = max(1.0, min(5.0, Double(ttlMS) / 3_000.0))
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                self?.renewResizeLease()
            }
            resizeLeaseHeartbeat = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func renewResizeLease() {
            guard transport == .surface,
                  let lease = resizeLease,
                  let client, let paneEpoch, let surfaceClientID else { return }
            let generation = attachmentGeneration
            var message = WireMessage(type: "renewResizeLease")
            message.paneID = paneID
            message.paneEpoch = paneEpoch
            message.surfaceClientID = surfaceClientID
            message.resizeLeaseToken = lease.token
            message.resizeLeaseGeneration = lease.generation
            client.request(message) { [weak self] response in
                DispatchQueue.main.async {
                    guard let self,
                          self.attachmentGeneration == generation,
                          self.transport == .surface,
                          self.resizeLease == lease else { return }
                    guard response?.type == "resizeLease",
                          let token = response?.resizeLeaseToken,
                          let leaseGeneration = response?.resizeLeaseGeneration,
                          let ttlMS = response?.resizeLeaseTTLMS else {
                        self.resizeLease = nil
                        self.resizeLeaseHeartbeat?.invalidate()
                        self.resizeLeaseHeartbeat = nil
                        if let tv = self.tv,
                           tv.window?.isKeyWindow == true,
                           tv.window?.firstResponder === tv {
                            self.wantsFocusedLease = true
                            self.requestResizeLease(claim: true)
                        }
                        return
                    }
                    self.resizeLease = ResizeLease(
                        token: token, generation: leaseGeneration, ttlMS: ttlMS)
                }
            }
        }

        private func releaseResizeLease() {
            resizeLeaseRequestSerial &+= 1 // invalidate acquire/claim completions
            resizeLeaseHeartbeat?.invalidate()
            resizeLeaseHeartbeat = nil
            guard let lease = resizeLease,
                  let client, let paneEpoch, let surfaceClientID,
                  !paneID.isEmpty else {
                resizeLease = nil
                return
            }
            resizeLease = nil
            var message = WireMessage(type: "releaseResizeLease")
            message.paneID = paneID
            message.paneEpoch = paneEpoch
            message.surfaceClientID = surfaceClientID
            message.resizeLeaseToken = lease.token
            message.resizeLeaseGeneration = lease.generation
            client.fire(message)
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func bell(source: TerminalView) { NSSound.beep() }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link) { NSWorkspace.shared.open(url) }
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let s = String(data: content, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(s, forType: .string)
            }
        }

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    }
}

/// The task's grid terminals: the recursive split tree with draggable
/// dividers (分割), or in tab mode (分頁) the same panes one at a time behind
/// a tab strip. Moving between the two rebuilds the terminal views once, like
/// a task switch (the daemon replays them); switching tabs never does.
struct TerminalGridView: View {
    @EnvironmentObject var session: TaskSession
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if let layout = session.machine.layout {
                // Trailing gutter comes from the 8pt divider handle, so the
                // grid↔notes gap matches every other 8pt margin.
                Group {
                    if session.machine.isTabMode {
                        TerminalTabsView(order: TerminalTabRules.order(layout))
                    } else {
                        LayoutNodeView(node: layout, path: [])
                    }
                }
                .padding(.leading, 8)
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "terminal")
                        .font(.system(size: 34))
                        .foregroundStyle(.quaternary)
                    Text("這個任務還沒有終端")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    NewPaneMenu(labelStyle: .button)
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// Tab mode: the strip, then every grid pane stacked in one frame with only
/// the selected one shown. The others stay built and attached — switching is
/// instant, scrollback stays, and every PTY keeps the one size — but they are
/// invisible, take no clicks (SwiftUI) and are hidden from AppKit drawing,
/// hit-testing and the keyboard (`TerminalHostView.visible`). The layout tree
/// only supplies the order; nothing here edits it.
private struct TerminalTabsView: View {
    @EnvironmentObject var session: TaskSession
    @EnvironmentObject var model: AppModel
    let order: [String]
    /// Every tab's note as a second line — one global switch.
    @AppStorage(PaneNoteRules.previewsKey) private var showNoteLines = PaneNoteRules.previewsDefault

    var body: some View {
        let selected = TerminalTabRules.selected(order: order, active: session.machine.activeTab)
        VStack(spacing: 4) {
            TerminalTabStrip(
                items: order.enumerated().map { index, id in
                    item(id, number: index + 1, selected: id == selected)
                },
                scale: model.uiScale,
                onSelect: { session.selectTab($0) },
                onRename: { id, typed, explicit in
                    session.renamePane(id, to: typed)
                    if explicit { session.returnKeyboardAfterRename(id) }
                },
                onRenameCancel: { session.returnKeyboardAfterRename($0) },
                onPickLabel: { session.setPaneLabel($0, team: $1) },
                onEditNote: { session.editPaneNote($0) },
                showNoteLines: showNoteLines,
                onToggleNoteLines: { showNoteLines.toggle() },
                // The ×: the same close as the pane ⋯ menu's 關閉.
                onClose: { id in
                    if let spec = session.spec(id) { session.closePane(spec) }
                },
                confirmClose: { id in
                    TerminalTabRules.closeNeedsConfirmation(live: model.paneLive[id] ?? .quiet,
                                                            activity: model.paneActivity[id]?.kind)
                },
                accessory: AnyView(ClosedTabsButton(scale: model.uiScale)),
                devTask: session.slug)
            ZStack {
                ForEach(order, id: \.self) { id in
                    let shown = id == selected
                    PaneContainerView(specID: id, visible: shown)
                        .opacity(shown ? 1 : 0)
                        .allowsHitTesting(shown)
                        .accessibilityHidden(!shown)
                        .zIndex(shown ? 1 : 0)
                }
            }
        }
    }

    private func item(_ id: String, number: Int, selected: Bool) -> TerminalTabItem {
        let spec = session.spec(id)
        return TerminalTabItem(id: id, number: number,
                               title: spec.map(PaneLabelRules.displayTitle) ?? "?",
                               info: model.paneRuntime[id],
                               aiOpen: model.paneActivity[id]?.kind == .ai,
                               live: model.paneLive[id] ?? .quiet,
                               selected: selected,
                               label: spec.flatMap(PaneLabelRules.label),
                               chip: spec.flatMap(PaneLabelRules.chip),
                               labelChoices: spec.map(model.paneLabelChoices) ?? [],
                               notePreview: spec.flatMap { PaneNoteRules.preview($0.note) },
                               noteLine: session.paneNoteLines[id])
    }
}

private struct LayoutNodeView: View {
    @EnvironmentObject var session: TaskSession
    let node: LayoutNode
    let path: [Bool]

    var body: some View {
        switch node {
        case .pane(let specID):
            PaneContainerView(specID: specID)
        case .split(let axis, let ratio, let a, let b):
            GeometryReader { geo in
                let horizontal = axis == "h"
                let total = horizontal ? geo.size.width : geo.size.height
                let first = max(60, total * ratio - 4)
                if horizontal {
                    HStack(spacing: 0) {
                        LayoutNodeView(node: a, path: path + [false]).frame(width: first)
                        DividerHandle(axis: axis, path: path, total: total)
                        LayoutNodeView(node: b, path: path + [true]).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    VStack(spacing: 0) {
                        LayoutNodeView(node: a, path: path + [false]).frame(height: first)
                        DividerHandle(axis: axis, path: path, total: total)
                        LayoutNodeView(node: b, path: path + [true]).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }
}

private struct DividerHandle: View {
    @EnvironmentObject var session: TaskSession
    let axis: String
    let path: [Bool]
    let total: CGFloat
    @State private var startRatio: Double?
    @State private var hovering = false

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .overlay(
                Capsule()
                    .fill(hovering || startRatio != nil ? Theme.accent.opacity(0.8) : Theme.text4.opacity(0.5))
                    .frame(width: axis == "h" ? 3 : 36, height: axis == "v" ? 3 : 36)
            )
            .frame(width: axis == "h" ? 10 : nil, height: axis == "v" ? 10 : nil)
            .contentShape(Rectangle())
            .onHover { h in
                hovering = h
                if h {
                    (axis == "h" ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                // .global：同 ColumnDividerHandle——把手隨拖動位移時，區域
                // 座標的 translation 會震盪，分隔線跳動且不跟手。
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { v in
                        if startRatio == nil { startRatio = session.ratio(at: path) }
                        guard total > 0 else { return }
                        let delta = Double((axis == "h" ? v.translation.width : v.translation.height) / total)
                        let next = min(0.9, max(0.1, (startRatio ?? 0.5) + delta))
                        session.setRatio(path: path, ratio: next)
                    }
                    .onEnded { _ in startRatio = nil }
            )
    }
}

struct PaneContainerView: View {
    @EnvironmentObject var session: TaskSession
    @EnvironmentObject var model: AppModel
    let specID: String
    /// false = a background tab in tab mode (see TerminalTabsView).
    var visible = true

    private var spec: PaneSpec? { session.spec(specID) }
    private var info: PaneInfo? { model.paneRuntime[specID] }
    /// 邊框高亮只屬於當前焦點區：點了筆記，terminal 的高亮就讓位。
    private var focused: Bool {
        session.focusedSpecID == specID && session.focusZone == .terminal
    }
    /// The pending "take the keyboard" request when it is this pane's. It
    /// expires so a terminal view rebuilt much later (a reconnect, coming
    /// back to the task) cannot pull the keyboard away from the notes.
    private var focusSerial: UInt64? {
        guard let request = session.terminalFocusRequest, request.specID == specID,
              request.expires > Date() else { return nil }
        return request.serial
    }
    /// 記到 AI Session 紀錄: the sheet (remark and/or picking a session) and
    /// the short confirmation shown in the header afterwards.
    @State private var recordRequest: RecordSessionRequest?
    @State private var recordFlash: String?
    /// The ⋯ menu's 重新命名…: the header's name is an inline field.
    @State private var renaming = false
    /// The pane's note as one line in the header — the tab strip's switch.
    @AppStorage(PaneNoteRules.previewsKey) private var showNoteLines = PaneNoteRules.previewsDefault

    /// The note line in this header: split mode, or a side pane in either
    /// mode. A tab-mode grid pane's line is on its tab already.
    private var headerNoteLine: String? {
        guard showNoteLines,
              !session.machine.isTabMode || spec?.location == "side" else { return nil }
        return session.paneNoteLines[specID]
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ZStack(alignment: .bottom) {
                if let info {
                    TerminalHostView(paneID: info.id, client: model.client,
                                     font: model.terminalFont,
                                     palette: model.ansiPalette ?? Theme.terminalAnsi,
                                     allowMouseModeRecovery:
                                         spec?.team?.caseInsensitiveCompare("opencode") == .orderedSame,
                                     visible: visible,
                                     focusSerial: focusSerial,
                                     onFocus: { session.focus(.terminal, spec: specID) })
                        .id("\(info.id):\(model.daemonConnectionGeneration)")
                        .padding(.leading, 6)
                        .padding(.top, 4)
                        .background(spec?.location == "side" ? Theme.terminalBGSide : Theme.terminalBG)
                } else {
                    notStarted
                }
                if let info, !info.running {
                    exitedBar(info)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.l, style: .continuous)
                .stroke(focused ? Theme.accent.opacity(0.55) : Theme.border,
                        lineWidth: focused ? 1.5 : 1)
        )
        .shadow(color: .black.opacity(0.30), radius: 10, y: 4)
        .padding(2)
        .contentShape(Rectangle())
        .onTapGesture { session.focus(.terminal, spec: specID) }
        .sheet(item: $recordRequest) { request in
            RecordSessionSheet(session: session, model: model, request: request) { result in
                recordRequest = nil
                if let result { showRecordFlash(result) }
            }
        }
    }

    /// The pane menu's 記到 AI Session 紀錄. A terminal that reported its
    /// session records in one click (no remark) or after the remark field;
    /// one that never did gets a pick-list instead of a guess.
    private func recordSession(_ spec: PaneSpec, withRemark: Bool) {
        let known = session.reportedSession(forPane: spec.id)
        if let known, !withRemark {
            showRecordFlash(session.recordSession(team: known.team, sid: known.sid, remark: ""))
            return
        }
        recordRequest = RecordSessionRequest(specID: spec.id, known: known, withRemark: withRemark)
    }

    private func showRecordFlash(_ result: TaskStore.SessionRecordResult) {
        let text: String
        switch result {
        case .added: text = "已記到 AI Session 紀錄"
        case .remarkUpdated: text = "已更新備註"
        case .alreadyRecorded: text = "已經在紀錄裡了"
        case .switchedBack: text = "已記一筆：切回這個 session"
        }
        withAnimation { recordFlash = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if recordFlash == text { withAnimation { recordFlash = nil } }
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            // Green = alive; teal + a slow ring = an AI CLI is open here;
            // red = the pane exited. The tab strip shows the same dot.
            PulseDot(pane: info, aiOpen: model.paneActivity[specID]?.kind == .ai)
            // The pane's name — the user's own if set (the tab shows the same)
            // — and the AI account it is marked with, unless that chip would
            // repeat the name or the account badge further along.
            if renaming, let spec {
                PaneTitleField(initial: PaneLabelRules.displayTitle(spec),
                               font: Theme.Fonts.ui(11 * model.uiScale, .semibold),
                               width: 180 * model.uiScale,
                               onCommit: { typed, explicit in
                                   renaming = false
                                   session.renamePane(spec.id, to: typed)
                                   if explicit { session.returnKeyboardAfterRename(spec.id) }
                               },
                               onCancel: {
                                   renaming = false
                                   session.returnKeyboardAfterRename(spec.id)
                               })
            } else {
                Text(spec.map(PaneLabelRules.displayTitle) ?? "?")
                    .font(Theme.Fonts.ui(11 * model.uiScale, .semibold))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
            }
            if let spec, let chip = PaneLabelRules.headerChip(spec) {
                PaneLabelChip(text: chip, team: PaneLabelRules.label(spec) ?? chip,
                              scale: model.uiScale)
            }
            // The pane has a note of its own: the mark's tooltip is its start,
            // a click opens it in the notes column (same as ⋯ → 編輯備註…).
            if let spec, let note = PaneNoteRules.preview(spec.note) {
                Button { session.editPaneNote(spec.id) } label: {
                    PaneNoteMark(preview: note, scale: model.uiScale)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if let sid = spec?.sessionID, spec?.kind == "ai" {
                Text(sid.prefix(8))
                    .font(Theme.Fonts.mono(9.5 * model.uiScale))
                    .foregroundStyle(Theme.text4)
                    .help(sid)
            }
            if let activity = model.paneActivity[specID], activity.kind == .service {
                Text("▶ \(activity.label) · \(activityDuration(activity.runningFor))")
                    .font(Theme.Fonts.mono(9.5 * model.uiScale, .semibold))
                    .foregroundStyle(Theme.good)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.good.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                    .help("這個終端在跑的長跑指令（dev server / DB / watcher）")
            }
            // Account badge, clickable: the pane's account as set (what a
            // restart launches), never a guess — a guess from the session's
            // file location went stale whenever another claude was run in the
            // pane. The menu marks what the pane is actually running, lets you
            // correct the account, or rebind the pane to the session it's
            // ACTUALLY running (fixes the task's grouping / attribution).
            if let spec, spec.kind == "ai" {
                let running = model.runningTeam(specID: spec.id)
                Menu {
                    Section("這個終端的帳號") {
                        ForEach(model.config.teams.filter { $0.kind == "claude" }) { t in
                            Button {
                                session.rebindPane(specID: spec.id, team: t.id, sid: nil)
                            } label: {
                                accountMenuLabel(t, chosen: t.id == spec.team, running: t.id == running)
                            }
                        }
                    }
                    let recents = model.recentSessions(cwd: Paths.expand(spec.cwd ?? model.config.defaultCwd))
                    if !recents.isEmpty {
                        Section("重新綁定到實際 session（近期）") {
                            ForEach(recents, id: \.sid) { r in
                                Button {
                                    session.rebindPane(specID: spec.id, team: r.team, sid: r.sid)
                                } label: {
                                    let mark = r.sid == spec.sessionID ? "● " : ""
                                    Text("\(mark)\(r.team) · \(r.sid.prefix(8))")
                                }
                            }
                        }
                    }
                } label: {
                    Text(spec.team ?? "?")
                        .font(Theme.Fonts.mono(9.5, .semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("點擊：改這個終端的帳號，或重新綁定到它實際在跑的 session")
            }
            if spec?.autoStart == true {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.orange)
                    .help("開任務時自動啟動")
            }
            if let recordFlash {
                Text(recordFlash)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Theme.accent.opacity(0.14), in: Capsule())
                    .transition(.opacity)
            }
            // A reopened tab: its conversation resumed, or not and why
            // (`TaskSession.reopen`).
            if let notice = session.reopenNotices[specID] {
                ReopenNoticeChip(notice: notice.notice, scale: model.uiScale) {
                    session.dismissReopenNotice(specID)
                }
            }
            // The note, in the header's free space: no height of its own, so
            // a note never resizes the terminal. It gives way first when the
            // pane is narrow (the name and badges keep their room); a click
            // opens it, like the mark.
            if let line = headerNoteLine, let spec {
                Button { session.editPaneNote(spec.id) } label: {
                    Text(line)
                        .font(Theme.Fonts.ui(10 * model.uiScale))
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 4)
                .layoutPriority(-1)
                .help("備註：\n\(PaneNoteRules.preview(spec.note) ?? line)")
            }
            Spacer()
            Menu {
                if let spec {
                    // The tab's right-click items, here too so split mode
                    // (and side panes) can name, annotate and label a pane.
                    PaneNameMenuItems(choices: model.paneLabelChoices(spec),
                                      onRename: { renaming = true },
                                      onEditNote: { session.editPaneNote(spec.id) },
                                      onPickLabel: { session.setPaneLabel(spec.id, team: $0) })
                    Divider()
                    // Side panes live outside the split tree — splitting one
                    // spawned an invisible pane parked in no layout.
                    if spec.location != "side" {
                        Button("向右分割") { session.splitPane(spec.id, axis: "h") }
                        Button("向下分割") { session.splitPane(spec.id, axis: "v") }
                        Divider()
                    }
                    if model.hasITerm2, let info, info.running {
                        Button("在 iTerm2 開啟（附掛）") { model.openPaneInITerm2(info) }
                        Divider()
                    }
                    Button("記到 AI Session 紀錄") { recordSession(spec, withRemark: false) }
                    Button("記到 AI Session 紀錄（加備註…）") { recordSession(spec, withRemark: true) }
                    Divider()
                    Button("重新啟動") { session.restartPane(spec) }
                    Toggle("開任務時自動啟動", isOn: Binding(
                        get: { spec.autoStart },
                        set: { _ in session.toggleAutoStart(spec) }
                    ))
                    Divider()
                    Button("關閉", role: .destructive) { session.closePane(spec) }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24)
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(Theme.headerStrip)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.border).frame(height: 1) }
    }

    private var notStarted: some View {
        VStack(spacing: 12) {
            Text(spec?.kind == "ai" ? "AI session 未啟動" : "終端未啟動")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            if let cmd = spec?.startCommand {
                Text(cmd)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .padding(.horizontal, 14)
            }
            Button {
                if let spec { session.restartPane(spec) }
            } label: {
                Label(spec?.sessionID != nil ? "啟動並續上對話" : "啟動", systemImage: "play.fill")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent.opacity(0.8))
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.terminalBG)
    }

    private func exitedBar(_ info: PaneInfo) -> some View {
        HStack(spacing: 10) {
            Text("已結束（exit \(info.exitCode.map(String.init) ?? "?")）")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Button("重新啟動") { if let spec { session.restartPane(spec) } }
                .controlSize(.small)
            Button("關閉") { if let spec { session.closePane(spec) } }
                .controlSize(.small)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
    }
}

/// One 記到 AI Session 紀錄 action that needs the sheet: a remark to type,
/// a session to pick (the terminal never reported one), or both.
struct RecordSessionRequest: Identifiable {
    let id = UUID()
    let specID: String
    /// The session the pane's hook reported; nil = let the user pick.
    let known: (team: String, sid: String)?
    let withRemark: Bool
}

/// Sheet for 記到 AI Session 紀錄: shows which session will be recorded (or a
/// pick-list when the terminal can't tell) and, when it is already listed,
/// what recording it does, plus the optional remark field. Return records,
/// Esc cancels.
struct RecordSessionSheet: View {
    @ObservedObject var session: TaskSession
    @ObservedObject var model: AppModel
    let request: RecordSessionRequest
    /// nil = cancelled.
    let onDone: (TaskStore.SessionRecordResult?) -> Void

    @State private var remark = ""
    /// The user typed in the remark field — stop prefilling it.
    @State private var remarkEdited = false
    @State private var picked: String?
    @State private var finished = false
    @FocusState private var remarkFocused: Bool

    private var candidates: [(team: String, sid: String, at: Date?)] {
        request.known == nil ? session.sessionCandidates(forPane: request.specID) : []
    }

    private var target: (team: String, sid: String)? {
        if let known = request.known { return known }
        let list = candidates
        if let picked, let c = list.first(where: { $0.sid == picked }) { return (c.team, c.sid) }
        return list.first.map { ($0.team, $0.sid) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.withRemark ? "記到 AI Session 紀錄（加備註）" : "記到 AI Session 紀錄")
                .font(.headline)
            if let known = request.known {
                Text("\(known.team) · \(known.sid)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else {
                picker
            }
            if let outcome = outcomeHint {
                Text(outcome)
                    .font(Theme.Fonts.ui(11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if request.withRemark {
                TextField("備註（例如：拆 PR 的討論）", text: Binding(
                    get: { remark },
                    set: { remark = $0; remarkEdited = true }
                ))
                .textFieldStyle(.roundedBorder)
                .focused($remarkFocused)
                .onSubmit { save() }
            }
            HStack {
                Spacer()
                Button("取消") { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("記錄") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear {
            prefillRemark()
            if request.withRemark { remarkFocused = true }
        }
        .onChange(of: target?.sid) { _ in prefillRemark() }
    }

    @ViewBuilder private var picker: some View {
        let list = candidates
        if list.isEmpty {
            Text("認不出這個終端在跑哪個 session（可能是這次改版前開的終端），這個資料夾最近也沒有 session 可選。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("認不出這個終端在跑哪個 session（可能是這次改版前開的終端，重新啟動後就認得了）。選一個：")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(list, id: \.sid) { c in
                        let selected = c.sid == target?.sid
                        Button {
                            picked = c.sid
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(selected ? Theme.accent : .secondary)
                                Text("\(c.team) · \(c.sid.prefix(8))")
                                    .font(.system(size: 11.5, design: .monospaced))
                                Spacer()
                                Text(c.at.map { Self.whenFormatter.string(from: $0) } ?? "這個終端啟動時的 session")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .background(selected ? Theme.accent.opacity(0.12) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 220)
        }
    }

    private static let whenFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    /// What 記錄 does to an already-listed session (`TaskStore.recordSession`),
    /// so the sheet never implies an edit that won't happen. nil when the
    /// session isn't listed yet: it is simply added.
    private var outcomeHint: String? {
        guard let sid = target?.sid else { return nil }
        switch TaskStore.sessionPosition(session.noteText, sid: sid) {
        case .latest:
            return request.withRemark
                ? "這是紀錄最後一筆（正在用的 session），備註會改在這一筆。"
                : "這是紀錄最後一筆（正在用的 session），不會重複記。"
        case .earlier:
            return "這個 session 上面記過：會在最下面再記一筆（切回），上面那筆和它的備註不動。"
        case .notListed:
            return nil
        }
    }

    /// Recording the session in use (the manifest's last record) edits that
    /// line, so the field starts from its remark. Any other session gets a
    /// new line (a switch back, or its first), so the field starts empty.
    private func prefillRemark() {
        guard request.withRemark, !remarkEdited, let sid = target?.sid else { return }
        let text = session.noteText
        remark = TaskStore.sessionPosition(text, sid: sid) == .latest
            ? TaskStore.sessionRecords(text).last?.remark ?? ""
            : ""
    }

    private func save() {
        guard let target else { return }
        finish(session.recordSession(team: target.team, sid: target.sid,
                                     remark: request.withRemark ? remark : ""))
    }

    private func finish(_ result: TaskStore.SessionRecordResult?) {
        guard !finished else { return } // Return can reach both onSubmit and the default button
        finished = true
        onDone(result)
    }
}
