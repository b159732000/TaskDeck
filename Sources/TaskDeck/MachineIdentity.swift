import CryptoKit
import Foundation
import SystemConfiguration
import TaskDeckCore

/// Which Mac this is, for the task notes' 分頁紀錄 (`PaneLog`): every Mac keeps
/// its own blocks there, found again by `id`, headed by `name`.
enum MachineIdentity {
    /// `id`: eight hex digits of a SHA-256 of the host UUID — the same on this
    /// Mac whatever it is called or reinstalled, and not the hardware id
    /// itself, which has no business in a synced note. `name`: the computer
    /// name (System Settings → General → Sharing), e.g. "James MBP14".
    static func current() -> PaneLog.Machine {
        PaneLog.Machine(id: hostKey() ?? storedKey(), name: computerName())
    }

    private static func hostKey() -> String? {
        var uuid = [UInt8](repeating: 0, count: 16)
        var wait = timespec(tv_sec: 0, tv_nsec: 0)
        let status = uuid.withUnsafeMutableBufferPointer { gethostuuid($0.baseAddress, &wait) }
        guard status == 0, uuid.contains(where: { $0 != 0 }) else { return nil }
        return SHA256.hash(data: Data(uuid)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// No host UUID (never seen): a random one, kept in the GUI's defaults.
    private static func storedKey() -> String {
        let key = "paneLogMachineID"
        if let stored = UserDefaults.standard.string(forKey: key), !stored.isEmpty { return stored }
        let made = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        UserDefaults.standard.set(made, forKey: key)
        return made
    }

    private static func computerName() -> String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?,
           !name.trimmingCharacters(in: .whitespaces).isEmpty {
            return name
        }
        return "這台 Mac"
    }
}
