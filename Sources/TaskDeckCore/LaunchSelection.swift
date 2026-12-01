import Foundation

/// Which task the main window shows when the GUI starts. It used to be the
/// first active task every time, so each relaunch (a deploy, an exception
/// recovery) dropped James onto the newest task, off the one he was in
/// (2026-12-01). The selection is remembered instead (UserDefaults
/// `selectedTask`, plus `selectedTaskKey` = the task's permanent id).
public enum LaunchSelectionRules {
    /// The task selected when the GUI last ran, if it still exists: by its
    /// permanent id first (it survives a rename made in Obsidian meanwhile),
    /// else by slug. Otherwise the first active task in sidebar order, as
    /// before. `tasks` is the sidebar order.
    public static func selection(storedSlug: String?, storedKey: String?,
                                 tasks: [(slug: String, key: String?, active: Bool)]) -> String? {
        if let key = storedKey, !key.isEmpty,
           let task = tasks.first(where: { $0.key == key }) {
            return task.slug
        }
        if let slug = storedSlug, !slug.isEmpty, tasks.contains(where: { $0.slug == slug }) {
            return slug
        }
        return tasks.first(where: { $0.active })?.slug
    }
}
