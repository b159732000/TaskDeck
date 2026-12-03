// Self-checks for TaskDeckCore (no XCTest/swift-testing on CLT toolchains).
// Run: `swift run taskdeck-selftest` — prints one line per check, exits 1 on
// any failure.
import Foundation
import TaskDeckCore

var failures = 0

func check(_ name: String, _ cond: @autoclosure () -> Bool) {
    if cond() {
        print("ok   \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

func multilineShiftReturn(
    _ keyCode: UInt16,
    shift: Bool = false,
    command: Bool = false,
    option: Bool = false,
    control: Bool = false
) -> [UInt8]? {
    TerminalInputEncoding.multilineShiftReturn(
        keyCode: keyCode,
        shift: shift,
        command: command,
        option: option,
        control: control
    )
}

check("terminal input: main Shift+Return stays distinct from submit",
      multilineShiftReturn(36, shift: true) == [0x0a])
check("terminal input: keypad Shift+Enter uses the same mapping",
      multilineShiftReturn(76, shift: true) == [0x0a])
check("terminal input: plain Return remains on SwiftTerm's normal path",
      multilineShiftReturn(36) == nil)
// A lone LF cannot be mistaken for the Escape key; an ESC-prefixed sequence
// can be, if the reader tokenizes the two bytes separately.
check("terminal input: Shift+Return carries no splittable ESC prefix",
      multilineShiftReturn(36, shift: true)?.first != 0x1b)
check("terminal input: modified Shift+Return is not stolen",
      multilineShiftReturn(36, shift: true, option: true) == nil
      && multilineShiftReturn(36, shift: true, command: true) == nil
      && multilineShiftReturn(36, shift: true, control: true) == nil)

/// True when `a` occurs before `b` in `s` (both must exist).
func ordered(_ s: String, _ a: String, _ b: String) -> Bool {
    guard let ra = s.range(of: a), let rb = s.range(of: b) else { return false }
    return ra.lowerBound < rb.lowerBound
}

// MARK: remote terminal surface — additive wire carrier + resize lease

var surfaceWire = WireMessage(type: "replay")
surfaceWire.surfaceVersion = Wire.remoteSurfaceVersion
surfaceWire.surfaceClientID = "view-a"
surfaceWire.paneEpoch = "epoch-a"
surfaceWire.surfaceRevision = 7
surfaceWire.setSurfaceSnapshot([0x00, 0x1b, 0xff])
let surfaceReader = FrameCodec.Reader()
surfaceReader.append(FrameCodec.encode(surfaceWire))
let decodedSurfaceWire = surfaceReader.next()
check("surface wire: opaque snapshot round-trips",
      decodedSurfaceWire?.surfaceSnapshotBytes == [0x00, 0x1b, 0xff])
check("surface wire: pane epoch + revision round-trip",
      decodedSurfaceWire?.surfaceVersion == Wire.remoteSurfaceVersion
      && decodedSurfaceWire?.paneEpoch == "epoch-a"
      && decodedSurfaceWire?.surfaceRevision == 7)

let legacyWireJSON = Data(#"{"type":"replay","data":"eA==","futureField":true}"#.utf8)
let legacyWire = try? JSONDecoder().decode(WireMessage.self, from: legacyWireJSON)
check("surface wire: legacy frame decodes with no capability",
      legacyWire?.dataBytes == [0x78]
      && legacyWire?.surfaceVersion == nil
      && legacyWire?.surfaceSnapshot == nil)

var lease = ResizeLeaseState()
let firstLease = lease.acquire(ownerID: "conn-a:view-a", nowMS: 100, ttlMS: 50,
                               token: "token-a")
check("resize lease: first owner acquires",
      firstLease?.token == "token-a"
      && firstLease?.generation == 1
      && firstLease?.expiresAtMS == 150)
check("resize lease: competing live owner is denied",
      lease.acquire(ownerID: "conn-b:view-b", nowMS: 120, ttlMS: 50,
                    token: "token-b") == nil)
let renewedLease = lease.acquire(ownerID: "conn-a:view-a", nowMS: 130, ttlMS: 50,
                                 token: "must-not-replace")
check("resize lease: same owner renews credential",
      renewedLease?.token == "token-a"
      && renewedLease?.generation == 1
      && renewedLease?.expiresAtMS == 180)
check("resize lease: valid resize renews",
      lease.validateAndRenew(ownerID: "conn-a:view-a", token: "token-a",
                             generation: 1, nowMS: 150, ttlMS: 50)?.expiresAtMS == 200)
check("resize lease: wrong token cannot resize",
      lease.validateAndRenew(ownerID: "conn-a:view-a", token: "stale",
                             generation: 1, nowMS: 160, ttlMS: 50) == nil)
let secondLease = lease.acquire(ownerID: "conn-b:view-b", nowMS: 200, ttlMS: 40,
                                token: "token-b")
check("resize lease: expiry permits new generation",
      secondLease?.token == "token-b" && secondLease?.generation == 2)
check("resize lease: expired owner's credential stays stale",
      !lease.isOwned(by: "conn-a:view-a", token: "token-a", generation: 1, at: 201))
check("resize lease: stale release cannot revoke new owner",
      !lease.release(ownerID: "conn-a:view-a", token: "token-a", generation: 1)
      && lease.isOwned(by: "conn-b:view-b", token: "token-b", generation: 2, at: 201))
check("resize lease: connection teardown revokes owner",
      lease.revoke(ownerID: "conn-b:view-b") && lease.grant == nil)

var claimedLease = ResizeLeaseState()
_ = claimedLease.acquire(ownerID: "conn-a:view-a", nowMS: 10, ttlMS: 100,
                         token: "old-token")
let claimedGrant = claimedLease.claim(ownerID: "conn-b:view-b", nowMS: 20, ttlMS: 100,
                                      token: "focus-token")
check("resize lease: focused viewer preempts immediately",
      claimedGrant?.ownerID == "conn-b:view-b"
      && claimedGrant?.token == "focus-token"
      && claimedGrant?.generation == 2)
check("resize lease: claim invalidates old in-flight resize",
      !claimedLease.isOwned(by: "conn-a:view-a", token: "old-token", generation: 1, at: 21))
let sameClaim = claimedLease.claim(ownerID: "conn-b:view-b", nowMS: 30, ttlMS: 100,
                                   token: "must-not-replace")
check("resize lease: repeated focus keeps credential stable",
      sameClaim?.token == "focus-token" && sameClaim?.generation == 2)

// MARK: terminal attach — replay/live barrier is per view

var replayBuffer = ReplayFirstOutputBuffer()
check("terminal replay: pre-response live is dropped as snapshot overlap",
      !replayBuffer.appendLive(Array("duplicate".utf8)) && replayBuffer.drain().isEmpty)
check("terminal replay: response opens applying phase",
      replayBuffer.receivedReplayResponse()
      && replayBuffer.phase == .applyingReplay)
check("terminal replay: post-snapshot live waits for UI replay",
      !replayBuffer.appendLive(Array("after-snapshot".utf8))
      && replayBuffer.drain().isEmpty)
check("terminal replay: applying replay releases newer bytes",
      replayBuffer.replayApplied()
      && replayBuffer.drain() == Array("after-snapshot".utf8))
check("terminal replay: live output is immediately deliverable",
      replayBuffer.appendLive(Array("live".utf8))
      && replayBuffer.drain() == Array("live".utf8))

var emptyReplayBuffer = ReplayFirstOutputBuffer()
_ = emptyReplayBuffer.receivedReplayResponse()
check("terminal replay: empty replay still unlocks subscription",
      !emptyReplayBuffer.replayApplied()
      && emptyReplayBuffer.phase == .live
      && emptyReplayBuffer.appendLive([0x78]))

var cancelledReplayBuffer = ReplayFirstOutputBuffer()
_ = cancelledReplayBuffer.receivedReplayResponse()
_ = cancelledReplayBuffer.appendLive([0x6f, 0x6c, 0x64])
cancelledReplayBuffer.cancel()
check("terminal replay: cancelled generation drops late output",
      cancelledReplayBuffer.phase == .cancelled
      && !cancelledReplayBuffer.replayApplied()
      && !cancelledReplayBuffer.appendLive([0x6e, 0x65, 0x77])
      && cancelledReplayBuffer.drain().isEmpty)

// MARK: terminal attach — conservative truncated OpenTUI recovery

let syncBegin = Array("\u{1b}[?2026h".utf8)
var truncatedTUIReplay = Array("29;6H".utf8) // ring begins inside a lost CSI
truncatedTUIReplay.append(contentsOf: syncBegin)
truncatedTUIReplay.append(contentsOf: Array("first draw\u{1b}[?2026l".utf8))
truncatedTUIReplay.append(contentsOf: syncBegin)
truncatedTUIReplay.append(contentsOf: Array("second draw\u{1b}[?2026l".utf8))
truncatedTUIReplay.append(contentsOf: repeatElement(
    0x20, count: TerminalReplayRecovery.daemonReplayCapacity - truncatedTUIReplay.count))
let recoveryPlan = TerminalReplayRecovery.plan(
    for: truncatedTUIReplay, allowMouseModeRecovery: true)
let recoveredReplay = recoveryPlan.prepare(truncatedTUIReplay)
let expectedMousePrefix = Array("\u{1b}[?1000h\u{1b}[?1006h".utf8)
check("terminal recovery: full repeated OpenTUI replay is recognized",
      recoveryPlan.applicationPagingFallback)
check("terminal recovery: partial leading CSI is discarded",
      recoveryPlan.startOffset == 5)
check("terminal recovery: local mouse state precedes first complete draw",
      recoveredReplay.starts(with: expectedMousePrefix + syncBegin))
check("terminal recovery: pane metadata is required",
      TerminalReplayRecovery.plan(
          for: truncatedTUIReplay, allowMouseModeRecovery: false) == .init())

var completeTUIReplay = truncatedTUIReplay
let mouseSetup = Array("\u{1b}[?1000;1006h".utf8)
completeTUIReplay.replaceSubrange(0 ..< 5, with: mouseSetup)
check("terminal recovery: existing combined mouse setup is never overridden",
      TerminalReplayRecovery.plan(
          for: completeTUIReplay, allowMouseModeRecovery: true) == .init())
var encodingOnlyTUIReplay = truncatedTUIReplay
let mouseEncodingOnly = Array("\u{1b}[?1006h".utf8)
encodingOnlyTUIReplay.replaceSubrange(0 ..< 5, with: mouseEncodingOnly)
check("terminal recovery: 1006 encoding alone does not imply mouse tracking",
      TerminalReplayRecovery.plan(
          for: encodingOnlyTUIReplay,
          allowMouseModeRecovery: true).applicationPagingFallback)
var hostileParameterReplay = truncatedTUIReplay
let oversizedParameter = Array(
    ("\u{1b}[?" + String(repeating: "9", count: 1024) + "h").utf8)
hostileParameterReplay.replaceSubrange(0 ..< 5, with: oversizedParameter)
check("terminal recovery: oversized CSI parameter cannot overflow parser",
      TerminalReplayRecovery.plan(
          for: hostileParameterReplay,
          allowMouseModeRecovery: true).applicationPagingFallback)
check("terminal recovery: non-full replay is left untouched",
      TerminalReplayRecovery.plan(
          for: Array(truncatedTUIReplay.prefix(4096)),
          allowMouseModeRecovery: true) == .init())

// MARK: title search — contiguous literal substring, title only

let searchTitle = "Keycap PRO-1816- [FE-GL] PRO-1280 keycap键帽生成器"

check("search: empty query matches",
      TaskSearchRules.matchesTitle(searchTitle, query: ""))
check("search: whitespace-only query matches",
      TaskSearchRules.matchesTitle(searchTitle, query: " \n\t "))
check("search: trims query edges",
      TaskSearchRules.matchesTitle(searchTitle, query: "  PRO-1816  "))
check("search: contiguous substring matches",
      TaskSearchRules.matchesTitle(searchTitle, query: "PRO-1816"))
check("search: ASCII case-insensitive",
      TaskSearchRules.matchesTitle(searchTitle, query: "keyCAP"))
check("search: Chinese substring matches",
      TaskSearchRules.matchesTitle(searchTitle, query: "键帽生成"))
check("search: no fuzzy token matching",
      !TaskSearchRules.matchesTitle(searchTitle, query: "Keycap PRO-1280"))
check("search: internal punctuation remains significant",
      !TaskSearchRules.matchesTitle(searchTitle, query: "PRO-1816 [FE-GL]"))
check("search: reordered text does not match",
      !TaskSearchRules.matchesTitle(searchTitle, query: "PRO-1280 PRO-1816"))
check("search: brackets are ordinary text",
      TaskSearchRules.matchesTitle(searchTitle, query: "[FE-GL]"))
check("search: regex wildcard is not evaluated",
      !TaskSearchRules.matchesTitle("plain title", query: ".*"))
check("search: regex anchor is not evaluated",
      !TaskSearchRules.matchesTitle("plain title", query: "^plain"))

let decomposedCafe = "Cafe" + String(UnicodeScalar(0x0301)!)
check("search: canonically equivalent Unicode matches",
      TaskSearchRules.matchesTitle("Café review", query: decomposedCafe))
check("search: accent is not discarded",
      !TaskSearchRules.matchesTitle("Café review", query: "cafe"))
check("search: no simplified/traditional conversion",
      !TaskSearchRules.matchesTitle("鍵帽生成器", query: "键帽"))
check("search: no width conversion",
      !TaskSearchRules.matchesTitle("ＰＲＯ task", query: "pro"))
check("search: grapheme cluster matches",
      TaskSearchRules.matchesTitle("Family 👨‍👩‍👧‍👦 task", query: "👨‍👩‍👧‍👦"))

let note = """
---
status: active
---

# demo

- claude3 abc-123

---

隨手筆記，這行不該被動到。

## Resources

- https://staging.meshy.ai/workspace
- safari: [PRO-1](https://linear.app/meshy/issue/PRO-1)
- https://meshyai.slack.com/archives/C0123/p1712345678901234
- slack://channel?team=T1&id=C9

### Chrome

- [old tab](https://old.example.com)

## 其他段

- https://not-a-resource.example.com
"""

// MARK: parse — kinds, prefixes, subsection defaults, section bounds

let rs = ResourceOps.parse(note)
check("parse: count", rs.count == 5)
check("parse: bare url → chrome", rs.count > 0 && rs[0].kind == .chrome)
check("parse: explicit safari prefix", rs.count > 1 && rs[1].kind == .safari && rs[1].title == "PRO-1")
check("parse: *.slack.com inferred", rs.count > 2 && rs[2].kind == .slack)
check("parse: slack:// is a URL not a prefix",
      rs.count > 3 && rs[3].kind == .slack && rs[3].url == "slack://channel?team=T1&id=C9")
check("parse: ### Chrome subsection default", rs.count > 4 && rs[4].kind == .chrome)
check("parse: other sections ignored", !rs.contains { $0.url.contains("not-a-resource") })

// MARK: snapshot — replaces only the ### Chrome bullets

let out = ResourceOps.setChromeSnapshot(note, entries: [
    (title: "new [1]", url: "https://a.example.com"),
    (title: "b", url: "https://b.example.com"),
])
check("snapshot: old bullets replaced", !out.contains("old.example.com"))
check("snapshot: titles sanitized", out.contains("- [new (1)](https://a.example.com)"))
check("snapshot: freeform text untouched", out.contains("隨手筆記，這行不該被動到。"))
check("snapshot: hand-written resources untouched",
      out.contains("- safari: [PRO-1](https://linear.app/meshy/issue/PRO-1)"))
check("snapshot: later sections untouched",
      out.contains("## 其他段") && out.contains("not-a-resource.example.com"))
let again = ResourceOps.setChromeSnapshot(out, entries: [(title: "c", url: "https://c.example.com")])
check("snapshot: idempotent — one ### Chrome", again.components(separatedBy: "### Chrome").count == 2)
check("snapshot: re-snapshot replaces", !again.contains("a.example.com") && again.contains("c.example.com"))

// MARK: snapshot — Safari subsection is independent of Chrome's

let withSafari = ResourceOps.setSnapshot(again, subsection: "Safari", entries: [
    (title: "Linear", url: "https://linear.app/x"),
])
check("safari: own subsection", withSafari.contains("### Safari")
      && withSafari.contains("(https://linear.app/x)"))
check("safari: chrome bullets untouched", withSafari.contains("c.example.com"))
let safariAgain = ResourceOps.setSnapshot(withSafari, subsection: "Safari",
                                          entries: [(title: "y", url: "https://y.example.com")])
check("safari: re-snapshot replaces only safari",
      !safariAgain.contains("linear.app/x") && safariAgain.contains("c.example.com")
      && safariAgain.components(separatedBy: "### Safari").count == 2)
check("safari: parsed with safari kind",
      ResourceOps.parse(safariAgain).contains { $0.kind == .safari && $0.url == "https://y.example.com" })

// MARK: snapshot — creates section when missing

let bare = ResourceOps.setChromeSnapshot("# t\n\n就一行",
                                         entries: [(title: "x", url: "https://x.example.com")])
check("snapshot: creates ## Resources", bare.contains("## Resources") && bare.contains("### Chrome"))
check("snapshot: created section parses", ResourceOps.parse(bare).count == 1)
check("snapshot: created section sits above free text", ordered(bare, "## Resources", "就一行"))

// MARK: top placement — new sections land under the manifest, above notes,
// closed by a --- rule so rewrites can't eat free text

let topNote = "---\nstatus: active\n---\n\n# demo\n\n- claude3 abc-123\n\n---\n\n自由筆記在下面。\n"
let topOut = ResourceOps.setChromeSnapshot(topNote, entries: [(title: "t", url: "https://t.example.com")])
check("top: manifest → resources → notes order",
      ordered(topOut, "- claude3 abc-123", "## Resources")
      && ordered(topOut, "## Resources", "自由筆記在下面。"))
check("top: block closed by --- before notes",
      (topOut.contains("---\n\n自由筆記在下面。") || topOut.contains("---\n自由筆記在下面。"))
      && ResourceOps.parse(topOut).count == 1)

let topNoisy = topOut.replacingOccurrences(
    of: "自由筆記在下面。",
    with: "自由筆記在下面。\n\n- https://free-note-link.example.com")
check("top: bullets below --- are not resources",
      !ResourceOps.parse(topNoisy).contains { $0.url.contains("free-note-link") })

let topAgain = ResourceOps.setChromeSnapshot(topNoisy, entries: [(title: "u", url: "https://u.example.com")])
check("top: re-snapshot replaces bullets only",
      !topAgain.contains("t.example.com") && topAgain.contains("u.example.com"))
check("top: re-snapshot keeps free notes",
      topAgain.contains("自由筆記在下面。") && topAgain.contains("free-note-link.example.com"))
check("top: still exactly one ### Chrome", topAgain.components(separatedBy: "### Chrome").count == 2)

let withSession = TaskStore.appendSessionLine(topOut, line: "- claude new-999")
check("top: session line joins manifest, not resources",
      ordered(withSession, "- claude new-999", "## Resources"))
check("top: manifest line count", TaskStore.manifestLines(withSession).count == 2)

// MARK: edge — heading at EOF must not crash

check("edge: heading at EOF parses empty", ResourceOps.parse("# t\n\n## Resources").isEmpty)
_ = ResourceOps.setChromeSnapshot("# t\n\n## Resources",
                                  entries: [(title: "x", url: "https://x.example.com")])
check("edge: snapshot onto EOF heading survives", true)

// MARK: frontmatter — waiting-group round trip

let fmNote = "---\nstatus: active\ncreated: 2026-07-17 20:00\n---\n\n# t\n\n內文 group: waiting 這行不是 frontmatter"
let parked = TaskStore.setFrontmatterValue(
    TaskStore.setFrontmatterValue(fmNote, key: "group", value: "waiting"),
    key: "waiting_since", value: "2026-07-17 21:00")
check("fm: park sets group", TaskStore.frontmatter(parked)["group"] == "waiting")
check("fm: park sets since", TaskStore.frontmatter(parked)["waiting_since"] == "2026-07-17 21:00")
let unparked = TaskStore.removeFrontmatterKey(
    TaskStore.removeFrontmatterKey(parked, key: "group"), key: "waiting_since")
check("fm: unpark removes both",
      TaskStore.frontmatter(unparked)["group"] == nil
      && TaskStore.frontmatter(unparked)["waiting_since"] == nil)
check("fm: body text untouched", unparked.contains("內文 group: waiting 這行不是 frontmatter"))
check("fm: other keys survive", TaskStore.frontmatter(unparked)["created"] == "2026-07-17 20:00")
check("fm: remove absent key is no-op",
      TaskStore.removeFrontmatterKey(fmNote, key: "group") == fmNote)

// setFrontmatterValue must scope to frontmatter, never rewrite a body line
let bodyLookalike = "---\nstatus: active\n---\n\n# t\n\n正文 group: 設計討論 這行不能被動\n"
let setG = TaskStore.setFrontmatterValue(bodyLookalike, key: "group", value: "waiting")
check("fm-set: body look-alike line untouched", setG.contains("正文 group: 設計討論 這行不能被動"))
check("fm-set: key inserted into frontmatter", TaskStore.frontmatter(setG)["group"] == "waiting")
let setG2 = TaskStore.setFrontmatterValue(setG, key: "group", value: "read")
check("fm-set: update existing key stays in frontmatter", TaskStore.frontmatter(setG2)["group"] == "read")
check("fm-set: update didn't touch body", setG2.contains("正文 group: 設計討論 這行不能被動"))

let mainlined = TaskStore.setFrontmatterValue(bodyLookalike, key: "priority", value: "main")
check("fm-priority: mainline marker stored", TaskStore.frontmatter(mainlined)["priority"] == "main")
let unmainlined = TaskStore.removeFrontmatterKey(mainlined, key: "priority")
check("fm-priority: marker removal keeps body",
      TaskStore.frontmatter(unmainlined)["priority"] == nil
      && unmainlined.contains("正文 group: 設計討論 這行不能被動"))

// MARK: archive ordering — completion time, never creation time

let archiveTemp = FileManager.default.temporaryDirectory
    .appendingPathComponent("taskdeck-archive-sort-\(UUID().uuidString)")
let archiveStore = TaskStore(dir: archiveTemp)
func archiveNote(created: String, archiveKey: String? = nil,
                 archiveValue: String? = nil) -> String {
    var rows = ["---", "status: done", "created: \(created)"]
    if let archiveKey, let archiveValue { rows.append("\(archiveKey): \(archiveValue)") }
    rows += ["---", "", "# archived"]
    return rows.joined(separator: "\n")
}
archiveStore.write("created-new-archived-old", archiveNote(
    created: "2026-07-30 10:00",
    archiveKey: "archived_at", archiveValue: "2026-07-20 10:00:00"
))
archiveStore.write("created-old-archived-new", archiveNote(
    created: "2026-07-01 10:00",
    archiveKey: "archived_at", archiveValue: "2026-07-30 10:00:00"
))
archiveStore.write("auto-archive-compat", archiveNote(
    created: "2026-07-29 10:00",
    archiveKey: "auto_archived", archiveValue: "2026-07-25 10:00"
))
archiveStore.write("legacy-mtime", archiveNote(created: "2026-07-28 10:00"))
let archiveTestDF = DateFormatter()
archiveTestDF.locale = Locale(identifier: "en_US_POSIX")
archiveTestDF.dateFormat = "yyyy-MM-dd HH:mm:ss"
let legacyMtime = archiveTestDF.date(from: "2026-07-28 10:00:00")!
try? FileManager.default.setAttributes(
    [.modificationDate: legacyMtime],
    ofItemAtPath: archiveStore.noteURL("legacy-mtime").path
)
let archivedRows = archiveStore.scan()
let archiveOrder = archivedRows.sorted(by: TaskSortRules.archivedNewestFirst).map(\.id)
check("archive-sort: newest archive wins despite older creation",
      archiveOrder.first == "created-old-archived-new")
check("archive-sort: exact, legacy mtime, auto fallback, old exact",
      archiveOrder == [
          "created-old-archived-new",
          "legacy-mtime",
          "auto-archive-compat",
          "created-new-archived-old",
      ])
check("archive-sort: auto_archived compatibility parsed",
      archivedRows.first(where: { $0.id == "auto-archive-compat" })?.archivedAt != nil)
check("archive-sort: legacy done falls back to file mtime",
      abs((archivedRows.first(where: { $0.id == "legacy-mtime" })?.archivedAt
           ?? .distantPast).timeIntervalSince(legacyMtime)) < 1)
try? FileManager.default.removeItem(at: archiveTemp)

// MARK: 置頂 marker — parsed from frontmatter only, apart from `group`

let pinTemp = FileManager.default.temporaryDirectory
    .appendingPathComponent("taskdeck-pin-\(UUID().uuidString)")
let pinStore = TaskStore(dir: pinTemp)
pinStore.write("pinned-read", "---\npinned: true\ngroup: read\nstatus: active\n---\n\n# 面試題庫\n")
pinStore.write("plain", "---\nstatus: active\n---\n\n# plain\n\npinned: true 這行在正文，不算\n")
let pinRows = pinStore.scan()
check("pin: frontmatter pinned: true → isPinned, group kept",
      pinRows.first(where: { $0.id == "pinned-read" }).map { $0.isPinned && $0.group == "read" } == true)
check("pin: a body line that looks like the key does not pin",
      pinRows.first(where: { $0.id == "plain" })?.isPinned == false)
try? FileManager.default.removeItem(at: pinTemp)

let autoParked = """
---
status: active
group: waiting
group_since: 2026-06-01 10:00
---

# auto lifecycle

正文 auto_archived: 只是文字，不能被動
"""
let firstAutoArchive = TaskStore.markArchived(
    autoParked, at: "2026-07-01 10:00:00", automatic: true
)
check("archive-lifecycle: automatic archive writes canonical + source marker",
      TaskStore.frontmatter(firstAutoArchive)["archived_at"] == "2026-07-01 10:00:00"
      && TaskStore.frontmatter(firstAutoArchive)["auto_archived"] == "2026-07-01 10:00:00")
let reactivatedAuto = TaskStore.markActive(firstAutoArchive)
check("archive-lifecycle: reactivating auto archive clears stale archive + parking",
      TaskStore.frontmatter(reactivatedAuto)["status"] == "active"
      && TaskStore.frontmatter(reactivatedAuto)["archived_at"] == nil
      && TaskStore.frontmatter(reactivatedAuto)["auto_archived"] == nil
      && TaskStore.frontmatter(reactivatedAuto)["group"] == nil
      && TaskStore.frontmatter(reactivatedAuto)["group_since"] == nil)
check("archive-lifecycle: reactivation leaves free-form body untouched",
      reactivatedAuto.contains("正文 auto_archived: 只是文字，不能被動"))
let secondAutoArchive = TaskStore.markArchived(
    reactivatedAuto, at: "2026-07-30 12:00:00", automatic: true
)
check("archive-lifecycle: reactivated task can auto-archive again",
      TaskStore.frontmatter(secondAutoArchive)["archived_at"] == "2026-07-30 12:00:00"
      && TaskStore.frontmatter(secondAutoArchive)["auto_archived"] == "2026-07-30 12:00:00")
let manualAfterAuto = TaskStore.markArchived(
    firstAutoArchive, at: "2026-07-30 13:00:00"
)
check("archive-lifecycle: manual archive clears stale automatic marker",
      TaskStore.frontmatter(manualAfterAuto)["archived_at"] == "2026-07-30 13:00:00"
      && TaskStore.frontmatter(manualAfterAuto)["auto_archived"] == nil)

// MARK: manifest merge-guard — three-way: rescue external additions only

let baseNote = "---\nstatus: active\n---\n\n# t\n\n- claude3 keep-456\n\n---\n\n內文"
// Another writer (vault sync) added old-123 on disk since this window synced.
let diskNote = "---\nstatus: active\n---\n\n# t\n\n- claude-eng old-123\n- claude3 keep-456\n\n---\n\n內文"
let staleMemory = "---\nstatus: active\n---\n\n# t\n\n- claude3 keep-456\n- claude-eng new-789\n\n---\n\n內文（多打了幾個字）"
let mergedNote = TaskStore.mergeManifestLines(disk: diskNote, into: staleMemory, base: baseNote)
check("merge: externally added line rescued, no marker",
      mergedNote.contains("- claude-eng old-123\n") && !mergedNote.contains("←自動保留"))
check("merge: memory's new line kept", mergedNote.contains("- claude-eng new-789"))
check("merge: shared line not duplicated",
      mergedNote.components(separatedBy: "keep-456").count == 2)
check("merge: body edits preserved", mergedNote.contains("內文（多打了幾個字）"))
check("merge: idempotent",
      TaskStore.mergeManifestLines(disk: diskNote, into: mergedNote, base: baseNote) == mergedNote)
check("merge: no manifest on disk is a no-op",
      TaskStore.mergeManifestLines(disk: "# t\n\n無 manifest", into: staleMemory, base: baseNote)
          == staleMemory)
// The 261110 bug: an autosave caught a half-typed line, the user kept typing —
// the half line must NOT come back as a "←自動保留" ghost.
let halfTyped = "# t\n\n- claude-eng 53ec99de-248f-40e7-bfc2-dc8b049736e9\n- claude-ext2\n\n---\n"
let fullyTyped = "# t\n\n- claude-eng 53ec99de-248f-40e7-bfc2-dc8b049736e9\n- claude-ext2 50e3381c-9596-4b8e-9337-0a3e146c4062\n\n---\n"
check("merge: a half-typed line the user finished is not resurrected",
      TaskStore.mergeManifestLines(disk: halfTyped, into: fullyTyped, base: halfTyped) == fullyTyped)
let userDeleted = "# t\n\n- claude-eng 53ec99de-248f-40e7-bfc2-dc8b049736e9\n\n---\n"
check("merge: a line the user deleted in the app stays deleted",
      TaskStore.mergeManifestLines(disk: fullyTyped, into: userDeleted, base: fullyTyped) == userDeleted)
let legacyGhost = "# t\n\n- claude-ext2 50e3381c-9596-4b8e-9337-0a3e146c4062 ←自動保留\n\n---\n"
let cleaned = "# t\n\n- claude-ext2 50e3381c-9596-4b8e-9337-0a3e146c4062\n\n---\n"
check("merge: removing a legacy marker in the app is not undone",
      TaskStore.mergeManifestLines(disk: legacyGhost, into: cleaned, base: legacyGhost) == cleaned)
let remarkEdited = "# t\n\n- 2611101530 claude-ext2 50e3381c-9596-4b8e-9337-0a3e146c4062 新備註\n\n---\n"
let externalSameSid = "# t\n\n- 2611101530 claude-ext2 50e3381c-9596-4b8e-9337-0a3e146c4062 舊備註\n\n---\n"
check("merge: an external remark edit of a dated line (same session + stamp) is not duplicated",
      TaskStore.mergeManifestLines(disk: externalSameSid, into: remarkEdited, base: "# t\n")
          == remarkEdited)
// (A session listed again under a new stamp, a switch back: see the merge
// checks after the AI Session record section.)

// MARK: AI Session records — a timeline: dated lines, optional remark, switch backs

let sidX = "50e3381c-9596-4b8e-9337-0a3e146c4062"
let sidY = "53ec99de-248f-40e7-bfc2-dc8b049736e9"
check("record-parse: legacy `- team sid`",
      TaskStore.parseSessionRecord("- claude-eng \(sidY)")
          == TaskStore.SessionRecord(stamp: nil, team: "claude-eng", sid: sidY))
check("record-parse: dated with remark",
      TaskStore.parseSessionRecord("- 2611101530 claude-ext2 \(sidX) 拆 PR 的討論")
          == TaskStore.SessionRecord(stamp: "2611101530", team: "claude-ext2", sid: sidX,
                                     remark: "拆 PR 的討論"))
check("record-parse: legacy marker + double space tolerated",
      TaskStore.parseSessionRecord("- claude-product  \(sidX) ←自動保留")?.sid == sidX)
check("record-parse: half-typed / run-together lines are not records",
      TaskStore.parseSessionRecord("- claude-ext2") == nil
      && TaskStore.parseSessionRecord("- claude-ext2= ←自動保留") == nil
      && TaskStore.parseSessionRecord("- claude-ext2 \(sidX)- claude-ext2 ←自動保留") == nil)
check("record-parse: opencode ids parse",
      TaskStore.parseSessionRecord("- 2611101530 opencode ses_01jz9abc123")?.sid == "ses_01jz9abc123")

var recCal = Calendar(identifier: .gregorian)
recCal.timeZone = .current
let recAt = recCal.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 15, minute: 30))!
check("record-line: `- yyMMddHHmm team sid remark`, remark flattened",
      TaskStore.sessionLine(team: "claude-ext2", sid: sidX, remark: " 拆 PR\n的討論 ", at: recAt)
          == "- 2611101530 claude-ext2 \(sidX) 拆 PR 的討論")

let recNoBlock = "---\nid: x\n---\n\n# 任務\n\n自由筆記\n"
let recAdded = TaskStore.recordSession(recNoBlock, team: "claude-ext2", sid: sidX, at: recAt)
check("record: first record creates the block under the H1",
      recAdded.result == .added
      && recAdded.text.hasPrefix("---\nid: x\n---\n\n# 任務\n\n- 2611101530 claude-ext2 \(sidX)\n\n---\n")
      && recAdded.text.hasSuffix("\n自由筆記\n"))
let recTwice = TaskStore.recordSession(recAdded.text, team: "claude-ext2", sid: sidX.uppercased(), at: recAt)
check("record: the latest (only) session again without remark is a no-op",
      recTwice.result == .alreadyRecorded && recTwice.text == recAdded.text)
let recRemark = TaskStore.recordSession(recAdded.text, team: "claude-ext2", sid: sidX,
                                        remark: "拆 PR 的討論",
                                        at: recAt.addingTimeInterval(86_400))
check("record: the latest (only) session + remark sets it in place, keeps the original stamp",
      recRemark.result == .remarkUpdated
      && recRemark.text.contains("- 2611101530 claude-ext2 \(sidX) 拆 PR 的討論\n")
      && TaskStore.sessionRecords(recRemark.text).count == 1)
let recSecond = TaskStore.recordSession(recRemark.text, team: "claude-eng", sid: sidY,
                                        remark: "review", at: recAt)
check("record: a new session appends below, block still closed by ---",
      recSecond.result == .added
      && recSecond.text.contains("# 任務\n\n- 2611101530 claude-ext2 \(sidX) 拆 PR 的討論\n- 2611101530 claude-eng \(sidY) review\n\n---\n")
      && recSecond.text.hasSuffix("\n自由筆記\n"))
let recLegacy = "# t\n\n- claude-eng \(sidY) ←自動保留\n\n---\n\nbody"
let recLegacyRemark = TaskStore.recordSession(recLegacy, team: "claude-eng", sid: sidY,
                                              remark: "補備註", at: recAt)
check("record: remark on a legacy line keeps it undated, drops the marker",
      recLegacyRemark.result == .remarkUpdated
      && recLegacyRemark.text == "# t\n\n- claude-eng \(sidY) 補備註\n\n---\n\nbody")
check("record: sessionRecords skips non-record bullets",
      TaskStore.sessionRecords("# t\n\n- claude-ext2\n- claude-ext2 \(sidX)\n\n---\n").map(\.sid) == [sidX])

// The block is a timeline of account switches; its last record is the session
// in use. James's 261124 note: ext4 → eng (週用量 95%) → ext2 (5hr 用量到).
let sidExt4 = "21168334-c83f-454c-8bca-166f7fadc947"
let sidEng = "022fdee5-87da-4420-a7c3-52a8d11eafa9"
let sidExt2 = "c475a5e7-0e12-41a6-b9a6-5efaa7cd82ae"
let lineExt4 = "- 2611240912 claude-ext4 \(sidExt4)"
let lineEng = "- 2611241531 claude-eng \(sidEng) 上面的 session 週用量 95%，提早改成這個 session 繼續執行。"
let lineExt2 = "- 2611241739 claude-ext2 \(sidExt2) 上面 session 5hr 用量到，後續切來這個主做"
func walkthroughNote(_ manifest: [String]) -> String {
    "---\nid: x\n---\n\n# Agent Viewer 走查\n\n" + manifest.joined(separator: "\n") + "\n\n---\n\n走查筆記\n"
}
let walkthrough = walkthroughNote([lineExt4, lineEng, lineExt2])
let backAt = recCal.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 10, minute: 5))!

