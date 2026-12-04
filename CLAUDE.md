# TaskDeck — guide for AI coding agents

macOS task workspace: 1 task = terminals + 1 markdown note. SwiftUI GUI ↔
unix socket ↔ `taskdeckd` (owns every PTY). Public, source-available repo
(PolyForm NC 1.0.0).

@CLAUDE.local.md

## Safety rules (non-negotiable)

- **Never kill `taskdeckd`** (`pkill taskdeckd`, `taskdeckctl shutdown`) on
  your own — it holds every live terminal session the user has. Daemon
  restarts (e.g. protocol changes) must be explicitly approved by the user
  and timed with them.
- **The GUI may be rebuilt/relaunched freely**: `Scripts/dev.sh` (build →
  install → `pkill -x TaskDeck` → relaunch). Sessions live in the daemon;
  this is always safe and is the normal dev loop.
- Protocol (`Sources/TaskDeckCore/Wire.swift`): additive changes only where
  possible; breaking changes bump `Wire.version` and imply a coordinated
  daemon restart.
- **No secrets in the repo — ever.** No API keys, tokens, or personal
  machine config. User config lives in
  `~/Library/Application Support/TaskDeck/` (never commit it). Personal,
  machine-specific notes for agents belong in `CLAUDE.local.md`
  (gitignored), not in this file.

## Build & test

- Swift Package Manager only: `swift build` / `Scripts/bundle.sh`. Do not
  use `xcodebuild` (Command Line Tools setups have no Xcode).
- Swift 5 language mode (tools-version 5.10), macOS 14+, SwiftTerm pinned
  to `1.x`.
- `Scripts/bundle.sh` signs with the keychain identity `JamesDesk Local
  Signing` when it exists (else ad-hoc): a fixed certificate keeps the
  designated requirement `identifier "app.taskdeck.TaskDeck" and certificate
  leaf = H"…"` across rebuilds, where ad-hoc made it a new cdhash each time —
  so macOS privacy grants (App 管理) survive every deploy instead of being
  asked for again. `Scripts/dev.sh` installs by copying the build next to
  `/Applications/JamesDesk.app` and swapping it in with two renames; a
  refusal stops before the GUI is touched, the old app intact.
- Headless verification via `taskdeckctl` against the running daemon:
  `ping` / `new <task> --cwd /tmp --cmd 'echo hi'` / `tail <paneID> 2` /
  `remove <paneID>`. Clean up panes you created; every other pane in
  `list` belongs to the user — do not touch.

## Seeing the UI without a screenshot permission

The GUI renders its own windows on request — no Screen Recording grant, no
focus change, safe while the user keeps working:

```sh
touch "$HOME/Library/Application Support/TaskDeck/snapshots/request"
# → snapshots/<stamp>-main.png (+ task-<slug>.png per popout) and latest.json
```

`latest.json` lists window frames, which bundled font families resolved,
the active background preset, per-List row counts (so an empty sidebar
in the PNG can be told from a capture miss), per task the account set
by hand vs the ones its terminals run (`accounts` — what the account menus,
which no capture draws, would show), and the task the main window shows
(`selection`). Metal terminal cells are drawn
through the layer tree; List rows through `cacheDisplay`; the result is
flattened over the window ink (0x0B0D12) because glass surfaces render as
cleared pixels. So the PNG is faithful for layout, type and tint, but NOT
for glass depth — the behind-window blur only exists in the compositor;
judging that needs a real screenshot from the user. See
`SnapshotService.swift`. Prefer this over `screencapture`, which fails from
a pane-hosted shell without a TCC grant.

## Driving the UI for a live test

`DevDriver` (beside SnapshotService) runs steps written to
`snapshots/drive.json` — write it under another name and rename it into place,
a half-written copy reads as nothing — and answers in
`snapshots/drive-result.json`: `newTask`, `select` / `restoreSelection`,
`tabMode`, `addShell`, `press {label}`, `reopenLast` (what ⇧⌘T runs),
`labels`, `state`, `deleteTask`, `wait`. `press` runs a button's own action by
its accessibility label. SwiftUI builds its accessibility tree only for an
assistive client, so from inside the app only AppKit-backed controls are
there (menus, the search field, the sidebar); a SwiftUI button the driver
must reach registers its action with `.devPressTarget(label, task:)`, which
does nothing unless a run has selected that test task (`DevPresses`) — the
tab ×, the 已關閉 button and its rows so far. It touches only tasks named
`JamesDesk 測試…` and presses only while the main window shows one, so a live
check (close a tab with its ×, reopen it from 已關閉) never reaches the user's
tasks. No permission prompt, no mouse, no focus change; the main window does
show the test task while a run lasts, and every run ends with it back on the
task it showed. Hover itself (the × appearing) cannot be driven this way.

