import Foundation

/// A pane's own name and its AI-account label, both set by hand (James,
/// 2026-12-01: 「能不能手動替每個分頁標明正在用的 ai team 以及自訂該分頁的任務名」).
///
/// Display only, on the tab and the pane header. The daemon's pane title
/// (`PaneSpec.title`, sent at spawn), `team` / `startCommand` / resume, the
/// task's `primaryTeam`, the note's AI Session 紀錄 and the account menus never
/// read either field. Both are optional and absent until set, so an untouched
/// pane's machine state is byte for byte what it was.
public enum PaneLabelRules {
    /// The name a pane shows: the user's own, else `title`.
    public static func displayTitle(_ spec: PaneSpec) -> String {
        if let custom = spec.customTitle,
           !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return custom
        }
        return spec.title
    }

    /// What a rename stores: the typed name on one line, trimmed. Empty — or
    /// the default name itself — is nil, which goes back to `title`.
    public static func customTitle(typed: String, defaultTitle: String) -> String? {
        let line = typed.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return line.isEmpty || line == defaultTitle ? nil : line
    }

    /// The label of a pane nobody labelled: the team an AI pane was launched
    /// with; nothing for a shell or command pane.
    public static func defaultLabel(_ spec: PaneSpec) -> String? {
        guard spec.kind == "ai", let team = spec.team, !team.isEmpty else { return nil }
        return team
    }

    /// The team the pane is marked with; nil = no label. `teamLabel` nil is
    /// the default, "" explicitly none, anything else that team.
    public static func label(_ spec: PaneSpec) -> String? {
        guard let picked = spec.teamLabel else { return defaultLabel(spec) }
        return picked.isEmpty ? nil : picked
    }

    /// What picking `team` in the AI 帳號 menu stores ("" = 不標明). A pick
    /// that matches the default stores nil, so choosing what the pane already
    /// shows by default writes nothing.
    public static func storedLabel(picking team: String, for spec: PaneSpec) -> String? {
        (team.isEmpty ? nil : team) == defaultLabel(spec) ? nil : team
    }

    /// The chip beside the name: the label's short alias (claude-eng → eng),
    /// or nil when there is no label or the chip would only repeat the name on
    /// show — an AI pane nobody renamed is called after its team already.
    public static func chip(_ spec: PaneSpec) -> String? {
        guard let label = label(spec) else { return nil }
        let alias = AccountRules.shortAlias(label)
        let shown = displayTitle(spec)
        return shown == label || shown == alias ? nil : alias
    }

    /// The chip in the pane header, which already carries an AI pane's
    /// account badge (`team`, what a restart launches): also hidden when the
    /// label is that same team.
    public static func headerChip(_ spec: PaneSpec) -> String? {
        if spec.kind == "ai", let team = spec.team, label(spec) == team { return nil }
        return chip(spec)
    }
}
