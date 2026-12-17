import Cocoa
import Darwin

// 往已经退出的子进程（codex app-server）写东西时，系统默认发 SIGPIPE 把整个 App 杀掉：忽略它，写失败只返回错误
signal(SIGPIPE, SIG_IGN)

// 测试用：只问一次 GPT 额度，打印 JSON 就退出（tests/codex_quota_probe.sh）
func probeResult(_ rl: [String: Any]?, _ err: String?, _ ms: Int) -> [String: Any] {
    CodexQuotaSource.payload(source: rl != nil ? "live" : "none", rateLimits: rl, error: rl != nil ? nil : err, ms: ms)
}
if CommandLine.arguments.contains("--codex-quota-probe") {
    let sem = DispatchSemaphore(value: 0); var out: [String: Any] = [:]
    if let bin = CodexQuotaSource.findBinary() {
        // CROSSPET_CODEX_TIMEOUT：测试时把 15 秒超时缩短
        let timeout = Double(ProcessInfo.processInfo.environment["CROSSPET_CODEX_TIMEOUT"] ?? "") ?? 15
        CodexQuotaSource.queryLive(binary: bin, timeout: timeout) { rl, err, ms in
            out = probeResult(rl, err, ms); sem.signal()
        }
        sem.wait()
    } else { out = probeResult(nil, "没找到 codex 程序", 0) }
    let d = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    print(String(decoding: d, as: UTF8.self)); exit(0)
}

// 测试用：定时到点时要不要问 GPT 额度，打印 yes / no 就退出（tests/codex_quota_probe.sh）。参数：离上次问过几秒、离上次干活几秒（-1 = 没有）
if let i = CommandLine.arguments.firstIndex(of: "--codex-tick-probe") {
    let n = CommandLine.arguments.dropFirst(i + 1).compactMap { Double($0) }
    guard n.count == 2 else { print("参数不对"); exit(1) }
    print(App.codexTickDue(since: n[0], busyAgo: n[1] < 0 ? nil : n[1]) ? "yes" : "no"); exit(0)
}

// 测试用：把一份 Antigravity 额度回复排版，打印结果 JSON 就退出（tests/antigravity_quota_probe.sh）
if let i = CommandLine.arguments.firstIndex(of: "--agy-quota-probe") {
    guard i + 1 < CommandLine.arguments.count, let data = FileManager.default.contents(atPath: CommandLine.arguments[i + 1]),
          let obj = try? JSONSerialization.jsonObject(with: data) else { print("null"); exit(1) }
    let q = App.antigravityParse(obj) ?? [:]
    print(String(decoding: try! JSONSerialization.data(withJSONObject: q), as: UTF8.self)); exit(0)
}

switch SingleInstanceLock.acquire() {
case .acquired:
    break
case .alreadyRunning:
    // 通知正在运行的实例弹出额度面板，避免双击 App 后「没反应」
    DistributedNotificationCenter.default().postNotificationName(
        App.reopenNotification, object: nil, userInfo: nil, deliverImmediately: true)
    exit(0)
case .failed(let code):
    let msg = "CrossPet single-instance lock failed (errno=\(code))\n"
    fputs(msg, stderr)
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "\(f.string(from: Date())) [\(ProcessInfo.processInfo.processIdentifier)] 单实例锁打开失败（errno=\(code)），中止启动\n"
    let url = App.logURL
    if let h = try? FileHandle(forWritingTo: url) {
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(line.utf8))
        try? h.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
    exit(1)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
App.installMainMenuIfNeeded()
app.run()
