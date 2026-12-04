# TaskDeck — guide for AI coding agents

macOS task workspace: 1 task = terminals + 1 markdown note. SwiftUI GUI ↔
unix socket ↔ `taskdeckd` (owns every PTY). Public, source-available repo
(PolyForm NC 1.0.0).

@Codex.local.md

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
  machine-specific notes for agents belong in `Codex.local.md`
  (gitignored), not in this file.

## Build & test

- Swift Package Manager only: `swift build` / `Scripts/bundle.sh`. Do not
  use `xcodebuild` (Command Line Tools setups have no Xcode).
- Swift 5 language mode (tools-version 5.10), macOS 14+, SwiftTerm pinned
  to `1.x`.
- Headless verification via `taskdeckctl` against the running daemon:
  `ping` / `new <task> --cwd /tmp --cmd 'echo hi'` / `tail <paneID> 2` /
  `remove <paneID>`. Clean up panes you created; every other pane in
  `list` belongs to the user — do not touch.

## Conventions

- Code comments in English. Design tokens live in
  `Sources/TaskDeck/Theme.swift` (dark-first).
- **Task notes are free-form user documents.** The only structure the app
  (or you) may maintain is (a) the top session-manifest block: a list right
  after the H1, closed by a `---` rule, lines
  `- <yyMMddHHmm> <team> <session-id> [remark]` (`TaskStore.recordSession`;
  legacy `- <team> <session-id>` lines stay as written); and (b) the
  `## Resources` section — URL
  bullets the "open resources" button launches (`ResourceOps.parse`), where
  tab snapshots rewrite ONLY the `### Chrome` / `### Safari` subsections
  (`ResourceOps.setSnapshot`); and (c) the `## 分頁紀錄` section at the end
  (`PaneLog`: each Mac's tabs and closed tabs, between JamesDesk's comment
  markers — never edit the markers). Never add other template sections or
  reformat the rest of a note.
- Closed tabs (`ClosedTabs`): `closePane` keeps each one's whole spec in
  `App Support/TaskDeck/closed-tabs/<task id>.json`; 已關閉 / ⇧⌘T reopen it
  (also from a note record alone), resuming an AI conversation only when its
  transcript is under the account's config dir and was started in the tab's
  directory, never onto a conversation another tab holds.
- AI pane resume: uuid is written to the note first, then the session
  starts with `--session-id`; restart uses `-r <uuid> || --session-id
  <uuid>` (single line, resumes or creates). `TeamDef.args` are captured
  into the pane spec at creation so restores start identically.
- `taskdeckctl attach` (Ctrl-] detaches) mirrors a daemon pane onto a real
  tty; the "open in iTerm2" menu item builds on it. Both views share one
  PTY; on resize, last writer wins.
