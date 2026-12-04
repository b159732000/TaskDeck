import AppKit
import Foundation
import SwiftUI
import TaskDeckCore

/// How the dev driver presses a SwiftUI button. SwiftUI builds its
/// accessibility tree only for an assistive client: looked at from inside the
/// app, only AppKit-backed controls (menus, the search field, the sidebar
/// list) are there, never a `.plain` Button such as a tab's ×. So a button that
/// should be drivable registers the very action it runs, under its
/// accessibility label (`devPressTarget`) — and only while a driver run has
/// named its task (`task`, always a test task), so nothing of James's tasks
/// ever registers.
@MainActor
enum DevPresses {
    /// The test task the current run drives; nil = nothing registers.
    static var task: String?
    private static var actions: [String: (token: UUID, action: () -> Void)] = [:]

    static func register(_ label: String, task: String?, token: UUID, action: @escaping () -> Void) {
        guard let task, task == self.task else { return }
        actions[label] = (token, action)
    }

    static func unregister(_ label: String, token: UUID) {
        if actions[label]?.token == token { actions[label] = nil }
    }

    /// Run the action registered under `label`; false = none.
    static func press(_ label: String) -> Bool {
        guard let entry = actions[label] else { return false }
        entry.action()
        return true
    }

    static var labels: [String] { actions.keys.sorted() }

    static func reset() {
        task = nil
        actions.removeAll()
    }
}

private struct DevPressTarget: ViewModifier {
    let label: String
    let task: String?
    let action: () -> Void
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { DevPresses.register(label, task: task, token: token, action: action) }
            .onDisappear { DevPresses.unregister(label, token: token) }
    }
}

extension View {
    /// Make this button pressable by the dev driver (`DevPresses`): `action`
    /// must be the button's own.
    func devPressTarget(_ label: String, task: String?, action: @escaping () -> Void) -> some View {
        modifier(DevPressTarget(label: label, task: task, action: action))
    }
}

/// Developer aid beside SnapshotService: drives the running GUI from a request
/// file, so an AI session can try a flow end to end — a tab's ×, the 已關閉
/// list — with no Accessibility or Screen Recording grant, no mouse, no
/// keyboard focus taken.
///
///     <App Support>/TaskDeck/snapshots/drive.json   {"steps": [{"op": …}, …]}
///     → <App Support>/TaskDeck/snapshots/drive-result.json
///
/// Ops: `newTask {name}`, `select {task}` / `restoreSelection`, `tabMode
/// {task, on}`, `addShell {task, name?, cwd?, note?}`, `press {label}`,
/// `reopenLast {task}` (what ⇧⌘T runs), `labels`, `state {task}`, `deleteTask
/// {task}`, `wait {seconds}`. `press` runs a button's own action by its
/// accessibility label: a SwiftUI button of the selected test task through
/// `DevPresses`, an AppKit control through accessibility.
///
/// It only ever touches a task whose name starts with `prefix`, and presses
/// only while the main window shows such a task: James's tasks are out of its
/// reach. A failed step stops the run; every run ends with the main window
/// back on the task it showed.
@MainActor
final class DevDriver {
    static let shared = DevDriver()
    static let prefix = "JamesDesk 測試"

    private var running = false
    /// The main window's task before the first `select` (`restoreSelection`).
    private var savedSelection: String??

    private static var requestFile: URL { SnapshotService.directory.appendingPathComponent("drive.json") }
    private static var resultFile: URL { SnapshotService.directory.appendingPathComponent("drive-result.json") }

