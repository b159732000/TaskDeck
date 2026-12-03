import Foundation
import TaskDeckCore

/// Keeps the vault's read-only copy of each task's pane notes in step
/// (`PaneNoteExport`, James 2026-12-03). The main thread only takes a snapshot
/// of the (value-type) machine state; every read and write of the vault runs
/// on one serial queue, in the order it was asked for — so a launch sync and
/// a later edit can never land out of order. Nothing here writes anything else
/// into the vault, and nothing runs git.
@MainActor
final class PaneNoteExporter {
    /// After a machine-state save (itself 0.5 s after the last keystroke): a
    /// burst of typing writes the vault once.
    static let delay: TimeInterval = 2

    private let tasksDir: URL
    private let queue = DispatchQueue(label: "app.taskdeck.pane-note-export", qos: .utility)
    private var pending: [ObjectIdentifier: DispatchWorkItem] = [:]
    /// What each session last handed the queue: a save that changed nothing
    /// the copy shows (a tab switch, a divider drag) costs no file access.
    private var lastExported: [ObjectIdentifier: Snapshot] = [:]

    private struct Snapshot: Equatable {
        let slug: String
        let title: String
        let sections: [PaneNoteExport.Section]
    }

    init(tasksDir: URL) {
        self.tasksDir = tasksDir
    }

    /// At launch: every task once, then the copies of tasks that are gone.
    func syncAll(tasks: [(slug: String, title: String)]) {
        let dir = tasksDir
        queue.async {
            for task in tasks {
                // Unreadable machine state: leave that task's copy as it is.
                guard let machine = PaneNoteExport.machineState(slug: task.slug) else { continue }
                Self.report(PaneNoteExport.sync(slug: task.slug, title: task.title,
                                                machine: machine, tasksDir: dir), task.slug)
            }
            let removed = PaneNoteExport.removeOrphans(keeping: Set(tasks.map(\.slug)), tasksDir: dir)
            if !removed.isEmpty {
                NSLog("TaskDeck: pane-note copies of gone tasks removed: \(removed)")
            }
        }
    }

    /// A machine-state save: the task's copy a moment later.
    func schedule(_ session: TaskSession) {
        let key = ObjectIdentifier(session)
        pending[key]?.cancel()
        let item = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session else { return }
            self.pending[key] = nil
            self.export(session)
        }
        pending[key] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay, execute: item)
    }

    /// Now, if one is pending: quit, rename, delete.
    func flush(_ session: TaskSession) {
        guard let item = pending.removeValue(forKey: ObjectIdentifier(session)) else { return }
        item.cancel()
        export(session)
    }

    /// A task renamed: the copy moves with it, nothing stays under the old
    /// name. `machine` nil = the task has no open session; read it from disk.
    func renamed(from old: String, to new: String, title: String,
                 machine: TaskMachineState?, session: TaskSession?) {
        if let session {
            pending.removeValue(forKey: ObjectIdentifier(session))?.cancel()
            lastExported[ObjectIdentifier(session)] = nil
        }
        let dir = tasksDir
        queue.async {
            guard let machine = machine ?? PaneNoteExport.machineState(slug: new) else {
                PaneNoteExport.remove(slug: old, tasksDir: dir)
                return
            }
            PaneNoteExport.rename(from: old, to: new, title: title, machine: machine, tasksDir: dir)
        }
    }

    /// A task deleted: its copy goes too.
    func removed(slug: String, session: TaskSession?) {
        if let session {
            pending.removeValue(forKey: ObjectIdentifier(session))?.cancel()
            lastExported[ObjectIdentifier(session)] = nil
        }
        let dir = tasksDir
        queue.async { PaneNoteExport.remove(slug: slug, tasksDir: dir) }
    }

    /// Quit: wait for what is queued (a few small files at most).
    func drain() {
        queue.sync {}
    }

    private func export(_ session: TaskSession) {
        guard !session.deleted else { return }
        let slug = session.slug
        let machine = session.machine
        let snapshot = Snapshot(slug: slug,
                                title: session.app.tasks.first { $0.id == slug }?.title ?? slug,
                                sections: PaneNoteExport.sections(machine))
        let key = ObjectIdentifier(session)
        guard lastExported[key] != snapshot else { return }
        lastExported[key] = snapshot
        let dir = tasksDir
        queue.async {
            Self.report(PaneNoteExport.sync(slug: snapshot.slug, title: snapshot.title,
                                            machine: machine, tasksDir: dir), snapshot.slug)
        }
    }

    nonisolated private static func report(_ outcome: PaneNoteExport.Outcome, _ slug: String) {
        switch outcome {
        case .foreign:
            NSLog("TaskDeck: pane-note copy for \(slug) not written — a file JamesDesk did not write is in the way")
        case .failed:
            NSLog("TaskDeck: pane-note copy for \(slug) could not be written or removed")
        case .written, .unchanged, .removed, .nothing:
            break
        }
    }
}
