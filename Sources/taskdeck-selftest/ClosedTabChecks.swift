// Self-checks for reopening closed tabs (TaskDeckCore/ClosedTabs.swift): the
// archive a close writes, what the 已關閉 list shows and leaves out, the pane a
// reopen builds — from the archive and from a note record alone — the
// transcript check that decides whether an AI conversation is resumed, the
// guard against a second tab on one conversation, and the tab ×'s rules.
// Called from main.swift. Everything on disk lives in a temp folder.
import Foundation
import TaskDeckCore

private func checkEqual<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    check(name, actual == expected)
    if actual != expected {
        print("     expected: \(String(reflecting: expected))")
        print("     actual:   \(String(reflecting: actual))")
    }
}

func runClosedTabChecks() {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("taskdeck-selftest-closed-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let home = root.appendingPathComponent("home", isDirectory: true)
    let meshy = root.appendingPathComponent("Meshy", isDirectory: true).path
    let elsewhere = root.appendingPathComponent("Meshy/.worktrees/x", isDirectory: true).path
    try? fm.createDirectory(atPath: meshy, withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
    func dir(_ name: String) -> String { home.appendingPathComponent(name).path }
    let args = "--dangerously-skip-permissions"
    let teams = [
        TeamDef(id: "claude", label: "Claude", kind: "claude", args: args, configDir: dir(".claude")),
        TeamDef(id: "claude3", label: "Claude 3", kind: "claude", args: args, configDir: dir(".claude-team3")),
        TeamDef(id: "claude-ext2", label: "Ext2", kind: "claude", args: args, configDir: dir(".claude-ext2")),
        TeamDef(id: "claude-aigw", label: "aigw", kind: "claude", args: args, configDir: dir(".claude")),
        TeamDef(id: "codex", label: "Codex", kind: "other"),
    ]
    let mac = PaneLog.Machine(id: "a1b2c3d4", name: "James MBP14")
    let otherMac = PaneLog.Machine(id: "e5f6a7b8", name: "James MBP16")

    /// A transcript as Claude 2.1.3xx writes it: rows without a cwd first
    /// (mode, permission mode, owner, file history), then message rows.
    func transcript(_ configDir: String, sid: String, cwd: String?, folder: String? = nil) {
        let project = URL(fileURLWithPath: configDir).appendingPathComponent("projects")
            .appendingPathComponent(folder ?? ClosedTabs.projectSlug(cwd ?? meshy))
        try? fm.createDirectory(at: project, withIntermediateDirectories: true)
        var rows = [
            #"{"type":"mode","mode":"normal","sessionId":"\#(sid)"}"#,
            #"{"type":"permission-mode","permissionMode":"bypassPermissions","sessionId":"\#(sid)"}"#,
            #"{"type":"attachment","attachment":{"type":"x","content":{"cwd":"/nested/not/this"}},"sessionId":"\#(sid)"}"#,
        ]
        if let cwd {
            rows.append(#"{"type":"user","cwd":"\#(cwd)","sessionId":"\#(sid)","message":{"role":"user","content":"hi"}}"#)
            rows.append(#"{"type":"assistant","cwd":"/later/cd","sessionId":"\#(sid)"}"#)
        }
        try? (rows.joined(separator: "\n") + "\n").write(
            to: project.appendingPathComponent(sid + ".jsonl"), atomically: true, encoding: .utf8)
        // The sidecar folder beside it is not the conversation.
        try? fm.createDirectory(at: project.appendingPathComponent(sid).appendingPathComponent("subagents"),
                                withIntermediateDirectories: true)
    }

    let sidExt2 = "89f24795-8c23-4ac0-b369-843b3f34c629"
    let sidHarry = "cc6d83d1-c30e-466b-bc96-e9f7f124f0d4"
    let sidTeam3 = "e79b5230-2980-4cac-89f2-32f5d1f648c2"
    let sidGone = "11111111-2222-3333-4444-555555555555"
    let sidMoved = "66666666-7777-8888-9999-aaaaaaaaaaaa"
    let sidElsewhere = "bbbbbbbb-cccc-dddd-eeee-ffffffffffff"
    let sidAigw = "0a0a0a0a-1b1b-2c2c-3d3d-4e4e4e4e4e4e"
    let sidBare = "12121212-3434-5656-7878-909090909090"
    transcript(dir(".claude-ext2"), sid: sidExt2, cwd: meshy)
    transcript(dir(".claude"), sid: sidHarry, cwd: meshy)
    transcript(dir(".claude-team3"), sid: sidTeam3, cwd: meshy)
    transcript(dir(".claude-team3"), sid: sidMoved, cwd: meshy)    // the tab said claude-ext2
    transcript(dir(".claude-ext2"), sid: sidElsewhere, cwd: elsewhere)
    transcript(dir(".claude"), sid: sidAigw, cwd: meshy)
    transcript(dir(".claude-team3"), sid: sidBare, cwd: elsewhere)
    let find = ClosedTabs.findTranscript
    let newID = "NEW-SPEC-1"
    let newSID = "deadbeef-0000-4000-8000-000000000001"

    // MARK: transcripts

    let found = ClosedTabs.findTranscript(configDir: dir(".claude-ext2"), sid: sidExt2)
    check("transcript: found under the account's projects/*/<sid>.jsonl, its start directory read",
          found?.cwd == meshy && found?.path.hasSuffix("/\(sidExt2).jsonl") == true)
    check("transcript: rows without a cwd and a nested \"cwd\" are skipped; the first message row's counts, not a later one",
          found?.cwd == meshy)
    check("transcript: not under another account's config dir",
          ClosedTabs.findTranscript(configDir: dir(".claude-team3"), sid: sidExt2) == nil)
    check("transcript: an id that is not a file name is never looked up",
          ClosedTabs.findTranscript(configDir: dir(".claude-ext2"), sid: "../\(sidExt2)") == nil
          && ClosedTabs.findTranscript(configDir: dir(".claude-ext2"), sid: "") == nil)
    // A long first line (a big attachment) across read chunks, no newline at the end.
    let longFile = root.appendingPathComponent("long.jsonl")
    let blob = String(repeating: "x", count: 200_000)
    try? (#"{"type":"attachment","content":"\#(blob)"}"# + "\n"
          + #"{"type":"user","cwd":"/very/long/way","message":{"content":"\#(blob)"}}"#)
        .write(to: longFile, atomically: true, encoding: .utf8)
    checkEqual("transcript: a start directory past long lines, last line without a newline",
               ClosedTabs.startDirectory(longFile), "/very/long/way")
    checkEqual("transcript: Claude's project folder name for a directory",
               ClosedTabs.projectSlug("/Users/james/Program Files/Obsidian/James"),
               "-Users-james-Program-Files-Obsidian-James")
    check("transcript: one directory however spelled (trailing slash, .., /tmp → /private/tmp)",
          ClosedTabs.samePath(meshy + "/", meshy)
          && ClosedTabs.samePath(meshy + "/sub/..", meshy)
          && ClosedTabs.samePath("/tmp", "/private/tmp")
          && !ClosedTabs.samePath(meshy, elsewhere))

    // MARK: the archive a close writes

    let ext2Tab = PaneSpec(id: "TAB-EXT2", title: "claude-ext2", kind: "ai", team: "claude-ext2",
                           sessionID: sidExt2, cwd: nil, autoStart: false, extraArgs: args,
                           customTitle: "換角併發 & 小遊戲接入 Christmas 頁",
                           note: "2612041058 All in 完成，關 Tab")
    let closedAt = Date(timeIntervalSince1970: 1796200000)
    let ext2Conversation = PaneLog.conversation(ext2Tab, report: nil, teams: teams)
    let ext2Record = PaneLog.entry(ext2Tab, conversation: ext2Conversation)
        .map { PaneLog.closedRecord($0, at: closedAt) }
    let archive = ClosedTabs.recording(ClosedTabs.Archive(), closing: ext2Tab, conversation: ext2Conversation,
                                       record: ext2Record, after: "TAB-LEFT", at: closedAt, id: "E-1")
    check("archive: a closed AI tab goes in whole — spec, conversation, record, the tab on its left",
          archive.entries.count == 1 && archive.entries[0].spec == ext2Tab
          && archive.entries[0].conversation == PaneLog.Conversation(team: "claude-ext2", sid: sidExt2)
          && archive.entries[0].record == ext2Record && archive.entries[0].after == "TAB-LEFT"
          && archive.entries[0].reopenedAt == nil)
    let plainShell = PaneSpec(id: "TAB-SH", title: "shell", kind: "shell")
    check("archive: a plain shell nobody named, labelled or noted, that ran nothing, is not kept",
          ClosedTabs.recording(archive, closing: plainShell, conversation: nil, record: nil,
                               after: nil, at: closedAt) == archive)
    var named = plainShell
    named.customTitle = "dev logs"
    let command = PaneSpec(id: "TAB-CMD", title: "dev server", kind: "command", command: "yarn dev",
                           cwd: meshy + "/meshy-webapp")
    check("archive: a named shell and a command tab are kept (the note's 已關閉 lists neither)",
          ClosedTabs.recording(archive, closing: named, conversation: nil, record: nil, after: nil,
                               at: closedAt).entries.count == 2
          && ClosedTabs.recording(archive, closing: command, conversation: nil, record: nil, after: nil,
                                  at: closedAt).entries.count == 2
          && PaneLog.entry(command, conversation: nil) == nil)
    let later = ClosedTabs.recording(archive, closing: named, conversation: nil, record: nil, after: nil,
                                     at: closedAt.addingTimeInterval(60), id: "E-2")
    check("archive: newest first", later.entries.map(\.id) == ["E-2", "E-1"])

    let store = root.appendingPathComponent("closed-tabs", isDirectory: true)
    let key = "8233026e-fe77-45d3-8851-f54cf4c34acf"
    check("archive: saved and read back the same (dates to the second)",
          ClosedTabs.save(later, taskKey: key, directory: store)
          && ClosedTabs.load(taskKey: key, directory: store) == later)
    let saved = (try? String(contentsOf: store.appendingPathComponent(key + ".json"), encoding: .utf8)) ?? ""
    check("archive: one file per task, named by its permanent id; the spec as the machine state keeps it",
          saved.contains("\"closedAt\" : 1796200000") && saved.contains("\"customTitle\" : \"換角併發")
          && !saved.contains("\"reopenedAt\""))
    check("archive: none yet reads as empty, not as unreadable",
          ClosedTabs.load(taskKey: "no-such-task", directory: store) == ClosedTabs.Archive())
    try? "{ not json".write(to: store.appendingPathComponent("broken.json"), atomically: true, encoding: .utf8)
    let unreadable = ClosedTabs.load(taskKey: "broken", directory: store)
    ClosedTabs.setAside(taskKey: "broken", directory: store, now: closedAt)
    let names = (try? fm.contentsOfDirectory(atPath: store.path)) ?? []
    check("archive: one that will not read is nil, and set aside before anything saves over it",
          unreadable == nil && !names.contains("broken.json")
          && names.contains { $0.hasPrefix("broken.corrupt-") && $0.hasSuffix(".json") })
    check("archive: a key that is not a plain file name gets no file",
          ClosedTabs.fileURL(taskKey: "../x", directory: store) == nil
          && ClosedTabs.fileURL(taskKey: "a/b", directory: store) == nil
          && ClosedTabs.fileURL(taskKey: "", directory: store) == nil
          && !ClosedTabs.save(later, taskKey: "a/b", directory: store))

    // MARK: reopening from the archive

    let ext2Item = ClosedTabs.items(archive: archive, noteText: "", machineID: mac.id, teams: teams)[0]
    let resumed = ClosedTabs.plan(ext2Item, teams: teams, defaultCwd: meshy, transcript: find,
                                  newID: newID, newSessionID: newSID)
    var expectedExt2 = ext2Tab
    expectedExt2.id = newID
    checkEqual("reopen: an AI tab whose conversation checks out resumes it", resumed.outcome,
               .resume(team: "claude-ext2", sid: sidExt2))
    checkEqual("reopen: …as the same tab — name, account, args, note, directory — under a new spec id",
               resumed.spec, expectedExt2)
    checkEqual("reopen: …typing `<account> <its args> -r <id>` (dry run of the command)",
               resumed.command,
               "claude-ext2 --dangerously-skip-permissions -r \(sidExt2) || claude-ext2 --dangerously-skip-permissions --session-id \(sidExt2)")
    check("reopen: …with no new conversation to record, and a notice that says it is back",
          resumed.freshSession == nil && ClosedTabs.notice(resumed).resumed
          && ClosedTabs.notice(resumed).short == "已接回原對話 89f24795")

    func entryItem(_ spec: PaneSpec, _ conversation: PaneLog.Conversation?,
                   at date: Date = closedAt) -> ClosedTabs.Item {
        let a = ClosedTabs.recording(ClosedTabs.Archive(), closing: spec, conversation: conversation,
                                     record: nil, after: nil, at: date)
        return ClosedTabs.items(archive: a, noteText: "", machineID: mac.id, teams: teams)[0]
    }

    var gone = ext2Tab
    gone.sessionID = sidGone
    let notFound = ClosedTabs.plan(entryItem(gone, PaneLog.Conversation(team: "claude-ext2", sid: sidGone)),
                                   teams: teams, defaultCwd: meshy, transcript: find,
                                   newID: newID, newSessionID: newSID)
    checkEqual("reopen: transcript not there → the same account starts a new conversation, and says why",
               notFound.outcome,
               .fresh(team: "claude-ext2", reason: .notFound(team: "claude-ext2", configDir: dir(".claude-ext2"),
                                                             sid: sidGone)))
    check("reopen: …its new id is launched and recorded first (as 新終端 → AI does), the tab otherwise as it was",
          notFound.spec.sessionID == newSID && notFound.spec.team == "claude-ext2"
          && notFound.spec.customTitle == ext2Tab.customTitle && notFound.spec.note == ext2Tab.note
          && notFound.freshSession == PaneLog.Conversation(team: "claude-ext2", sid: newSID)
          && notFound.command == "claude-ext2 \(args) -r \(newSID) || claude-ext2 \(args) --session-id \(newSID)")
    let missNotice = ClosedTabs.notice(notFound)
    check("reopen: …the header says 沒接回 and why, the tooltip the whole story",
          !missNotice.resumed && missNotice.short == "沒接回原對話：找不到對話紀錄"
          && missNotice.detail.contains(dir(".claude-ext2")) && missNotice.detail.contains(sidGone)
          && missNotice.detail.contains("所以用 claude-ext2 開了新對話（deadbeef）")
          && !missNotice.detail.contains("續上"))

    var moved = ext2Tab
    moved.sessionID = sidMoved
    let wrongAccount = ClosedTabs.plan(entryItem(moved, PaneLog.Conversation(team: "claude-ext2", sid: sidMoved)),
                                       teams: teams, defaultCwd: meshy, transcript: find,
                                       newID: newID, newSessionID: newSID)
    checkEqual("reopen: the conversation under another account → not resumed (帳號錯)", wrongAccount.outcome,
               .fresh(team: "claude-ext2", reason: .otherAccount(team: "claude-ext2", found: "claude3", sid: sidMoved)))
    check("reopen: …and the notice points at 續上, which can still take it",
          ClosedTabs.notice(wrongAccount).detail.contains("續上")
          && ClosedTabs.Reason.otherAccount(team: "a", found: "b", sid: "c").recoverable)

    var away = ext2Tab
    away.sessionID = sidElsewhere
    let wrongDirectory = ClosedTabs.plan(entryItem(away, PaneLog.Conversation(team: "claude-ext2", sid: sidElsewhere)),
                                         teams: teams, defaultCwd: meshy, transcript: find,
                                         newID: newID, newSessionID: newSID)
    checkEqual("reopen: the conversation was started in another directory than the tab's → not resumed (cwd 錯)",
               wrongDirectory.outcome,
               .fresh(team: "claude-ext2", reason: .otherDirectory(sid: sidElsewhere, transcript: elsewhere, tab: meshy)))
    var thereTab = away
    thereTab.cwd = elsewhere
    checkEqual("reopen: …and resumed when the tab's own directory is that one",
               ClosedTabs.plan(entryItem(thereTab, PaneLog.Conversation(team: "claude-ext2", sid: sidElsewhere)),
                               teams: teams, defaultCwd: meshy, transcript: find, newID: newID).outcome,
               .resume(team: "claude-ext2", sid: sidElsewhere))

    // claude and claude-aigw share ~/.claude; a report names the first of them.
    let aigwTab = PaneSpec(id: "TAB-AIGW", title: "claude-aigw", kind: "ai", team: "claude-aigw",
                           sessionID: sidAigw, extraArgs: args)
    let aigw = ClosedTabs.plan(entryItem(aigwTab, PaneLog.Conversation(team: "claude", sid: sidAigw)),
                               teams: teams, defaultCwd: meshy, transcript: find, newID: newID)
    check("reopen: an aigw tab stays aigw though its report names claude (one config dir)",
          aigw.outcome == .resume(team: "claude-aigw", sid: sidAigw)
          && aigw.command?.hasPrefix("claude-aigw \(args) -r \(sidAigw)") == true)

    // A shell tab where claude was started by hand.
    let byHand = PaneSpec(id: "TAB-HAND", title: "shell", kind: "shell", customTitle: "Review Li PR",
                          note: "2612041239 All in 完畢")
    let handPlan = ClosedTabs.plan(entryItem(byHand, PaneLog.Conversation(team: "claude3", sid: sidTeam3)),
                                   teams: teams, defaultCwd: meshy, transcript: find, newID: newID)
    check("reopen: a shell that ran claude by hand comes back as that AI tab, under its name, resumed",
          handPlan.outcome == .resume(team: "claude3", sid: sidTeam3)
          && handPlan.spec.kind == "ai" && handPlan.spec.team == "claude3" && handPlan.spec.title == "claude3"
          && PaneLabelRules.displayTitle(handPlan.spec) == "Review Li PR"
          && handPlan.spec.extraArgs == args && handPlan.spec.note == byHand.note && handPlan.spec.cwd == nil)
    let unnamed = ClosedTabs.plan(entryItem(PaneSpec(id: "TAB-U", title: "shell", kind: "shell"),
                                            PaneLog.Conversation(team: "claude3", sid: sidTeam3)),
                                  teams: teams, defaultCwd: meshy, transcript: find, newID: newID)
    check("reopen: …an unnamed one keeps showing 「shell」",
          PaneLabelRules.displayTitle(unnamed.spec) == "shell" && unnamed.spec.kind == "ai")

    let codexTab = PaneSpec(id: "TAB-CX", title: "codex", kind: "ai", team: "codex", cwd: meshy)
    let codex = ClosedTabs.plan(entryItem(codexTab, nil), teams: teams, defaultCwd: meshy, transcript: find,
                                newID: newID, newSessionID: newSID)
    check("reopen: codex keeps no conversation id: the same CLI anew, no id recorded, and said so",
          codex.outcome == .fresh(team: "codex", reason: .unsupported(team: "codex"))
          && codex.command == "codex" && codex.freshSession == nil && codex.spec.sessionID == nil
          && ClosedTabs.notice(codex).short == "沒接回原對話：codex 不記對話 id")

    let oldAccount = PaneSpec(id: "TAB-OLD", title: "claude-old", kind: "ai", team: "claude-old",
                              sessionID: sidGone, extraArgs: args, note: "舊帳號")
    let unknown = ClosedTabs.plan(entryItem(oldAccount, PaneLog.Conversation(team: "claude-old", sid: sidGone)),
                                  teams: teams, defaultCwd: meshy, transcript: find, newID: newID)
    check("reopen: an account no longer configured: a plain shell, nothing typed, its name and label kept",
          unknown.outcome == .shell(reason: .unknownAccount(team: "claude-old"))
          && unknown.spec.kind == "shell" && unknown.command == nil
          && PaneLabelRules.displayTitle(unknown.spec) == "claude-old"
          && PaneLabelRules.label(unknown.spec) == "claude-old" && unknown.spec.note == "舊帳號")

    let commandPlan = ClosedTabs.plan(entryItem(command, nil), teams: teams, defaultCwd: meshy,
                                      transcript: find, newID: newID)
    check("reopen: a command tab runs its command again in its directory",
          commandPlan.outcome == .plain && commandPlan.command == "yarn dev"
          && commandPlan.spec.cwd == meshy + "/meshy-webapp" && commandPlan.spec.id == newID)
    var notedSide = PaneSpec(id: "TAB-SIDE", title: "shell", kind: "shell", cwd: elsewhere, location: "side",
                             note: "看 log")
    notedSide.teamLabel = "claude-ext2"
    let sidePlan = ClosedTabs.plan(entryItem(notedSide, nil), teams: teams, defaultCwd: meshy,
                                   transcript: find, newID: newID)
    check("reopen: a noted shell (a side pane here) as it was: place, directory, label, note",
          sidePlan.outcome == .plain && sidePlan.spec.location == "side" && sidePlan.spec.cwd == elsewhere
          && sidePlan.spec.teamLabel == "claude-ext2" && sidePlan.spec.note == "看 log"
          && sidePlan.command == nil && ClosedTabs.notice(sidePlan).short == "已重新打開")

    // MARK: the 已關閉 records in the note (tabs closed before the archive)

    let harry = PaneSpec(id: "TAB-HARRY", title: "claude", kind: "ai", team: "claude", sessionID: sidHarry,
                         extraArgs: args, customTitle: "Harry 聖誕遊戲多語言",
                         note: "2612040043 all in 結束，可關 (等 Jamesdesk 改造完可留分頁備註在筆記再關)\n\n2612041056 All in 結束，準備關此 tab")
    let team3Tab = PaneSpec(id: "TAB-T3", title: "claude3", kind: "ai", team: "claude3", sessionID: sidTeam3,
                            extraArgs: args, customTitle: "meshy land 遷移", note: "2612031752 All in 接口補全")
    let marked = PaneSpec(id: "TAB-MK", title: "shell", kind: "shell", location: "side",
                          customTitle: "a · b *c* [x]", note: "> 引用\n## 不是標題")
    func record(_ spec: PaneSpec, _ conversation: PaneLog.Conversation?, _ date: Date) -> String {
        PaneLog.closedRecord(PaneLog.entry(spec, conversation: conversation)!, at: date)
    }
    let tHarry = Date(timeIntervalSince1970: 1796180000)
    let tTeam3 = Date(timeIntervalSince1970: 1796190000)
    let tMarked = Date(timeIntervalSince1970: 1796170000)
    var note = "---\nid: \(key)\nstatus: active\n---\n\n# Agent 遊戲\n\n自由筆記。\n"
    note = PaneLog.addClosed(note, machine: mac, record: record(marked, nil, tMarked))
    note = PaneLog.addClosed(note, machine: mac, record: record(harry, PaneLog.Conversation(team: "claude", sid: sidHarry), tHarry))
    note = PaneLog.addClosed(note, machine: mac, record: record(team3Tab, PaneLog.Conversation(team: "claude3", sid: sidTeam3), tTeam3))
    note = PaneLog.addClosed(note, machine: otherMac,
                             record: record(harry, PaneLog.Conversation(team: "claude", sid: sidHarry), tTeam3))
    let records = ClosedTabs.noteRecords(note, machineID: mac.id, teams: teams)
    check("note records: this Mac's 已關閉 read back, newest first; another Mac's left out",
          records.map(\.title) == ["meshy land 遷移", "Harry 聖誕遊戲多語言", "a · b *c* [x]"])
    check("note records: name, account, close time, note and conversation from the record",
          records.count == 3 && records[1].account == "claude" && records[1].stamp == TaskStore.statusStamp(tHarry)
          && records[1].note == PaneLog.body(harry.note)
          && records[1].conversation == PaneLog.Conversation(team: "claude", sid: sidHarry))
    check("note records: a name with ` · ` and markup, a side pane, a quoted note — read back as typed",
          records.count == 3 && records[2].title == "a · b *c* [x]" && records[2].side
          && records[2].account == nil && records[2].note == "> 引用\n## 不是標題"
          && records[2].conversation == nil)

    let noteItems = ClosedTabs.items(archive: ClosedTabs.Archive(), noteText: note, machineID: mac.id, teams: teams)
    check("list: with no archive, this Mac's records are the list (no other Mac's)",
          noteItems.map(\.title) == ["meshy land 遷移", "Harry 聖誕遊戲多語言", "a · b *c* [x]"]
          && noteItems.allSatisfy { $0.entry == nil && $0.record != nil })
    let harryItem = noteItems[1]
    let harryPlan = ClosedTabs.plan(harryItem, teams: teams, defaultCwd: meshy, transcript: find,
                                    newID: newID, newSessionID: newSID)
    check("from a record: name, account and conversation from it, resumed in the transcript's directory",
          harryPlan.outcome == .resume(team: "claude", sid: sidHarry)
          && PaneLabelRules.displayTitle(harryPlan.spec) == "Harry 聖誕遊戲多語言"
          && harryPlan.spec.team == "claude" && harryPlan.spec.teamLabel == nil
          && harryPlan.spec.note == PaneLog.body(harry.note) && harryPlan.spec.cwd == nil
          && harryPlan.command == "claude \(args) -r \(sidHarry) || claude \(args) --session-id \(sidHarry)")
    // A record whose conversation was started in a worktree: the tab opens there.
    let worktreeNote = PaneLog.addClosed(note, machine: mac, record: record(
        PaneSpec(id: "TAB-W", title: "shell", kind: "shell", customTitle: "worktree"),
        PaneLog.Conversation(team: nil, sid: sidBare), Date(timeIntervalSince1970: 1796195000)))
    let worktree = ClosedTabs.items(archive: ClosedTabs.Archive(), noteText: worktreeNote, machineID: mac.id,
                                    teams: teams)[0]
    let worktreePlan = ClosedTabs.plan(worktree, teams: teams, defaultCwd: meshy, transcript: find, newID: newID)
    check("from a record: 對話 without an account — the account that has it; the directory it was started in",
          worktree.title == "worktree"
          && worktreePlan.outcome == .resume(team: "claude3", sid: sidBare) && worktreePlan.spec.cwd == elsewhere)
    let lost = PaneLog.addClosed(note, machine: mac, record: record(
        PaneSpec(id: "TAB-L", title: "claude-ext2", kind: "ai", team: "claude-ext2", sessionID: sidGone,
                 extraArgs: args, customTitle: "lost"),
        PaneLog.Conversation(team: "claude-ext2", sid: sidGone), Date(timeIntervalSince1970: 1796196000)))
    let lostPlan = ClosedTabs.plan(ClosedTabs.items(archive: ClosedTabs.Archive(), noteText: lost, machineID: mac.id,
                                                    teams: teams)[0],
                                   teams: teams, defaultCwd: meshy, transcript: find, newID: newID,
                                   newSessionID: newSID)
    check("from a record: no transcript → a new conversation under its account, in the default directory",
          lostPlan.outcome == .fresh(team: "claude-ext2",
                                     reason: .notFound(team: "claude-ext2", configDir: dir(".claude-ext2"), sid: sidGone))
          && lostPlan.spec.cwd == nil && lostPlan.spec.sessionID == newSID
          && PaneLabelRules.displayTitle(lostPlan.spec) == "lost")
    let edited = note.replacingOccurrences(of: "#### meshy land 遷移 · claude3（\(TaskStore.statusStamp(tTeam3)) 關閉）",
                                           with: "#### meshy land 遷移（改過的標題）")
    check("note records: a heading edited without its （… 關閉） ending is no longer a record",
          ClosedTabs.noteRecords(edited, machineID: mac.id, teams: teams).map(\.title)
          == ["Harry 聖誕遊戲多語言", "a · b *c* [x]"])

    // MARK: what the list shows, and what it leaves out

    let harryRecordText = record(harry, PaneLog.Conversation(team: "claude", sid: sidHarry), tHarry)
    let harryEntry = ClosedTabs.Entry(id: "E-H", closedAt: tHarry, spec: harry,
                                      conversation: PaneLog.Conversation(team: "claude", sid: sidHarry),
                                      record: harryRecordText, after: nil)
    let mixed = ClosedTabs.Archive(entries: [harryEntry])
    let mixedItems = ClosedTabs.items(archive: mixed, noteText: note, machineID: mac.id, teams: teams)
    check("list: a tab in the archive and in the note is listed once, from the archive",
          mixedItems.map(\.title) == ["meshy land 遷移", "Harry 聖誕遊戲多語言", "a · b *c* [x]"]
          && mixedItems[1].entry?.id == "E-H")
    let reopenedHarry = ClosedTabs.markingReopened(mixed, item: mixedItems[1], as: "SPEC-H2",
                                                   at: closedAt.addingTimeInterval(600))
    check("list: reopened → marked in the archive and no longer listed; the note's record untouched",
          reopenedHarry.entries[0].reopenedAt != nil && reopenedHarry.entries[0].reopenedAs == "SPEC-H2"
          && ClosedTabs.items(archive: reopenedHarry, noteText: note, machineID: mac.id, teams: teams)
              .map(\.title) == ["meshy land 遷移", "a · b *c* [x]"]
          && ClosedTabs.noteRecords(note, machineID: mac.id, teams: teams).count == 3)
    let reopenedRecord = ClosedTabs.markingReopened(reopenedHarry, item: mixedItems[0], as: "SPEC-T3",
                                                    at: closedAt.addingTimeInterval(700), id: "E-T3")
    let fromNoteEntry = reopenedRecord.entries.first { $0.id == "E-T3" }
    check("list: a record reopened gets an archive entry of its own (its copy kept), and leaves the list",
          fromNoteEntry?.fromNote == true && fromNoteEntry?.record == records[0].text
          && fromNoteEntry?.reopenedAs == "SPEC-T3"
          && ClosedTabs.items(archive: reopenedRecord, noteText: note, machineID: mac.id, teams: teams)
              .map(\.title) == ["a · b *c* [x]"])
    let closedAgain = ClosedTabs.recording(reopenedRecord, closing: team3Tab,
                                           conversation: PaneLog.Conversation(team: "claude3", sid: sidTeam3),
                                           record: nil, after: nil, at: closedAt.addingTimeInterval(900))
    check("list: the reopened tab closed again is a new row, on top",
          ClosedTabs.items(archive: closedAgain, noteText: note, machineID: mac.id, teams: teams)
              .map(\.title) == ["meshy land 遷移", "a · b *c* [x]"]
          && closedAgain.entries.count == 3)
    check("list: the archive key and the record's agree (close minute + conversation)",
          ClosedTabs.key(stamp: records[1].stamp, sid: records[1].conversation?.sid, title: records[1].title)
          == mixedItems[1].id)
    check("list: nothing to list without an archive or a 已關閉 of this Mac",
          ClosedTabs.items(archive: ClosedTabs.Archive(), noteText: "# t\n", machineID: mac.id, teams: teams).isEmpty
          && ClosedTabs.items(archive: ClosedTabs.Archive(), noteText: note, machineID: "ffffffff", teams: teams).isEmpty)

    // MARK: one conversation, one tab

    var openState = TaskMachineState()
    openState.panes = [
        PaneSpec(id: "OPEN-AI", title: "claude", kind: "ai", team: "claude", sessionID: sidHarry.uppercased(),
                 customTitle: "已經接回的 Harry"),
        PaneSpec(id: "OPEN-SH", title: "shell", kind: "shell", sessionID: sidExt2),
        PaneSpec(id: "OPEN-RUN", title: "shell", kind: "shell"),
    ]
    let reports = ["OPEN-RUN": sidTeam3, "OPEN-SH": sidElsewhere]
    func open(_ sid: String, running: Set<String> = ["OPEN-RUN"]) -> ClosedTabs.OpenTab? {
        ClosedTabs.openTab(sid: sid, tasks: [("Other task", TaskMachineState()), ("Agent 遊戲", openState)],
                           reported: { reports[$0] }, running: { running.contains($0) })
    }
    checkEqual("open: an AI tab launched with the conversation holds it (any case)", open(sidHarry),
               ClosedTabs.OpenTab(task: "Agent 遊戲", specID: "OPEN-AI", title: "已經接回的 Harry"))
    checkEqual("open: a running tab that reports it holds it", open(sidTeam3)?.specID, "OPEN-RUN")
    check("open: a report from a tab no longer running does not; a shell's stray launch id does not",
          open(sidTeam3, running: []) == nil && open(sidElsewhere) == nil && open(sidExt2) == nil)
    var asked: [String] = []
    let held = ClosedTabs.openTabs(tasks: [("Agent 遊戲", openState)],
                                   reported: { asked.append($0); return reports[$0] },
                                   running: { $0 == "OPEN-RUN" })
    check("open: the list indexes every held conversation in one pass, reading reports of running tabs only",
          held.count == 2 && held[sidHarry]?.specID == "OPEN-AI" && held[sidTeam3]?.specID == "OPEN-RUN"
          && asked == ["OPEN-RUN"])

    // MARK: the pieces a reopen uses

    let layout = LayoutNode.split(axis: "h", ratio: 0.5, a: .pane("A"), b: .pane("B"))
    checkEqual("layout: a reopened first tab goes back before the first",
               TerminalTabRules.order(LayoutOps.insertSplitBefore(layout, target: "A", axis: "h", newPane: "N")),
               ["N", "A", "B"])
    checkEqual("layout: …and after the tab that was on its left",
               TerminalTabRules.order(LayoutOps.insertSplit(layout, target: "A", axis: "h", newPane: "N")),
               ["A", "N", "B"])
    var commits = PaneNoteCommits(panes: [])
    commits.baseline("R", note: "2612041056 舊的\n沒有時間的舊行")
    let stampNow = Date(timeIntervalSince1970: 1796300000)
    check("note stamps: a reopened tab's note is not stamped after the fact…",
          commits.commit("R", note: "2612041056 舊的\n沒有時間的舊行", now: stampNow) == nil)
    checkEqual("note stamps: …a line added after it is",
               commits.commit("R", note: "2612041056 舊的\n沒有時間的舊行\n新的一行", now: stampNow),
               "2612041056 舊的\n沒有時間的舊行\n\(TaskStore.statusStamp(stampNow)) 新的一行")

    // MARK: the × on a tab

    check("×: an AI that finished its turn, a quiet shell — closed at once",
          !TerminalTabRules.closeNeedsConfirmation(live: .quiet, activity: .ai)
          && !TerminalTabRules.closeNeedsConfirmation(live: .newOutput, activity: .ai)
          && !TerminalTabRules.closeNeedsConfirmation(live: .quiet, activity: .idle)
          && !TerminalTabRules.closeNeedsConfirmation(live: .quiet, activity: nil))
    check("×: an AI mid-turn or at a permission prompt, a command still running — asks first",
          TerminalTabRules.closeNeedsConfirmation(live: .running, activity: .ai)
          && TerminalTabRules.closeNeedsConfirmation(live: .permission, activity: nil)
          && TerminalTabRules.closeNeedsConfirmation(live: .quiet, activity: .service)
          && TerminalTabRules.closeNeedsConfirmation(live: .quiet, activity: .command))
    let clickAt = Date(timeIntervalSince1970: 1796300000)
    check("×: a double-click's second click (the next tab slid under it) closes nothing",
          TerminalTabRules.acceptsClose(lastClose: nil, now: clickAt)
          && !TerminalTabRules.acceptsClose(lastClose: clickAt, now: clickAt.addingTimeInterval(0.25))
          && TerminalTabRules.acceptsClose(lastClose: clickAt, now: clickAt.addingTimeInterval(0.7)))
}