check("record-position: last record is latest, earlier ones earlier, any case; unknown not listed",
      TaskStore.sessionPosition(walkthrough, sid: sidExt2) == .latest
      && TaskStore.sessionPosition(walkthrough, sid: sidEng.uppercased()) == .earlier
      && TaskStore.sessionPosition(walkthrough, sid: sidExt4) == .earlier
      && TaskStore.sessionPosition(walkthrough, sid: sidX) == .notListed)

let walkLatestRemark = TaskStore.recordSession(walkthrough, team: "claude-ext2", sid: sidExt2,
                                               remark: "主做 viewer 走查", at: backAt)
check("record: latest session + remark edits only the last line (stamp, team kept), no new line",
      walkLatestRemark.result == .remarkUpdated
      && walkLatestRemark.text == walkthroughNote([
          lineExt4, lineEng, "- 2611241739 claude-ext2 \(sidExt2) 主做 viewer 走查",
      ]))
let walkLatestBare = TaskStore.recordSession(walkthrough, team: "claude-ext2", sid: sidExt2, at: backAt)
check("record: latest session without remark is already recorded, text unchanged",
      walkLatestBare.result == .alreadyRecorded && walkLatestBare.text == walkthrough)

// James 261125: ext2 hit its limit, back to the eng session.
let walkBack = TaskStore.recordSession(walkthrough, team: "claude-eng", sid: sidEng,
                                       remark: "ext2 5hr 用量到，切回 eng 這個 session 繼續",
                                       at: backAt)
let lineEngBack = "- 2611251005 claude-eng \(sidEng) ext2 5hr 用量到，切回 eng 這個 session 繼續"
check("record: switching back to 022fdee5 (James's note) → 4 lines, earlier lines byte-identical",
      walkBack.result == .switchedBack
      && walkBack.text == walkthroughNote([lineExt4, lineEng, lineExt2, lineEngBack]))
check("record: after the switch back, eng is the latest record",
      TaskStore.sessionPosition(walkBack.text, sid: sidEng) == .latest
      && TaskStore.sessionRecords(walkBack.text).map(\.sid) == [sidExt4, sidEng, sidExt2, sidEng])
let walkBackBare = TaskStore.recordSession(walkthrough, team: "claude-eng", sid: sidEng, at: backAt)
check("record: switching back without remark appends a bare dated line",
      walkBackBare.result == .switchedBack
      && walkBackBare.text == walkthroughNote([
          lineExt4, lineEng, lineExt2, "- 2611251005 claude-eng \(sidEng)",
      ]))
let walkBackEdit = TaskStore.recordSession(walkBack.text, team: "claude-eng", sid: sidEng,
                                           remark: "改：切回 eng 收尾",
                                           at: backAt.addingTimeInterval(3_600))
check("record: after a switch back, a remark edits the NEW bottom line, not the old eng line",
      walkBackEdit.result == .remarkUpdated
      && walkBackEdit.text == walkthroughNote([
          lineExt4, lineEng, lineExt2, "- 2611251005 claude-eng \(sidEng) 改：切回 eng 收尾",
      ]))
let walkBackAgain = TaskStore.recordSession(walkBack.text, team: "claude-eng", sid: sidEng, at: backAt)
check("record: after a switch back, eng again without remark adds no third eng line",
      walkBackAgain.result == .alreadyRecorded && walkBackAgain.text == walkBack.text)
let walkBackTwice = TaskStore.recordSession(walkBack.text, team: "claude-ext2", sid: sidExt2,
                                            at: backAt.addingTimeInterval(7_200))
check("record: moving on again (back to ext2) appends again — the timeline keeps every move",
      walkBackTwice.result == .switchedBack
      && walkBackTwice.text == walkthroughNote([
          lineExt4, lineEng, lineExt2, lineEngBack, "- 2611251205 claude-ext2 \(sidExt2)",
      ]))

// Legacy undated lines follow the same rule.
let legacyTimeline = "# t\n\n- claude-eng \(sidY) 舊的\n- claude-ext2 \(sidX)\n\n---\n\nbody"
let legacyLatest = TaskStore.recordSession(legacyTimeline, team: "claude-ext2", sid: sidX,
                                           remark: "主做", at: backAt)
check("record: latest legacy line + remark edits it in place, stays undated",
      legacyLatest.result == .remarkUpdated
      && legacyLatest.text == "# t\n\n- claude-eng \(sidY) 舊的\n- claude-ext2 \(sidX) 主做\n\n---\n\nbody")
let legacyBack = TaskStore.recordSession(legacyTimeline, team: "claude-eng", sid: sidY,
                                         remark: "切回", at: backAt)
check("record: switching back to an earlier legacy line appends a dated line, legacy line untouched",
      legacyBack.result == .switchedBack
      && legacyBack.text
          == "# t\n\n- claude-eng \(sidY) 舊的\n- claude-ext2 \(sidX)\n- 2611251005 claude-eng \(sidY) 切回\n\n---\n\nbody")

// A free bullet inside the block is not a record (so it doesn't displace the
// last record), and lines below the --- are not the manifest — even ones that
// look like records. Both stay byte-identical whatever is recorded.
let sidZ = "9b1d4c2e-0f3a-4e5b-8c7d-6a5b4c3d2e1f"
let freeBody = "\n\n---\n\n- 2611101700 claude-eng \(sidY) 正文裡像紀錄的一行\n"
    + "- 2611101800 claude-eng \(sidZ) 只在正文的 session\n正文\n"
let freeHead = "# t\n\n- 2611101530 claude-eng \(sidY)\n- 2611101600 claude-ext2 \(sidX) 主做\n- 備忘：週三前收尾"
let freeNote = freeHead + freeBody
check("record-position: a free bullet after the last record doesn't displace it; body ids not listed",
      TaskStore.sessionPosition(freeNote, sid: sidX) == .latest
      && TaskStore.sessionPosition(freeNote, sid: sidY) == .earlier
      && TaskStore.sessionPosition(freeNote, sid: sidZ) == .notListed)
let freeLatest = TaskStore.recordSession(freeNote, team: "claude-ext2", sid: sidX,
                                         remark: "改備註", at: backAt)
check("record: editing the latest leaves the free bullet and the body untouched",
      freeLatest.result == .remarkUpdated
      && freeLatest.text == freeHead.replacingOccurrences(of: "\(sidX) 主做", with: "\(sidX) 改備註")
          + freeBody)
let freeBack = TaskStore.recordSession(freeNote, team: "claude-eng", sid: sidY,
                                       remark: "切回", at: backAt)
check("record: a switch back appends below the free bullet; free bullet and body untouched",
      freeBack.result == .switchedBack
      && freeBack.text == freeHead + "\n- 2611251005 claude-eng \(sidY) 切回" + freeBody)
let freeAdded = TaskStore.recordSession(freeNote, team: "claude-eng", sid: sidZ, at: backAt)
check("record: an id found only below the --- is added to the block; the body untouched",
      freeAdded.result == .added
      && freeAdded.text == freeHead + "\n- 2611251005 claude-eng \(sidZ)" + freeBody)

// MARK: manifest merge-guard — a session listed again (switch back)

// Another Mac switched back to eng while this window held unsaved typing.
let mergeTyping = walkthrough.replacingOccurrences(of: "走查筆記", with: "走查筆記（多打了幾個字）")
let mergedBack = TaskStore.mergeManifestLines(disk: walkBack.text, into: mergeTyping, base: walkthrough)
check("merge: a switch back (same session, new stamp) that is only on disk is rescued",
      mergedBack == walkthroughNote([lineExt4, lineEng, lineExt2, lineEngBack])
          .replacingOccurrences(of: "走查筆記", with: "走查筆記（多打了幾個字）"))
check("merge: rescuing a switch back is idempotent",
      TaskStore.mergeManifestLines(disk: walkBack.text, into: mergedBack, base: walkthrough) == mergedBack)
// Obsidian edited the OLD eng line's remark while memory lists eng twice.
let diskOldEngEdited = walkBack.text.replacingOccurrences(
    of: lineEng, with: "- 2611241531 claude-eng \(sidEng) 週用量 95%")
check("merge: a disk-only remark edit of a listed line (same session + stamp) is not duplicated",
      TaskStore.mergeManifestLines(disk: diskOldEngEdited, into: walkBack.text, base: walkBack.text)
          == walkBack.text)
// A legacy (undated) line is matched by session alone …
let legacyMemory = "# t\n\n- claude-eng \(sidY) 新備註\n- 2611101530 claude-ext2 \(sidX)\n\n---\n"
let legacyDiskEdit = "# t\n\n- claude-eng \(sidY) 舊備註\n- 2611101530 claude-ext2 \(sidX)\n\n---\n"
check("merge: a legacy line is matched by session alone — its remark edited elsewhere isn't duplicated",
      TaskStore.mergeManifestLines(disk: legacyDiskEdit, into: legacyMemory, base: "# t\n") == legacyMemory)
