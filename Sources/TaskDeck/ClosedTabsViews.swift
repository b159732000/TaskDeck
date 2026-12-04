import AppKit
import SwiftUI
import TaskDeckCore

// 重新打開關掉的分頁 (ClosedTabs): the 已關閉 button — at the tab strip's end in
// tab mode, in the task header otherwise — its list, and the chip a reopened
// tab shows in its header. ⇧⌘T (the 終端 menu) reopens the list's top row.

/// 「↺ N」: how many closed tabs this task can reopen; a click lists them.
/// Absent while there are none.
struct ClosedTabsButton: View {
    @EnvironmentObject var session: TaskSession
    var scale: CGFloat = 1
    /// 20 in the tab strip (its switch's height), 18 in the task header.
    var height: CGFloat = 20
    @State private var showing = false
    @State private var hovering = false
    /// Worked out when the list opens (it looks at transcripts on disk).
    @State private var rows: [TaskSession.ClosedTabRow] = []

    var body: some View {
        let count = session.closedTabs.count
        if count > 0 {
            let toggle = {
                if !showing { rows = session.closedTabRows() }
                showing.toggle()
            }
            Button(action: toggle) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 9.5 * scale, weight: .semibold))
                    Text("已關閉 \(count)")
                        .font(Theme.Fonts.ui(10 * scale, .semibold))
                }
                .foregroundStyle(showing ? Theme.accent : Theme.text2)
                .padding(.horizontal, 7)
                .frame(height: height * scale)
                .background(background, in: RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(showing ? Theme.accent.opacity(0.45) : Theme.border,
                                lineWidth: hovering || showing ? 1 : 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5))
                .fixedSize()
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(help(count))
            .accessibilityLabel("已關閉的分頁")
            .devPressTarget("已關閉的分頁", task: session.slug, action: toggle)
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                ClosedTabsPopover(rows: rows, task: session.slug) { row in
                    showing = false
                    // After the popover lets go: the new tab takes the keyboard.
                    DispatchQueue.main.async { session.reopen(row.item) }
                }
            }
        }
    }

    private var background: Color {
        if showing { return Theme.accent.opacity(0.12) }
        return hovering ? Theme.paneHeaderBG : .clear
    }

    private func help(_ count: Int) -> String {
        var text = "關掉的分頁（\(count)）：點一下看清單，選一個重新打開——名稱、帳號、目錄、備註都帶回來，AI 分頁找得到原本的對話就接回去。"
        if let last = session.closedTabs.first?.title { text += "\n⇧⌘T：重新打開最近關的「\(last)」" }
        return text
    }
}

/// The list: newest first, one row per closed tab — name, account, when, the
/// note's first line, and what a click does (resume / a new conversation and
/// why / the tab that holds it already).
struct ClosedTabsPopover: View {
    let rows: [TaskSession.ClosedTabRow]
    /// The task, for the dev driver (`DevPresses`).
    var task: String? = nil
    let onPick: (TaskSession.ClosedTabRow) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("已關閉的分頁")
                    .font(Theme.Fonts.display(13, .semibold))
                    .foregroundStyle(Theme.text)
                Spacer()
                Text("⇧⌘T 重開最上面那個")
                    .font(Theme.Fonts.ui(10.5))
                    .foregroundStyle(Theme.text3)
            }
            Text("這台 Mac 上這個任務關掉的分頁，新的在上。點一下就重新打開：名稱、帳號、目錄、備註都帶回來；AI 分頁找得到原本的對話就接回去，找不到會說為什麼。")
                .font(Theme.Fonts.ui(11))
                .foregroundStyle(Theme.text3)
                .fixedSize(horizontal: false, vertical: true)
            if rows.isEmpty {
                Text("沒有可以重新打開的分頁。")
                    .font(Theme.Fonts.ui(11))
                    .foregroundStyle(Theme.text3)
            } else if rows.count <= 5 {
                list
            } else {
                ScrollView { list }
                    .frame(height: 380)
            }
        }
        .padding(14)
        .frame(width: 440)
    }

    private var list: some View {
        VStack(spacing: 2) {
            ForEach(rows) { row in
                ClosedTabRowView(row: row, task: task) { onPick(row) }
            }
        }
    }
}

