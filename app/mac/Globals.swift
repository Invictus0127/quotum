// Quotum：纯原生 macOS 菜单栏 AI 额度监控工具。
// 顶部菜单栏显示 Gemini / Claude / GPT 周剩余百分比，左键展开进度条详情卡片，右键提供快捷控制与偏好设置。
import Foundation

let testDefaultsSuitePrefix = "io.github.quotum.test."
let legacyPreferencesDomain = "io.github.crosspet"
let legacyMigrationMarkerKey = "quotumMigratedFromCrossPet.v1"

private let legacyMigratablePreferenceKeys: [String] = [
    "geminiQuota",
    "claudeQuota",
    "agyQuota",
    "gptQuota",
    "gptQuotaSourceMode",
    "sub2QuotaHost",
    "sub2QuotaPort",
    "sub2QuotaUser"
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

/// 一次性白名单迁移旧版配置字典（仅迁移菜单栏开关与 GPT 数据源配置，绝不迁移旧桌宠冗余键或历史缓存；不覆盖目标已有配置）。
@discardableResult
func migrateLegacyPreferencesIfNeeded(into target: UserDefaults, from legacy: [String: Any]?) -> Bool {
    guard !target.bool(forKey: legacyMigrationMarkerKey) else { return false }
    var migratedAny = false
    if let legacy {
        for key in legacyMigratablePreferenceKeys {
            guard target.object(forKey: key) == nil, let value = legacy[key] else { continue }
            target.set(value, forKey: key)
            migratedAny = true
        }
    }
    target.set(true, forKey: legacyMigrationMarkerKey)
    return migratedAny
}

/// 生产启动时仅在标准偏好域（非测试隔离套件）执行一次从旧 `io.github.crosspet` 域到 `io.github.quotum` 的平滑迁移。
@discardableResult
func migrateLegacyPreferencesFromStandardIfNeeded(env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
    if let suite = env["QUOTUM_TEST_DEFAULTS_SUITE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !suite.isEmpty {
        return false
    }
    guard defaults === UserDefaults.standard else { return false }
    guard !defaults.bool(forKey: legacyMigrationMarkerKey) else { return false }
    let legacy = UserDefaults.standard.persistentDomain(forName: legacyPreferencesDomain)
    return migrateLegacyPreferencesIfNeeded(into: defaults, from: legacy)
}

let defaults: UserDefaults = resolveAppDefaults()