// … but a dated switch back to a session listed by a legacy line is a new entry.
let legacyDiskBack = "# t\n\n- claude-eng \(sidY) 新備註\n- 2611101530 claude-ext2 \(sidX)\n"
    + "- 2611251005 claude-eng \(sidY) 切回\n\n---\n"
check("merge: a dated switch back to a legacy-listed session is rescued",
      TaskStore.mergeManifestLines(disk: legacyDiskBack, into: legacyMemory, base: legacyMemory)
          == legacyDiskBack)

// MARK: pane → session map (hook-written) and account resolution

let paneDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("taskdeck-pane-sessions-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: paneDir, withIntermediateDirectories: true)
try? #"{"session_id": "50E3381C-9596-4B8E-9337-0A3E146C4062", "config_dir": "/Users/me/.claude-ext2", "ts": 1794300000, "event": "SessionStart"}"#
    .write(to: paneDir.appendingPathComponent("PANE-1.json"), atomically: true, encoding: .utf8)
let paneRec = PaneSessionFiles.read(directory: paneDir, paneID: "PANE-1")
check("pane-session: reads sid (lowercased) + config dir",
      paneRec?.sid == sidX && paneRec?.configDir == "/Users/me/.claude-ext2")
check("pane-session: a pane that never reported is nil",
      PaneSessionFiles.read(directory: paneDir, paneID: "PANE-2") == nil)
check("pane-session: path-like pane ids are refused",
      PaneSessionFiles.read(directory: paneDir, paneID: "../PANE-1") == nil)
PaneSessionFiles.remove(directory: paneDir, paneID: "PANE-1")
check("pane-session: closing a pane forgets its report",
      PaneSessionFiles.read(directory: paneDir, paneID: "PANE-1") == nil)
try? FileManager.default.removeItem(at: paneDir)
// (Account from the reported config dir: AccountRules, tested below.)

// MARK: session discovery — one note scan + batched off-main directory lookup

let uuidA = "11111111-2222-3333-4444-555555555555"
let uuidB = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
let discoveryNote = """
---
id: \(uuidA)
---

# sessions

Body UUID: \(uuidB)
Duplicate uppercase: \(uuidB.uppercased())
OpenCode: ses_01jz9abc123
Malformed: 1111-2222 and ses_
"""
check("sessions: references are deduped + canonical",
      SessionDiscovery.references(in: discoveryNote)
          == [uuidA, uuidB, "ses_01jz9abc123"])
check("sessions: resumable excludes permanent + open",
      SessionDiscovery.resumableReferences(
          in: discoveryNote, openSessionIDs: ["ses_01jz9abc123"]
      ) == [uuidB])

let discoveryTemp = FileManager.default.temporaryDirectory
    .appendingPathComponent("taskdeck-session-discovery-\(UUID().uuidString)")
let teamAProjects = discoveryTemp.appendingPathComponent("team-a/projects")
let teamBProjects = discoveryTemp.appendingPathComponent("team-b/projects")
let projectA = teamAProjects.appendingPathComponent("project-a")
let projectB = teamBProjects.appendingPathComponent("project-b")
try? FileManager.default.createDirectory(at: projectA, withIntermediateDirectories: true)
try? FileManager.default.createDirectory(
    at: projectB.appendingPathComponent(uuidB), withIntermediateDirectories: true
)
try? FileManager.default.createDirectory(
    at: projectB.appendingPathComponent(uuidA), withIntermediateDirectories: true
)
try? Data("{}".utf8).write(to: projectA.appendingPathComponent("\(uuidA).jsonl"))
let discoveredTeams = SessionDiscovery.resolveTeams(
    sessionIDs: [uuidA, uuidB, "ffffffff-ffff-ffff-ffff-ffffffffffff"],
    roots: [
        .init(team: "team-a", projects: teamAProjects),
        .init(team: "team-b", projects: teamBProjects),
    ]
)
check("sessions: batch resolver finds jsonl + preserves team priority",
      discoveredTeams[uuidA] == "team-a")
check("sessions: batch resolver finds directory record", discoveredTeams[uuidB] == "team-b")
check("sessions: unresolved id omitted", discoveredTeams.count == 2)

// A transcript's filesystem mtime can move without any new conversation
// event. Status fallback must use the latest top-level JSONL timestamp.
let transcriptURL = projectA.appendingPathComponent("legacy-status.jsonl")
let embeddedTimestamp = "2026-07-23T05:11:48.151Z"
let eventLine = #"{"type":"assistant","timestamp":"\#(embeddedTimestamp)"}"#
let nestedFakeTimestamp = #"{"type":"metadata","payload":{"timestamp":"2099-01-01T00:00:00.000Z"}}"#
let largeUntimestampedMetadata = try! JSONSerialization.data(withJSONObject: [
    "type": "metadata",
    "payload": String(repeating: "x", count: 70_000),
])
var transcriptData = Data(eventLine.utf8)
transcriptData.append(Data("\n".utf8))
transcriptData.append(Data(nestedFakeTimestamp.utf8))
transcriptData.append(Data("\n".utf8))
transcriptData.append(largeUntimestampedMetadata)
transcriptData.append(Data("\n{not-json\n".utf8))
try? transcriptData.write(to: transcriptURL)
let touchedAt = Date(timeIntervalSince1970: 1_785_387_600)
try? FileManager.default.setAttributes(
    [.modificationDate: touchedAt], ofItemAtPath: transcriptURL.path
)
let timestampParser = ISO8601DateFormatter()
timestampParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
let expectedEventAt = timestampParser.date(from: embeddedTimestamp)!
let parsedEventAt = SessionDiscovery.transcriptEventTimestamp(transcriptURL)
check("transcript status: embedded event beats a touched filesystem mtime",
      parsedEventAt.map { abs($0.timeIntervalSince(expectedEventAt)) < 0.001 } == true)
check("transcript status: nested timestamp is not an event",
      parsedEventAt.map { abs($0.timeIntervalSince(expectedEventAt)) < 0.001 } == true)
check("transcript status: reverse scan crosses large timestamp-free tail",
      parsedEventAt != nil)
let fallbackNow = expectedEventAt.addingTimeInterval(8 * 24 * 3600)
check("transcript status: expired embedded event yields no signal",
      SessionDiscovery.transcriptSignal(
          eventTimestamp: parsedEventAt, now: fallbackNow,
          signalWindow: 7 * 24 * 3600, runningWindow: 600
      ) == nil)
check("transcript status: genuinely recent event is running",
      SessionDiscovery.transcriptSignal(
          eventTimestamp: fallbackNow.addingTimeInterval(-60), now: fallbackNow,
          signalWindow: 7 * 24 * 3600, runningWindow: 600
      )?.state == "running")
check("transcript status: quiet recent event is waiting",
      SessionDiscovery.transcriptSignal(
          eventTimestamp: fallbackNow.addingTimeInterval(-1200), now: fallbackNow,
          signalWindow: 7 * 24 * 3600, runningWindow: 600
      )?.state == "waiting")

let sidecarURL = projectA.appendingPathComponent("sidecar-only")
let subagentsURL = sidecarURL.appendingPathComponent("subagents")
try? FileManager.default.createDirectory(at: subagentsURL, withIntermediateDirectories: true)
try? Data(eventLine.utf8).write(to: subagentsURL.appendingPathComponent("agent-a.jsonl"))
check("transcript status: auxiliary sidecar cannot drive task grouping",
      SessionDiscovery.transcriptEventTimestamp(sidecarURL) == nil)

// 11-17 移動端崩潰問題: last turn 11-10 14:53:44 (Stop hook stamped it, the
// user acked it), then a compaction at 15:48:44 wrote a boundary, a summary
// `user` row, attachments and a system notice — no turn. Seven days on, the
// hook file aged out with its ack; the fallback must age out with them, not
// live on at the compaction's time as an unread 等你.
let compactedURL = projectA.appendingPathComponent("compacted-after-turn.jsonl")
let compactedRows = [
    #"{"type":"user","timestamp":"2026-11-10T06:50:01.000Z"}"#,
    #"{"type":"assistant","timestamp":"2026-11-10T06:53:44.500Z"}"#,
    #"{"type":"system","subtype":"stop_hook_summary","timestamp":"2026-11-10T06:53:44.600Z"}"#,
    #"{"type":"system","subtype":"compact_boundary","timestamp":"2026-11-10T07:48:44.900Z"}"#,
    #"{"type":"user","isCompactSummary":true,"isVisibleInTranscriptOnly":true,"timestamp":"2026-11-10T07:48:44.910Z"}"#,
    #"{"type":"attachment","timestamp":"2026-11-10T07:48:44.919Z"}"#,
    #"{"type":"user","isMeta":true,"timestamp":"2026-11-10T07:48:44.950Z"}"#,
    #"{"type":"system","subtype":"informational","timestamp":"2026-11-10T07:48:44.982Z"}"#,
    #"{"type":"last-prompt"}"#,
]
try? Data((compactedRows.joined(separator: "\n") + "\n").utf8).write(to: compactedURL)
let lastTurnAt = timestampParser.date(from: "2026-11-10T06:53:44.500Z")!
let compactedEventAt = SessionDiscovery.transcriptEventTimestamp(compactedURL)
check("transcript status: compaction, attachments, notices and meta rows are not a turn",
      compactedEventAt.map { abs($0.timeIntervalSince(lastTurnAt)) < 0.001 } == true)
let hookStampedAt = lastTurnAt.addingTimeInterval(0.1) // the Stop hook runs after the row
let hookExpiredAt = hookStampedAt.addingTimeInterval(7 * 24 * 3600 + 1)
check("transcript status: fallback ages out with the hook file it replaces",
      SessionDiscovery.transcriptSignal(
          eventTimestamp: compactedEventAt, now: hookExpiredAt,
          signalWindow: 7 * 24 * 3600, runningWindow: 600
      ) == nil)
check("transcript status: a real user prompt after the last reply counts",
      SessionDiscovery.isTurnRow(["type": "user", "timestamp": "x"]))
check("transcript status: summary / meta / system / attachment rows do not",
      !SessionDiscovery.isTurnRow(["type": "user", "isCompactSummary": true])
        && !SessionDiscovery.isTurnRow(["type": "user", "isMeta": true])
        && !SessionDiscovery.isTurnRow(["type": "system", "subtype": "turn_duration"])
        && !SessionDiscovery.isTurnRow(["type": "attachment"]))
try? FileManager.default.removeItem(at: discoveryTemp)

// MARK: background hold — a stop that left work running is not yet yours

// Fixed local-time instants so cron math is deterministic (Asia/Taipei has
// no DST; a fixed zone keeps the checks independent of the machine's).
var cronCal = Calendar(identifier: .gregorian)
cronCal.timeZone = TimeZone(identifier: "Asia/Taipei")!
func taipei(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int = 0) -> Date {
    cronCal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s))!
}
func nextFire(_ cron: String, after: Date, horizon: TimeInterval = BackgroundHoldRules.cronHorizon) -> Date? {
    CronSchedule(parsing: cron)?.nextFire(after: after, within: horizon, calendar: cronCal)
}
// Thu 2026-11-19 12:25:00 — the stop of the t-1118-1011 case.
let cronStop = taipei(2026, 11, 19, 12, 25)

check("cron: a one-shot (calendar minute) fires at that minute",
      nextFire("50 13 19 11 *", after: cronStop) == taipei(2026, 11, 19, 13, 50))
check("cron: an overdue one-shot finds nothing within the horizon (not next year)",
      nextFire("17 1 19 11 *", after: cronStop) == nil)
check("cron: */30 fires at the next half hour",
      nextFire("*/30 * * * *", after: cronStop) == taipei(2026, 11, 19, 12, 30))
check("cron: next fire is strictly after the instant, never the same minute",
      nextFire("25 12 * * *", after: cronStop) == taipei(2026, 11, 20, 12, 25)
          && nextFire("* * * * *", after: taipei(2026, 11, 19, 12, 25, 30)) == taipei(2026, 11, 19, 12, 26))
check("cron: weekdays 1-5 skip the weekend (Fri 09:07 → Mon 09:07)",
      nextFire("7 9 * * 1-5", after: taipei(2026, 11, 20, 10, 0)) == taipei(2026, 11, 23, 9, 7))
check("cron: day-of-week 7 is Sunday, like 0",
      nextFire("0 8 * * 7", after: cronStop) == taipei(2026, 11, 22, 8, 0)
          && nextFire("0 8 * * 0", after: cronStop) == taipei(2026, 11, 22, 8, 0))
check("cron: both day fields restricted → either matches (Vixie)",
      nextFire("0 6 1 * 6", after: cronStop) == taipei(2026, 11, 21, 6, 0))
check("cron: lists, ranges with steps, start/step",
      nextFire("5,40 12 * * *", after: cronStop) == taipei(2026, 11, 19, 12, 40)
          && nextFire("10-50/20 12 * * *", after: cronStop) == taipei(2026, 11, 19, 12, 30)
          && nextFire("5/15 13 * * *", after: cronStop) == taipei(2026, 11, 19, 13, 5))
check("cron: malformed schedules are rejected",
      CronSchedule(parsing: "") == nil && CronSchedule(parsing: "* * * *") == nil
          && CronSchedule(parsing: "60 * * * *") == nil && CronSchedule(parsing: "*/0 * * * *") == nil
          && CronSchedule(parsing: "a * * * *") == nil && CronSchedule(parsing: "1,,2 * * * *") == nil
          && CronSchedule(parsing: "5-1 * * * *") == nil && CronSchedule(parsing: "* * 0 * *") == nil)

let holdStop = Date(timeIntervalSince1970: 1_795_062_000)
let agentWork = PendingWork(tasks: [PendingWork.Task(kind: .agent, label: "Write two vault notes")], crons: [])
func effective(_ state: String = "waiting", pending: PendingWork?, heartbeat: Date? = nil,
               after seconds: TimeInterval) -> (state: String, ts: Date) {
    BackgroundHoldRules.effective(state: state, ts: holdStop, pending: pending, heartbeat: heartbeat,
                                  now: holdStop.addingTimeInterval(seconds), calendar: cronCal)
}
let holdSilence = BackgroundHoldRules.taskSilence
check("hold: a stop with nothing pending is yours, as before",
      effective(pending: nil, after: 5).state == "waiting"
          && effective(pending: nil, after: 5).ts == holdStop)
check("hold: a stop that left a sub-agent running is background, keeping its stamp",
      effective(pending: agentWork, after: 60).state == BackgroundHoldRules.state
          && effective(pending: agentWork, after: 60).ts == holdStop)
check("hold: only a waiting stop is held (permission / ended / running pass through)",
      effective("permission", pending: agentWork, after: 60).state == "permission"
          && effective("ended", pending: agentWork, after: 60).state == "ended"
          && effective("running", pending: agentWork, after: 60).state == "running")
check("hold: silent past the limit → a fresh waiting debt stamped at the lapse",
      effective(pending: agentWork, after: holdSilence + 1).state == "waiting"
          && effective(pending: agentWork, after: holdSilence + 1).ts == holdStop.addingTimeInterval(holdSilence))
check("hold: a sub-agent beat keeps it held, counted from the beat",
      effective(pending: agentWork, heartbeat: holdStop.addingTimeInterval(1500),
                after: holdSilence + 600).state == BackgroundHoldRules.state
          && effective(pending: agentWork, heartbeat: holdStop.addingTimeInterval(1500),
                       after: 1500 + holdSilence + 1).ts == holdStop.addingTimeInterval(1500 + holdSilence))
check("hold: a beat with no list (older hook) still holds; a beat BEFORE the stop does not",
      effective(pending: nil, heartbeat: holdStop.addingTimeInterval(30), after: 60).state
          == BackgroundHoldRules.state
          && effective(pending: nil, heartbeat: holdStop.addingTimeInterval(-30), after: 60).state == "waiting")
let cronOnly = PendingWork(tasks: [], crons: [PendingWork.Cron(schedule: "50 13 19 11 *", recurring: false)])
func cronEffective(after: Date) -> (state: String, ts: Date) {
    BackgroundHoldRules.effective(state: "waiting", ts: cronStop, pending: cronOnly, heartbeat: nil,
                                  now: after, calendar: cronCal)
}
check("hold: a scheduled wake-up holds until it is due + grace (hours, not 30 min)",
      cronEffective(after: taipei(2026, 11, 19, 13, 55)).state == BackgroundHoldRules.state
          && cronEffective(after: taipei(2026, 11, 19, 14, 1)).state == "waiting"
          && cronEffective(after: taipei(2026, 11, 19, 14, 1)).ts == taipei(2026, 11, 19, 14, 0))
check("hold: an overdue or unparsable wake-up only holds for the grace",
      BackgroundHoldRules.holdUntil(
          stoppedAt: cronStop,
          pending: PendingWork(tasks: [], crons: [PendingWork.Cron(schedule: "17 1 19 11 *", recurring: false),
                                                  PendingWork.Cron(schedule: "nonsense", recurring: true)]),
          heartbeat: nil, calendar: cronCal) == cronStop.addingTimeInterval(BackgroundHoldRules.cronGrace))
check("hold: tasks AND a wake-up → whichever lasts longer",
      BackgroundHoldRules.holdUntil(
          stoppedAt: cronStop,
          pending: PendingWork(tasks: agentWork.tasks, crons: cronOnly.crons),
          heartbeat: nil, calendar: cronCal) == taipei(2026, 11, 19, 14, 0))
check("hold: the earliest of several wake-ups decides",
      BackgroundHoldRules.nextWake(
          after: cronStop,
          pending: PendingWork(tasks: [], crons: [PendingWork.Cron(schedule: "12 16 19 11 *", recurring: false),
                                                  PendingWork.Cron(schedule: "50 13 19 11 *", recurring: false)]),
          calendar: cronCal) == taipei(2026, 11, 19, 13, 50))
check("pending: Claude's type names map to kinds (display and internal names)",
      PendingWork.kind(forType: "subagent") == .agent && PendingWork.kind(forType: "workflow") == .agent
          && PendingWork.kind(forType: "local_agent") == .agent && PendingWork.kind(forType: "shell") == .shell
          && PendingWork.kind(forType: "monitor") == .monitor && PendingWork.kind(forType: "MCP task") == .monitor
          && PendingWork.kind(forType: "something new") == .other)

var bgSummary = BackgroundSummary()
bgSummary.add(pending: PendingWork(tasks: [PendingWork.Task(kind: .agent, label: "A"),
                                           PendingWork.Task(kind: .agent, label: ""),
                                           PendingWork.Task(kind: .shell, label: "sleep")],
                                   crons: [PendingWork.Cron(schedule: "12 16 19 11 *", recurring: false)]),
              heartbeat: nil, stoppedAt: cronStop, calendar: cronCal)
bgSummary.add(pending: cronOnly, heartbeat: nil, stoppedAt: cronStop, calendar: cronCal)
check("summary: counts by kind across sessions, labels only when given",
      bgSummary.agents == 2 && bgSummary.shells == 1 && bgSummary.taskCount == 3
          && bgSummary.labels == ["A", "sleep"] && !bgSummary.unlisted)
check("summary: the earliest wake-up across sessions, one-shots are not recurring",
      bgSummary.nextWake == taipei(2026, 11, 19, 13, 50) && !bgSummary.recurring)
var beatOnly = BackgroundSummary()
beatOnly.add(pending: nil, heartbeat: cronStop.addingTimeInterval(10), stoppedAt: cronStop, calendar: cronCal)
check("summary: a beat with no list is 'running, count unknown'",
      beatOnly.unlisted && beatOnly.taskCount == 0 && beatOnly.nextWake == nil)

// MARK: slack deep links

check("slack: permalink → deep link",
      ResourceOps.slackDeepLink("https://meshyai.slack.com/archives/C0123/p1712345678901234",
                                teamID: "T01PCQ9AS21")
          == "slack://channel?team=T01PCQ9AS21&id=C0123&thread_ts=1712345678.901234")
check("slack: query thread_ts wins",
      ResourceOps.slackDeepLink(
          "https://meshyai.slack.com/archives/C0123/p9999999999000000?thread_ts=1712345678.901234&cid=C0123",
          teamID: "T01PCQ9A S21".replacingOccurrences(of: " ", with: ""))
          == "slack://channel?team=T01PCQ9AS21&id=C0123&thread_ts=1712345678.901234")
check("slack: no team id → nil",
      ResourceOps.slackDeepLink("https://meshyai.slack.com/archives/C0123/p1712345678901234",
                                teamID: nil) == nil)
check("slack: non-permalink → nil",
      ResourceOps.slackDeepLink("https://example.com/x", teamID: "T1") == nil)

// MARK: status line — smart stamp, history log, dedupe

check("status: manual stamp detected", TaskStore.statusHasStamp("2607221046 等 QA"))
check("status: no stamp → not detected", !TaskStore.statusHasStamp("等 QA"))
check("status: strip stamp", TaskStore.statusText("2607221046 等 QA") == "等 QA")
check("status: strip no-op when no stamp", TaskStore.statusText("等 QA") == "等 QA")

let s0 = "---\nstatus: active\n---\n\n# t\n\n- claude x\n\n---\n\n## Resources\n\n### Chrome\n"
let s1 = TaskStore.prependStatusLog(s0, entry: "2607221046 第一則")
check("status: log section created", s1.contains("## 狀態") && s1.contains("- 2607221046 第一則"))
check("status: log sits above Resources", ordered(s1, "## 狀態", "## Resources"))
let s2 = TaskStore.prependStatusLog(s1, entry: "2607221100 第二則")
check("status: newest prepended on top",
      ordered(s2, "第二則", "第一則"))
check("status: history parses newest-first",
      TaskStore.statusHistory(s2) == ["2607221100 第二則", "2607221046 第一則"])
check("status: Resources still intact after log", ResourceOps.parse(s2).isEmpty == false || s2.contains("### Chrome"))

// MARK: status line — editing just the timestamp edits in place, no dup line
let s3 = TaskStore.replaceStatusLogEntry(s2, old: "2607221100 第二則", new: "2607221146 第二則")
check("status: replace edits the entry in place",
      s3 != nil && s3!.contains("- 2607221146 第二則") && !s3!.contains("- 2607221100 第二則"))
check("status: replace keeps entry count", TaskStore.statusHistory(s3 ?? s2).count == 2)
check("status: replace leaves the other entry", (s3 ?? "").contains("2607221046 第一則"))
check("status: replace absent entry → nil",
      TaskStore.replaceStatusLogEntry(s2, old: "9999999999 不存在", new: "x") == nil)

// MARK: grouping rules (260720 v3) — lock behavior before it moved out of AppModel