private struct ClosedTabRowView: View {
    let row: TaskSession.ClosedTabRow
    let task: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.item.title)
                        .font(Theme.Fonts.ui(12, .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    if let account = row.item.account, account != row.item.title,
                       AccountRules.shortAlias(account) != row.item.title {
                        PaneLabelChip(text: AccountRules.shortAlias(account), team: account)
                    }
                    if row.item.side {
                        Text("側欄")
                            .font(Theme.Fonts.ui(9.5, .medium))
                            .foregroundStyle(Theme.text3)
                    }
                    Spacer(minLength: 8)
                    Text(ClosedTabTime.label(row.item.closedAt))
                        .font(Theme.Fonts.mono(10))
                        .foregroundStyle(Theme.text3)
                        .fixedSize()
                }
                if let line = row.item.noteLine {
                    Text(line)
                        .font(Theme.Fonts.ui(11))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                HStack(spacing: 4) {
                    Image(systemName: status.icon)
                        .font(.system(size: 9, weight: .semibold))
                    Text(status.text)
                        .font(Theme.Fonts.ui(10.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(status.tint)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering ? Color.white.opacity(0.06) : .clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(helpText)
        .accessibilityLabel("重新打開「\(row.item.title)」")
        .devPressTarget("重新打開「\(row.item.title)」", task: task, action: action)
    }

    private var status: (icon: String, text: String, tint: Color) {
        if let open = row.open {
            return ("arrow.right.circle", "已開著：「\(open.title)」（\(open.task)）— 點一下跳過去", Theme.Lane.ai)
        }
        switch row.outcome {
        case .resume:
            return ("arrow.uturn.backward.circle", ClosedTabs.preview(row.outcome), Theme.accent)
        case .fresh, .shell:
            return ("exclamationmark.triangle", ClosedTabs.preview(row.outcome), Theme.warn)
        case .plain:
            return ("terminal", ClosedTabs.preview(row.outcome), Theme.text3)
        }
    }

    private var helpText: String {
        var lines: [String] = []
        if let note = row.item.note.flatMap({ PaneNoteRules.preview($0, maxLines: 6, maxCharacters: 400) }) {
            lines.append("備註：\n\(note)")
        }
        if let conversation = row.item.conversation {
            lines.append("對話：\([conversation.team, conversation.sid].compactMap { $0 }.joined(separator: " "))")
        }
        if row.open == nil, case let .fresh(_, reason) = row.outcome { lines.append(reason.detail) }
        if row.open == nil, case let .shell(reason) = row.outcome { lines.append(reason.detail) }
        if row.item.entry == nil { lines.append("（從筆記的「已關閉」紀錄還原：這個分頁關的時候還沒有本機封存）") }
        return lines.joined(separator: "\n")
    }
}

/// When a closed tab closed, for its row: 今天 / 昨天 HH:mm, else M/d HH:mm.
enum ClosedTabTime {
    static func label(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let calendar = Calendar.current
        let time = formatter("HH:mm").string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return "今天 \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "昨天 \(time)" }
        return formatter("M/d HH:mm").string(from: date)
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }
}

/// A reopened tab's header chip: 已接回原對話 (goes by itself) or 沒接回 and
/// why (stays until clicked); the tooltip tells the whole story.
struct ReopenNoticeChip: View {
    let notice: ClosedTabs.Notice
    var scale: CGFloat = 1
    let onDismiss: () -> Void

    var body: some View {
        let tint = notice.resumed ? Theme.accent : Theme.warn
        Button(action: onDismiss) {
            HStack(spacing: 4) {
                Image(systemName: notice.resumed ? "arrow.uturn.backward.circle.fill"
                                                 : "exclamationmark.triangle.fill")
                    .font(.system(size: 8.5 * scale))
                Text(notice.short)
                    .font(.system(size: 9.5 * scale, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !notice.resumed {
                    Image(systemName: "xmark")
                        .font(.system(size: 6.5 * scale, weight: .bold))
                        .opacity(0.7)
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.14), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(notice.detail + (notice.resumed ? "" : "\n點一下收起。"))
        .accessibilityLabel(notice.short)
    }
}
