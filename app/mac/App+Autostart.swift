import Cocoa
import Darwin

@_silgen_name("flock")
private func bsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// 用户级单实例文件锁：在创建菜单栏和启动额度轮询前获取独占非阻塞 `flock`，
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
    func applicationWillTerminate(_ note: Notification) {
        SingleInstanceLock.release()
    }

    /// 菜单或弹窗里的「退出」：立即结束进程，不再延迟挥手。
    @objc func quit() {
        NSApp.terminate(nil)
    }
}
