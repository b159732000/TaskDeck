// Self-checks for the task note's 分頁紀錄 section (TaskDeckCore/PaneLog.swift):
// what it lists, where it goes, that nothing outside it moves, that closed
// records are only ever added, the task note editor that never shows it, and
// two Macs writing the same note. Called from main.swift.
import Foundation
import TaskDeckCore

/// `check`, printing both strings when they differ.
private func checkSame(_ name: String, _ actual: String?, _ expected: String?) {
    check(name, actual == expected)
    if actual != expected {
        print("     expected: \(String(reflecting: expected))")
        print("     actual:   \(String(reflecting: actual))")
    }
}

/// This Mac's 進行中 block (markers included) as it stands in `text`.
private func liveBlockText(_ text: String, _ id: String) -> String? {
    let lines = text.components(separatedBy: "\n")
    guard let begin = lines.firstIndex(of: PaneLog.liveBegin(id)),
          let end = lines[begin...].firstIndex(of: PaneLog.liveEndMarker) else { return nil }
    return lines[begin ... end].joined(separator: "\n")
}

/// `git merge-file -p ours base theirs`: the merged text and the number of
/// conflicts; nil when git is not there.
private func gitMerge(base: String, ours: String, theirs: String) -> (conflicts: Int32, text: String)? {
    let git = "/usr/bin/git"
    guard FileManager.default.isExecutableFile(atPath: git) else { return nil }
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("taskdeck-selftest-merge-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let files = [("ours.md", ours), ("base.md", base), ("theirs.md", theirs)].map { name, text in
        let url = dir.appendingPathComponent(name)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = ["merge-file", "-p"] + files
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

func runPaneLogChecks() {
    let mac = PaneLog.Machine(id: "a1b2c3d4", name: "James MBP14")
    let other = PaneLog.Machine(id: "e5f6a7b8", name: "James MBP16")
    let teams = [
        TeamDef(id: "claude", label: "Claude", kind: "claude", configDir: "~/.claude"),
        TeamDef(id: "claude-ext2", label: "Ext2", kind: "claude", configDir: "~/.claude-ext2"),
        TeamDef(id: "claude-eng", label: "Eng", kind: "claude", configDir: "~/.claude-eng"),
    ]
    let sidExt2 = "89f24795-8c23-4ac0-b369-843b3f34c629"
    let sidHarry = "cc6d83d1-c30e-466b-bc96-e9f7f124f0d4"
    let sidHand = "4f1c2a3b-0000-4000-8000-000000000001"

    // Agent 遊戲 as James has it (2026-12-03): claude started by hand in shell
    // tabs labelled with their account, one launched AI tab, a plain shell,
    // and a side pane whose note looks like markup.
    let tabShell = PaneSpec(id: "T1", title: "shell", kind: "shell",
                            customTitle: "換角併發 & 小遊戲接入 Christmas 頁", teamLabel: "claude-ext2",
                            note: "2612031745 扣費檢查已上線，併發 all in 中")
    let tabAI = PaneSpec(id: "T2", title: "claude", kind: "ai", team: "claude",
                         sessionID: sidHarry.uppercased(), extraArgs: "--dangerously-skip-permissions",
                         customTitle: "Harry 聖誕遊戲多語言", note: "all in 中")
    let tabPlain = PaneSpec(id: "T3", title: "shell", kind: "shell")
    let tabHand = PaneSpec(id: "T4", title: "shell", kind: "shell", customTitle: "手動 claude")
    let tabSide = PaneSpec(id: "S1", title: "shell", kind: "shell", location: "side",
                           note: "\ntail -f log\n\n## 不是標題\n---\n- 不是 session\n\n")
    var state = TaskMachineState()
    state.panes = [tabSide, tabShell, tabAI, tabPlain, tabHand]
    // Tab order T2, T1, T3, T4 — not the spec order.
    state.layout = .split(axis: "h", ratio: 0.5, a: .pane("T2"),
                          b: .split(axis: "v", ratio: 0.5, a: .pane("T1"),
                                    b: .split(axis: "h", ratio: 0.5, a: .pane("T3"), b: .pane("T4"))))
    let reports: [String: PaneSessionFiles.Record] = [
        "T1": .init(sid: sidExt2, configDir: "~/.claude-ext2", ts: .distantPast),
        "T4": .init(sid: sidHand, configDir: "", ts: .distantPast),
    ]
    func entries(_ machine: TaskMachineState) -> [PaneLog.Entry] {
        PaneLog.entries(machine) { PaneLog.conversation($0, report: reports[$0.id], teams: teams) }
    }
    let live = entries(state)

    check("分頁紀錄 entries: tab order then side panes; a plain shell without a note is left out",
          live.map(\.title) == ["Harry 聖誕遊戲多語言", "換角併發 & 小遊戲接入 Christmas 頁", "手動 claude", "shell"]
          && live.map(\.side) == [false, false, false, true])
    check("分頁紀錄 entries: the tab's own account label, hidden only where it repeats the name",
          live.map(\.account) == ["claude", "claude-ext2", nil, nil])
    check("分頁紀錄 entries: the conversation a tab reported (account from its config dir), else the AI tab's launch id",
          live.map(\.conversation) == [
              PaneLog.Conversation(team: "claude", sid: sidHarry),
              PaneLog.Conversation(team: "claude-ext2", sid: sidExt2),
              PaneLog.Conversation(team: "claude", sid: sidHand),
              nil,
          ])
    check("分頁紀錄 entries: a note verbatim minus blank lines at its ends; a blank note is none",
          live[3].note == "tail -f log\n\n## 不是標題\n---\n- 不是 session"
          && PaneLog.body(" \n\t\n") == nil && PaneLog.body(nil) == nil)
    check("分頁紀錄 entries: an AI tab and a tab that reported a conversation count without a note",
          PaneLog.entry(tabPlain, conversation: nil) == nil
          && PaneLog.entry(PaneSpec(id: "A", title: "claude-eng", kind: "ai", team: "claude-eng"),
                           conversation: nil)?.title == "claude-eng"
          && PaneLog.entry(tabPlain, conversation: .init(team: "claude", sid: sidHand)) != nil)
    check("分頁紀錄 entries: an unknown config dir falls back to the AI tab's team, else its label",
          PaneLog.conversation(tabAI, report: .init(sid: sidHand, configDir: "/nowhere", ts: .distantPast),
                               teams: teams)?.team == "claude"
          && PaneLog.conversation(tabShell, report: .init(sid: sidHand, configDir: "/nowhere", ts: .distantPast),
                                  teams: teams)?.team == "claude-ext2")

    let note = """
    ---
    status: active
    id: 0b7c2a3e-1111-4222-8333-944455556666
    ---

    # Agent 遊戲

    - 2612031745 claude-ext2 \(sidExt2)

    ---

    ## 狀態

    - 2612031745 扣費檢查已上線

    自由筆記，**粗體**也在

    """
    let block = """
    <!-- JamesDesk 進行中 開始 mac:a1b2c3d4 -->
    ### 進行中 · James MBP14
    #### Harry 聖誕遊戲多語言 · claude
    > all in 中

    對話：claude \(sidHarry)

    #### 換角併發 & 小遊戲接入 Christmas 頁 · claude-ext2
    > 2612031745 扣費檢查已上線，併發 all in 中

    對話：claude-ext2 \(sidExt2)

    #### 手動 claude
    對話：claude \(sidHand)

    #### shell · 側欄
    > tail -f log
    >
    > ## 不是標題
    > ---
    > - 不是 session
    <!-- JamesDesk 進行中 結束 -->
    """
    let applied = PaneLog.apply(note, machine: mac, live: live)
    checkSame("分頁紀錄 section: appended at the end of the note after a blank line, the note before it byte for byte",
              applied,
              note + "\n## 分頁紀錄\n" + PaneLog.notice + "\n\n" + block + "\n\n" + PaneLog.endMarker + "\n")
    checkSame("分頁紀錄 section: the heading and notice read as the brief asked",
              PaneLog.notice,
              "<!-- JamesDesk 維護：「進行中」會自動更新，要改請在 JamesDesk 的分頁備註裡改；「已關閉」是關分頁時留下的紀錄，可以直接改。每台 Mac 各記各的。 -->")
    check("分頁紀錄 section: the same tabs again change nothing",
          PaneLog.apply(applied, machine: mac, live: live) == applied)
    check("分頁紀錄 section: a task with no tab note (and no closed record) never gets one",
          PaneLog.apply(note, machine: mac, live: live.map {
              PaneLog.Entry(title: $0.title, account: $0.account, side: $0.side, note: nil,
                            conversation: $0.conversation)
          }) == note
          && PaneLog.apply(note, machine: mac, live: []) == note)

    // Quoted notes never look like the note's own structure: nothing else
    // that reads the note sees anything new.
    let bare = "# 沒有清單的任務\n\n自由筆記\n"
    let bareApplied = PaneLog.apply(bare, machine: mac, live: live)
    check("分頁紀錄 section: the AI Session 紀錄, 狀態 log, title and frontmatter read as before",
          TaskStore.manifestLines(applied) == TaskStore.manifestLines(note)
          && TaskStore.sessionRecords(applied) == TaskStore.sessionRecords(note)
          && TaskStore.statusHistory(applied) == TaskStore.statusHistory(note)
          && TaskStore.h1(applied) == "Agent 遊戲"
          && TaskStore.frontmatter(applied) == TaskStore.frontmatter(note)
          && ResourceOps.parse(applied).count == ResourceOps.parse(note).count)
    check("分頁紀錄 section: a note's `---` and `- ` lines are no AI Session block in a note without one",
          TaskStore.manifestLines(bareApplied).isEmpty
          && TaskStore.appendSessionLine(bareApplied, line: "- 2612041000 claude \(sidHand)")
              .hasSuffix(PaneLog.editorSplit(bareApplied)!.section))
    let statusAfter = TaskStore.prependStatusLog(applied, entry: "2612041000 新狀態")
    let recordAfter = TaskStore.recordSession(applied, team: "claude", sid: sidHand).text
    check("分頁紀錄 section: a status line or a session record leaves the section as it was",
          PaneLog.editorSplit(statusAfter)?.section == PaneLog.editorSplit(applied)?.section
          && PaneLog.editorSplit(recordAfter)?.section == PaneLog.editorSplit(applied)?.section
          && TaskStore.statusHistory(statusAfter).first == "2612041000 新狀態")
    check("分頁紀錄 section: status writes and section writes commute (setLatestStatus while 進行中 updates)",
          TaskStore.prependStatusLog(PaneLog.apply(note, machine: mac, live: live), entry: "x")
              == PaneLog.apply(TaskStore.prependStatusLog(note, entry: "x"), machine: mac, live: live)
          && TaskStore.setFrontmatterValue(applied, key: "latest", value: "2612041000 y")
              == PaneLog.apply(TaskStore.setFrontmatterValue(note, key: "latest", value: "2612041000 y"),
                               machine: mac, live: live))
    check("分頁紀錄 section: the conversations it lists are found in the note (續上, grouping)",
          SessionDiscovery.references(in: applied).isSuperset(of: [sidExt2, sidHarry, sidHand]))

    var edited = state
    edited.panes[2].note = "2612041000 換完了"
    checkSame("分頁紀錄 section: an edited note rewrites only its lines in this Mac's 進行中",
              PaneLog.apply(applied, machine: mac, live: entries(edited)),
              applied.replacingOccurrences(of: "> all in 中\n", with: "> 2612041000 換完了\n"))
    var unnoted = state
    unnoted.panes = unnoted.panes.map { var spec = $0; spec.note = nil; return spec }
    checkSame("分頁紀錄 section: once no tab has a note and nothing else is in it, it goes — the note as it was",
              PaneLog.apply(applied, machine: mac, live: entries(unnoted)), note)

    // MARK: 分頁紀錄 — the task note editor never shows it

    let split = PaneLog.editorSplit(applied)
    check("分頁紀錄 editor: before + separator + section + after is the note, byte for byte",
          split.map { $0.before + $0.separator + $0.section + $0.after } == applied
          && split?.separator == "\n\n" && split?.after == "")
    checkSame("分頁紀錄 editor: it shows the note without the section", PaneLog.editorView(applied),
              String(note.dropLast()))
    check("分頁紀錄 editor: a note without the section shows whole", PaneLog.editorView(note) == note
          && PaneLog.spliceEditorEdit(note, newView: "改") == "改")
    let viewA = PaneLog.editorView(applied)
    let typedAtEnd = PaneLog.spliceEditorEdit(applied, newView: viewA + "\n新的一行")
    checkSame("分頁紀錄 editor: typing at the end stays above the section, which stays last",
              typedAtEnd, viewA + "\n新的一行\n\n" + split!.section)
    check("分頁紀錄 editor: Return at the end is kept (the line break is not taken for the separator)",
          PaneLog.editorView(PaneLog.spliceEditorEdit(applied, newView: viewA + "\n")) == viewA + "\n"
          && PaneLog.editorView(PaneLog.spliceEditorEdit(applied, newView: viewA + "\n\n")) == viewA + "\n\n")
    let frontEdit = viewA.replacingOccurrences(of: "status: active", with: "status: done")
    checkSame("分頁紀錄 editor: an edit above leaves the section where it is",
              PaneLog.spliceEditorEdit(applied, newView: frontEdit),
              applied.replacingOccurrences(of: "status: active", with: "status: done"))
    let impostor = PaneLog.spliceEditorEdit(applied, newView: viewA + "\n## 分頁紀錄\n我自己寫的")
    check("分頁紀錄 editor: a 分頁紀錄 heading typed by hand is not the section, and the section is untouched",
          PaneLog.editorSplit(impostor)?.section == split?.section
          && PaneLog.editorView(impostor) == viewA + "\n## 分頁紀錄\n我自己寫的")
    let archived = applied + "\n> 🗄 2612041200 系統自動封存：半封存超過 30 天無動靜，自動歸入「已完成」。\n"
    let archivedView = PaneLog.editorView(archived)
    check("分頁紀錄 editor: text after the section (the 🗄 annotation) shows and stays after it",
          archivedView == viewA + "\n> 🗄 2612041200 系統自動封存：半封存超過 30 天無動靜，自動歸入「已完成」。\n"
          && PaneLog.spliceEditorEdit(archived, newView: archivedView + "結尾")
              == archived + "結尾")
    var noEnd = applied.components(separatedBy: "\n")
    noEnd.removeAll { $0 == PaneLog.endMarker }
    let noEndText = noEnd.joined(separator: "\n")
    let repaired = PaneLog.spliceEditorEdit(noEndText, newView: PaneLog.editorView(noEndText) + "x")
    check("分頁紀錄 editor: a section whose end marker was deleted gets it back before text lands next to it",
          PaneLog.editorSplit(noEndText)?.hasEndMarker == false
          && PaneLog.editorSplit(repaired)?.hasEndMarker == true
          && PaneLog.editorView(repaired) == PaneLog.editorView(noEndText) + "x")

    // Any edit — inserts, deletes, replacements, line breaks, multi-scalar
    // characters, a hand-typed heading — shows exactly as typed, and the
    // section comes out of it byte for byte.
    var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    func random(_ bound: Int) -> Int {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return bound <= 0 ? 0 : Int((seed >> 33) % UInt64(bound))
    }
    let snippets = ["x", "\n", "中文", "\n\n", "🚀", "## 分頁紀錄", "> ", "e\u{301}", "👩‍💻", " "]
    var fuzzed = archived
    let fuzzSection = PaneLog.editorSplit(archived)?.section
    var fuzzHeld = true
    for _ in 0 ..< 600 {
        var characters = Array(PaneLog.editorView(fuzzed))
        let at = random(characters.count + 1)
        let snippet = Array(snippets[random(snippets.count)])
        switch random(3) {
        case 0:
            characters.insert(contentsOf: snippet, at: at)
        case 1:
            characters.removeSubrange(at ..< min(characters.count, at + random(5)))
        default:
            characters.replaceSubrange(at ..< min(characters.count, at + random(4)), with: snippet)
        }
        let view = String(characters)
        let next = PaneLog.spliceEditorEdit(fuzzed, newView: view)
        guard PaneLog.editorView(next) == view, PaneLog.editorSplit(next)?.section == fuzzSection else {
            fuzzHeld = false
            print("     fuzz broke on view \(String(reflecting: view))")
            break
        }
        fuzzed = next
    }
    check("分頁紀錄 editor: 600 random edits each show as typed; the section never changes", fuzzHeld)

    // MARK: 分頁紀錄 — closed tabs, only ever added

    let closedAt = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 10, minute: 30))!
    let recordT1 = PaneLog.closedRecord(live[1], at: closedAt)
    checkSame("分頁紀錄 closed: the record — name, account, close time, last note, conversation",
              recordT1,
              "#### 換角併發 & 小遊戲接入 Christmas 頁 · claude-ext2（2612041030 關閉）\n"
                  + "> 2612031745 扣費檢查已上線，併發 all in 中\n\n對話：claude-ext2 \(sidExt2)")
    checkSame("分頁紀錄 closed: an AI tab without a note leaves its name and conversation",
              PaneLog.closedRecord(live[2], at: closedAt),
              "#### 手動 claude（2612041030 關閉）\n對話：claude \(sidHand)")

    // T1 closes: recorded, gone from 進行中.
    var afterClose = state
    afterClose.panes.removeAll { $0.id == "T1" }
    let closedOnce = PaneLog.apply(PaneLog.addClosed(applied, machine: mac, record: recordT1),
                                   machine: mac, live: entries(afterClose))
    let closedBlock = "### 已關閉 · James MBP14\n" + PaneLog.closedMarker(mac.id) + "\n" + recordT1 + "\n"
    checkSame("分頁紀錄 closed: a first close adds 已關閉 straight under this Mac's 進行中; the tab leaves 進行中",
              closedOnce,
              applied
                  .replacingOccurrences(of: "#### 換角併發 & 小遊戲接入 Christmas 頁 · claude-ext2\n"
                                            + "> 2612031745 扣費檢查已上線，併發 all in 中\n\n"
                                            + "對話：claude-ext2 \(sidExt2)\n\n", with: "")
                  .replacingOccurrences(of: PaneLog.liveEndMarker + "\n\n",
                                        with: PaneLog.liveEndMarker + "\n" + closedBlock + "\n"))
    // James edits that record in Obsidian; then T4 closes and T2's note moves on.
    let handEdited = closedOnce.replacingOccurrences(
        of: "> 2612031745 扣費檢查已上線，併發 all in 中\n\n對話：claude-ext2",
        with: "> 2612031745 扣費檢查已上線（James 補：明天再看）\n\n對話：claude-ext2")
    var later = afterClose
    later.panes.removeAll { $0.id == "T4" }
    later.panes[1].note = "2612041100 收尾"
    let recordT4 = PaneLog.closedRecord(live[2], at: closedAt.addingTimeInterval(3600))
    let closedTwice = PaneLog.apply(PaneLog.addClosed(handEdited, machine: mac, record: recordT4),
                                    machine: mac, live: entries(later))
    let editedRecord = recordT1.replacingOccurrences(of: "扣費檢查已上線，併發 all in 中",
                                                     with: "扣費檢查已上線（James 補：明天再看）")
    check("分頁紀錄 closed: newest first, and a record edited by hand stays exactly as edited",
          closedTwice.contains(PaneLog.closedMarker(mac.id) + "\n" + recordT4 + "\n\n" + editedRecord + "\n")
          && closedTwice.contains("> 2612041100 收尾"))
    check("分頁紀錄 closed: …and every other line of the note is where it was",
          closedTwice.hasPrefix(note)
          && closedTwice.hasSuffix("\n" + editedRecord + "\n\n" + PaneLog.endMarker + "\n"))
    // Whatever happens next, each record written stays, in its order.
    var stream = closedTwice
    var written = [recordT4, editedRecord]
    for step in 0 ..< 12 {
        var machine = later
        machine.panes[1].note = step.isMultiple(of: 3) ? nil : "第 \(step) 步"
        stream = PaneLog.apply(stream, machine: mac, live: entries(machine))
        if step.isMultiple(of: 4) {
            let record = PaneLog.closedRecord(
                PaneLog.Entry(title: "分頁 \(step)", account: "claude-eng", side: false, note: "第 \(step) 步的備註",
                              conversation: .init(team: "claude-eng", sid: sidHand)),
                at: closedAt.addingTimeInterval(Double(step) * 60))
            stream = PaneLog.addClosed(stream, machine: mac, record: record)
            written.insert(record, at: 0)
        }
    }
    let streamSection = PaneLog.editorSplit(stream)?.section ?? ""
    let positions = written.compactMap { streamSection.range(of: $0)?.lowerBound }
    check("分頁紀錄 closed: records are only ever added — every one stays, newest first, through 12 more updates",
          positions.count == written.count && positions == positions.sorted() && stream.hasPrefix(note))
    check("分頁紀錄 closed: once the last noted tab is gone, 進行中 goes and 已關閉 stays",
          PaneLog.apply(closedTwice, machine: mac, live: []).contains(recordT4)
          && liveBlockText(PaneLog.apply(closedTwice, machine: mac, live: []), mac.id) == nil
          && !PaneLog.apply(closedTwice, machine: mac, live: []).contains("\n\n\n"))

    // A task whose tabs never had a note: closing an AI tab alone starts the
    // section; the tabs still open are then listed above it.
    let aiOnly = [PaneLog.Entry(title: "claude-eng", account: nil, side: false, note: nil,
                                conversation: .init(team: "claude-eng", sid: sidHand))]
    let recordAI = PaneLog.closedRecord(aiOnly[0], at: closedAt)
    let startedByClose = PaneLog.addClosed(note, machine: mac, record: recordAI)
    checkSame("分頁紀錄 closed: a close alone starts the section (only 已關閉)",
              startedByClose,
              note + "\n## 分頁紀錄\n" + PaneLog.notice + "\n\n" + closedBlock.replacingOccurrences(of: recordT1, with: recordAI)
                  + "\n" + PaneLog.endMarker + "\n")
    let withOpenAI = PaneLog.apply(startedByClose, machine: mac, live: aiOnly)
    let liveAt = withOpenAI.range(of: PaneLog.liveBegin(mac.id))?.lowerBound
    let closedAt2 = withOpenAI.range(of: "### 已關閉 · James MBP14")?.lowerBound
    check("分頁紀錄 closed: …then the open AI tabs are listed in 進行中, above 已關閉",
          liveAt != nil && closedAt2 != nil && liveAt! < closedAt2! && withOpenAI.hasPrefix(note)
          && withOpenAI.contains(recordAI))

    // MARK: 分頁紀錄 — two Macs on one note

    let otherLive = [PaneLog.Entry(title: "家裡的分頁", account: "claude-ext5", side: false, note: "在 MBP16 上跑",
                                   conversation: .init(team: "claude-ext5", sid: sidHand))]
    let both = PaneLog.apply(applied, machine: other, live: otherLive)
    check("two Macs: the second Mac adds its own blocks after the first's; the first's bytes stay",
          liveBlockText(both, mac.id) == liveBlockText(applied, mac.id)
          && both.contains("### 進行中 · James MBP16") && both.hasPrefix(note)
          && both.range(of: PaneLog.liveBegin(mac.id))!.lowerBound
              < both.range(of: PaneLog.liveBegin(other.id))!.lowerBound)
    let otherClosed = PaneLog.closedRecord(otherLive[0], at: closedAt)
    let opsA: (String) -> String = {
        PaneLog.addClosed(PaneLog.apply($0, machine: mac, live: entries(afterClose)), machine: mac, record: recordT1)
    }
    let opsB: (String) -> String = {
        PaneLog.addClosed(PaneLog.apply($0, machine: other, live: []), machine: other, record: otherClosed)
    }
    check("two Macs: each Mac's writes leave the other's block byte for byte",
          liveBlockText(opsA(both), other.id) == liveBlockText(both, other.id)
          && liveBlockText(opsB(both), mac.id) == liveBlockText(both, mac.id))
    check("two Macs: the order two Macs write in does not matter (their changes are independent)",
          opsA(opsB(both)) == opsB(opsA(both)))
    // Through git, as the vault syncs: each Mac's change on its own copy,
    // merged. Every pairing of "close a tab (first or later record)", "notes
    // change" and "its tabs all gone" on the two Macs.
    let otherEdited = [PaneLog.Entry(title: "家裡的分頁", account: "claude-ext5", side: false,
                                     note: "在 MBP16 上跑\n第二行", conversation: .init(team: "claude-ext5", sid: sidHand))]
    let changesA: [(String) -> String] = [
        opsA,
        { PaneLog.apply($0, machine: mac, live: entries(edited)) },
        { PaneLog.addClosed(opsA($0), machine: mac, record: recordT4) },
    ]
    let changesB: [(String) -> String] = [
        opsB,
        { PaneLog.apply($0, machine: other, live: otherEdited) },
        { PaneLog.addClosed(PaneLog.apply($0, machine: other, live: otherEdited), machine: other, record: otherClosed) },
    ]
    var merges = 0, cleanMerges = 0
    for changeA in changesA {
        for changeB in changesB {
            guard let merged = gitMerge(base: both, ours: changeA(both), theirs: changeB(both)) else { continue }
            merges += 1
            if merged.conflicts == 0, merged.text == changeB(changeA(both)),
               merged.text == changeA(changeB(both)) { cleanMerges += 1 }
        }
    }
    if merges > 0 {
        check("two Macs: each of 9 pairs of changes, synced through git, merges with no conflict to the note either order gives",
              merges == 9 && cleanMerges == 9)
        if cleanMerges != merges { print("     clean merges: \(cleanMerges) of \(merges)") }
    } else {
        print("skip two Macs: git merge-file (no /usr/bin/git)")
    }
    let renamed = PaneLog.apply(both, machine: PaneLog.Machine(id: mac.id, name: "James 的 MBP14"), live: live)
    check("two Macs: a renamed Mac keeps its blocks (found by id), its 進行中 heading follows the name",
          renamed.components(separatedBy: PaneLog.liveBegin(mac.id)).count == 2
          && renamed.contains("### 進行中 · James 的 MBP14") && !renamed.contains("### 進行中 · James MBP14\n"))

    // MARK: 分頁紀錄 — saving while others write the same note

    let entriesEdited = entries(edited)
    let memoryLive = PaneLog.apply(applied, machine: mac, live: entriesEdited)
    let diskOther = PaneLog.apply(applied, machine: other, live: otherLive)
    let flushOther = PaneLog.flush(memory: memoryLive, disk: diskOther, base: applied, machine: mac,
                                   pending: [], live: { entriesEdited })
    check("save: another Mac's block that arrived on disk is kept, this Mac's 進行中 put back — no conflict copy",
          flushOther.text == PaneLog.apply(diskOther, machine: mac, live: entriesEdited) && !flushOther.conflictCopy)
    let withRecord = PaneLog.addClosed(applied, machine: mac, record: recordT1)
    let obsidianEdit = withRecord.replacingOccurrences(of: "（2612041030 關閉）\n> 2612031745 扣費檢查已上線，併發 all in 中",
                                                       with: "（2612041030 關閉）\n> 在 Obsidian 改過")
    let flushEdit = PaneLog.flush(memory: PaneLog.apply(withRecord, machine: mac, live: entriesEdited),
                                  disk: obsidianEdit, base: withRecord, machine: mac, pending: [],
                                  live: { entriesEdited })
    check("save: a record edited in Obsidian survives the app's next write",
          flushEdit.text.contains("（2612041030 關閉）\n> 在 Obsidian 改過")
          && flushEdit.text == PaneLog.apply(obsidianEdit, machine: mac, live: entriesEdited)
          && !flushEdit.conflictCopy)
    let typing = PaneLog.addClosed(PaneLog.spliceEditorEdit(applied, newView: viewA + "\n今天的想法"),
                                   machine: mac, record: recordT4)
    let flushTyping = PaneLog.flush(memory: typing, disk: diskOther, base: applied, machine: mac,
                                    pending: [recordT4], live: { live })
    check("save: typing in the editor + another Mac's block on disk + a record not yet written — all kept",
          flushTyping.text.contains("今天的想法") && flushTyping.text.contains("### 進行中 · James MBP16")
          && flushTyping.text.contains(recordT4) && !flushTyping.conflictCopy
          && PaneLog.editorView(flushTyping.text) == viewA + "\n今天的想法")
    let bodyEdited = applied.replacingOccurrences(of: "自由筆記，", with: "自由筆記（Obsidian 改），")
    let flushBody = PaneLog.flush(memory: PaneLog.spliceEditorEdit(applied, newView: viewA + "\nA"),
                                  disk: bodyEdited, base: applied, machine: mac, pending: [], live: { live })
    check("save: the text outside the section changed on disk AND in the app → conflict copy, as before",
          flushBody.conflictCopy && PaneLog.editorView(flushBody.text) == viewA + "\nA")
    let flushPending = PaneLog.flush(memory: applied, disk: applied, base: applied, machine: mac,
                                     pending: [recordT1], live: { live })
    let flushAgain = PaneLog.flush(memory: flushPending.text, disk: flushPending.text, base: flushPending.text,
                                   machine: mac, pending: [recordT1], live: { live })
    check("save: a record whose write failed goes in on the next save — once",
          flushPending.text == withRecord && flushAgain.text == withRecord)
    let flushUnread = PaneLog.flush(memory: withRecord, disk: "", base: withRecord, machine: mac,
                                    pending: [], live: { live })
    check("save: a note that read back empty never costs the section",
          flushUnread.text == withRecord && !flushUnread.conflictCopy)
    let flushDeleted = PaneLog.flush(memory: withRecord, disk: note, base: withRecord, machine: mac,
                                     pending: [], live: { live })
    check("save: the section deleted in Obsidian stays deleted — only 進行中 comes back",
          flushDeleted.text == PaneLog.apply(note, machine: mac, live: live) && !flushDeleted.text.contains(recordT1))
    let flushBlocked = PaneLog.flush(memory: applied, disk: diskOther, base: applied, machine: mac,
                                     pending: [], live: { nil })
    check("save: with 進行中 frozen (machine state unreadable) the disk's section is taken as it is",
          flushBlocked.text == diskOther)

    // MARK: 分頁紀錄 — reading it, and the copies it replaces

    let readable = PaneLog.readable(applied) ?? ""
    check("分頁紀錄 popover: the section without its markers",
          readable.hasPrefix("## 分頁紀錄\n\n### 進行中 · James MBP14\n#### Harry 聖誕遊戲多語言 · claude")
          && !readable.contains("<!--") && readable.hasSuffix("> - 不是 session")
          && PaneLog.readable(note) == nil)

    let legacy = """
    # Agent 遊戲 · 分頁備註

    \(PaneLog.LegacyCopy.notice)

    任務筆記：[[Agent 遊戲]]
    更新於 2026-12-03 19:01

    ## 換角併發 & 小遊戲接入 Christmas 頁 · claude-ext2

    2612031745 扣費檢查已上線，併發 all in 中

    ## Harry 聖誕遊戲多語言 · claude

    all in 中

    """
    check("retired copies: named after their task, told apart by the notice",
          PaneLog.LegacyCopy.slug(fileName: "Agent 遊戲 · 分頁備註.md") == "Agent 遊戲"
          && PaneLog.LegacyCopy.slug(fileName: "Agent 遊戲.md") == nil
          && PaneLog.LegacyCopy.isCopy(legacy) && !PaneLog.LegacyCopy.isCopy("# 我自己的筆記\n不要動\n"))
    check("retired copies: covered only once every note line is in the task note's section",
          PaneLog.LegacyCopy.covered(copy: legacy, by: applied)
          && !PaneLog.LegacyCopy.covered(copy: legacy, by: note)
          && !PaneLog.LegacyCopy.covered(copy: legacy.replacingOccurrences(of: "all in 中\n", with: "改過了\n"),
                                         by: applied)
          && !PaneLog.LegacyCopy.covered(copy: "# x · 分頁備註\n\n\(PaneLog.LegacyCopy.notice)\n", by: applied))

    let states = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("taskdeck-selftest-panelog-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: states, withIntermediateDirectories: true)
    try? "{ not json".write(to: states.appendingPathComponent("壞的.json"), atomically: true, encoding: .utf8)
    check("分頁紀錄 launch pass: an unreadable machine state is skipped (nil), a missing one is no tabs",
          PaneLog.machineState(slug: "壞的", directory: states) == nil
          && PaneLog.machineState(slug: "沒有", directory: states)?.panes.isEmpty == true)
    try? FileManager.default.removeItem(at: states)
}