let gNow = Date()
func sig(_ state: String, agoSec: TimeInterval, acked: Bool) -> SessionSignal {
    SessionSignal(state: state, ts: gNow.addingTimeInterval(-agoSec), acked: acked)
}
func grp(status: String = "active", group: String? = nil, pinned: Bool = false,
         quiet: TimeInterval = 0, _ signals: [SessionSignal]) -> TaskGroup {
    GroupingRules.classify(status: status, group: group, pinned: pinned, quiet: quiet,
                           signals: signals, now: gNow)
}
let sink = GroupingRules.sinkAfter

check("grp: done wins over everything",
      grp(status: "done", group: "needsyou", [sig("running", agoSec: 10, acked: false)]) == .done)
check("grp: fresh running → aiRunning (overrides manual group)",
      grp(group: "waiting", [sig("running", agoSec: 60, acked: false)]) == .aiRunning)
check("grp: STALE running (>30m) is not running",
      grp([sig("running", agoSec: 2000, acked: true)]) == .idle)
check("grp: waiting → fresh unacked AI stop → 等你",
      grp(group: "waiting", [sig("waiting", agoSec: 30, acked: false)]) == .needsYou)
check("grp: waiting remains sticky after current stop is acknowledged",
      grp(group: "waiting", [sig("waiting", agoSec: 30, acked: true)]) == .waitingExt)
check("grp: waiting group sinks when quiet",
      grp(group: "waiting", quiet: sink + 10, [sig("ended", agoSec: sink + 10, acked: true)]) == .semiArchived)
check("grp: FRESH unacked stop resurfaces a 已讀 task to 等你",
      grp(group: "read", [sig("waiting", agoSec: 30, acked: false)]) == .needsYou)
check("grp: 已讀 with only an ACKED stop stays 已讀",
      grp(group: "read", [sig("ended", agoSec: 300, acked: true)]) == .read)
check("grp: 已讀 sinks to 半封存 when quiet",
      grp(group: "read", quiet: sink + 10, [sig("ended", agoSec: sink + 10, acked: true)]) == .semiArchived)
check("grp: unparked + unacked waiting → 等你",
      grp([sig("waiting", agoSec: 30, acked: false)]) == .needsYou)
check("grp: unparked + acked stop → 已讀",
      grp([sig("waiting", agoSec: 30, acked: true)]) == .read)
check("grp: manual 等你 survives with no signal", grp(group: "needsyou", []) == .needsYou)
check("grp: nothing → 待開工", grp([]) == .idle)
check("grp: 長期運行 stays put while its AI runs",
      grp(group: "longrun", [sig("running", agoSec: 60, acked: false)]) == .longRunning)
check("grp: 長期運行 stays put on fresh unacked output / permission",
      grp(group: "longrun", [sig("waiting", agoSec: 30, acked: false),
                             sig("permission", agoSec: 20, acked: false)]) == .longRunning)
check("grp: 長期運行 never sinks to 半封存 (so never auto-archives)",
      grp(group: "longrun", quiet: sink + 10, [sig("ended", agoSec: sink + 10, acked: true)]) == .longRunning)
check("grp: done still wins over 長期運行",
      grp(status: "done", group: "longrun", [sig("running", agoSec: 10, acked: false)]) == .done)
check("grp: 置頂 with no signal rests on the shelf (not 待開工)",
      grp(pinned: true, []) == .pinned)
check("grp: 置頂 + acked stop rests on the shelf (not 已讀)",
      grp(pinned: true, [sig("waiting", agoSec: 30, acked: true)]) == .pinned
          && grp(group: "read", pinned: true, [sig("ended", agoSec: 300, acked: true)]) == .pinned)
check("grp: 置頂 while its AI runs → AI 執行中",
      grp(pinned: true, [sig("running", agoSec: 60, acked: false)]) == .aiRunning)
check("grp: 置頂 with fresh unacked output → 等你",
      grp(group: "read", pinned: true, [sig("waiting", agoSec: 30, acked: false)]) == .needsYou)
check("grp: 置頂 + manual 等你 stays in 等你 until marked seen",
      grp(group: "needsyou", pinned: true, []) == .needsYou)
check("grp: 置頂 never sinks to 半封存 (so never auto-archives)",
      grp(group: "read", pinned: true, quiet: sink * 20, [sig("ended", agoSec: sink * 20, acked: true)]) == .pinned
          && grp(group: "waiting", pinned: true, quiet: sink * 20, []) == .pinned
          && grp(pinned: true, quiet: sink * 20, []) == .pinned)
check("grp: 長期運行 wins over 置頂 (leaving it falls back to the shelf)",
      grp(group: "longrun", pinned: true, [sig("waiting", agoSec: 30, acked: false)]) == .longRunning
          && grp(pinned: true, [sig("waiting", agoSec: 30, acked: true)]) == .pinned)
check("grp: done wins over 置頂",
      grp(status: "done", pinned: true, []) == .done)
check("live: blocked on permission beats running",
      GroupingRules.liveState([sig("running", agoSec: 10, acked: false),
                               sig("permission", agoSec: 20, acked: false)], now: gNow) == .permission)
check("live: running beats unseen output",
      GroupingRules.liveState([sig("running", agoSec: 10, acked: false),
                               sig("waiting", agoSec: 20, acked: false)], now: gNow) == .running)
check("live: unacked stop → newOutput, acked → quiet",
      GroupingRules.liveState([sig("ended", agoSec: 20, acked: false)], now: gNow) == .newOutput
          && GroupingRules.liveState([sig("waiting", agoSec: 20, acked: true)], now: gNow) == .quiet)
check("live: stale running is quiet",
      GroupingRules.liveState([sig("running", agoSec: 2000, acked: true)], now: gNow) == .quiet)
check("attn: unacked permission beats waiting, since = oldest",
      {
          let a = GroupingRules.attention([
              sig("waiting", agoSec: 100, acked: false),
              sig("permission", agoSec: 50, acked: false),
          ])
          return a?.permission == true && a?.since == gNow.addingTimeInterval(-100)
      }())
check("attn: all acked → nil",
      GroupingRules.attention([sig("waiting", agoSec: 30, acked: true)]) == nil)
// A stop that left background work running (resolved by BackgroundHoldRules).
let bgState = BackgroundHoldRules.state
check("grp: a held stop (background) → AI 執行中, seen or not",
      grp([sig(bgState, agoSec: 600, acked: false)]) == .aiRunning
          && grp([sig(bgState, agoSec: 600, acked: true)]) == .aiRunning)
check("grp: a held stop is never owed to you, so it does not resurface 已讀 / 等待外部",
      grp(group: "read", [sig(bgState, agoSec: 30, acked: false)]) == .aiRunning
          && grp(group: "waiting", [sig(bgState, agoSec: 30, acked: false)]) == .aiRunning
          && GroupingRules.attention([sig(bgState, agoSec: 30, acked: false)]) == nil)
check("grp: a held stop does not age out like a running turn (its hold decides)",
      grp([sig(bgState, agoSec: 4 * 3600, acked: true)]) == .aiRunning)
check("grp: 長期運行 still stays put while held",
      grp(group: "longrun", [sig(bgState, agoSec: 30, acked: false)]) == .longRunning)
check("grp: 置頂 while held → AI 執行中 (the pin rides along)",
      grp(pinned: true, [sig(bgState, agoSec: 30, acked: true)]) == .aiRunning)
check("live: unseen held output → newOutput, seen → running",
      GroupingRules.liveState([sig(bgState, agoSec: 30, acked: false)], now: gNow) == .newOutput
          && GroupingRules.liveState([sig(bgState, agoSec: 30, acked: true)], now: gNow) == .running)
check("live: a live turn still beats unseen held output; permission beats both",
      GroupingRules.liveState([sig("running", agoSec: 10, acked: false),
                               sig(bgState, agoSec: 30, acked: false)], now: gNow) == .running
          && GroupingRules.liveState([sig("permission", agoSec: 10, acked: false),
                                      sig(bgState, agoSec: 30, acked: false)], now: gNow) == .permission)
check("unseen: only an unacked held stop counts",
      GroupingRules.unseenBackgroundOutput([sig(bgState, agoSec: 30, acked: false)])
          && !GroupingRules.unseenBackgroundOutput([sig(bgState, agoSec: 30, acked: true),
                                                    sig("waiting", agoSec: 30, acked: false)]))

// MARK: acknowledgement retention — transcript-only fallback sessions

let ackWindow: TimeInterval = 7 * 24 * 3600
let fallbackSID = "transcript-only"
let expiredSID = "expired"
let fallbackTS = gNow.addingTimeInterval(-1800)
let retainedAcks = AIStatusAcknowledgementRules.prune(
    [
        fallbackSID: fallbackTS,
        expiredSID: gNow.addingTimeInterval(-ackWindow - 1),
    ],
    now: gNow,
    signalWindow: ackWindow
)
check("ack: transcript fallback survives hook-less refresh",
      retainedAcks[fallbackSID] == fallbackTS)
check("ack: entries older than signal window are pruned",
      retainedAcks[expiredSID] == nil)
check("ack: retained fallback keeps manual 已讀 stable",
      grp(group: "read", [
          SessionSignal(
              state: "waiting",
              ts: fallbackTS,
              acked: (retainedAcks[fallbackSID] ?? .distantPast) >= fallbackTS
          ),
      ]) == .read)
let genuinelyNewTS = fallbackTS.addingTimeInterval(60)
check("ack: genuinely newer AI signal resurfaces to 等你",
      grp(group: "read", [
          SessionSignal(
              state: "waiting",
              ts: genuinelyNewTS,
              acked: (retainedAcks[fallbackSID] ?? .distantPast) >= genuinelyNewTS
          ),
      ]) == .needsYou)

// MARK: pane activity — what a terminal is running (process-table rules)

check("activity: an interpreter names the tool, not itself",
      PaneActivityRules.label(argv: [
          "node",
          "/Users/x/.local/state/fnm_multishells/92172_1789548477753/bin/yarn",
          "dev",
      ]) == "yarn dev")
check("activity: a bare shell is just the shell",
      PaneActivityRules.label(argv: ["/bin/zsh", "-il"]) == "zsh")
check("activity: flags and session uuids never become the second word",
      PaneActivityRules.label(argv: [
          "claude", "--dangerously-skip-permissions",
          "-r", "25d9d1bc-0a67-41b2-83e1-fa17000b617a",
      ]) == "claude")
check("activity: a path argument is not a subcommand",
      PaneActivityRules.label(argv: [
          "/opt/homebrew/opt/postgresql@16/bin/postgres", "-D", "/opt/homebrew/var/pg",
      ]) == "postgres")
check("activity: a port number is not a subcommand",
      PaneActivityRules.label(argv: ["python3", "tools/serve.py", "8000"]) == "serve.py")
check("activity: a self-renamed process keeps its own name",
      PaneActivityRules.label(argv: ["next-server (v16.2.12)"]) == "next-server (v16.2.12)")
check("activity: no argv falls back to the kernel name",
      PaneActivityRules.label(argv: [], fallbackName: "postgres") == "postgres")

let actNow = Date()
func proc(_ pid: Int32, parent: Int32 = 1, group: Int32? = nil, fg: Int32 = -1,
          name: String = "zsh", agoSec: TimeInterval = 0) -> ProcessRecord {
    ProcessRecord(pid: pid, parent: parent, group: group ?? pid,
                  terminalForegroundGroup: fg, name: name,
                  started: actNow.addingTimeInterval(-agoSec))
}
let actTable = [
    proc(100, fg: 100),                                               // idle shell
    proc(101, parent: 100, group: 100, fg: 100, name: "zsh"),         // its child
    proc(200, fg: 300),                                               // shell w/ AI
    proc(300, parent: 200, fg: 300, name: "2.1.276", agoSec: 5),      // claude, young
    proc(400, fg: 500),                                               // shell w/ server
    proc(500, parent: 400, fg: 500, name: "node", agoSec: 600),
    proc(600, fg: 700),                                               // shell w/ command
    proc(700, parent: 600, fg: 700, name: "rg", agoSec: 3),
    proc(800, fg: 900, name: "zsh"),                                  // leader exited
    proc(901, parent: 800, group: 900, fg: 900, name: "node", agoSec: 900),
]
let actArgv: [Int32: [String]] = [
    300: ["claude", "--dangerously-skip-permissions"],
    500: ["node", "/x/bin/yarn", "dev"],
    700: ["rg", "TODO"],
    901: ["node", "/x/bin/vite", "preview"],
]
let activity = PaneActivityRules.classify(
    shells: [100, 200, 400, 600, 800, 999], processes: actTable,
    aiCommands: ["claude", "codex", "opencode"], now: actNow,
    argv: { actArgv[$0] ?? [] },
    residentBytes: { _ in 1_048_576 }
)
check("activity: a shell owning its own terminal is idle",
      activity[100]?.kind == .idle && activity[100]?.label == "")
check("activity: memory covers the whole pane tree, not just the shell",
      activity[100]?.residentBytes == 2_097_152)
check("activity: an AI CLI is AI however young the process is",
      activity[200]?.kind == .ai && activity[200]?.label == "claude")
check("activity: a long-running foreground job is a service",
      activity[400]?.kind == .service && activity[400]?.label == "yarn dev")
check("activity: a just-typed command is not yet a service",
      activity[600]?.kind == .command && activity[600]?.label == "rg TODO")
check("activity: an exited group leader falls back to the oldest member",
      activity[800]?.kind == .service && activity[800]?.label == "vite preview")
check("activity: a pane whose process is gone is simply absent",
      activity[999] == nil)
check("activity: the service threshold is the only clock involved",
      PaneActivityRules.serviceAfter == 30)

// The live reader must at least see this very process, or the sampler is blind.
let liveTable = ProcessTable.snapshot()
check("activity: the process table reader finds this process",
      liveTable.contains { $0.pid == getpid() })
check("activity: the argument vector reader returns this process's argv",
      ProcessTable.commandLine(getpid()).first?.contains("taskdeck-selftest") == true)
check("activity: resident memory of a live process is non-zero",
      ProcessTable.residentBytes(getpid()) > 0)

// MARK: accounts — a running claude's account is the CLAUDE_CONFIG_DIR it started with

let acctTeams = [
    TeamDef(id: "claude", label: "Claude", kind: "claude", configDir: "~/.claude"),
    TeamDef(id: "claude3", label: "Claude 3", kind: "claude", configDir: "~/.claude-team3"),
    TeamDef(id: "codex", label: "Codex", kind: "other"),
]
let acctHome = NSHomeDirectory()
check("account: an alias's expanded CLAUDE_CONFIG_DIR names its team",
      AccountRules.team(configDir: acctHome + "/.claude-team3", teams: acctTeams) == "claude3")
check("account: ~ spelling and a trailing slash still match",
      AccountRules.team(configDir: "~/.claude-team3/", teams: acctTeams) == "claude3")
check("account: no CLAUDE_CONFIG_DIR is the default account",
      AccountRules.team(configDir: nil, teams: acctTeams) == "claude"
          && AccountRules.team(configDir: "", teams: acctTeams) == "claude")
check("account: a directory no team declares stays unnamed",
      AccountRules.team(configDir: acctHome + "/.claude-clean", teams: acctTeams) == nil)

/// A KERN_PROCARGS2 buffer as the kernel lays it out: argc, the exec path
/// with alignment padding, argv, then the environment and apple[] strings.
func procArgsBuffer(argv: [String], environment: [String]) -> [UInt8] {
    var argc = Int32(argv.count)
    var out = withUnsafeBytes(of: &argc) { Array($0) }
    out += Array("/usr/local/bin/claude".utf8) + [0, 0, 0]
    for entry in argv + environment { out += Array(entry.utf8) + [0] }
    return out + [0, 0]
}
let parsedArgs = ProcessTable.parseArguments(procArgsBuffer(
    argv: ["claude", "--dangerously-skip-permissions"],
    environment: ["HOME=/Users/x", "CLAUDE_CONFIG_DIR=/Users/x/.claude-team3",
                  "executable_path=/usr/local/bin/claude"]))
check("process args: argv stops at argc",
      parsedArgs.argv == ["claude", "--dangerously-skip-permissions"])
check("process args: the environment follows argv",
      parsedArgs.environmentValue("CLAUDE_CONFIG_DIR") == "/Users/x/.claude-team3")
check("process args: lookup is by whole name, unset is nil",
      parsedArgs.environmentValue("CLAUDE") == nil && parsedArgs.environmentValue("TERM") == nil)
check("process args: the live reader sees this process's environment",
      ProcessTable.arguments(getpid()).environmentValue("PATH") != nil)

// MARK: acknowledgement carry-forward — a session that merely ENDS keeps its 已讀

let cfNow = Date()
let cfOld = cfNow.addingTimeInterval(-3600)
let cfAcks: [String: Date] = ["seen": cfOld, "seen-running": cfOld, "seen-waiting": cfOld]
let cfCarried = AIStatusAcknowledgementRules.carryingForward(
    cfAcks,
    previous: [
        "seen": (state: "waiting", ts: cfOld),           // acked, then the pane died
        "unseen": (state: "waiting", ts: cfOld),         // never acked
        "seen-running": (state: "running", ts: cfOld),  // ack is stale: a turn ran after it
        "seen-waiting": (state: "waiting", ts: cfOld),  // re-stamped but still waiting
    ],
    next: [
        "seen": (state: "ended", ts: cfNow),
        "unseen": (state: "ended", ts: cfNow),
        "seen-running": (state: "ended", ts: cfNow),
        "seen-waiting": (state: "waiting", ts: cfNow),
        "brand-new": (state: "ended", ts: cfNow),
    ]
)
check("carry: an acked idle session that ends stays acked at the new stamp",
      cfCarried["seen"] == cfNow)
check("carry: a session nobody acknowledged still owes its review",
      cfCarried["unseen"] == nil)
check("carry: a session cut off mid-turn is NOT carried (something was lost)",
      cfCarried["seen-running"] == cfOld)
check("carry: waiting→waiting is never carried (a fast turn can look identical)",
      cfCarried["seen-waiting"] == cfOld)
check("carry: sessions without history are untouched",
      cfCarried["brand-new"] == nil && cfCarried.count == cfAcks.count)

// MARK: the hook script itself — ts must survive rewrites that carry no new output

func selftestRepoRoot() -> URL? {
    var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        .deletingLastPathComponent()
    for _ in 0 ..< 6 {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            return dir
        }
        dir = dir.deletingLastPathComponent()
    }
    return nil
}

let hookTemp = FileManager.default.temporaryDirectory
    .appendingPathComponent("taskdeck-selftest-hook-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: hookTemp, withIntermediateDirectories: true)

func runHook(_ script: URL, event: String, payload: [String: Any],
             env extra: [String: String] = [:]) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [script.path, event]
    var environment = ProcessInfo.processInfo.environment
    environment["HOME"] = hookTemp.path
    // The selftest itself may run inside a TaskDeck pane / a Claude account:
    // never let the caller's tags leak into the hook under test.
    for key in ["TASKDECK_TASK", "TASKDECK_TASK_KEY", "TASKDECK_PANE", "CLAUDE_CONFIG_DIR"] {
        environment.removeValue(forKey: key)
    }
    for (k, v) in extra { environment[k] = v }
    process.environment = environment
    let input = Pipe()
    process.standardInput = input
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
    if let data = try? JSONSerialization.data(withJSONObject: payload) {
        input.fileHandleForWriting.write(data)
    }
    try? input.fileHandleForWriting.close()
    process.waitUntilExit()
}