    /// Write the request next to it and rename it into place: a copy still
    /// being written reads as half a file (it is tried again once, 0.3 s on).
    func consume(retry: Bool = true) {
        guard !running, let model = AppDelegate.model else { return }
        let url = Self.requestFile
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let data = try? Data(contentsOf: url)
        guard let data,
              let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let steps = request["steps"] as? [[String: Any]] else {
            if retry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.consume(retry: false)
                }
                return
            }
            try? FileManager.default.removeItem(at: url)
            write([["op": "parse", "ok": false, "detail": "expected {\"steps\": [...]}"]])
            return
        }
        try? FileManager.default.removeItem(at: url)
        running = true
        Task { @MainActor in
            var results: [[String: Any]] = []
            for step in steps {
                var result = await self.run(step, model: model)
                result["op"] = step["op"] ?? "?"
                results.append(result)
                if result["ok"] as? Bool != true { break }
            }
            // A run never leaves the main window on a test task, failed or not.
            if let saved = self.savedSelection {
                model.selection = saved
                self.savedSelection = nil
                results.append(["op": "restoreSelection (end of run)", "ok": true, "selection": saved ?? ""])
            }
            DevPresses.reset()
            self.write(results)
            self.running = false
        }
    }

    private func write(_ results: [[String: Any]]) {
        let stamped: [String: Any] = ["at": Date().timeIntervalSince1970, "results": results]
        guard let data = try? JSONSerialization.data(withJSONObject: stamped,
                                                     options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: Self.resultFile, options: .atomic)
    }

    private func fail(_ detail: String) -> [String: Any] { ["ok": false, "detail": detail] }

    private func run(_ step: [String: Any], model: AppModel) async -> [String: Any] {
        let op = step["op"] as? String ?? ""
        /// The step's task, when it is a test task that exists.
        var testTask: String? {
            guard let task = step["task"] as? String, task.hasPrefix(Self.prefix),
                  model.tasks.contains(where: { $0.id == task }) else { return nil }
            return task
        }
        switch op {
        case "wait":
            let seconds = min(30, max(0, step["seconds"] as? Double ?? 1))
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return ["ok": true]
        case "newTask":
            guard let name = step["name"] as? String, name.hasPrefix(Self.prefix) else {
                return fail("a test task's name starts with \(Self.prefix)")
            }
            let slug = model.store.create(named: name)
            model.rescan()
            return ["ok": slug.hasPrefix(Self.prefix), "task": slug]
        case "select":
            guard let task = testTask else { return fail("not a test task") }
            if savedSelection == nil { savedSelection = .some(model.selection) }
            // Its buttons register as they appear (`DevPresses`).
            DevPresses.task = task
            model.selection = task
            return ["ok": true]
        case "reopenLast":
            // What ⇧⌘T runs for the key window's task.
            guard let task = testTask else { return fail("not a test task") }
            let session = model.session(task)
            guard let top = session.closedTabs.first else { return fail("nothing closed") }
            session.reopenLastClosedTab()
            return ["ok": true, "reopened": top.title]
        case "restoreSelection":
            guard let saved = savedSelection else { return ["ok": true, "detail": "nothing to restore"] }
            model.selection = saved
            savedSelection = nil
            return ["ok": true, "selection": saved ?? ""]
        case "tabMode":
            guard let task = testTask else { return fail("not a test task") }
            model.session(task).setTabMode(step["on"] as? Bool ?? true)
            return ["ok": true]
        case "addShell":
            guard let task = testTask else { return fail("not a test task") }
            var spec = PaneSpec(title: "shell", kind: "shell")
            spec.customTitle = step["name"] as? String
            spec.cwd = step["cwd"] as? String
            spec.note = step["note"] as? String
            model.session(task).addDriverPane(spec)
            return ["ok": true, "spec": spec.id]
        case "press":
            guard let label = step["label"] as? String else { return fail("no label") }
            guard let shown = model.selection, shown.hasPrefix(Self.prefix) else {
                return fail("the main window does not show a test task")
            }
            // A SwiftUI button of the test task, by the action it registered;
            // else an AppKit control, by accessibility.
            if DevPresses.press(label) { return ["ok": true, "via": "button action"] }
            guard let element = find(label) else {
                return ["ok": false, "detail": "nothing labelled \(label)",
                        "registered": DevPresses.labels, "labels": labels(limit: 400)]
            }
            return ["ok": element.accessibilityPerformPress(), "via": "accessibility"]
        case "labels":
            guard let shown = model.selection, shown.hasPrefix(Self.prefix) else {
                return fail("the main window does not show a test task")
            }
            return ["ok": true, "labels": labels(limit: 600)]
        case "state":
            guard let task = testTask else { return fail("not a test task") }
            return ["ok": true, "state": state(model.session(task), model: model)]
        case "deleteTask":
            guard let task = testTask else { return fail("not a test task") }
            if model.selection == task, let saved = savedSelection {
                model.selection = saved
                savedSelection = nil
            }
            model.deleteTask(task)
            return ["ok": !model.tasks.contains { $0.id == task }]
        default:
            return fail("unknown op \(op)")
        }
    }

    // MARK: - Buttons, by accessibility label

    /// The main window, then the app's open popovers.
    private func windows() -> [NSWindow] {
        var out: [NSWindow] = []
        if let main = WindowRoles.window(WindowRoleRules.main) { out.append(main) }
        out += NSApp.windows.filter {
            $0.isVisible && String(describing: type(of: $0)).contains("Popover")
        }
        return out
    }

    private func find(_ label: String) -> NSAccessibilityProtocol? {
        for window in windows() {
            if let found = search(window, label: label, depth: 0) { return found }
        }
        return nil
    }

    private static let labelSelector = NSSelectorFromString("accessibilityLabel")
    private static let childrenSelector = NSSelectorFromString("accessibilityChildren")

    private func children(_ element: Any) -> [Any] {
        guard let ax = element as? NSAccessibilityProtocol, let object = element as? NSObject,
              object.responds(to: Self.childrenSelector) else { return [] }
        return ax.accessibilityChildren() ?? []
    }

    private func label(_ element: Any) -> String? {
        guard let ax = element as? NSAccessibilityProtocol, let object = element as? NSObject,
              object.responds(to: Self.labelSelector) else { return nil }
        return ax.accessibilityLabel()
    }

    private func search(_ element: Any, label wanted: String, depth: Int) -> NSAccessibilityProtocol? {
        guard depth < 80 else { return nil }
        if label(element) == wanted, let ax = element as? NSAccessibilityProtocol,
           (element as? NSObject)?.responds(to: NSSelectorFromString("accessibilityPerformPress")) == true {
            return ax
        }
        for child in children(element) {
            if let found = search(child, label: wanted, depth: depth + 1) { return found }
        }
        return nil
    }

    private func labels(limit: Int) -> [String] {
        var out: [String] = []
        func walk(_ element: Any, _ depth: Int) {
            guard depth < 80, out.count < limit else { return }
            if let text = label(element), !text.isEmpty { out.append(text) }
            for child in children(element) { walk(child, depth + 1) }
        }
        for window in windows() { walk(window, 0) }
        return out
    }

    // MARK: - What a test task looks like now

    private func state(_ session: TaskSession, model: AppModel) -> [String: Any] {
        [
            "panes": session.machine.panes.map { spec -> [String: Any] in
                [
                    "id": spec.id, "title": spec.title, "name": PaneLabelRules.displayTitle(spec),
                    "kind": spec.kind, "team": spec.team ?? "", "sessionID": spec.sessionID ?? "",
                    "cwd": spec.cwd ?? "", "note": spec.note ?? "", "location": spec.location ?? "",
                    "command": spec.startCommand ?? "",
                    "running": model.paneRuntime[spec.id]?.running == true,
                ]
            },
            "tabOrder": session.tabOrder,
            "selectedTab": session.selectedTab ?? "",
            "closedTabs": session.closedTabs.map { item -> [String: Any] in
                ["title": item.title, "stamp": item.stamp, "source": item.entry == nil ? "note" : "archive",
                 "sid": item.conversation?.sid ?? "", "note": item.note ?? ""]
            },
            "notices": session.reopenNotices.mapValues { $0.notice.short },
            "archiveFile": session.closedArchiveFile?.path ?? "",
            "section": PaneLog.readable(session.noteText) ?? "",
            "reopenTitle": session.tabsMenu.reopenTitle ?? "",
        ]
    }
}