Relaunching the GUI while the user is active: `Scripts/dev.sh` quits and
reopens the window (2–3 s). If the user may be typing in JamesDesk, gate it
on idleness (front app not JamesDesk, or ≥ 90 s without input) rather than
interrupting them.

## Diagnosing lag

`defaults write app.taskdeck.TaskDeck perfTrace -bool true`, relaunch, then
read `App Support/TaskDeck/perftrace.log` (5 s blocks: main-thread lag, which
SwiftUI drawing layers re-rendered and how often, who notified AppModel).
`defaults delete … perfTrace` and relaunch to switch it off. On macOS 27 every
SwiftUI drawing-layer re-render can wait for the window server to retire an
earlier frame, so anything that re-renders per frame pins the main thread:
never animate with a SwiftUI `repeatForever` (use a Core Animation layer —
`PulseRing`, `CursorBlock`), and publish model changes only when what the UI
shows actually changes.

A window that stopped redrawing while `sample` shows the main thread idle is
an Objective-C exception AppKit swallowed mid SwiftUI update; one thrown
during layout instead kills the GUI outright (AppKit's
`+[NSApplication _crashOnException:]`, never `reportException:`). The GUI
relaunches itself on either (`ExceptionRecovery`; terminals live in
taskdeckd) and appends the exception — with the reason the unified log
redacts — to `App Support/TaskDeck/exceptions.log`. Start there; a GUI that
vanished without an entry left a `TaskDeck-*.ips` in
`~/Library/Logs/DiagnosticReports` (`asiBacktraces` holds the exception's
stack). The four so far (10-26 → 11-17) were all one AppKit bug: an
NSRangeException from the sidebar List's group-row index set
(`NSTableBannerRowData`). Lane headers are therefore plain rows, not
`Section` headers — keep it that way (`sidebarSection` has the measurements).

Every terminal blank and a red dot in the sidebar dock means the GUI lost its
daemon connection — usually taskdeckd dropping a GUI that stopped reading
for 3 s (`daemon.log`: `made no write progress … dropping subscriber`; on
2026-10-29 the whole Mac was deep in swap). The GUI reconnects by itself
(`scheduleDaemonReconnect`, backoff in `DaemonReconnectRules`), connect-only:
a dot that stays red means the daemon itself is gone, and only 重連 or a
relaunch starts a new one.

## Design tokens (Night Lane)

`Theme.swift` is the single source: lane colours (`Theme.Lane`, one
saturated hue per sidebar lane), semantic `good/warn/crit`, the text ramp
`text…text4`, `Radius`, and the three type voices `Theme.Fonts.display /
ui / mono` (Bricolage Grotesque / Instrument Sans / JetBrains Mono, bundled
under `Support/Fonts`, registered via `ATSApplicationFontsPath`). Use those
instead of `.system(size:)` and literal colours in new UI.

## Conventions

- Code comments in English. Design tokens live in
  `Sources/TaskDeck/Theme.swift` (dark-first).
- **Task notes are free-form user documents.** The app (or you) may maintain
  ONLY these structured pieces, and must never reformat the rest of a note:
  - **frontmatter** lifecycle keys: `id` (permanent uuid), `status`,
    `created`, `group`, `group_since`, `latest`, `auto_archived`, `pinned`
    (`TaskStore.setFrontmatterValue` — scoped to the frontmatter block);
  - the top **session-manifest block** ("AI Session 紀錄"): a list right
    after the H1, closed by a `---` rule. Lines are written as
    `- <yyMMddHHmm> <team> <session-id> [remark]`
    (`TaskStore.recordSession`); legacy `- <team> <session-id>` lines stay
    as written (never back-filled). Written when the app launches an AI pane
    (a fresh id) or rebinds one to an id the block lacks — one line per
    session — and when the user picks 記到 AI Session 紀錄 in a pane's ⋯
    menu. The block is a timeline of account switches; its last record is
    the session in use. Recording that one again with a remark edits its
    line; recording one listed only above appends a new dated line (a
    switch back) and leaves the earlier line, remark included, as written.
    The flush guard (`mergeManifestLines`) is three-way: it only re-adds
    lines something ELSE added on disk, never the user's own edits or
    deletions; a dated line is matched by session + stamp (a legacy one by
    session alone), so a switch back made elsewhere survives;
  - the **`## 狀態` log**: newest-first status-history bullets
    (`TaskStore.prependStatusLog` / `replaceStatusLogEntry`) — James chose
    keeping status history IN the note (Obsidian-visible) over a sidecar
    file (decision 260721);
  - the **`## Resources`** section — URL bullets the "open resources" button
    launches (`ResourceOps.parse`); tab snapshots rewrite ONLY the
    `### Chrome` / `### Safari` subsections (`ResourceOps.setSnapshot`);
  - the **auto-archive annotation**: one trailing `> 🗄 …` blockquote when a
    task auto-archives after 30d of silence (`autoArchiveSweep`);
  - the **`## 分頁紀錄` section** at the end (`PaneLog`, see the pane-note
    bullets below): from its heading (followed by the `<!-- JamesDesk 維護…`
    notice) to `<!-- JamesDesk 分頁紀錄 結束 -->`. Never edit its markers;
    anything around it is the user's.
  Concurrent-edit safety: if an external (Obsidian) edit raced an in-app
  save, the external version is preserved under `<tasksDir>/conflicts/`.