func hookStatus(_ sid: String) -> [String: Any]? {
    let url = hookTemp.appendingPathComponent(
        "Library/Application Support/TaskDeck/status/\(sid).json")
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

if let root = selftestRepoRoot() {
    let hook = root.appendingPathComponent("Scripts/taskdeck-ai-status.sh")
    let idle = "hook-idle-session"
    runHook(hook, event: "Stop", payload: ["session_id": idle])
    let waitingTS = hookStatus(idle)?["ts"] as? Double
    check("hook: Stop writes waiting with a timestamp",
          hookStatus(idle)?["state"] as? String == "waiting" && waitingTS != nil)

    runHook(hook, event: "Notification",
            payload: ["session_id": idle, "message": "Claude is waiting for your input",
                      "notification_type": "idle_prompt"])
    check("hook: an idle notification while already waiting keeps the old ts",
          hookStatus(idle)?["state"] as? String == "waiting"
          && hookStatus(idle)?["ts"] as? Double == waitingTS)

    runHook(hook, event: "SessionEnd", payload: ["session_id": idle, "reason": "other"])
    check("hook: SessionEnd after waiting becomes ended but KEEPS the ts (nothing new was said)",
          hookStatus(idle)?["state"] as? String == "ended"
          && hookStatus(idle)?["ts"] as? Double == waitingTS)
    check("hook: SessionEnd records why (diagnostic only)",
          hookStatus(idle)?["reason"] as? String == "other")

    let busy = "hook-busy-session"
    runHook(hook, event: "UserPromptSubmit", payload: ["session_id": busy])
    let runningTS = hookStatus(busy)?["ts"] as? Double
    runHook(hook, event: "PreToolUse", payload: ["session_id": busy])
    check("hook: PreToolUse within 60 s of a fresh running does not rewrite",
          hookStatus(busy)?["ts"] as? Double == runningTS)
    runHook(hook, event: "SessionEnd", payload: ["session_id": busy, "reason": "other"])
    let cutOffTS = hookStatus(busy)?["ts"] as? Double
    check("hook: a session killed mid-turn gets a FRESH stamp (that is worth a look)",
          hookStatus(busy)?["state"] as? String == "ended"
          && cutOffTS != nil && runningTS != nil && cutOffTS! > runningTS!)

    let prompt = "hook-permission-session"
    runHook(hook, event: "Stop", payload: ["session_id": prompt])
    let promptWaitingTS = hookStatus(prompt)?["ts"] as? Double
    runHook(hook, event: "Notification",
            payload: ["session_id": prompt, "message": "Claude needs your permission to use Bash",
                      "notification_type": "permission_prompt"])
    check("hook: a permission prompt is new — fresh stamp, state permission",
          hookStatus(prompt)?["state"] as? String == "permission"
          && (hookStatus(prompt)?["ts"] as? Double ?? 0) > (promptWaitingTS ?? .infinity))

    let orphan = "hook-orphan-session"
    runHook(hook, event: "SessionEnd", payload: ["session_id": orphan])
    check("hook: SessionEnd with no prior file still records ended",
          hookStatus(orphan)?["state"] as? String == "ended" && hookStatus(orphan)?["ts"] != nil)

    // A stop that leaves work running: Claude's own list, as 2.1.328 sends it.
    let held = "hook-held-session"
    runHook(hook, event: "UserPromptSubmit", payload: ["session_id": held])
    runHook(hook, event: "Stop", payload: [
        "session_id": held,
        "background_tasks": [
            ["id": "a7ce2761a6591e045", "type": "subagent", "status": "running",
             "description": "Write two vault notes", "agent_type": "general-purpose"],
            ["id": "b1", "type": "shell", "status": "pending", "description": "sleep 600",
             "command": "sleep 600"],
            ["id": "d1", "type": "dream", "status": "running", "description": "memory upkeep"],
            ["id": "b2", "type": "shell", "status": "completed", "description": "done already"],
        ],
        "session_crons": [
            ["id": "22c5581a", "schedule": "50 13 19 11 *", "recurring": false,
             "prompt": "check the deploy and send the Slack note"],
        ],
    ])
    let heldTS = hookStatus(held)?["ts"] as? Double
    let heldPending = hookStatus(held)?["pending"] as? [String: Any]
    let heldTasks = heldPending?["tasks"] as? [[String: Any]]
    let heldCrons = heldPending?["crons"] as? [[String: Any]]
    check("hook: Stop records what it left running — waking tasks only (no dream, no finished)",
          hookStatus(held)?["state"] as? String == "waiting"
          && heldTasks?.compactMap { $0["type"] as? String } == ["subagent", "shell"]
          && heldTasks?.first?["desc"] as? String == "Write two vault notes")
    check("hook: Stop records the schedule of each wake-up, never its prompt",
          heldCrons?.count == 1 && heldCrons?.first?["schedule"] as? String == "50 13 19 11 *"
          && heldCrons?.first?["recurring"] as? Bool == false && heldCrons?.first?["prompt"] == nil)

    runHook(hook, event: "PreToolUse", payload: ["session_id": held, "agent_id": "a7ce2761a6591e045"])
    let beat = hookStatus(held)?["sub_seen"] as? Double
    check("hook: a sub-agent's tool call after the stop is a beat — state and ts untouched",
          hookStatus(held)?["state"] as? String == "waiting"
          && hookStatus(held)?["ts"] as? Double == heldTS && beat != nil
          && hookStatus(held)?["pending"] != nil)
    runHook(hook, event: "PreToolUse", payload: ["session_id": held, "agent_id": "a7ce2761a6591e045"])
    check("hook: beats are throttled to one write a minute",
          hookStatus(held)?["sub_seen"] as? Double == beat)

    runHook(hook, event: "Notification",
            payload: ["session_id": held, "message": "Claude is waiting for your input",
                      "notification_type": "idle_prompt"])
    check("hook: the idle notification of the same stop keeps ts, the list and the beat",
          hookStatus(held)?["state"] as? String == "waiting"
          && hookStatus(held)?["ts"] as? Double == heldTS
          && hookStatus(held)?["pending"] != nil
          && hookStatus(held)?["sub_seen"] as? Double == beat)

    runHook(hook, event: "Notification",
            payload: ["session_id": held, "message": "Claude needs your permission to use Bash",
                      "notification_type": "permission_prompt"])
    runHook(hook, event: "PreToolUse", payload: ["session_id": held, "agent_id": "a-parallel"])
    check("hook: a sub-agent never clears a prompt (whose it is cannot be told)",
          hookStatus(held)?["state"] as? String == "permission"
          && hookStatus(held)?["pending"] != nil)

    runHook(hook, event: "PreToolUse", payload: ["session_id": held])
    check("hook: the main conversation's next turn drops the list (the next stop reports afresh)",
          hookStatus(held)?["state"] as? String == "running"
          && hookStatus(held)?["pending"] == nil && hookStatus(held)?["sub_seen"] == nil)
    runHook(hook, event: "PreToolUse", payload: ["session_id": held, "agent_id": "a-foreground"])
    check("hook: a sub-agent inside a running turn keeps it running (no beat written)",
          hookStatus(held)?["state"] as? String == "running" && hookStatus(held)?["sub_seen"] == nil)

    runHook(hook, event: "Stop", payload: ["session_id": held, "background_tasks": [],
                                           "session_crons": []])
    check("hook: a stop with nothing left running writes no list",
          hookStatus(held)?["state"] as? String == "waiting" && hookStatus(held)?["pending"] == nil)
    runHook(hook, event: "Stop", payload: ["session_id": held, "background_tasks": [
        ["id": "w1", "type": "monitor", "status": "running",
         "description": "live updates for artifact https://claude.ai/artifact/6NqHeScUjTmbCNYBwywhbj (review)"],
    ]])
    check("hook: an artifact watch (wakes only on a comment) is not work the AI comes back from",
          hookStatus(held)?["state"] as? String == "waiting" && hookStatus(held)?["pending"] == nil)
    runHook(hook, event: "Stop", payload: ["session_id": held, "background_tasks": [
        ["id": "w1", "type": "monitor", "status": "running",
         "description": "live updates for artifact https://claude.ai/artifact/x (review)"],
        ["id": "m1", "type": "monitor", "status": "running", "description": "until CI is green"],
    ]])
    check("hook: other monitors still count next to an artifact watch",
          ((hookStatus(held)?["pending"] as? [String: Any])?["tasks"] as? [[String: Any]])?
              .compactMap { $0["desc"] as? String } == ["until CI is green"])
    runHook(hook, event: "Stop", payload: ["session_id": held, "background_tasks": "garbage",
                                           "session_crons": [["schedule": ""], "x"]])
    check("hook: malformed lists are ignored, the stop still lands",
          hookStatus(held)?["state"] as? String == "waiting" && hookStatus(held)?["pending"] == nil)

    // Pane → session map (記到 AI Session 紀錄).
    let paneSessionsDir = hookTemp.appendingPathComponent(
        "Library/Application Support/TaskDeck/pane-sessions")
    let paneEnv = ["TASKDECK_PANE": "PANE-A", "CLAUDE_CONFIG_DIR": "/Users/me/.claude-ext2"]
    runHook(hook, event: "SessionStart", payload: ["session_id": "hook-pane-first"], env: paneEnv)
    check("hook: SessionStart maps the pane to its session",
          PaneSessionFiles.read(directory: paneSessionsDir, paneID: "PANE-A")?.sid == "hook-pane-first"
          && PaneSessionFiles.read(directory: paneSessionsDir, paneID: "PANE-A")?.configDir
              == "/Users/me/.claude-ext2")
    check("hook: SessionStart never touches the badge state",
          hookStatus("hook-pane-first") == nil)
    runHook(hook, event: "SessionStart", payload: ["session_id": "hook-pane-cleared"], env: paneEnv)
    check("hook: /clear (a new SessionStart) moves the pane to the new session",
          PaneSessionFiles.read(directory: paneSessionsDir, paneID: "PANE-A")?.sid == "hook-pane-cleared")
    runHook(hook, event: "Stop", payload: ["session_id": "hook-pane-untagged"])
    check("hook: a session outside TaskDeck panes writes no pane map",
          (try? FileManager.default.contentsOfDirectory(atPath: paneSessionsDir.path))?
              .filter { $0.hasSuffix(".json") } == ["PANE-A.json"])
} else {
    print("skip hook: repo root not found from \(CommandLine.arguments[0])")
    failures += 1
}
try? FileManager.default.removeItem(at: hookTemp)

// MARK: hook status directory — the read that feeds grouping (sync prime + async loader)

let statusTemp = FileManager.default.temporaryDirectory
    .appendingPathComponent("taskdeck-selftest-status-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: statusTemp, withIntermediateDirectories: true)

let statusWindow: TimeInterval = 7 * 24 * 3600
let statusNow = Date()
func writeStatus(_ name: String, _ json: String) {
    try? json.data(using: .utf8)?
        .write(to: statusTemp.appendingPathComponent(name), options: .atomic)
}
func epoch(_ agoSec: TimeInterval) -> String {
    String(format: "%.0f", statusNow.addingTimeInterval(-agoSec).timeIntervalSince1970)
}

writeStatus("AABBCCDD-0000-0000-0000-000000000001.json", """
{"state":"waiting","ts":\(epoch(60)),"task_key":"key-renamed","task":"old-slug",
 "transcript_path":"/tmp/live.jsonl","sub_seen":\(epoch(30)),
 "pending":{"tasks":[{"type":"subagent","desc":"Write notes"},{"type":"shell"}],
            "crons":[{"schedule":"50 13 19 11 *","recurring":false},{"recurring":true}]}}
""")
writeStatus("aabbccdd-0000-0000-0000-000000000005.json", """
{"state":"waiting","ts":\(epoch(90)),"task":"bad-pending","pending":"not an object","sub_seen":"soon"}
""")
writeStatus("aabbccdd-0000-0000-0000-000000000002.json", """
{"state":"ended","ts":\(epoch(120)),"task":"plain-slug","transcript_path":"/tmp/done.jsonl"}
""")
writeStatus("aabbccdd-0000-0000-0000-000000000003.json", """
{"state":"waiting","ts":\(epoch(statusWindow + 600)),"task":"ancient"}
""")
writeStatus("aabbccdd-0000-0000-0000-000000000004.json", "{ not json at all")
writeStatus("notes.txt", "ignored, not a status file")

let statusScan = AIStatusFiles.scan(directory: statusTemp,
                                    keyToSlug: ["key-renamed": "current-slug"],
                                    now: statusNow, signalWindow: statusWindow)
let live = "aabbccdd-0000-0000-0000-000000000001"
let ended = "aabbccdd-0000-0000-0000-000000000002"
check("status-dir: an unreadable directory is nil, never an empty scan",
      AIStatusFiles.scan(directory: statusTemp.appendingPathComponent("missing"),
                         keyToSlug: [:], now: statusNow, signalWindow: statusWindow) == nil)
check("status-dir: fresh records survive, sid comes from the filename lowercased",
      statusScan?.records[live]?.state == "waiting")
check("status-dir: a corrupt file is skipped without losing its neighbours",
      statusScan?.records.count == 3)
check("status-dir: task_key wins over the slug the hook recorded",
      statusScan?.sessionsByTask["current-slug"] == [live]
      && statusScan?.sessionsByTask["old-slug"] == nil)
check("status-dir: a session without task_key keeps its recorded slug",
      statusScan?.sessionsByTask["plain-slug"] == [ended])
check("status-dir: what a stop left running is read (kinds, labels, schedules)",
      statusScan?.records[live]?.pending == PendingWork(
          tasks: [PendingWork.Task(kind: .agent, label: "Write notes"),
                  PendingWork.Task(kind: .shell, label: "")],
          crons: [PendingWork.Cron(schedule: "50 13 19 11 *", recurring: false)])
      && statusScan?.records[live]?.heartbeat
          == Date(timeIntervalSince1970: Double(epoch(30))!))
check("status-dir: a record without a list has none",
      statusScan?.records[ended]?.pending == nil && statusScan?.records[ended]?.heartbeat == nil)
check("status-dir: a malformed list or beat costs only those fields, not the record",
      statusScan?.records["aabbccdd-0000-0000-0000-000000000005"]?.state == "waiting"
      && statusScan?.records["aabbccdd-0000-0000-0000-000000000005"]?.pending == nil
      && statusScan?.records["aabbccdd-0000-0000-0000-000000000005"]?.heartbeat == nil)
check("status-dir: an aged-out signal is reported, not returned as a signal",
      statusScan?.expired.count == 1
      && statusScan?.expired.first?.lastPathComponent
          == "aabbccdd-0000-0000-0000-000000000003.json")
check("status-dir: scanning never writes — deleting expired files is the caller's job",
      FileManager.default.fileExists(
          atPath: statusTemp.appendingPathComponent(
              "aabbccdd-0000-0000-0000-000000000003.json").path))
check("status-dir: an unmatched task_key still falls back to the recorded slug",
      AIStatusFiles.slug(for: "unknown-key", task: "recorded", keyToSlug: [:]) == "recorded")
check("status-dir: no attribution at all stays unattributed",
      AIStatusFiles.slug(for: nil, task: "", keyToSlug: [:]) == nil)

try? FileManager.default.removeItem(at: statusTemp)

// MARK: priority alert — only the unseen mainline AI-running → needs-you edge

check("priority-alert: mainline AI completion triggers",
      PriorityAlertRules.shouldTrigger(
          isMainline: true, previous: .aiRunning, current: .needsYou,
          isCurrentlyViewed: false))
check("priority-alert: non-mainline completion stays quiet",
      !PriorityAlertRules.shouldTrigger(
          isMainline: false, previous: .aiRunning, current: .needsYou,
          isCurrentlyViewed: false))
check("priority-alert: needs-you reload does not replay",
      !PriorityAlertRules.shouldTrigger(
          isMainline: true, previous: .needsYou, current: .needsYou,
          isCurrentlyViewed: false))
check("priority-alert: tagging an already-waiting task does not trigger",
      !PriorityAlertRules.shouldTrigger(
          isMainline: true, previous: .needsYou, current: .needsYou,
          isCurrentlyViewed: false))
check("priority-alert: currently viewed completion stays quiet",
      !PriorityAlertRules.shouldTrigger(
          isMainline: true, previous: .aiRunning, current: .needsYou,
          isCurrentlyViewed: true))

// MARK: exception recovery — relaunch once, never in a loop

let erNow = Date(timeIntervalSince1970: 1_800_000_000)
check("exception-recovery: a GUI up for minutes relaunches",
      ExceptionRecoveryRules.shouldRelaunch(
          launchedAt: erNow.addingTimeInterval(-3600), lastRelaunch: nil, now: erNow))
check("exception-recovery: thrown during startup — no relaunch (it would throw again)",
      !ExceptionRecoveryRules.shouldRelaunch(
          launchedAt: erNow.addingTimeInterval(-20), lastRelaunch: nil, now: erNow))
check("exception-recovery: again within 10 min of the last relaunch — no loop",
      !ExceptionRecoveryRules.shouldRelaunch(
          launchedAt: erNow.addingTimeInterval(-300),
          lastRelaunch: erNow.addingTimeInterval(-305), now: erNow))
check("exception-recovery: an old relaunch does not block a new one",
      ExceptionRecoveryRules.shouldRelaunch(
          launchedAt: erNow.addingTimeInterval(-3600),
          lastRelaunch: erNow.addingTimeInterval(-86_400), now: erNow))
check("exception-recovery: exactly at the uptime minimum relaunches",
      ExceptionRecoveryRules.shouldRelaunch(
          launchedAt: erNow.addingTimeInterval(-ExceptionRecoveryRules.minimumUptime),
          lastRelaunch: nil, now: erNow))

// MARK: daemon reconnect — quick after a drop, backing off while it flaps

check("reconnect: first try comes within a second",
      DaemonReconnectRules.delay(attempt: 0) < 1)
check("reconnect: waits never shrink",
      zip(DaemonReconnectRules.delays, DaemonReconnectRules.delays.dropFirst()).allSatisfy { $0 <= $1 })
check("reconnect: capped — attempt 99 waits like the last step",
      DaemonReconnectRules.delay(attempt: 99) == DaemonReconnectRules.delays.last)
check("reconnect: a connection healthy for an hour starts over",
      DaemonReconnectRules.attemptAfterDrop(previous: 4, uptime: 3600) == 0)
check("reconnect: dropped again 5 s after reconnecting keeps backing off",
      DaemonReconnectRules.attemptAfterDrop(previous: 4, uptime: 5) == 4)
check("reconnect: lost before it was ever ready keeps backing off",
      DaemonReconnectRules.attemptAfterDrop(previous: 2, uptime: nil) == 2)

// MARK: snapshot — URLs containing parens survive the markdown round-trip

let parenOut = ResourceOps.setChromeSnapshot("# t\n", entries: [
    (title: "wiki", url: "https://en.wikipedia.org/wiki/Foo_(bar)"),
])
check("paren: raw ) escaped in link target", parenOut.contains("(https://en.wikipedia.org/wiki/Foo_%28bar%29)"))
let parenParsed = ResourceOps.parse(parenOut)
check("paren: parses back as one resource", parenParsed.count == 1
      && parenParsed[0].url == "https://en.wikipedia.org/wiki/Foo_%28bar%29")

// MARK: ByteQueue — FIFO semantics survive consume/compaction/trim

var bq = ByteQueue()
bq.append([1, 2, 3, 4, 5])
bq.consume(2)
check("bq: count after consume", bq.count == 3)
check("bq: logical indexing", bq[0] == 3 && bq[2] == 5)
check("bq: snapshot", bq.snapshot() == [3, 4, 5])
bq.append([6, 7])
check("bq: append after consume", bq.snapshot() == [3, 4, 5, 6, 7])
bq.trimFront(toCount: 2)
check("bq: trimFront keeps newest", bq.snapshot() == [6, 7])
bq.consume(99)
check("bq: over-consume empties", bq.isEmpty && bq.count == 0)
// Compaction path: push enough through to trigger the head reset.
var big = ByteQueue()
let chunk = [UInt8](repeating: 0xAB, count: 32 * 1024)
for _ in 0 ..< 8 { big.append(chunk) }
big.consume(6 * 32 * 1024 + 5)
check("bq: compaction keeps content", big.count == 2 * 32 * 1024 - 5 && big[0] == 0xAB)
big.append([0xCD])
check("bq: append after compaction", big.snapshot().last == 0xCD)
// Frame reader still parses across chunked appends (offset-based buffer).
let frMsg = { () -> WireMessage in var m = WireMessage(type: "ping"); m.id = "x"; return m }()
let frData = FrameCodec.encode(frMsg)
let fr = FrameCodec.Reader()
fr.append(frData.prefix(3))
check("bq-reader: partial frame → nil", fr.next() == nil)
fr.append(frData.dropFirst(3))
fr.append(frData) // second whole frame
check("bq-reader: first frame parses", fr.next()?.type == "ping")
check("bq-reader: second frame parses", fr.next()?.id == "x")
check("bq-reader: drained", fr.next() == nil)

// MARK: quota sort — header clicks cycle a column; non-Claude accounts never move

/// Aliases in display order for rows given in claude-quota's order.
func quotaOrder(_ rows: [(alias: String, key: QuotaSortKey?)], _ sort: QuotaSort?) -> [String] {
    let input = rows.map { QuotaSortRow(key: $0.key, pinned: QuotaSortRules.isPinned(alias: $0.alias)) }
    return QuotaSortRules.order(input, by: sort).map { rows[$0].alias }
}

check("quota sort: every column × direction round-trips through the stored string",
      QuotaSortColumn.allCases.allSatisfy { column in
          [QuotaSortDirection.ascending, .descending].allSatisfy { direction in
              QuotaSort(stored: QuotaSort(column, direction).stored) == QuotaSort(column, direction)
          }
      })
check("quota sort: the stored form is what `defaults write … quotaSort` takes",
      QuotaSort(.weekly, .descending).stored == "weekly:desc"
      && QuotaSort(stored: "5h:asc") == QuotaSort(.fiveHour, .ascending))
check("quota sort: an empty or unknown stored value is claude-quota's order",
      ["", "weekly", "weekly:", ":asc", "weekly:up", "Weekly:asc", "weekly:asc:x", "5h:desc "]
          .allSatisfy { QuotaSort(stored: $0) == nil })

let clickOnce = QuotaSort.afterClick(on: .weekly, from: nil)
let clickTwice = QuotaSort.afterClick(on: .weekly, from: clickOnce)
check("quota sort: first click on a column sorts ascending", clickOnce == QuotaSort(.weekly, .ascending))
check("quota sort: second click on it sorts descending", clickTwice == QuotaSort(.weekly, .descending))
check("quota sort: third click on it goes back to claude-quota's order",
      QuotaSort.afterClick(on: .weekly, from: clickTwice) == nil)
check("quota sort: another column starts at ascending, whatever the current direction",
      QuotaSort.afterClick(on: .reset, from: QuotaSort(.weekly, .ascending)) == QuotaSort(.reset, .ascending)
      && QuotaSort.afterClick(on: .account, from: QuotaSort(.weekly, .descending)) == QuotaSort(.account, .ascending))

check("quota sort: codex / aigw / opencode are pinned, Claude accounts are not",
      ["codex", "aigw", "opencode"].allSatisfy { QuotaSortRules.isPinned(alias: $0) }
      && !["claude", "claude3", "claude-eng", "claude-ext5"].contains { QuotaSortRules.isPinned(alias: $0) })

// claude-quota --json, 2026-11-26 (percent per column; nil = the cell shows "—").
let quotaAliases = ["claude", "claude3", "claude-eng", "claude-ext2", "claude-ext3", "claude-product",
                    "claude-ext4", "claude-dataset", "claude-ext5", "codex", "aigw"]
func percentRows(_ values: [Double?]) -> [(alias: String, key: QuotaSortKey?)] {
    zip(quotaAliases, values).map { ($0, $1.map { QuotaSortKey.number($0) }) }
}
let weeklyRows = percentRows([26, 94, 95, 67, 88, 24, 0, 39, 39, nil, nil])
check("quota sort: no sort keeps claude-quota's order", quotaOrder(weeklyRows, nil) == quotaAliases)
check("quota sort: 週 ascending (39 tie keeps dataset before ext5)",
      quotaOrder(weeklyRows, QuotaSort(.weekly, .ascending))
      == ["claude-ext4", "claude-product", "claude", "claude-dataset", "claude-ext5",
          "claude-ext2", "claude-ext3", "claude3", "claude-eng", "codex", "aigw"])
check("quota sort: 週 descending (the tie still keeps dataset before ext5)",
      quotaOrder(weeklyRows, QuotaSort(.weekly, .descending))
      == ["claude-eng", "claude3", "claude-ext3", "claude-ext2", "claude-dataset", "claude-ext5",
          "claude", "claude-product", "claude-ext4", "codex", "aigw"])
let fiveHourRows = percentRows([1, 17, 0, 0, 0, 44, 0, 32, 12, nil, nil])
check("quota sort: 5h ascending — four 0% accounts stay in claude-quota's order",
      quotaOrder(fiveHourRows, QuotaSort(.fiveHour, .ascending))
      == ["claude-eng", "claude-ext2", "claude-ext3", "claude-ext4", "claude", "claude-ext5",
          "claude3", "claude-dataset", "claude-product", "codex", "aigw"])
check("quota sort: 5h descending — the 0% accounts too",
      quotaOrder(fiveHourRows, QuotaSort(.fiveHour, .descending))
      == ["claude-product", "claude-dataset", "claude3", "claude-ext5", "claude",
          "claude-eng", "claude-ext2", "claude-ext3", "claude-ext4", "codex", "aigw"])
// 點數: three Claude accounts have credits; codex 58 / aigw 94 would sort in
// if they took part.
let creditRows = percentRows([nil, nil, 100, nil, nil, 100, nil, 59, nil, 58, 94])
check("quota sort: 點數 ascending — '—' rows after every value, codex / aigw still last",
      quotaOrder(creditRows, QuotaSort(.credits, .ascending))
      == ["claude-dataset", "claude-eng", "claude-product", "claude", "claude3", "claude-ext2",
          "claude-ext3", "claude-ext4", "claude-ext5", "codex", "aigw"])
check("quota sort: 點數 descending — '—' rows still after every value",
      quotaOrder(creditRows, QuotaSort(.credits, .descending))
      == ["claude-eng", "claude-product", "claude-dataset", "claude", "claude3", "claude-ext2",
          "claude-ext3", "claude-ext4", "claude-ext5", "codex", "aigw"])

let nameRows: [(alias: String, key: QuotaSortKey?)] = [
    ("claude", .text("claude")), ("claude3", .text("claude3")), ("claude-ext10", .text("ext10")),
    ("claude-eng", .text("eng")), ("claude-ext2", .text("ext2")), ("claude-product", .text("product")),
    ("claude-dataset", .text("dataset")), ("codex", .text("codex")), ("aigw", .text("aigw")),
]
check("quota sort: 帳號 ascending in natural order (ext2 before ext10), aigw not first",
      quotaOrder(nameRows, QuotaSort(.account, .ascending))
      == ["claude", "claude3", "claude-dataset", "claude-eng", "claude-ext2", "claude-ext10",
          "claude-product", "codex", "aigw"])
check("quota sort: 帳號 descending (ext10 before ext2)",
      quotaOrder(nameRows, QuotaSort(.account, .descending))
      == ["claude-product", "claude-ext10", "claude-ext2", "claude-eng", "claude-dataset",
          "claude3", "claude", "codex", "aigw"])

let quotaISO = ISO8601DateFormatter()
quotaISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
func resetKey(_ stamp: String) -> QuotaSortKey { .time(quotaISO.date(from: stamp)!) }
// claude and claude-ext3 reset at the same minute; the API's sub-second
// jitter (08:59:59.8 vs 09:00:00.138) must not order them.
let resetRows: [(alias: String, key: QuotaSortKey?)] = [
    ("claude", resetKey("2026-11-27T09:00:00.138Z")), ("claude3", resetKey("2026-11-28T08:00:00.178Z")),
    ("claude-ext3", resetKey("2026-11-27T08:59:59.800Z")), ("claude-ext2", nil),
    ("claude-ext4", resetKey("2026-11-26T12:40:00.000Z")), ("codex", resetKey("2026-11-26T00:00:00.000Z")),
]
check("quota sort: 重置 ascending = soonest first; same-minute resets tie; 未登入 last",
      quotaOrder(resetRows, QuotaSort(.reset, .ascending))
      == ["claude-ext4", "claude", "claude-ext3", "claude3", "claude-ext2", "codex"])
check("quota sort: 重置 descending = latest first; the tie and 未登入 as before",
      quotaOrder(resetRows, QuotaSort(.reset, .descending))
      == ["claude3", "claude", "claude-ext3", "claude-ext4", "claude-ext2", "codex"])

// Non-Claude accounts listed mid-table, with keys that would sort first in
// either direction: in every mode they sit below every Claude row, in
// claude-quota's order.
let mixedRows: [(alias: String, key: QuotaSortKey?)] = [
    ("claude", .number(50)), ("codex", .number(0)), ("claude3", .number(60)),
    ("opencode", .number(100)), ("aigw", nil), ("claude-eng", .number(40)),
]
let everyQuotaSort: [QuotaSort?] = [nil] + QuotaSortColumn.allCases.flatMap {
    [QuotaSort($0, .ascending), QuotaSort($0, .descending)]
}
check("quota sort: non-Claude rows stay last in claude-quota's order in every mode",
      everyQuotaSort.allSatisfy { sort in
          let order = quotaOrder(mixedRows, sort)
          return Array(order.suffix(3)) == ["codex", "opencode", "aigw"]
              && Set(order.prefix(3)) == ["claude", "claude3", "claude-eng"]
      })
check("quota sort: unsorted, a mid-table non-Claude row drops below the Claude rows",
      quotaOrder(mixedRows, nil) == ["claude", "claude3", "claude-eng", "codex", "opencode", "aigw"])

// MARK: tab mode — tab order, the tab on show, close / step / ⌘N, machine state

func tabsOrder(_ layout: LayoutNode?) -> [String] { TerminalTabRules.order(layout) }
func tabsShown(_ order: [String], _ active: String?) -> String? {
    TerminalTabRules.selected(order: order, active: active)
}
func tabsStep(_ order: [String], _ from: String?, _ offset: Int) -> String? {
    TerminalTabRules.step(order: order, from: from, by: offset)
}

// A | (B over C): A on the left, B above C on the right.
let tabsLayout: LayoutNode = .split(axis: "h", ratio: 0.5, a: .pane("A"),
                                    b: .split(axis: "v", ratio: 0.6, a: .pane("B"), b: .pane("C")))
// (A | B) over (C | D): a 2×2 grid.
let tabsGrid: LayoutNode = .split(axis: "v", ratio: 0.5,
                                  a: .split(axis: "h", ratio: 0.5, a: .pane("A"), b: .pane("B")),
                                  b: .split(axis: "h", ratio: 0.5, a: .pane("C"), b: .pane("D")))
check("tab mode: tabs follow the layout depth-first, first child first (left→right, top→bottom)",
      tabsOrder(tabsLayout) == ["A", "B", "C"])
check("tab mode: a 2×2 grid reads its top row first",
      tabsOrder(tabsGrid) == ["A", "B", "C", "D"])
check("tab mode: one pane is one tab; no layout is no tabs",
      tabsOrder(.pane("A")) == ["A"] && tabsOrder(nil).isEmpty)

let tabsABC = ["A", "B", "C"]
check("tab mode: the stored tab is on show while it is a tab", tabsShown(tabsABC, "B") == "B")
check("tab mode: a stale or missing stored tab falls back to the first",
      tabsShown(tabsABC, "gone") == "A" && tabsShown(tabsABC, nil) == "A" && tabsShown([], "A") == nil)
check("tab mode: entering selects the pane last focused in split mode",
      TerminalTabRules.entry(order: tabsABC, lastFocused: "C") == "C")
check("tab mode: entering after a side pane (never a tab) or no focus selects the first",
      TerminalTabRules.entry(order: tabsABC, lastFocused: "SIDE") == "A"
      && TerminalTabRules.entry(order: tabsABC, lastFocused: nil) == "A")
check("tab mode: closing a tab selects its right-hand neighbour",
      TerminalTabRules.neighbour(order: tabsABC, closing: "B") == "C"
      && TerminalTabRules.neighbour(order: tabsABC, closing: "A") == "B")
check("tab mode: closing the last tab selects the one to its left",
      TerminalTabRules.neighbour(order: tabsABC, closing: "C") == "B")
check("tab mode: closing the only tab, or a pane that is no tab, selects nothing",
      TerminalTabRules.neighbour(order: ["A"], closing: "A") == nil
      && TerminalTabRules.neighbour(order: tabsABC, closing: "SIDE") == nil)
let tabsAfterClose = LayoutOps.remove(tabsLayout, target: "B")
check("tab mode: after closing the tab on show, its neighbour is on show in what remains",
      tabsOrder(tabsAfterClose) == ["A", "C"]
      && tabsShown(tabsOrder(tabsAfterClose),
                   TerminalTabRules.neighbour(order: tabsABC, closing: "B")) == "C")
check("tab mode: next / previous move one tab",
      tabsStep(tabsABC, "A", 1) == "B" && tabsStep(tabsABC, "C", -1) == "B")
check("tab mode: next wraps from the last tab to the first, previous from the first to the last",
      tabsStep(tabsABC, "C", 1) == "A" && tabsStep(tabsABC, "A", -1) == "C")
check("tab mode: stepping from a stale tab counts from the one on show (the first)",
      tabsStep(tabsABC, "gone", 1) == "B" && tabsStep(tabsABC, nil, -1) == "C")
check("tab mode: steps longer than the strip still wrap",
      tabsStep(tabsABC, "A", 4) == "B" && tabsStep(tabsABC, "A", -4) == "C")
check("tab mode: one tab steps to itself; no tabs step nowhere",
      tabsStep(["A"], "A", 1) == "A" && tabsStep(["A"], "A", -1) == "A" && tabsStep([], nil, 1) == nil)
check("tab mode: ⌘1–⌘9 pick the tab at that position",
      TerminalTabRules.tab(order: tabsABC, number: 1) == "A"
      && TerminalTabRules.tab(order: tabsABC, number: 3) == "C")
check("tab mode: ⌘N past the last tab, or ⌘0, picks nothing",
      TerminalTabRules.tab(order: tabsABC, number: 4) == nil
      && TerminalTabRules.tab(order: tabsABC, number: 9) == nil
      && TerminalTabRules.tab(order: tabsABC, number: 0) == nil)

// A machine-state file as the app wrote it before tab mode (ids shortened).
let tabsLegacyState = """
{
  "chromeWindowIDs" : [
    1437067049
  ],
  "layout" : {
    "split" : {
      "a" : {
        "pane" : {
          "_0" : "D197384B"
        }
      },
      "axis" : "v",
      "b" : {
        "pane" : {
          "_0" : "4CFEBAF3"
        }
      },
      "ratio" : 0.8623319575471697
    }
  },
  "panes" : [
    {
      "autoStart" : true,
      "extraArgs" : "--dangerously-skip-permissions",
      "id" : "D197384B",
      "kind" : "ai",
      "sessionID" : "0c05362c-5ba0-4c0c-95e3-6f8db40c4b95",
      "team" : "claude-eng",
      "title" : "claude-eng"
    },
    {
      "autoStart" : false,
      "id" : "4CFEBAF3",
      "kind" : "shell",
      "title" : "shell"
    }
  ],
  "primaryTeam" : "claude-eng"
}
"""
let tabsEncoder = JSONEncoder()
tabsEncoder.outputFormatting = [.prettyPrinted, .sortedKeys] // = TaskStore.saveMachineState
let tabsLegacy = try? JSONDecoder().decode(TaskMachineState.self, from: Data(tabsLegacyState.utf8))
check("tab mode: a state file from before tab mode decodes as split, layout and panes intact",
      tabsLegacy != nil && tabsLegacy?.viewMode == nil && tabsLegacy?.activeTab == nil
      && tabsLegacy?.isTabMode == false
      && tabsOrder(tabsLegacy?.layout) == ["D197384B", "4CFEBAF3"]
      && tabsLegacy?.panes.map(\.title) == ["claude-eng", "shell"]
      && tabsLegacy?.primaryTeam == "claude-eng"
      && tabsLegacy?.rememberedChromeWindows == [1437067049])
let tabsLegacyRewritten = tabsLegacy.flatMap { try? tabsEncoder.encode($0) }
    .flatMap { String(data: $0, encoding: .utf8) }
check("tab mode: saving a split task writes the file byte for byte as before",
      tabsLegacyRewritten == tabsLegacyState)
var tabsState = tabsLegacy ?? TaskMachineState()
tabsState.viewMode = TerminalTabRules.tabsMode
tabsState.activeTab = "4CFEBAF3"
let tabsSaved = (try? tabsEncoder.encode(tabsState)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
let tabsReloaded = try? JSONDecoder().decode(TaskMachineState.self, from: Data(tabsSaved.utf8))
check("tab mode: the mode and the tab on show survive a save and reload",
      tabsReloaded == tabsState && tabsReloaded?.isTabMode == true
      && tabsReloaded?.activeTab == "4CFEBAF3"
      && tabsSaved.contains("\"viewMode\" : \"tabs\"") && tabsSaved.contains("\"activeTab\" : \"4CFEBAF3\""))
check("tab mode: the layout tree is untouched by tab mode (back to split = the old split)",
      tabsReloaded?.layout == tabsLegacy?.layout)
var tabsUnknown = tabsState
tabsUnknown.viewMode = "grid"
check("tab mode: an unknown view mode reads as split", !tabsUnknown.isTabMode && !TaskMachineState().isTabMode)

// MARK: tab strip seen mark — a tab on show counts as seen; the sidebar ack never moves

// Tabs A and B each run an AI session (sa, sb); C is a shell (no signal, no
// tab entry). `seenStrip` replays AppModel.refreshPaneLive: one refresh =
// TabSeenRules.refresh over every tab, with the marks carried between calls.
let seenT0 = gNow.addingTimeInterval(-600)
func seenAt(_ minutes: Double) -> Date { seenT0.addingTimeInterval(minutes * 60) }
func seenTab(_ pane: String, _ sid: String, _ state: String, _ ts: Date) -> TabSeenRules.Tab {
    TabSeenRules.Tab(pane: pane, sid: sid, state: state, ts: ts)
}
var seenMarks: [String: Date] = [:]
let seenNoAck: [String: Date] = [:]
func seenStrip(_ tabs: [TabSeenRules.Tab], shown: String?,
               acked: [String: Date] = seenNoAck) -> [String: LiveState] {
    let r = TabSeenRules.refresh(tabs: tabs, shown: shown, acked: acked, seen: seenMarks, now: gNow)
    seenMarks = r.seen
    return r.live
}

check("tab seen: only the selected tab of a task in tab mode, on screen, is on show",
      TabSeenRules.shownTab(onScreen: true, tabMode: true, order: tabsABC, active: "B") == "B"
      && TabSeenRules.shownTab(onScreen: true, tabMode: true, order: tabsABC, active: "gone") == "A"
      && TabSeenRules.shownTab(onScreen: false, tabMode: true, order: tabsABC, active: "B") == nil
      && TabSeenRules.shownTab(onScreen: true, tabMode: false, order: tabsABC, active: "B") == nil)
// Both sessions stopped; nobody has looked yet. A is on show.
let seenStops = [seenTab("A", "sa", "waiting", seenAt(0)), seenTab("B", "sb", "waiting", seenAt(0))]
let seenFirst = seenStrip(seenStops, shown: "A")
check("tab seen: the tab on show clears at once; the tab left behind still says 新輸出",
      seenFirst["A"] == nil && seenFirst["B"] == .newOutput && seenMarks["sa"] == seenAt(0))
// A tab click (or ⌘2 / ⇧⌘]) puts B on show: the same refresh clears it.
let seenClicked = seenStrip(seenStops, shown: "B")
check("tab seen: clicking a 新輸出 tab clears its chip in that refresh",
      seenClicked["B"] == nil && seenMarks["sb"] == seenAt(0))
check("tab seen: the tab just left stays clear — its stop was seen",
      seenClicked["A"] == nil)
// The sidebar reads its own ack (AppModel.ackedAI), which `refresh` takes by
// value and never returns: built the way AppModel builds it, the task still
// sits in 等你 and a 長期運行 row would still say 新輸出.
let seenSidebar = seenStops.map {
    SessionSignal(state: $0.state, ts: $0.ts, acked: (seenNoAck[$0.sid] ?? .distantPast) >= $0.ts)
}
check("tab seen: both stops seen on the strip, yet the sidebar still owes them (等你, 新輸出 badge)",
      seenMarks["sa"] == seenAt(0) && seenMarks["sb"] == seenAt(0)
      && grp(seenSidebar) == .needsYou && grp(group: "read", seenSidebar) == .needsYou
      && GroupingRules.liveState(seenSidebar, now: gNow) == .newOutput)
// B stays on show while its AI takes another turn and stops again.
let seenRunning = seenStrip([seenTab("A", "sa", "waiting", seenAt(0)),
                             seenTab("B", "sb", "running", seenAt(1))], shown: "B")
check("tab seen: a turn running on show reads 在跑 and is not marked (nothing to see yet)",
      seenRunning["B"] == .running && seenMarks["sb"] == seenAt(0))
let seenStoppedOnShow = seenStrip([seenTab("A", "sa", "waiting", seenAt(0)),
                                   seenTab("B", "sb", "waiting", seenAt(2))], shown: "B")
check("tab seen: output that lands while the tab stays on show never lights it",
      seenStoppedOnShow["B"] == nil && seenMarks["sb"] == seenAt(2))
// A stops again while B is on show: A was left behind, the stop is newer.
let seenRelit = seenStrip([seenTab("A", "sa", "waiting", seenAt(3)),
                           seenTab("B", "sb", "waiting", seenAt(2))], shown: "B")
check("tab seen: a tab left behind lights 新輸出 again for a newer stop",
      seenRelit["A"] == .newOutput && seenRelit["B"] == nil && seenMarks["sa"] == seenAt(0))
check("tab seen: …and clears again once it is on show",
      seenStrip([seenTab("A", "sa", "waiting", seenAt(3))], shown: "A")["A"] == nil)
// B blocks on a permission prompt while on show.
let seenPrompt = [seenTab("B", "sb", "permission", seenAt(4))]
check("tab seen: 要授權 stays on the tab on show — seeing a prompt does not answer it",
      seenStrip(seenPrompt, shown: "B")["B"] == .permission
      && seenStrip(seenPrompt, shown: "B")["B"] == .permission
      && seenMarks["sb"] == seenAt(2))
check("tab seen: a mark at the prompt's own stamp still does not hide it",
      TabSeenRules.liveState(state: "permission", ts: seenAt(4), acked: false,
                             seen: seenAt(4), now: gNow) == .permission)
check("tab seen: once the session moves on and stops on show, the tab is clear",
      seenStrip([seenTab("B", "sb", "running", seenAt(5))], shown: "B")["B"] == .running
      && seenStrip([seenTab("B", "sb", "waiting", seenAt(6))], shown: "B")["B"] == nil)
// JamesDesk not in front (another app, or another window key): nothing is on show.
check("tab seen: with no tab on show even the selected tab lights for a new stop, and clears on return",
      seenStrip([seenTab("B", "sb", "waiting", seenAt(7))], shown: nil)["B"] == .newOutput
      && seenStrip([seenTab("B", "sb", "waiting", seenAt(7))], shown: "B")["B"] == nil)
check("tab seen: marking 已讀 in the sidebar still clears every tab (acked counts as seen)",
      seenStrip([seenTab("A", "sa", "waiting", seenAt(8))], shown: nil,
                acked: ["sa": seenAt(8)])["A"] == nil)
check("tab seen: a stop that left background work running reads 新輸出 until shown, then 在跑",
      seenStrip([seenTab("A", "sa", bgState, seenAt(9))], shown: nil)["A"] == .newOutput
      && seenStrip([seenTab("A", "sa", bgState, seenAt(9))], shown: "A")["A"] == .running)
check("tab seen: the mark never moves back to an older stamp",
      TabSeenRules.marking(["s": seenAt(5)], sid: "s", state: "waiting", ts: seenAt(1)) == ["s": seenAt(5)])
check("tab seen: two panes showing one session both read the new mark",
      TabSeenRules.refresh(tabs: [seenTab("X", "shared", "waiting", seenAt(10)),
                                  seenTab("Y", "shared", "waiting", seenAt(10))],
                           shown: "Y", acked: [:], seen: [:], now: gNow).live.isEmpty)
let seenEnded = AIStatusAcknowledgementRules.carryingForward(
    ["sb": seenAt(7)],
    previous: ["sb": (state: "waiting", ts: seenAt(7))],
    next: ["sb": (state: "ended", ts: seenAt(11))])
check("tab seen: a seen stop whose session merely ends stays seen (carried like the sidebar ack)",
      TabSeenRules.liveState(state: "ended", ts: seenAt(11), acked: false,
                             seen: seenEnded["sb"], now: gNow) == .quiet)
check("tab seen: marks are pruned with the sidebar's acks (same signal window)",
      AIStatusAcknowledgementRules.prune(["old": gNow.addingTimeInterval(-ackWindow - 1),
                                          "new": seenAt(0)],
                                         now: gNow, signalWindow: ackWindow) == ["new": seenAt(0)])

// MARK: a pane's own name and AI-account label — display only

let labelAI = PaneSpec(id: "P1", title: "claude-eng", kind: "ai", team: "claude-eng",
                       sessionID: "0c05362c-5ba0-4c0c-95e3-6f8db40c4b95",
                       extraArgs: "--dangerously-skip-permissions")
let labelShell = PaneSpec(id: "P2", title: "shell", kind: "shell")
func with(_ spec: PaneSpec, name: String? = nil, label: String? = nil) -> PaneSpec {
    var s = spec
    s.customTitle = name
    s.teamLabel = label
    return s
}

check("pane name: no name of its own shows the pane title",
      PaneLabelRules.displayTitle(labelAI) == "claude-eng"
      && PaneLabelRules.displayTitle(labelShell) == "shell")
check("pane name: a name of its own replaces the title (tab and header alike)",
      PaneLabelRules.displayTitle(with(labelShell, name: "dev server")) == "dev server")
check("pane name: a blank stored name falls back to the title",
      PaneLabelRules.displayTitle(with(labelShell, name: "  ")) == "shell")
check("pane name: a rename is trimmed and kept on one line",
      PaneLabelRules.customTitle(typed: "  前端 review \n", defaultTitle: "shell") == "前端 review"
      && PaneLabelRules.customTitle(typed: "a\nb", defaultTitle: "shell") == "a b")
check("pane name: an empty rename goes back to the default",
      PaneLabelRules.customTitle(typed: "", defaultTitle: "shell") == nil
      && PaneLabelRules.customTitle(typed: "   ", defaultTitle: "shell") == nil)
check("pane name: typing the default name stores nothing",
      PaneLabelRules.customTitle(typed: " shell ", defaultTitle: "shell") == nil)

check("pane label: nil on an AI pane is the team it was launched with",
      PaneLabelRules.label(labelAI) == "claude-eng")
check("pane label: nil on a shell pane is no label",
      PaneLabelRules.label(labelShell) == nil
      && PaneLabelRules.label(PaneSpec(title: "claude-eng", kind: "ai")) == nil)
check("pane label: \"\" is explicitly none, even on an AI pane",
      PaneLabelRules.label(with(labelAI, label: "")) == nil)
check("pane label: a team id is that team, on any pane",
      PaneLabelRules.label(with(labelAI, label: "claude-ext2")) == "claude-ext2"
      && PaneLabelRules.label(with(labelShell, label: "claude-eng")) == "claude-eng")
check("pane label: picking the default stores nothing (the JSON stays as it was)",
      PaneLabelRules.storedLabel(picking: "claude-eng", for: labelAI) == nil
      && PaneLabelRules.storedLabel(picking: "", for: labelShell) == nil
      && PaneLabelRules.storedLabel(picking: "claude-eng", for: with(labelAI, label: "claude-ext2")) == nil)
check("pane label: 不標明 on an AI pane stores \"\"; another team stores its id",
      PaneLabelRules.storedLabel(picking: "", for: labelAI) == ""
      && PaneLabelRules.storedLabel(picking: "claude-ext2", for: labelAI) == "claude-ext2"
      && PaneLabelRules.storedLabel(picking: "claude-eng", for: labelShell) == "claude-eng")
let labelled = with(labelAI, name: "前端 review", label: "claude-ext2")
check("pane label: never touches team, start command or resume",
      labelled.team == labelAI.team && labelled.sessionID == labelAI.sessionID
      && labelled.startCommand == labelAI.startCommand && labelled.title == labelAI.title)

check("pane chip: short alias of the label",
      AccountRules.shortAlias("claude-ext2") == "ext2" && AccountRules.shortAlias("claude3") == "claude3"
      && AccountRules.shortAlias("codex") == "codex")
check("pane chip: hidden on an untouched AI pane (its title is the team already)",
      PaneLabelRules.chip(labelAI) == nil)
check("pane chip: shown once the AI pane has a name of its own",
      PaneLabelRules.chip(with(labelAI, name: "前端 review")) == "eng")
check("pane chip: shown when the label differs from the title, renamed or not",
      PaneLabelRules.chip(with(labelAI, label: "claude-ext2")) == "ext2"
      && PaneLabelRules.chip(with(labelShell, label: "claude-eng")) == "eng")
check("pane chip: none without a label",
      PaneLabelRules.chip(labelShell) == nil && PaneLabelRules.chip(with(labelAI, name: "x", label: "")) == nil)
check("pane chip: hidden when the name on show already says it (team id or alias)",
      PaneLabelRules.chip(with(labelShell, name: "eng", label: "claude-eng")) == nil
      && PaneLabelRules.chip(with(labelShell, name: "claude-eng", label: "claude-eng")) == nil)
check("pane chip: the header skips a label equal to the AI pane's account badge",
      PaneLabelRules.headerChip(with(labelAI, name: "前端 review")) == nil
      && PaneLabelRules.headerChip(with(labelAI, name: "前端 review", label: "claude-ext2")) == "ext2"
      && PaneLabelRules.headerChip(with(labelShell, label: "claude-eng")) == "eng")

// Old and new specs on disk: synthesized Codable, optional fields.
let labelLegacy = try? JSONDecoder().decode(TaskMachineState.self, from: Data(tabsLegacyState.utf8))
check("pane name/label: a spec from before decodes with neither set",
      labelLegacy?.panes.allSatisfy { $0.customTitle == nil && $0.teamLabel == nil } == true)
let labelLegacyRewritten = labelLegacy.flatMap { try? tabsEncoder.encode($0) }
    .flatMap { String(data: $0, encoding: .utf8) }
check("pane name/label: untouched panes are written byte for byte as before",
      labelLegacyRewritten == tabsLegacyState)
var labelState = labelLegacy ?? TaskMachineState()
if labelState.panes.count == 2 {
    labelState.panes[1].customTitle = "dev server"
    labelState.panes[1].teamLabel = "claude-eng"
}
let labelSaved = (try? tabsEncoder.encode(labelState)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
let labelAdded = ["      \"customTitle\" : \"dev server\",", "      \"teamLabel\" : \"claude-eng\","]
check("pane name/label: setting them adds exactly their two lines to that pane, nothing else moves",
      labelSaved.components(separatedBy: "\n").filter { !labelAdded.contains($0) }.joined(separator: "\n")
          == tabsLegacyState
      && labelAdded.allSatisfy { labelSaved.components(separatedBy: "\n").contains($0) })
let labelReloaded = try? JSONDecoder().decode(TaskMachineState.self, from: Data(labelSaved.utf8))
check("pane name/label: both survive a save and reload",
      labelReloaded == labelState && labelReloaded?.panes[1].customTitle == "dev server"
      && labelReloaded?.panes[1].teamLabel == "claude-eng"
      && labelReloaded?.panes[0].customTitle == nil && labelReloaded?.primaryTeam == "claude-eng")
var labelNone = labelState
if labelNone.panes.count == 2 { labelNone.panes[0].teamLabel = "" }
let labelNoneSaved = (try? tabsEncoder.encode(labelNone)) ?? Data()
let labelNoneReloaded = try? JSONDecoder().decode(TaskMachineState.self, from: labelNoneSaved)
check("pane label: an explicit 不標明 (\"\") survives a reload, distinct from unset",
      labelNoneReloaded?.panes[0].teamLabel == ""
      && labelNoneReloaded.map { PaneLabelRules.label($0.panes[0]) } == .some(nil))

// MARK: launch selection — a relaunch lands on the task that was on show

let launchTasks: [(slug: String, key: String?, active: Bool)] = [
    (slug: "最新任務", key: "k-new", active: true),
    (slug: "創意批量號", key: "k-batch", active: true),
    (slug: "舊任務", key: nil, active: true),
    (slug: "已完成的", key: "k-done", active: false),
]
check("launch selection: the remembered task, when it still exists",
      LaunchSelectionRules.selection(storedSlug: "創意批量號", storedKey: "k-batch", tasks: launchTasks)
          == "創意批量號"
      && LaunchSelectionRules.selection(storedSlug: "舊任務", storedKey: nil, tasks: launchTasks) == "舊任務")
check("launch selection: a remembered task renamed since is found by its permanent id",
      LaunchSelectionRules.selection(storedSlug: "批量號（舊名）", storedKey: "k-batch", tasks: launchTasks)
          == "創意批量號")
check("launch selection: a remembered done task still exists, so it is restored",
      LaunchSelectionRules.selection(storedSlug: "已完成的", storedKey: "k-done", tasks: launchTasks) == "已完成的")
check("launch selection: a task that is gone falls back to the first active one",
      LaunchSelectionRules.selection(storedSlug: "刪掉的", storedKey: "k-gone", tasks: launchTasks) == "最新任務")
check("launch selection: nothing remembered (first launch) is the first active task, as before",
      LaunchSelectionRules.selection(storedSlug: nil, storedKey: nil, tasks: launchTasks) == "最新任務"
      && LaunchSelectionRules.selection(storedSlug: "", storedKey: "", tasks: launchTasks) == "最新任務")
check("launch selection: no active task and nothing remembered is none",
      LaunchSelectionRules.selection(storedSlug: nil, storedKey: nil,
                                     tasks: [(slug: "已完成的", key: nil, active: false)]) == nil)

// MARK: a pane's own note — machine-local, one per pane, gone with the pane

check("pane note: an edit stores the text exactly as typed",
      PaneNoteRules.stored("  跑 yarn dev \n") == "  跑 yarn dev \n" && PaneNoteRules.stored(" ") == " ")
check("pane note: an empty edit stores nothing (the key goes away)",
      PaneNoteRules.stored("") == nil)
func noted(_ spec: PaneSpec, _ note: String?) -> PaneSpec {
    var s = spec
    s.note = note
    return s
}
check("pane note: a mark only for a note with something in it",
      PaneNoteRules.hasNote(noted(labelShell, "x")) && !PaneNoteRules.hasNote(labelShell)
      && !PaneNoteRules.hasNote(noted(labelShell, "")) && !PaneNoteRules.hasNote(noted(labelShell, " \n\t \n")))
check("pane note: the preview is the first lines, blank lines and trailing spaces dropped",
      PaneNoteRules.preview("\n  修 viewer 陰影   \n\n第二步：跑 e2e\n") == "  修 viewer 陰影\n第二步：跑 e2e")
check("pane note: no preview for a missing or blank note",
      PaneNoteRules.preview(nil) == nil && PaneNoteRules.preview(" \n \n") == nil)
check("pane note: a preview past three lines ends in …",
      PaneNoteRules.preview("1\n2\n3\n4") == "1\n2\n3…" && PaneNoteRules.preview("1\n2\n3") == "1\n2\n3")
let noteLong = String(repeating: "字", count: 200)
check("pane note: a long preview is cut at 120 characters (CJK counts one each) and ends in …",
      PaneNoteRules.preview(noteLong) == String(repeating: "字", count: 120) + "…"
      && PaneNoteRules.preview(String(repeating: "字", count: 120)) == String(repeating: "字", count: 120))

let noteTabs = ["A", "B", "C"], noteSide = ["S"]
func noteTarget(tabMode: Bool, active: String? = nil, focused: String?,
                tabs: [String] = noteTabs, side: [String] = noteSide) -> String? {
    PaneNoteRules.target(tabMode: tabMode, tabs: tabs, activeTab: active, focused: focused, sidePanes: side)
}
check("pane note column: in tab mode, the tab on show",
      noteTarget(tabMode: true, active: "B", focused: "B") == "B"
      && noteTarget(tabMode: true, active: "C", focused: nil) == "C")
check("pane note column: in tab mode, a grid pane focused earlier never beats the tab on show",
      noteTarget(tabMode: true, active: "B", focused: "A") == "B")
check("pane note column: in tab mode, a stale tab on show falls back to the first tab",
      noteTarget(tabMode: true, active: "gone", focused: nil) == "A")
check("pane note column: a side pane last focused, in either mode",
      noteTarget(tabMode: true, active: "B", focused: "S") == "S"
      && noteTarget(tabMode: false, focused: "S") == "S")
check("pane note column: in split mode, the pane last focused",
      noteTarget(tabMode: false, focused: "C") == "C")
check("pane note column: in split mode with no focus yet (or a closed pane), the first grid pane",
      noteTarget(tabMode: false, focused: nil) == "A" && noteTarget(tabMode: false, focused: "gone") == "A")
check("pane note column: only side panes → the first of them; no panes → none",
      noteTarget(tabMode: false, focused: nil, tabs: []) == "S"
      && noteTarget(tabMode: true, focused: nil, tabs: []) == "S"
      && noteTarget(tabMode: false, focused: nil, tabs: [], side: []) == nil)

// On disk: synthesized Codable, an optional field next to the name and label.
let noteLegacy = try? JSONDecoder().decode(TaskMachineState.self, from: Data(tabsLegacyState.utf8))
check("pane note: a spec from before decodes with no note",
      noteLegacy?.panes.count == 2 && noteLegacy?.panes.allSatisfy { $0.note == nil } == true)
let noteLegacyRewritten = noteLegacy.flatMap { try? tabsEncoder.encode($0) }
    .flatMap { String(data: $0, encoding: .utf8) }
check("pane note: panes without a note are written byte for byte as before",
      noteLegacyRewritten == tabsLegacyState)
let noteText = "跑 yarn dev（port 3001）\n別關 — \"staging\" 用 C:\\tmp 🚀"
var noteState = noteLegacy ?? TaskMachineState()
if noteState.panes.count == 2 { noteState.panes[1].note = PaneNoteRules.stored(noteText) }
let noteSaved = (try? tabsEncoder.encode(noteState)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
let noteLines = noteSaved.components(separatedBy: "\n")
let noteAdded = noteLines.filter { $0.hasPrefix("      \"note\" : ") }
check("pane note: writing one adds exactly its one line to that pane, nothing else moves",
      noteAdded.count == 1
      && noteLines.filter { !noteAdded.contains($0) }.joined(separator: "\n") == tabsLegacyState)
let noteReloaded = try? JSONDecoder().decode(TaskMachineState.self, from: Data(noteSaved.utf8))
check("pane note: survives a save and reload as typed (lines, quotes, backslash, CJK, emoji)",
      noteReloaded == noteState && noteReloaded?.panes[1].note == noteText
      && noteReloaded?.panes[0].note == nil)
var noteCleared = noteState
if noteCleared.panes.count == 2 { noteCleared.panes[1].note = PaneNoteRules.stored("") }
check("pane note: clearing it writes the file byte for byte as before",
      (try? tabsEncoder.encode(noteCleared)).flatMap { String(data: $0, encoding: .utf8) }
          == tabsLegacyState)

// Renaming, relabelling or switching the account (what TaskSession.renamePane
// / setPaneLabel / rebindPane change) touches other fields only.
var noteKept = noted(labelAI, "先 review PR，再修 CI")
noteKept.customTitle = PaneLabelRules.customTitle(typed: "前端 review", defaultTitle: noteKept.title)
noteKept.teamLabel = PaneLabelRules.storedLabel(picking: "claude-ext2", for: noteKept)
noteKept.team = "claude-ext3"
noteKept.extraArgs = nil
noteKept.sessionID = "6a7c0f5e-2a43-4f3f-9a1e-2b5c3d4e5f60"
check("pane note: renaming the pane, relabelling it or switching its account keeps the note",
      noteKept.note == "先 review PR，再修 CI" && noteKept.customTitle == "前端 review"
      && noteKept.teamLabel == "claude-ext2" && noteKept.team == "claude-ext3")
let noteKeptReloaded = (try? tabsEncoder.encode(noteKept))
    .flatMap { try? JSONDecoder().decode(PaneSpec.self, from: $0) }
check("pane note: …and the renamed pane's note survives a reload",
      noteKeptReloaded == noteKept && noteKeptReloaded?.note == "先 review PR，再修 CI")
check("pane note: a note never touches the name, label, team, start command or resume",
      PaneLabelRules.displayTitle(noted(labelAI, "x")) == PaneLabelRules.displayTitle(labelAI)
      && PaneLabelRules.label(noted(labelAI, "x")) == PaneLabelRules.label(labelAI)
      && noted(labelAI, "x").startCommand == labelAI.startCommand)

// Closing a pane (TaskSession.closePane) removes its spec and its layout leaf;
// the note has nowhere else to live.
var noteClosed = noteState
if noteClosed.panes.count == 2 { noteClosed.panes[0].note = "留著" }
noteClosed.panes.removeAll { $0.id == "4CFEBAF3" }
noteClosed.layout = noteClosed.layout.flatMap { LayoutOps.remove($0, target: "4CFEBAF3") }
let noteClosedSaved = (try? tabsEncoder.encode(noteClosed)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
check("pane note: closing the pane drops its note with it; the other pane keeps its own",
      !noteClosedSaved.contains("yarn dev") && noteClosedSaved.contains("\"note\" : \"留著\"")
      && (try? JSONDecoder().decode(TaskMachineState.self, from: Data(noteClosedSaved.utf8)))?
          .panes.map(\.id) == ["D197384B"])
let noteSidePane = PaneSpec(id: "S1", title: "shell", kind: "shell", location: "side", note: "tail -f log")
check("pane note: a side pane keeps a note too",
      (try? tabsEncoder.encode(noteSidePane)).flatMap { try? JSONDecoder().decode(PaneSpec.self, from: $0) }?
          .note == "tail -f log")

// MARK: a tab's note as one line under its title — and the one switch for all

check("note line: lines trimmed, blank lines skipped, joined with 「 · 」",
      PaneNoteRules.line("\n  修 viewer 陰影   \n\n第二步：跑 e2e\n") == "修 viewer 陰影 · 第二步：跑 e2e")
check("note line: runs of spaces and tabs inside a line become one space",
      PaneNoteRules.line("跑  yarn\tdev （port 3001）") == "跑 yarn dev （port 3001）")
check("note line: none for a missing, empty or blank note",
      PaneNoteRules.line(nil) == nil && PaneNoteRules.line("") == nil
      && PaneNoteRules.line(" \n\t\n ") == nil)
check("note line: a one-line note shows as typed",
      PaneNoteRules.line("等 ai 用量重置審核 all in 計劃書") == "等 ai 用量重置審核 all in 計劃書")
check("note line: CRLF and Unicode line separators split lines too",
      PaneNoteRules.line("a\r\nb\u{2028}c") == "a · b · c")
let lineLong = String(repeating: "字", count: 250)
check("note line: past 200 characters (CJK counts one each) it is cut with …",
      PaneNoteRules.line(lineLong) == String(repeating: "字", count: 200) + "…"
      && PaneNoteRules.line(String(repeating: "字", count: 200)) == String(repeating: "字", count: 200))
check("note line: a cut never ends on a dangling separator",
      PaneNoteRules.line("一二三\n四五六", maxCharacters: 5) == "一二三…"
      && PaneNoteRules.line("一二三\n四五六", maxCharacters: 4) == "一二三…")
check("note line: a cut never splits an emoji or a combining mark",
      PaneNoteRules.line("🚀👩‍💻e\u{301}", maxCharacters: 2) == "🚀👩‍💻…")

let linesSuite = "app.taskdeck.selftest"
UserDefaults.standard.removePersistentDomain(forName: linesSuite)
if let prefs = UserDefaults(suiteName: linesSuite) {
    check("note lines switch: on by default (nothing stored yet), under the GUI's key",
          PaneNoteRules.previewsDefault && PaneNoteRules.previewsShown(prefs)
          && PaneNoteRules.previewsKey == "tabNotePreviews")
    PaneNoteRules.setPreviewsShown(false, prefs)
    let nextLaunch = UserDefaults(suiteName: linesSuite)
    check("note lines switch: switched off, it is stored and read back off",
          prefs.object(forKey: PaneNoteRules.previewsKey) as? Bool == false
          && nextLaunch.map { !PaneNoteRules.previewsShown($0) } == true)
    PaneNoteRules.setPreviewsShown(true, prefs)
    check("note lines switch: switched on again, on",
          nextLaunch.map(PaneNoteRules.previewsShown) == true)
    UserDefaults.standard.removePersistentDomain(forName: linesSuite)
}

// MARK: the vault's read-only copy of a task's pane notes

let exportTasks = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("taskdeck-selftest-export-\(UUID().uuidString)", isDirectory: true)
try? FileManager.default.createDirectory(at: exportTasks, withIntermediateDirectories: true)
check("export path: a 分頁備註 folder inside the tasks folder, named after the task",
      PaneNoteExport.folder(tasksDir: exportTasks).lastPathComponent == "分頁備註"
      && PaneNoteExport.fileName(slug: "Agent 遊戲") == "Agent 遊戲 · 分頁備註.md"
      && PaneNoteExport.fileURL(slug: "Agent 遊戲", tasksDir: exportTasks).path
          == exportTasks.path + "/分頁備註/Agent 遊戲 · 分頁備註.md")
check("export path: a copy's name gives its task back; other names give none",
      PaneNoteExport.slug(fileName: "Agent 遊戲 · 分頁備註.md") == "Agent 遊戲"
      && PaneNoteExport.slug(fileName: "Agent 遊戲.md") == nil
      && PaneNoteExport.slug(fileName: " · 分頁備註.md") == nil)

func exportPane(_ id: String, _ title: String, kind: String = "shell", team: String? = nil,
                custom: String? = nil, label: String? = nil, side: Bool = false,
                note: String?) -> PaneSpec {
    PaneSpec(id: id, title: title, kind: kind, team: team, location: side ? "side" : nil,
             customTitle: custom, teamLabel: label, note: note)
}
var exportMachine = TaskMachineState()
exportMachine.panes = [
    exportPane("A", "shell", custom: "前端 review", label: "claude-ext2",
               note: "\n\n先 review PR\n\n  再修 CI（別動 main）\n\n"),
    exportPane("B", "claude-eng", kind: "ai", team: "claude-eng", note: "等 ai 用量重置審核 all in 計劃書"),
    exportPane("C", "shell", note: nil),
    exportPane("D", "claude", kind: "ai", team: "claude", custom: "PR #8152 [WIP] *fix* $5 a_b | x",
               note: " \n\t\n"),
    exportPane("E", "claude", kind: "ai", team: "claude", custom: "Harry 聖誕遊戲多語言", note: "多語言 QA"),
    exportPane("S", "shell", side: true, note: "tail -f log"),
]
// Tab order B, E, A, C, D — not the spec order.
exportMachine.layout = .split(axis: "h", ratio: 0.5,
    a: .split(axis: "v", ratio: 0.5, a: .pane("B"), b: .pane("E")),
    b: .split(axis: "v", ratio: 0.5, a: .pane("A"), b: .split(axis: "h", ratio: 0.5, a: .pane("C"), b: .pane("D"))))
let exportSections = PaneNoteExport.sections(exportMachine)
check("export sections: tab order, then side panes; a tab with no note (or a blank one) is left out",
      exportSections.map(\.title) == ["claude-eng", "Harry 聖誕遊戲多語言", "前端 review", "shell"]
      && exportSections.map(\.side) == [false, false, false, true])
check("export sections: the account label only where it says more than the title",
      exportSections.map(\.label) == [nil, "claude", "claude-ext2", nil])
check("export sections: a multi-line note verbatim, minus blank lines at its ends",
      exportSections[2].note == "先 review PR\n\n  再修 CI（別動 main）")
let exportStamp = Date(timeIntervalSince1970: 1796283000) // 2026-12-03 15:30 +0800
let exportText = PaneNoteExport.render(title: "Agent 遊戲", slug: "Agent 遊戲", sections: exportSections,
                                       updated: PaneNoteExport.stamp(exportStamp))
let exportExpected = """
# Agent 遊戲 · 分頁備註

\(PaneNoteExport.notice)

任務筆記：[[Agent 遊戲]]
更新於 \(PaneNoteExport.stamp(exportStamp))

## claude-eng

等 ai 用量重置審核 all in 計劃書

## Harry 聖誕遊戲多語言 · claude

多語言 QA

## 前端 review · claude-ext2

先 review PR

  再修 CI（別動 main）

## shell · 側欄

tail -f log

"""
check("export render: title, notice, link back, 更新於, then one section per noted pane",
      exportText == exportExpected)
check("export render: special characters in a title show as typed (escaped, no tags or links)",
      PaneNoteExport.escaped("PR #8152 [WIP] *fix* $5 a_b | x") == "PR \\#8152 \\[WIP\\] \\*fix\\* \\$5 a\\_b \\| x"
      && PaneNoteExport.escaped("兩行\n標題") == "兩行 標題")
check("export render: a task name a wikilink cannot carry links back with a relative Markdown link",
      PaneNoteExport.noteLink(slug: "Agent 遊戲") == "[[Agent 遊戲]]"
      && PaneNoteExport.noteLink(slug: "review Talon webapp #8152")
          == "[review Talon webapp \\#8152](../review%20Talon%20webapp%20%238152.md)")
var exportNone = exportMachine
exportNone.panes = exportNone.panes.map { var p = $0; p.note = nil; return p }
check("export render: no note in any pane → no file",
      PaneNoteExport.render(title: "x", slug: "x", sections: PaneNoteExport.sections(exportNone),
                            updated: "") == nil)

let exportURL = PaneNoteExport.fileURL(slug: "Agent 遊戲", tasksDir: exportTasks)
func exportRead() -> String? { try? String(contentsOf: exportURL, encoding: .utf8) }
check("export file: written atomically into the folder, carrying the notice",
      PaneNoteExport.sync(slug: "Agent 遊戲", title: "Agent 遊戲", machine: exportMachine,
                          tasksDir: exportTasks, now: exportStamp) == .written
      && exportRead() == exportExpected && exportRead().map(PaneNoteExport.isExport) == true)
check("export file: the same notes later are not rewritten (更新於 keeps the change time)",
      PaneNoteExport.sync(slug: "Agent 遊戲", title: "Agent 遊戲", machine: exportMachine,
                          tasksDir: exportTasks, now: exportStamp.addingTimeInterval(3600)) == .unchanged
      && exportRead() == exportExpected)
var exportEdited = exportMachine
exportEdited.panes[1].note = "審核完了，開跑"
check("export file: an edited note rewrites it",
      PaneNoteExport.sync(slug: "Agent 遊戲", title: "Agent 遊戲", machine: exportEdited,
                          tasksDir: exportTasks, now: exportStamp) == .written
      && exportRead()?.contains("審核完了，開跑") == true)
check("export file: no note left → the copy is removed; then nothing to do",
      PaneNoteExport.sync(slug: "Agent 遊戲", title: "Agent 遊戲", machine: exportNone,
                          tasksDir: exportTasks) == .removed
      && !FileManager.default.fileExists(atPath: exportURL.path)
      && PaneNoteExport.sync(slug: "Agent 遊戲", title: "Agent 遊戲", machine: exportNone,
                             tasksDir: exportTasks) == .nothing)
let exportForeign = "# 我自己的筆記\n不要動\n"
try? exportForeign.write(to: exportURL, atomically: true, encoding: .utf8)
check("export file: a file without the notice is never overwritten or removed",
      PaneNoteExport.sync(slug: "Agent 遊戲", title: "Agent 遊戲", machine: exportMachine,
                          tasksDir: exportTasks) == .foreign
      && PaneNoteExport.sync(slug: "Agent 遊戲", title: "Agent 遊戲", machine: exportNone,
                             tasksDir: exportTasks) == .foreign
      && !PaneNoteExport.remove(slug: "Agent 遊戲", tasksDir: exportTasks)
      && exportRead() == exportForeign)
try? FileManager.default.removeItem(at: exportURL)
PaneNoteExport.sync(slug: "舊名", title: "舊名", machine: exportMachine, tasksDir: exportTasks)
PaneNoteExport.rename(from: "舊名", to: "新名", title: "新名", machine: exportMachine, tasksDir: exportTasks)
let exportRenamed = try? String(contentsOf: PaneNoteExport.fileURL(slug: "新名", tasksDir: exportTasks),
                                encoding: .utf8)
check("export file: a renamed task's copy moves to the new name, none left under the old",
      exportRenamed?.hasPrefix("# 新名 · 分頁備註\n") == true && exportRenamed?.contains("[[新名]]") == true
      && !FileManager.default.fileExists(
          atPath: PaneNoteExport.fileURL(slug: "舊名", tasksDir: exportTasks).path))
PaneNoteExport.sync(slug: "刪掉的", title: "刪掉的", machine: exportMachine, tasksDir: exportTasks)
try? "別人的".write(to: PaneNoteExport.fileURL(slug: "手寫的", tasksDir: exportTasks),
                  atomically: true, encoding: .utf8)
check("export file: an empty task list removes nothing (an unreadable tasks folder is not 'no tasks')",
      PaneNoteExport.removeOrphans(keeping: [], tasksDir: exportTasks).isEmpty)
check("export file: copies of gone tasks are removed; files JamesDesk did not write stay",
      PaneNoteExport.removeOrphans(keeping: ["新名"], tasksDir: exportTasks) == ["刪掉的"]
      && FileManager.default.fileExists(atPath: PaneNoteExport.fileURL(slug: "新名", tasksDir: exportTasks).path)
      && FileManager.default.fileExists(atPath: PaneNoteExport.fileURL(slug: "手寫的", tasksDir: exportTasks).path))
let exportStates = exportTasks.appendingPathComponent("states", isDirectory: true)
try? FileManager.default.createDirectory(at: exportStates, withIntermediateDirectories: true)
try? "{ not json".write(to: exportStates.appendingPathComponent("壞的.json"), atomically: true, encoding: .utf8)
check("export file: an unreadable machine state is skipped, a missing one is no notes",
      PaneNoteExport.machineState(slug: "壞的", directory: exportStates) == nil
      && PaneNoteExport.machineState(slug: "沒有", directory: exportStates)?.panes.isEmpty == true)
try? "---\nstatus: active\n---\n\n# Agent 遊戲\n".write(
    to: exportTasks.appendingPathComponent("Agent 遊戲.md"), atomically: true, encoding: .utf8)
check("export file: the task scan never takes a copy for a task",
      TaskStore(dir: exportTasks).scan().map(\.id) == ["Agent 遊戲"])
try? FileManager.default.removeItem(at: exportTasks)

// MARK: a task's AI accounts — every one its open AI conversations run

func acctPane(_ id: String, kind: String = "shell", team: String? = nil, label: String? = nil,
              side: Bool = false) -> PaneSpec {
    PaneSpec(id: id, title: kind == "ai" ? (team ?? "ai") : "shell", kind: kind, team: team,
             location: side ? "side" : nil, teamLabel: label)
}
check("task accounts: a tab counts only while an AI conversation is open in it (label or not)",
      TaskAccountRules.account(acctPane("p", kind: "ai", team: "claude-eng"), aiOpen: false,
                               running: "claude-eng") == nil
      && TaskAccountRules.account(acctPane("p", label: "claude-eng"), aiOpen: false, running: nil) == nil)
check("task accounts: the tab's own label wins over an AI pane's team and what its CLI runs",
      TaskAccountRules.account(acctPane("p", kind: "ai", team: "claude", label: "claude-ext2"),
                               aiOpen: true, running: "claude-eng") == "claude-ext2")
check("task accounts: an explicit 不標明 leaves the tab out",
      TaskAccountRules.account(acctPane("p", kind: "ai", team: "claude", label: ""),
                               aiOpen: true, running: "claude") == nil)
check("task accounts: an AI pane's launch team comes before what its CLI runs",
      TaskAccountRules.account(acctPane("p", kind: "ai", team: "claude-eng"), aiOpen: true,
                               running: "claude") == "claude-eng")
check("task accounts: claude started by hand in a shell counts as the account it runs",
      TaskAccountRules.account(acctPane("p"), aiOpen: true, running: "claude-ext2") == "claude-ext2")
check("task accounts: an account that cannot be told is left out, never guessed",
      TaskAccountRules.account(acctPane("p"), aiOpen: true, running: nil) == nil
      && TaskAccountRules.account(acctPane("p"), aiOpen: true, running: "") == nil)

// 「Agent 遊戲」 as it runs: five tabs, a side pane, a plain shell.
var acctMachine = TaskMachineState()
acctMachine.panes = [
    acctPane("S", side: true),
    acctPane("A333", label: "claude"),
    acctPane("06F1", kind: "ai", team: "claude"),
    acctPane("04DE"),
    acctPane("2768", label: "claude-ext2"),
    acctPane("AC0C", label: "claude-eng"),
    acctPane("X"),
]
acctMachine.layout = .split(axis: "v", ratio: 0.5, a: .pane("AC0C"),
    b: .split(axis: "v", ratio: 0.5,
              a: .split(axis: "h", ratio: 0.5,
                        a: .split(axis: "h", ratio: 0.5, a: .pane("2768"), b: .pane("04DE")),
                        b: .pane("06F1")),
              b: .split(axis: "h", ratio: 0.5, a: .pane("A333"), b: .pane("X"))))
let acctOpen: Set<String> = ["AC0C", "2768", "04DE", "06F1", "A333", "S"] // X: a plain shell
let acctRunning = ["AC0C": "claude-eng", "2768": "claude-ext2", "04DE": "claude-eng",
                   "06F1": "claude", "A333": "claude", "S": "claude-product"]
func acctDisplay(_ machine: TaskMachineState, open: Set<String> = acctOpen) -> TaskAccountRules.Display {
    TaskAccountRules.display(machine, aiOpen: { open.contains($0) }, running: { acctRunning[$0] })
}
let acctAuto = acctDisplay(acctMachine)
check("task accounts: in tab order, side panes after, one entry per account with its tabs",
      !acctAuto.pinned && acctAuto.accounts == [
          TaskAccountRules.Account(team: "claude-eng", panes: ["AC0C", "04DE"]),
          TaskAccountRules.Account(team: "claude-ext2", panes: ["2768"]),
          TaskAccountRules.Account(team: "claude", panes: ["06F1", "A333"]),
          TaskAccountRules.Account(team: "claude-product", panes: ["S"]),
      ])
check("task accounts: header chips use the tab chips' short names, ×N for several tabs",
      acctAuto.accounts.map(TaskAccountRules.chip) == ["eng ×2", "ext2", "claude ×2", "product"])
check("task accounts: an ended conversation drops out (its tab no longer counts)",
      acctDisplay(acctMachine, open: acctOpen.subtracting(["04DE", "S"])).accounts.map(TaskAccountRules.chip)
          == ["eng", "ext2", "claude ×2"])
check("task accounts: no AI conversation open → nothing to show",
      acctDisplay(acctMachine, open: []) == .empty)
var acctPinned = acctMachine
acctPinned.pinnedTeams = ["claude-ext2", "claude-dataset", "claude-ext2"]
let acctPinnedShown = acctDisplay(acctPinned)
check("task accounts: pinned, the picked list shows in its order, each with the live tabs that run it",
      acctPinnedShown.pinned && acctPinnedShown.accounts == [
          TaskAccountRules.Account(team: "claude-ext2", panes: ["2768"]),
          TaskAccountRules.Account(team: "claude-dataset", panes: []),
      ])
check("task accounts: a pin stays put while the tabs change",
      acctDisplay(acctPinned, open: []).teams == ["claude-ext2", "claude-dataset"])
acctPinned.pinnedTeams = nil
check("task accounts: 恢復自動 follows the tabs again", acctDisplay(acctPinned) == acctAuto)
let acctSaved = (try? tabsEncoder.encode(acctMachine)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
var acctPinnedSave = acctMachine
acctPinnedSave.pinnedTeams = ["claude-eng"]
let acctPinnedReloaded = (try? tabsEncoder.encode(acctPinnedSave))
    .flatMap { try? JSONDecoder().decode(TaskMachineState.self, from: $0) }
check("task accounts: a pin survives a save and reload; unpinned, no key is written",
      acctPinnedReloaded?.pinnedTeams == ["claude-eng"] && !acctSaved.contains("pinnedTeams"))
let acctLegacy = try? JSONDecoder().decode(TaskMachineState.self, from: Data(tabsLegacyState.utf8))
check("task accounts: an existing task's hand-set primaryTeam is not a pin — it starts automatic",
      acctLegacy?.primaryTeam == "claude-eng" && acctLegacy?.pinnedTeams == nil
      && acctLegacy.map { acctDisplay($0, open: []) } == .empty
      && acctLegacy.map { acctDisplay($0, open: ["D197384B"]).teams } == ["claude-eng"]
      && acctLegacy.flatMap { try? tabsEncoder.encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
          == tabsLegacyState)
check("task accounts: the sidebar's one chip joins the short names with 「·」",
      TaskAccountRules.joined(acctDisplay(acctMachine, open: ["AC0C", "2768", "06F1"])) == "eng·ext2·claude"
      && TaskAccountRules.joined(.empty) == nil)
check("task accounts: a long list is cut at 18 characters with …, never on a dangling 「·」",
      TaskAccountRules.joined(acctAuto) == "eng·ext2·claude·pr…"
      && TaskAccountRules.joined(acctAuto, maxCharacters: 16) == "eng·ext2·claude…")
check("task accounts: the tooltip names every account and the tabs that run it",
      TaskAccountRules.help(acctDisplay(acctMachine, open: ["AC0C", "04DE", "2768"])) { $0 }
          == "開著的 AI 對話用的帳號（跟著分頁）：\n· claude-eng ×2：AC0C、04DE\n· claude-ext2：2768\n右鍵可固定顯示")
check("task accounts: a lane's 「N 帳號」 counts each account once across its tasks",
      TaskAccountRules.distinctCount([acctAuto, acctPinnedShown, .empty]) == 5)
check("task accounts: a note or the tab on show is no change to look at; a label or a rename is",
      TaskAccountRules.inputs({ var m = acctMachine; m.panes[1].note = "x"; m.activeTab = "2768"; return m }())
          == TaskAccountRules.inputs(acctMachine)
      && TaskAccountRules.inputs({ var m = acctMachine; m.panes[3].teamLabel = "claude"; return m }())
          != TaskAccountRules.inputs(acctMachine)
      && TaskAccountRules.inputs({ var m = acctMachine; m.panes[3].customTitle = "新名字"; return m }())
          != TaskAccountRules.inputs(acctMachine))

// MARK: a pane note's time stamps — at commit, on lines new or changed since

let stampAt = Date(timeIntervalSince1970: 1796283000)
let stampNow = TaskStore.statusStamp(stampAt)
check("note stamp: a new note — every non-blank line gets one, blank lines stay blank",
      PaneNoteRules.stamped("跑 yarn dev\n\n等 CI", previous: nil, now: stampAt)
          == "\(stampNow) 跑 yarn dev\n\n\(stampNow) 等 CI")
check("note stamp: only the line added; an unchanged line is never stamped after the fact",
      PaneNoteRules.stamped("舊的一行\n新的一行", previous: "舊的一行", now: stampAt)
          == "舊的一行\n\(stampNow) 新的一行")
check("note stamp: a changed line gets one; an unchanged stamped line keeps its own",
      PaneNoteRules.stamped("2612011649 做到 PR review\n等 CI 綠", previous: "2612011649 做到 PR review\n等 CI",
                            now: stampAt) == "2612011649 做到 PR review\n\(stampNow) 等 CI 綠")
check("note stamp: a stamp typed by hand stays as typed",
      PaneNoteRules.stamped("2612011200 早上跟 Xudong 對過", previous: "", now: stampAt)
          == "2612011200 早上跟 Xudong 對過")
check("note stamp: an edited line still led by its old stamp keeps it, as the status line does",
      PaneNoteRules.stamped("2612011649 做到 PR review，等 CI", previous: "2612011649 做到 PR review",
                            now: stampAt) == "2612011649 做到 PR review，等 CI")
check("note stamp: re-indenting, trailing spaces or moving a line is no change",
      PaneNoteRules.stamped("  第二\n第一  ", previous: "第一\n第二", now: stampAt) == "  第二\n第一  ")
check("note stamp: list, task-box, quote and heading markers stay in front",
      PaneNoteRules.stamped("- 做到 PR\n  1. 第一步\n- [ ] 待辦\n> 引用\n## 下一步", previous: nil, now: stampAt)
          == "- \(stampNow) 做到 PR\n  1. \(stampNow) 第一步\n- [ ] \(stampNow) 待辦\n> \(stampNow) 引用\n## \(stampNow) 下一步")
check("note stamp: rules, code fences and what is inside them are left alone",
      PaneNoteRules.stamped("---\n```\nyarn dev\n```\n完成", previous: nil, now: stampAt)
          == "---\n```\nyarn dev\n```\n\(stampNow) 完成")
check("note stamp: a line repeated is new the second time",
      PaneNoteRules.stamped("OK\nOK", previous: "OK", now: stampAt) == "OK\n\(stampNow) OK")
check("note stamp: an empty bullet or a whitespace line gets none",
      PaneNoteRules.stamped("- \n   \n", previous: nil, now: stampAt) == "- \n   \n")

var noteLedger = PaneNoteCommits(panes: [PaneSpec(id: "P", title: "shell", kind: "shell", note: "舊的一行")])
let noteTyped = PaneNoteRules.stored("舊的一行\n新的一行")
check("note stamp: typing (the per-keystroke write) stores the text as typed — no stamp before a commit",
      noteTyped == "舊的一行\n新的一行")
let noteCommitted = noteLedger.commit("P", note: noteTyped, now: stampAt)
check("note stamp: a commit stamps only what was typed since the note was loaded",
      noteCommitted == "舊的一行\n\(stampNow) 新的一行")
check("note stamp: committing again without an edit writes nothing",
      noteLedger.commit("P", note: noteCommitted, now: stampAt.addingTimeInterval(600)) == nil)
check("note stamp: a loaded note nobody edits is never stamped; a new pane's first lines are",
      { var ledger = PaneNoteCommits(panes: [PaneSpec(id: "Q", title: "shell", kind: "shell", note: "沒動過")])
        return ledger.commit("Q", note: "沒動過", now: stampAt) == nil
            && ledger.commit("R", note: "第一行", now: stampAt) == "\(stampNow) 第一行" }())
check("note stamp: clearing a note commits to nothing",
      noteLedger.commit("P", note: nil, now: stampAt) == nil)
let caretBefore = "第一\n新的一行"
let caretAfter = "第一\n\(stampNow) 新的一行"
let caretShift = (stampNow as NSString).length + 1
check("note stamp: the caret stays before the same character when the stamps go in",
      PaneNoteRules.insertionOffset(5, from: caretBefore, to: caretAfter) == 5 + caretShift
      && PaneNoteRules.insertionOffset(1, from: caretBefore, to: caretAfter) == 1
      && PaneNoteRules.insertionOffset(7, from: caretBefore, to: caretAfter) == (caretAfter as NSString).length)
check("note stamp: any other change leaves the caret to the editor's own rule",
      PaneNoteRules.insertionOffset(0, from: "a\nb", to: "a") == nil
      && PaneNoteRules.insertionOffset(1, from: "abc", to: "ac") == nil)

// MARK: claude-aigw — James's personal gateway budget, a team in config only

let aigwTeams = [
    TeamDef(id: "claude", label: "Claude", kind: "claude", configDir: "~/.claude"),
    TeamDef(id: "claude-ext5", label: "Claude Extended 5", kind: "claude", configDir: "~/.claude-ext5"),
    TeamDef(id: "claude-aigw", label: "Claude aigw（自費額度・緊急用）", kind: "claude",
            args: "--dangerously-skip-permissions", configDir: "~/.claude"),
]
check("aigw: its chip reads 「aigw」",
      AccountRules.shortAlias("claude-aigw") == "aigw"
      && TaskAccountRules.chip(TaskAccountRules.Account(team: "claude-aigw", panes: ["x"])) == "aigw")
check("aigw: a claude started by hand on ~/.claude still maps to claude, listed before it",
      AccountRules.team(configDir: nil, teams: aigwTeams) == "claude"
      && AccountRules.team(configDir: "~/.claude", teams: aigwTeams) == "claude")
check("aigw: a pane launched as claude-aigw counts as claude-aigw (its team), whatever its CLI reports",
      TaskAccountRules.account(PaneSpec(title: "claude-aigw", kind: "ai", team: "claude-aigw"),
                               aiOpen: true, running: "claude") == "claude-aigw")

// MARK: the window a tab is on show in — told by its role, not its autosave name

let swiftUIName = "SwiftUI.WindowGroup<SwiftUI.ModifiedContent<TaskDeck.ContentView>>-1-AppWindow-1"
check("window role: the main window shows the selection though SwiftUI renamed it",
      WindowRoleRules.task(role: WindowRoleRules.main, autosaveName: swiftUIName, selection: "Agent 遊戲")
          == "Agent 遊戲")
check("window role: by its autosave name alone that window shows no task (the 12-03 新輸出 bug)",
      WindowRoleRules.task(role: nil, autosaveName: swiftUIName, selection: "Agent 遊戲") == nil)
check("window role: a popout shows its own task, whatever SwiftUI named it",
      WindowRoleRules.task(role: WindowRoleRules.task("Agent 遊戲"), autosaveName: "task-AppWindow-1",
                           selection: "Meshy Land") == "Agent 遊戲")
check("window role: settings, a sheet, no selection or an empty popout role show no task",
      WindowRoleRules.task(role: nil, autosaveName: "com_apple_SwiftUI_Settings_window", selection: "x") == nil
      && WindowRoleRules.task(role: WindowRoleRules.main, autosaveName: "", selection: nil) == nil
      && WindowRoleRules.task(role: WindowRoleRules.taskPrefix, autosaveName: "", selection: "x") == nil)
check("window role: an autosave name that did stick still counts (fallback)",
      WindowRoleRules.task(role: nil, autosaveName: WindowRoleRules.main, selection: "x") == "x")

// James's tab 「換角 & 排行榜 skill 架構」 (AC0C7F13) shows session 9d63da9a, which
// stopped 2026-12-01 20:37:04; the sidebar ack (20:19:34) predates the stop.
let stuckStop = Date(timeIntervalSince1970: 1796128624.168428)
let stuckAck = Date(timeIntervalSince1970: 1796127574.665835)
let stuckNow = Date(timeIntervalSince1970: 1796282500)
let stuckOrder = ["AC0C7F13", "2768A5E5", "04DEB85A", "06F1E35F", "A333F69E"]
let stuckTabs = [
    TabSeenRules.Tab(pane: "AC0C7F13", sid: "9d63da9a", state: "waiting", ts: stuckStop),
    TabSeenRules.Tab(pane: "06F1E35F", sid: "cc6d83d1", state: "running", ts: stuckNow.addingTimeInterval(-60)),
]
func stuckRefresh(role: String?, seen: [String: Date], active: String,
                  tabs: [TabSeenRules.Tab] = stuckTabs) -> (seen: [String: Date], live: [String: LiveState]) {
    let onScreen = WindowRoleRules.task(role: role, autosaveName: swiftUIName, selection: "Agent 遊戲")
    let shown = TabSeenRules.shownTab(onScreen: onScreen == "Agent 遊戲", tabMode: true,
                                      order: stuckOrder, active: active)
    return TabSeenRules.refresh(tabs: tabs, shown: shown, acked: ["9d63da9a": stuckAck],
                                seen: seen, now: stuckNow)
}
let stuckBefore = stuckRefresh(role: nil, seen: [:], active: "AC0C7F13")
check("tab seen: read by autosave name, the tab on show kept 新輸出 and wrote no mark (the bug)",
      stuckBefore.live["AC0C7F13"] == .newOutput && stuckBefore.seen.isEmpty)
let stuckClicked = stuckRefresh(role: WindowRoleRules.main, seen: [:], active: "AC0C7F13")
check("tab seen: told by its role, the tab on show clears and marks that stop",
      stuckClicked.live["AC0C7F13"] == nil && stuckClicked.seen["9d63da9a"] == stuckStop)
let stuckLeft = stuckRefresh(role: WindowRoleRules.main, seen: stuckClicked.seen, active: "06F1E35F")
check("tab seen: …and stays clear once another tab is on show (an idle re-notify keeps the stamp)",
      stuckLeft.live["AC0C7F13"] == nil && stuckLeft.seen == stuckClicked.seen)
let stuckNewTurn = stuckRefresh(role: WindowRoleRules.main, seen: stuckClicked.seen, active: "06F1E35F",
    tabs: [TabSeenRules.Tab(pane: "AC0C7F13", sid: "9d63da9a", state: "waiting",
                            ts: stuckNow.addingTimeInterval(-5))])
check("tab seen: …until that session stops again with something new",
      stuckNewTurn.live["AC0C7F13"] == .newOutput)

print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
