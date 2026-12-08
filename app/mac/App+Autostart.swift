import Carbon
import Cocoa
import Darwin
import ServiceManagement
import WebKit

@_silgen_name("flock")
private func bsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// 用户级单实例文件锁：在写入 PID、创建菜单栏和启动额度轮询前获取独占非阻塞 `flock`，
/// 防止短时间重复拉起多个 CrossPet 进程互相覆盖状态、争抢 CLI 和污染日志。
enum SingleInstanceLock {
    enum AcquireResult: Equatable {
        case acquired
        case alreadyRunning
        case failed(errnoCode: Int32)
    }

    private static var lockedFD: Int32 = -1

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CrossPet/instance.lock")
    }

    /// 供测试或辅助进程尝试检测文件锁状态
    static func tryLockFD(_ fd: Int32) -> Bool {
        bsdFlock(fd, LOCK_EX | LOCK_NB) == 0
    }

    static func unlockFD(_ fd: Int32) {
        _ = bsdFlock(fd, LOCK_UN)
    }

    @discardableResult
    static func acquire(at lockURL: URL = defaultURL) -> AcquireResult {
        if lockedFD >= 0 { return .acquired }
        let dir = lockURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return .failed(errnoCode: errno != 0 ? errno : EIO)
        }
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            return .failed(errnoCode: errno)
        }
        if !tryLockFD(fd) {
            let err = errno
            Darwin.close(fd)
            return (err == EWOULDBLOCK || err == EAGAIN) ? .alreadyRunning : .failed(errnoCode: err)
        }
        _ = Darwin.ftruncate(fd, 0)
        let pidText = "\(ProcessInfo.processInfo.processIdentifier)\n"
        _ = pidText.withCString { Darwin.write(fd, $0, strlen($0)) }
        lockedFD = fd
        return .acquired
    }

    /// 供单元测试显式释放锁
    static func release() {
        guard lockedFD >= 0 else { return }
        unlockFD(lockedFD)
        Darwin.close(lockedFD)
        lockedFD = -1
    }
}

extension App {
    // MARK: 跟着 AI 出现
    // 接入的 AI 开始工作时，钩子脚本 / DSH 插件发现桌宠没在跑就把它打开（看 /tmp/crosspet/pet.pid）。
    // 从菜单手动退出 = 这会儿不想看到它：记下 user-quit（看文件修改时间），在那之前就开着的 AI 不再把它拉起来；
    // AI 程序关掉重开、重启电脑后就作废，自己打开桌宠也会清掉。
    // 设置里关掉「AI 开始工作时自动出现」= 写 ai-autostart-off。两个记号都放在 Application Support，重启电脑也不丢。
    var userQuitFlag: URL { root.appendingPathComponent("user-quit") }
    var aiAutostartOffFlag: URL { root.appendingPathComponent("ai-autostart-off") }
    var aiAutostart: Bool { !FileManager.default.fileExists(atPath: aiAutostartOffFlag.path) }
    func setAIAutostart(_ on: Bool) {
        if on { try? FileManager.default.removeItem(at: aiAutostartOffFlag) }
        else { try? Data().write(to: aiAutostartOffFlag) }
    }
    static let pidRefreshInterval: TimeInterval = 6 * 3600

    /// 维护 `/tmp/crosspet/pet.pid`：macOS 会定期清理 `/tmp` 里几天没动过的文件，
    /// 如果启动写一次后长期不退出，`pet.pid` 会被系统删掉导致 AI 钩子误判 CrossPet 没在跑。
    /// 运行期发现缺失、PID 不匹配或距上次刷新满 6 小时时自动重写并刷新 mtime。
    @discardableResult
    static func ensurePidFile(at pidURL: URL, pid: Int32, lastTouchedAt: Date,
                              force: Bool = false, now: Date = Date(),
                              refreshInterval: TimeInterval = pidRefreshInterval) -> Bool {
        let expected = String(pid)
        if !force, now.timeIntervalSince(lastTouchedAt) < refreshInterval,
           let content = try? String(contentsOf: pidURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           content == expected {
            return false
        }
        try? FileManager.default.createDirectory(at: pidURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try expected.write(to: pidURL, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    func ensurePidFile(force: Bool = false, now: Date = Date()) {
        let pidURL = stateDir.appendingPathComponent("pet.pid")
        let pid = ProcessInfo.processInfo.processIdentifier
        if Self.ensurePidFile(at: pidURL, pid: pid, lastTouchedAt: lastPidEnsureAt, force: force, now: now) {
            lastPidEnsureAt = now
        }
    }

    func markLaunched() {
        try? FileManager.default.removeItem(at: userQuitFlag)
        ensurePidFile(force: true)
    }
    func applicationWillTerminate(_ note: Notification) {
        let pidURL = stateDir.appendingPathComponent("pet.pid")
        let myPID = String(ProcessInfo.processInfo.processIdentifier)
        if let recorded = try? String(contentsOf: pidURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           recorded == myPID {
            try? FileManager.default.removeItem(at: pidURL)
        }
        SingleInstanceLock.release()
    }

    /// 菜单里的「退出」：用户主动退出。第一次退出时说一句，让人知道什么时候会再出来
    @objc func quit() {
        try? Data().write(to: userQuitFlag)
        // 挥手道别再走；第一次退出时说明什么时候会再出来，多停一会儿让人看清
        let hint = aiAutostart && !defaults.bool(forKey: "quitHinted")
        if hint { defaults.set(true, forKey: "quitHinted") }
        js(hint ? "farewell('我先走啦～下次重新打开 AI 我再出来', 5000)" : "farewell(null, 2000)")
        companionsJS("farewell(null, \(hint ? 5000 : 2000))")   // 多桌宠：额外那几只也一起挥手、同一时刻走开
        DispatchQueue.main.asyncAfter(deadline: .now() + (hint ? 5 : 2)) { NSApp.terminate(nil) }
    }

}