- A task shows every AI account it is running (James 2026-12-03;
  `TaskAccountRules`, `AppModel.taskAccounts`): one header chip per account
  in tab order (×N; a click shows that tab, ×N pops an NSMenu of them — a
  plain Button like the others, since a SwiftUI Menu label loses its capsule), one
  「eng·ext2·claude」 chip in the sidebar row (tail-cut, gives way first), and
  the lane header's 「N 帳號」 counts the same lists. A tab counts only while
  an AI CLI is open in it — the activity sampler's process fact, never
  session files or hook signals (the 2026-11-04 guess built on those showed
  accounts no terminal ran) — and its account is its own label (an explicit
  不標明 leaves it out), else an AI pane's team, else its CLI's
  CLAUDE_CONFIG_DIR (`AccountRules`); unknown is left out. Right-click →
  固定顯示… pins a list by hand (`TaskMachineState.pinnedTeams`, a small pin)
  until 恢復自動. Every task starts automatic: the old hand-set
  `primaryTeam` is kept in the file but no longer read or seeded; nothing
  else read it (a new terminal's account is picked in the 新終端 menu).
- The sidebar lane 長期運行 (frontmatter `group: longrun`) holds tasks whose
  agents run for hours (sub-agents, loops); James moves tasks in and out by
  hand. It is sticky: no AI signal moves a task in or out, and it never
  sinks to 半封存 or auto-archives. The live state rides on the row as a
  badge instead (`GroupingRules.liveState`: 要授權 / 在跑 / 新輸出), and
  viewing such a task (selecting it, or having it on screen) acks its
  output — viewing acks only where an ack cannot move anything (here, and
  held stops below). A pending permission prompt is never acked by viewing.
- A stop that left work running is not 等你 (James, 2026-11-19). Claude's
  Stop hook payload lists `background_tasks` (sub-agents, workflows,
  background commands, monitors) and `session_crons` (CronCreate, /loop
  wake-ups); the status hook records the waking ones as `pending` (not
  memory upkeep, not an artifact's live-update watch, which wakes the
  session only when someone comments), and a
  sub-agent's tool call after the stop (hooks inside a sub-agent carry the
  parent's session_id plus `agent_id`) only beats `sub_seen` instead of
  flipping the session back to running. `BackgroundHoldRules` resolves such
  a stop to "background": AI 執行中, with 背景 N / ⏰ HH:mm chips and a 新輸出
  mark until viewed (viewing acks only those held sessions). The hold lapses
  — a fresh 等你 debt — after 30 min without a beat, or 10 min past the
  earliest wake-up; the AI's next turn reports its list afresh.
- The sidebar lane 置頂, at the top (frontmatter `pinned: true`, a marker
  kept apart from `group`), holds tasks that never finish — daily routines,
  career exploration — while they rest. Unlike 長期運行 it moves nothing out
  of the way: AI 執行中 / 等你 still take the task while its AI runs or owes
  a reply (the row carries a pin there), and every resting state (待開工 /
  已讀 / 等待外部) lands on the shelf instead, which never sinks to 半封存 or
  auto-archives. 長期運行 wins over the pin; leaving it falls back to the
  shelf. Unpinning restamps `group_since`, or the weeks spent on the shelf
  would count as silence and archive the task on the next sweep.
- AI pane resume: uuid is written to the note first, then the session
  starts with `--session-id`; restart uses `-r <uuid> || --session-id
  <uuid>` (single line, resumes or creates). `TeamDef.args` are captured
  into the pane spec at creation so restores start identically.
- Every pane is spawned with `TASKDECK_PANE=<spec id>`; the status hook
  (`Scripts/taskdeck-ai-status.sh`, also registered for SessionStart)
  writes `pane-sessions/<spec id>.json` = the session that pane last ran
  (`PaneSessionFiles`). Panes spawned before that tag existed report
  nothing, and the record sheet asks the user to pick instead of guessing.
- `taskdeckctl attach` (Ctrl-] detaches) mirrors a daemon pane onto a real
  tty; the "open in iTerm2" menu item builds on it. Both views share one
  PTY; on resize, last writer wins.
