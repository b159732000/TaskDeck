// `taskdeck-selftest --reopen-dry-run [task…]`: what 已關閉 would list on this
// Mac and what reopening each row would do — resume or not and why, the
// directory, the command typed — read off the real config, task notes,
// archives, machine states and transcripts. It changes nothing and starts
// nothing: no claude is run, no file written.
import CryptoKit
import Foundation
import TaskDeckCore

/// This Mac's 分頁紀錄 id, as the GUI's MachineIdentity works it out.
private func thisMacID() -> String? {
    var uuid = [UInt8](repeating: 0, count: 16)
    var wait = timespec(tv_sec: 0, tv_nsec: 0)
    let status = uuid.withUnsafeMutableBufferPointer { gethostuuid($0.baseAddress, &wait) }
    guard status == 0, uuid.contains(where: { $0 != 0 }) else { return nil }
    return SHA256.hash(data: Data(uuid)).prefix(4).map { String(format: "%02x", $0) }.joined()
}

func runReopenDryRun(only: [String]) -> Int32 {
    let fm = FileManager.default
    let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TaskDeck", isDirectory: true)
    guard let data = try? Data(contentsOf: support.appendingPathComponent("config.json")),
          let config = try? JSONDecoder().decode(AppConfig.self, from: data) else {
        print("dry run: cannot read config.json")
        return 1
    }
    guard let mac = thisMacID() else {
        print("dry run: no host UUID")
        return 1
    }
    let tasksDir = config.tasksDirURL
    let machineDir = support.appendingPathComponent("tasks", isDirectory: true)
    let archiveDir = support.appendingPathComponent("closed-tabs", isDirectory: true)
    let reportsDir = support.appendingPathComponent("pane-sessions", isDirectory: true)
    let slugs = ((try? fm.contentsOfDirectory(atPath: tasksDir.path)) ?? [])
        .filter { $0.hasSuffix(".md") }.map { String($0.dropLast(3)) }.sorted()
    let states = slugs.map { slug in
        (slug: slug, machine: PaneLog.machineState(slug: slug, directory: machineDir) ?? TaskMachineState())
    }
    print("dry run: mac:\(mac), \(slugs.count) task notes, default cwd \(config.defaultCwd)")
    print("(nothing is started or written; a report counts as running)\n")
    var rows = 0
    for slug in slugs where only.isEmpty || only.contains(slug) {
        guard let text = try? String(contentsOf: tasksDir.appendingPathComponent(slug + ".md"), encoding: .utf8)
        else { continue }
        let key = TaskStore.frontmatter(text)["id"] ?? ""
        let archive = key.isEmpty ? ClosedTabs.Archive()
            : (ClosedTabs.load(taskKey: key, directory: archiveDir) ?? ClosedTabs.Archive())
        let items = ClosedTabs.items(archive: archive, noteText: text, machineID: mac, teams: config.teams)
        guard !items.isEmpty else { continue }
        print("== \(slug)  (archive entries \(archive.entries.count))")
        for item in items {
            rows += 1
            let source = item.entry == nil ? "note record" : "archive"
            print("  #### \(item.title)\(item.account.map { " · \($0)" } ?? "")  closed \(item.stamp)  [\(source)]")
            if let line = item.noteLine { print("       note: \(line)") }
            if let sid = item.conversation?.sid,
               let open = ClosedTabs.openTab(
                   sid: sid, tasks: states,
                   reported: { PaneSessionFiles.read(directory: reportsDir, paneID: $0)?.sid },
                   running: { _ in true }) {
                print("       ALREADY OPEN in 「\(open.title)」 (\(open.task)) → a click shows that tab")
                continue
            }
            let plan = ClosedTabs.plan(item, teams: config.teams, defaultCwd: config.defaultCwd,
                                       transcript: ClosedTabs.findTranscript)
            print("       outcome: \(plan.outcome)")
            print("       preview: \(ClosedTabs.preview(plan.outcome))")
            print("       cwd:     \(Paths.expand(plan.spec.cwd ?? config.defaultCwd))")
            print("       command: \(plan.command ?? "(none — a plain shell)")")
            if let fresh = plan.freshSession {
                print("       records: \(fresh.team ?? "?") \(fresh.sid) in AI Session 紀錄 first")
            }
            print("       notice:  \(ClosedTabs.notice(plan).short)")
        }
        print("")
    }
    print("dry run: \(rows) row(s)")
    return 0
}
