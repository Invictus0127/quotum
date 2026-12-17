// CrossPet：纯原生 macOS 菜单栏 AI 额度监控工具。
// 顶部菜单栏显示 Gemini / Claude / GPT 周剩余百分比，左键展开进度条详情卡片，右键提供快捷控制与偏好设置。
import Foundation

let testDefaultsSuitePrefix = "io.github.crosspet.test."

func resolveAppDefaults(env: [String: String] = ProcessInfo.processInfo.environment) -> UserDefaults {
    if let suite = env["CROSSPET_TEST_DEFAULTS_SUITE"]?
        .trimmingCharacters(in: .whitespacesAndNewlines),
       suite.hasPrefix(testDefaultsSuitePrefix),
       suite.count > testDefaultsSuitePrefix.count,
       let isolated = UserDefaults(suiteName: suite) {
        return isolated
    }
    return UserDefaults.standard
}

let defaults: UserDefaults = resolveAppDefaults()