- Tab mode (分頁, James 2026-12-01), per task: machine state `viewMode:
  "tabs"` (absent = split) shows the grid panes one at a time behind a tab
  strip; `activeTab` is the pane on show. Rules in `TerminalTabRules` (layout
  order, stale → first, close → right neighbour else left, ⇧⌘] / ⇧⌘[ wrap,
  ⌘1–⌘9). It never edits `layout` and side panes are never tabs. Every tab's
  terminal view stays attached, stacked in one frame (no rebuild on a switch,
  one PTY size); a background one is `isHidden`, gives up first responder and
  sends no input (`TerminalStack`). Tab badges (在跑 / 新輸出 / 要授權) come
  from `AppModel.paneLive`, computed only for tasks in tab mode. The tab on
  show (the selected tab of the task on screen in the key window of the
  active app) counts as seen: it writes the strip's own per-session mark
  (`tabSeenAI`, UserDefaults, pruned and carried like `ackedAI`; rules in
  `TabSeenRules`), never `ackedAI` — the sidebar's 等你 / 已讀 does not move.
  A tab left behind lights 新輸出 again only for a newer stop; 要授權 is never
  marked. Which window is key is told by the role its glass probe registers
  (`WindowRoles`, `WindowRoleRules`), never by `frameAutosaveName`: SwiftUI
  replaces that name with its own, so until 2026-12-03 no task was ever "on
  screen" — no tab on show was marked, nothing on screen was acked, and a
  mainline alert fired while James was looking at the task.
  A pane also has its own name and AI-account label, set by hand (James
  2026-12-01; double-click a tab, its right-click menu, or the pane ⋯ menu
  in split mode): `PaneSpec.customTitle` (nil = `title`) and `teamLabel`
  (nil = `team` on an AI pane, else none; "" = none; else a team id), rules
  in `PaneLabelRules`. The tab and the header show the name plus a short
  alias chip, hidden when it would repeat the name (and in the header when
  it equals the AI pane's account badge). Display only: the daemon keeps the
  spawn `title`, and `team` / `startCommand` / resume / `primaryTeam` / the
  AI Session 紀錄 / the account menus never read either field. Both are
  absent until set, so an untouched pane's JSON is unchanged.
- A pane's own note (James 2026-12-03: every tab gets its own note):
  `PaneSpec.note`, free text kept beside `customTitle` / `teamLabel` — the
  source, machine-local; the task note's 分頁紀錄 only mirrors it (below);
  never on the wire. Stored as typed, "" = absent (`PaneNoteRules`). It lives
  with the spec: rename / relabel / rebind keep it, closing the pane drops it
  (its last version stays in the 分頁紀錄's 已關閉). The notes column shows one pane's note in a section above the
  task note (`PaneNoteSection`): the tab on show in tab mode (分頁備註), else
  the pane last focused (終端備註; the first grid pane when none), a side pane
  whenever it was the one last focused (`PaneNoteRules.target`). It folds
  (`paneNoteExpanded`, global) and grows with the text up to 220 pt / 30 % of
  the column, then scrolls; that height is part of the column budget,
  measured with the editor's own text attributes (`PaneNoteLayout`). A tab or
  pane header whose note has content carries a `note.text` mark whose tooltip
  is the start of the note (`PaneNoteRules.preview`); the header's mark, a
  tab's right-click and the pane ⋯ menu's 編輯備註… bring the note up unfolded
  with the keyboard in it (`TaskSession.editPaneNote`; a background tab is
  shown first, its terminal does not take the keyboard). Typing writes the
  spec per keystroke like the task note; the machine state saves 0.5 s
  later. The empty-note hint is drawn by the text view
  (`MarkdownTextView.placeholder`): marked text (注音 being composed) never
  reaches the binding, so a SwiftUI overlay would sit under it.
  Note lines (James 2026-12-03, to see where each tab was left without
  clicking it): while the one global switch is on (UserDefaults
  `tabNotePreviews`, default on; the switch at the tab strip's end and 終端 →
  顯示分頁備註), every tab carries its note as a second, dimmer line —
  `PaneNoteRules.line`: lines trimmed, blanks skipped, joined with 「 · 」,
  capped at 200 characters — tail-cut to the tab's width (the hover tooltip
  keeps the fuller note). Every tab is 39 pt tall while lines are on, note or
  not (26 off), and the line never widens a tab, so a note's first or last
  character moves nothing; tabs drop the note mark meanwhile. A split-mode
  pane header (and a side pane's) shows the line in its free space instead:
  no height of its own, so it never resizes a terminal, and it gives way
  first in a narrow pane. The lines come from `TaskSession.paneNoteLines`,
  refreshed on the machine-state save (0.5 s after the last keystroke) and
  published only when one changed — nothing flattens a note while rendering.
  Time stamps (James 2026-12-03, like the status line's): when a pane note
  is committed — its editor lets go of the keyboard, the column turns to
  another pane or goes away, a window resigns key, the app quits; never on
  the 0.5 s save while typing — every non-blank line new or changed since
  the last commit gets `statusStamp()` + " " after its indent / list / quote
  / heading marker, unless it already begins with a stamp
  (`statusHasStamp`: typed by hand, or an earlier one on a line edited
  after it — kept, as the status line keeps its own). Unchanged, moved or
  re-indented lines, blank lines, rules and fenced code are left alone; the
  baseline is the note as loaded (`PaneNoteCommits`), so nothing is stamped
  after the fact. The stored note, the tab line and the 分頁紀錄 all carry
  the stamps; the editor keeps the caret on its character across them
  (`PaneNoteRules.insertionOffset`).
- 分頁紀錄 (James 2026-12-04: the tabs' notes belong in the task note, so a
  task split over tabs shows where each one got to, and a tab closed when its
  work is done still says what it did): a `## 分頁紀錄` section appended at the
  end of the task's markdown note (`PaneLog`). Per Mac — found by `mac:<id>`
  in its markers, an id hashed from the host UUID (`MachineIdentity`), headed
  by the computer name — a 進行中 block lists every tab with a note or an AI
  conversation (name, account label, note as a blockquote, `對話：<team>
  <sid>` from the tab's hook report, else its launch id), rewritten 2 s after
  a machine-state save that changed it, at launch for every task, every 20 s
  for open tasks (a `/clear` changes the conversation); and a 已關閉 block
  where `TaskSession.closePane` — the only path that takes a pane out of a
  task (the ⋯ menu's 關閉, the exited bar's 關閉, the tab's ×) — inserts the closed tab's
  record (close time `yyMMddHHmm`, last note stamped like a commit, its
  conversation), newest first. A plain shell tab without a note is neither
  listed nor recorded. The app never changes or removes a record once
  written (James edits them in Obsidian), never touches another Mac's
  blocks, and keeps one Mac's blocks one run of lines whose insertions sit
  between non-blank lines, so two Macs' changes merge through git without a
  conflict (selftest runs `git merge-file`). Notes are quoted so no note line
  reads as the note's structure (manifest, `---`, `## 狀態`, `#` title). A
  task gets the section only once a tab has a note or a tab was closed; it
  goes again (the note as before) when neither holds. Deleting a task trashes
  the note as it stands (no records — there is nothing left to record in);
  收尾 keeps the tabs, so they stay in 進行中.
  The task note editor never shows the section (`TaskSession.editorText`,
  `PaneLog.editorSplit` / `spliceEditorEdit`): typing there can neither
  change nor revert it, its updates never move the caret, and an edit puts it
  back between the same text. The notes header's 分頁紀錄 button (shown when
  the note has one) reads it in a popover. Saving (`PaneLog.flush`, inside
  `flushNote`) takes a section that changed on disk — another Mac's blocks, a
  record edited in Obsidian — and puts back only this Mac's 進行中 plus
  records not yet written (`pendingClosed`, kept until a write lands); a
  conflict copy is kept only when the text OUTSIDE the section changed on
  disk and would be overwritten. A section write first reloads the note from
  disk unless the app holds unsaved typing, so it never overwrites an AI's or
  Obsidian's edit with a stale copy. The 續上 list leaves out conversations
  an open tab is running by its own report (the section now names them), and
  those of the closed tabs 已關閉 lists (below).
  It replaces the read-only `<tasksDir>/分頁備註/` copies (2026-12-03 → 04): at
  launch a copy carrying JamesDesk's notice goes to the Trash once every note
  line in it is in its task note's section, then the folder if empty.
- 重新打開關掉的分頁 (James 2026-12-04: 「能不能加一個功能把過去開過、後來關掉的
  tab 重新打開來？如果有記錄到正確的 tab 在執行的 AI Session，就自動還原」;
  `ClosedTabs`). `closePane` also puts the whole tab in this Mac's archive,
  `App Support/TaskDeck/closed-tabs/<task permanent id>.json`: its `PaneSpec`
  as it was (name, label, kind, account, args, cwd, side or grid, last note),
  the conversation it last ran, the 已關閉 record it wrote (the archive is this
  Mac's copy of those records — a record deleted from the note is still
  here), and the tab on its left. Every closed tab but a plain shell nobody
  named, labelled or noted that ran nothing. Deleting a task sends its archive
  to the Trash with the note. The list (`ClosedTabs.items`, newest first) is
  the archive's entries not reopened yet plus this Mac's 已關閉 records in the
  note no entry covers (same close minute and conversation, else name) — tabs
  closed before the archive existed; another Mac's records never (their
  transcripts are on that Mac). It is the 「↺ 已關閉 N」 button at the tab
  strip's end in tab mode, in the task header otherwise (a popover: name,
  account, close time, the note's first line, and what a click will do); ⇧⌘T
  (終端 → 重新打開「…」) takes its top row. Reopening (`ClosedTabs.plan`, then
  `TaskSession.reopen`) adds a new pane (new spec id) where the tab was —
  after its left neighbour, or first — with its name, label, account, args,
  cwd and note (`PaneNoteCommits.baseline`: only lines typed afterwards get
  stamps); a record alone gives name, account, note and conversation, and the
  conversation's transcript the directory. An AI conversation is resumed
  (`<team> <args> -r <sid> || … --session-id <sid>`, the AI pane's command)
  only when it checks out: `<configDir>/projects/*/<sid>.jsonl` exists under
  the account it is resumed with (where `claude -r` looks; the `<sid>/` folder
  beside it is sidecars) and its first `cwd` row is the tab's directory.
  Otherwise the tab's own account starts a new conversation, its id recorded
  in AI Session 紀錄 first like 新終端 → AI, and the reason is shown
  (`Reason`: not found, under another account, started elsewhere, codex /
  opencode keep no ids, account no longer configured → a plain shell). A
  shell that ran claude by hand comes back as that AI tab under its name.
  claude and claude-aigw share ~/.claude: the tab's own account wins over the
  report's. A conversation another tab on this Mac holds (an AI tab launched
  with it, or a running tab reporting it — `ClosedTabs.openTabs`) is never
  opened twice: the row says 已開著 and a click shows that tab. The tab's header
  then carries a chip (`ReopenNoticeChip`): 已接回原對話 (goes after 12 s) or
  沒接回原對話：<why> (stays until clicked; the tooltip has the whole story and
  points at 續上 when the conversation is still on this Mac). The record is
  never changed; the entry is marked reopened and leaves the list (a record
  alone gets an entry of its own, already reopened); closing the tab again
  adds a new one. 續上 keeps to conversations no tab holds, open or closed.
  `taskdeck-selftest --reopen-dry-run [task…]` prints, read-only, what every
  row on this Mac would do — outcome, directory, the command typed — without
  starting anything.
- The tab ×: a hovered tab shows one at its right end (its room is kept in
  every tab, so hovering changes no width); it is an overlay over the tab, not
  inside its Button, so a hidden × lets the click through. It calls
  `closePane` like the ⋯ menu's 關閉, at once — the tab is a ⇧⌘T away — and
  asks first only while something in the tab is at work
  (`TerminalTabRules.closeNeedsConfirmation`: AI 在跑 or 要授權, a command
  running). A second × within 0.6 s, and the double-click rename it would
  turn into on the tab sliding under the pointer, are ignored
  (`acceptsClose`).
- The main window's task survives a relaunch (UserDefaults `selectedTask`,
  plus `selectedTaskKey` = its permanent id for a rename in between;
  `LaunchSelectionRules`); it used to be the first active task every time,
  so each deploy moved James off the task he was in. No match → first
  active task, as before.
