import Foundation

/// 所有跨 App / 扩展 / 工程 / 权限共享的身份标识集中在这里。
/// 修改时同步更新 Info.plist、entitlements 与 tools/check_app_identity.py。
enum AppIdentity {
    static let displayName = "Wayknot"
    static let appBundleID = "com.qdsfdhvh.wayknot"
    static let tunnelBundleID = "com.qdsfdhvh.wayknot.packettunnel"
    static let appGroupID = "group.com.qdsfdhvh.wayknot"
    static let urlScheme = "wayknot"
    static let wireGuardUTType = "com.qdsfdhvh.wayknot.wireguard-config"
    static let logSubsystem = "com.qdsfdhvh.wayknot"
    static let appCoreQueue = "com.qdsfdhvh.wayknot.appcore"
    static let coreQueue = "com.qdsfdhvh.wayknot.core"
    static let ssidDirectQueue = "com.qdsfdhvh.wayknot.ssid-direct"
    static let backupFileNamePrefix = "Wayknot_backup"
    static let legacyBackupFileNamePrefix = "FlClash_backup"
    static let legacyVPNDisplayNames = ["Concord", "Lumen"] // 旧配置名迁移用
}
