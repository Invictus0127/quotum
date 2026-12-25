// Quotum：纯原生 macOS 菜单栏 AI 额度监控工具。
// 顶部菜单栏显示 Gemini / Claude / GPT 周剩余百分比，左键展开进度条详情卡片，右键提供快捷控制与偏好设置。
import Foundation

let testDefaultsSuitePrefix = "io.github.quotum.test."
let legacyPreferencesDomain = "io.github.crosspet"
let legacyMigrationMarkerKey = "quotumMigratedFromCrossPet.v1"
let retiredSub2CleanupMarkerKey = "quotumCleanedRetiredSub2Keys.v1"

private let legacyMigratablePreferenceKeys: [String] = [
    "geminiQuota",
    "claudeQuota",
    "agyQuota",
    "gptQuota"
]

private let retiredSub2ExactKeys: [String] = [
    "gptQuotaSourceMode",
    "sub2QuotaHost",
    "sub2QuotaPort",
    "sub2QuotaUser",
    "sub2QuotaCheckedAt"
]

private let retiredSub2KeyPrefixes: [String] = [
    "sub2AccountId.",
    "sub2FiveHourVerified.",
    "sub2WeeklyVerified.",
    "sub2WeeklyQuota."
]

func resolveAppDefaults(env: [String: String] = ProcessInfo.processInfo.environment) -> UserDefaults {
    if let suite = env["QUOTUM_TEST_DEFAULTS_SUITE"]?
        .trimmingCharacters(in: .whitespacesAndNewlines),
       suite.hasPrefix(testDefaultsSuitePrefix),
       suite.count > testDefaultsSuitePrefix.count,
       let isolated = UserDefaults(suiteName: suite) {
        return isolated
    }
    return UserDefaults.standard
}

/// 清理已废弃的远端 Sub2API 偏好键与缓存键（GPT 现仅读取本机 Codex）。
func purgeRetiredSub2Preferences(in target: UserDefaults, domainName: String? = nil) {
    for key in retiredSub2ExactKeys {
        target.removeObject(forKey: key)
    }
    let keysToInspect: [String]
    if let domainName, let dict = target.persistentDomain(forName: domainName) {
        keysToInspect = Array(dict.keys)
    } else {
        keysToInspect = Array(target.dictionaryRepresentation().keys)
    }
    for key in keysToInspect where retiredSub2KeyPrefixes.contains(where: { key.hasPrefix($0) }) {
        target.removeObject(forKey: key)
    }
    target.set(true, forKey: retiredSub2CleanupMarkerKey)
}

/// 一次性白名单迁移旧版布尔开关字典（严格校验布尔类型，绝不迁移非法类型、旧桌宠键、历史缓存或废弃 Sub2API 配置；不覆盖目标已有配置）。
@discardableResult
func migrateLegacyPreferencesIfNeeded(into target: UserDefaults, from legacy: [String: Any]?) -> Bool {
    guard !target.bool(forKey: legacyMigrationMarkerKey) else { return false }
    var migratedAny = false
    if let legacy {
        for key in legacyMigratablePreferenceKeys {
            guard target.object(forKey: key) == nil, let raw = legacy[key] else { continue }
            let boolVal: Bool?
            if let b = raw as? Bool {
                boolVal = b
            } else if let n = raw as? NSNumber, (n.intValue == 0 || n.intValue == 1) {
                boolVal = n.boolValue
            } else {
                boolVal = nil
            }
            guard let validBool = boolVal else { continue }
            target.set(validBool, forKey: key)
            migratedAny = true
        }
    }
    target.set(true, forKey: legacyMigrationMarkerKey)
    return migratedAny
}

/// 生产启动时仅在标准偏好域（非测试隔离套件）执行一次旧开关迁移、废弃 Sub2API 键清理及首次安装默认值注册。
@discardableResult
func migrateLegacyPreferencesFromStandardIfNeeded(env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
    if let suite = env["QUOTUM_TEST_DEFAULTS_SUITE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !suite.isEmpty {
        return false
    }
    guard defaults === UserDefaults.standard else { return false }
    let migrated = migrateLegacyPreferencesIfNeeded(
        into: defaults,
        from: UserDefaults.standard.persistentDomain(forName: legacyPreferencesDomain)
    )
    if !defaults.bool(forKey: retiredSub2CleanupMarkerKey) {
        purgeRetiredSub2Preferences(in: defaults, domainName: Bundle.main.bundleIdentifier)
    }
    // S3 修复：在旧键迁移完成后注册首次安装默认开关（全新安装开箱即显示三家额度，且不干扰旧 agyQuota 回退或用户显式关闭项）
    defaults.register(defaults: [
        "agyQuota": true,
        "gptQuota": true
    ])
    return migrated
}

let defaults: UserDefaults = resolveAppDefaults()
