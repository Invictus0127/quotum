// CrossPet：纯原生 macOS 菜单栏 AI 额度监控工具。
// 顶部菜单栏显示 Gemini / Claude / GPT 周剩余百分比，左键展开进度条详情卡片，右键提供快捷控制与偏好设置。
import Foundation

let defaults: UserDefaults = {
    if let suite = ProcessInfo.processInfo.environment["CROSSPET_TEST_DEFAULTS_SUITE"]?
        .trimmingCharacters(in: .whitespacesAndNewlines),
       !suite.isEmpty,
       let isolated = UserDefaults(suiteName: suite) {
        return isolated
    }
    return UserDefaults.standard
}()
