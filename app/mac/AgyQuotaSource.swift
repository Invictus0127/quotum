import Darwin
import Foundation

// MARK: Gemini / Claude（Antigravity）本地 CLI 额度来源
// 优先调用本机轻量命令 `agy usage --json`（旧版 CLI 自动回退 `agy --print /usage --output-format json`）查询实时额度：
// 不建会话、不发模型请求、0 token 消耗、不碰登录凭据、不需要辅助功能权限。
enum AgyQuotaSource {
    struct RunResult {
        let data: Data
        let exitCode: Int32?
        let error: String?
        let stderrData: Data

        init(data: Data, exitCode: Int32?, error: String?, stderrData: Data = Data()) {
            self.data = data
            self.exitCode = exitCode
            self.error = error
            self.stderrData = stderrData
        }

        var stderrText: String {
            String(decoding: stderrData, as: UTF8.self)
        }
    }

    static let maxOutputBytes = 1_048_576
    static let maxStderrBytes = 4_096
    private static let queue = DispatchQueue(label: "quotum.agy.quota")
    private static let negativeCacheTTL: TimeInterval = 60

    private static var cachedBinary: String?
    private static var missingUntil = Date.distantPast
    private static var activeQuery = false
    private static var _preflightProbe: ((@escaping (Bool) -> Void) -> Void)?
    /// 测试可注入自定义联网预检；生产默认 `nil`，走 `defaultPreflightOAuth`
    static var preflightProbe: ((@escaping (Bool) -> Void) -> Void)? {
        get { queue.sync { _preflightProbe } }
        set { queue.sync { _preflightProbe = newValue } }
    }

    static var isBusy: Bool {
        queue.sync { activeQuery }
    }

    /// 告知 `agy` 当前处于无终端的非交互后台环境，禁用内置自动更新，并补全 GUI 启动缺失的 CLI `PATH`（R3：不触发登录 shell 查 `node`，避免串行队列自等）
    static func nonInteractiveEnvironment(forBinary binary: String? = nil,
                                          base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env["CI"] = "true"
        env["NO_BROWSER"] = "1"
        // B1 修复：旧版 agy（< 1.6.2）仅识别字符串 "true"，新版同时兼容 "true"/"1"；统一设为 "true" 兼顾全版本，
        // 防止子进程后台自动更新触碰 /Applications/Gemini.app/Contents/Helpers/ 触发 macOS App Management 弹窗。
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        env["NO_UPDATE_NOTIFIER"] = "1"
        env["PATH"] = CodexQuotaSource.effectivePATH(forBinary: binary, base: base, allowLoginShellNodeLookup: false)
        return env
    }

    /// 决定本次执行是否需要先做 Google OAuth 端点联网预检（默认对真实 `agy` 开启，测试替身脚本跳过）
    static func shouldRunPreflight(for binary: String,
                                   env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if env["QUOTUM_AGY_FORCE_PREFLIGHT"] == "1" { return true }
        if env["QUOTUM_AGY_SKIP_PREFLIGHT"] == "1" { return false }
        if let rawOverride = env["QUOTUM_AGY_BIN"],
           !rawOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        return URL(fileURLWithPath: binary).lastPathComponent == "agy"
    }

    /// 轻量探测 `https://oauth2.googleapis.com/` 是否可连（跟随系统路由与代理，3 秒超时，强制新建连接）。
    /// 只要收到任意 HTTP 响应（如 404/405）即证明 DNS + TLS + 代理链路通畅；断网或刚唤醒隧道未就绪时直接拦截，避免 `agy` 超时后弹出浏览器登录页。
    private static func defaultPreflightOAuth(completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: "https://oauth2.googleapis.com/") else {
            completion(false)
            return
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.0
        cfg.timeoutIntervalForResource = 3.5
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.httpMaximumConnectionsPerHost = 1
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 3.0
        req.setValue("close", forHTTPHeaderField: "Connection")
        let task = session.dataTask(with: req) { _, response, error in
            session.finishTasksAndInvalidate()
            completion(error == nil && (response as? HTTPURLResponse) != nil)
        }
        task.resume()
    }

    /// R3 修复：供登录 shell 探针（`zsh -lc "command -v ..."`）使用的统一非交互环境，避免用户 shell 配置中的交互提示或自动更新产生副作用
    static func sanitizedShellProbeEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env["CI"] = "true"
        env["NO_BROWSER"] = "1"
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        env["NO_UPDATE_NOTIFIER"] = "1"
        return env
    }

    /// R4 修复：读取进程的精确启动时间戳（微秒），供延迟 SIGKILL 前复核 PID 身份，彻底杜绝 PID 复用误杀无关进程
    static func processStartTimestamp(pid: pid_t) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.stride
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
        guard got == Int32(size) else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    /// 递归列出某进程的全部子孙 pid（上限 256 个，防异常进程树）
    static func descendantPIDs(of root: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var stack: [pid_t] = [root]
        while let cur = stack.popLast(), result.count < 256 {
            let needed = proc_listchildpids(cur, nil, 0)
            guard needed > 0 else { continue }
            var buf = [pid_t](repeating: 0, count: Int(needed) + 16)
            let got = buf.withUnsafeMutableBytes { raw -> Int32 in
                proc_listchildpids(cur, raw.baseAddress, Int32(raw.count))
            }
            guard got > 0 else { continue }
            for child in buf.prefix(min(Int(got), buf.count)) where child > 0 && child != root && !result.contains(child) {
                result.append(child)
                stack.append(child)
            }
        }
        return result
    }

    /// 供测试重置缓存状态
    static func resetCacheForTesting() {
        queue.sync {
            cachedBinary = nil
            missingUntil = .distantPast
            _preflightProbe = nil
        }
    }

    /// 在受控单所有权串行生命周期中运行外部进程：
    /// - 用 `DispatchSourceRead` + `O_NONBLOCK` 独占读端 fd，读取与关闭均在 `queue` 上串行执行（无并发 close / ObjC 异常）
    /// - 父进程 `run()` 后立即关闭写端；子进程退出后若子孙仍持有写端，短暂排空后主动取消读源
    /// - 仅在 `run()` 成功后安装超时 watchdog：先 SIGTERM，2s 宽限后 SIGKILL
    /// - 严格等到「读端已关闭 (`readClosed`) 且进程已确认退出 (`exited`)」后才在串行 `queue` 上触发 `onCleanup` 释放并发锁
    /// - `done` 回调在 `queue` 之外异步派发且至多触发一次；`onCleanup` 在串行 `queue` 上执行以便原子更新锁状态
    static func runBounded(executable: String,
                           arguments: [String],
                           timeout: TimeInterval,
                           maxBytes: Int = maxOutputBytes,
                           environment: [String: String]? = nil,
                           currentDirectoryURL: URL? = nil,
                           onCleanup: (() -> Void)? = nil,
                           done: @escaping (RunResult) -> Void) {
        var fds: [Int32] = [-1, -1]
        guard Darwin.pipe(&fds) == 0 else {
            queue.async { onCleanup?() }
            DispatchQueue.global(qos: .utility).async {
                done(RunResult(data: Data(), exitCode: nil, error: "无法创建管道"))
            }
            return
        }
        var errFds: [Int32] = [-1, -1]
        guard Darwin.pipe(&errFds) == 0 else {
            _ = Darwin.close(fds[0])
            _ = Darwin.close(fds[1])
            queue.async { onCleanup?() }
            DispatchQueue.global(qos: .utility).async {
                done(RunResult(data: Data(), exitCode: nil, error: "无法创建错误管道"))
            }
            return
        }
        let readFD = fds[0]
        let writeFD = fds[1]
        let errReadFD = errFds[0]
        let errWriteFD = errFds[1]
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(errReadFD, F_SETFD, FD_CLOEXEC)
        let currentFlags = fcntl(readFD, F_GETFL)
        let errFlags = fcntl(errReadFD, F_GETFL)
        guard currentFlags >= 0, errFlags >= 0,
              fcntl(readFD, F_SETFL, currentFlags | O_NONBLOCK) == 0,
              fcntl(errReadFD, F_SETFL, errFlags | O_NONBLOCK) == 0 else {
            _ = Darwin.close(readFD)
            _ = Darwin.close(writeFD)
            _ = Darwin.close(errReadFD)
            _ = Darwin.close(errWriteFD)
            queue.async { onCleanup?() }
            DispatchQueue.global(qos: .utility).async {
                done(RunResult(data: Data(), exitCode: nil, error: "无法配置非阻塞管道"))
            }
            return
        }

        let writeHandle = FileHandle(fileDescriptor: writeFD, closeOnDealloc: true)
        let errWriteHandle = FileHandle(fileDescriptor: errWriteFD, closeOnDealloc: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        if let environment { p.environment = environment }
        if let currentDirectoryURL { p.currentDirectoryURL = currentDirectoryURL }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = writeHandle
        p.standardError = errWriteHandle

        let readSource = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
        let errSource = DispatchSource.makeReadSource(fileDescriptor: errReadFD, queue: queue)

        var buffer = Data()
        var errBuffer = Data()
        var exited = false
        var eofReached = false
        var errEofReached = false
        var readCancelled = false
        var errCancelled = false
        var readClosed = false
        var errClosed = false
        var oversized = false
        var timedOut = false
        var notified = false
        var cleanedUp = false
        var exitCode: Int32?
        var launchedPID: pid_t = 0
        var launchedPIDStart: UInt64?
        var timeoutWork: DispatchWorkItem?
        var killWork: DispatchWorkItem?
        var reapPollWork: DispatchWorkItem?
        var drainWork: DispatchWorkItem?

        func cancelRead() {
            if !readCancelled {
                readCancelled = true
                readSource.cancel()
            }
            if !errCancelled {
                errCancelled = true
                errSource.cancel()
            }
        }

        func emitOnce(_ result: RunResult) {
            guard !notified else { return }
            notified = true
            DispatchQueue.global(qos: .utility).async {
                done(result)
            }
        }

        var trackedDescendants: [pid_t: UInt64] = [:]
        var descendantWatchTimer: DispatchSourceTimer?

        func isRootStillSameProcess() -> Bool {
            guard launchedPID > 0, let expected = launchedPIDStart,
                  let current = processStartTimestamp(pid: launchedPID) else { return false }
            return current == expected
        }

        func captureDescendants() {
            guard !exited, isRootStillSameProcess() else { return }
            for d in descendantPIDs(of: launchedPID) where trackedDescendants[d] == nil {
                if let startedAt = processStartTimestamp(pid: d) {
                    trackedDescendants[d] = startedAt
                }
            }
        }

        func signalVerifiedDescendants(_ targets: [pid_t: UInt64], signal sig: Int32) {
            for (d, expectedStart) in targets where d > 0 {
                if let currentStart = processStartTimestamp(pid: d), currentStart == expectedStart {
                    _ = Darwin.kill(d, sig)
                }
            }
        }

        func maybeFinishCleanup() {
            guard !cleanedUp, exited, readClosed, errClosed else { return }
            cleanedUp = true
            descendantWatchTimer?.cancel()
            descendantWatchTimer = nil
            // R4 修复：取消并清空所有 DispatchWorkItem 引用，彻底打破闭包循环引用，防止长期运行内存累积
            timeoutWork?.cancel()
            timeoutWork = nil
            killWork?.cancel()
            killWork = nil
            reapPollWork?.cancel()
            reapPollWork = nil
            drainWork?.cancel()
            drainWork = nil
            // 无论正常退出、提前退出还是超时强杀，只要本次查询衍生的子孙进程（经启动时间复核确为同一进程）仍存活，立即 SIGTERM 并在 2s 后复核兜底 SIGKILL
            let lingering = trackedDescendants.filter { pid, expectedStart in
                guard pid > 0, let cur = processStartTimestamp(pid: pid), cur == expectedStart else { return false }
                return Darwin.kill(pid, 0) == 0
            }
            trackedDescendants.removeAll()
            if !lingering.isEmpty {
                signalVerifiedDescendants(lingering, signal: SIGTERM)
                queue.asyncAfter(deadline: .now() + 2.0) {
                    signalVerifiedDescendants(lingering, signal: SIGKILL)
                }
            }
            onCleanup?()
        }

        func pollReapedAfterKill(remainingChecks: Int) {
            guard !exited else { maybeFinishCleanup(); return }
            let stillAlive = isRootStillSameProcess() && (Darwin.kill(launchedPID, 0) == 0 || errno == EPERM)
            if !stillAlive && !p.isRunning {
                exited = true
                maybeFinishCleanup()
                return
            }
            guard remainingChecks > 0 else {
                if !stillAlive && !p.isRunning {
                    exited = true
                    maybeFinishCleanup()
                    return
                }
                // 进程仍未被回收：继续每 2 秒复核根 PID 启动时间后补发 SIGKILL 直至真正消亡，绝不误杀复用 PID
                let fw = DispatchWorkItem {
                    guard !exited else { maybeFinishCleanup(); return }
                    if isRootStillSameProcess() { _ = Darwin.kill(launchedPID, SIGKILL) }
                    signalVerifiedDescendants(trackedDescendants, signal: SIGKILL)
                    let aliveNow = isRootStillSameProcess() && (Darwin.kill(launchedPID, 0) == 0 || errno == EPERM)
                    if !aliveNow && !p.isRunning {
                        exited = true
                        cancelRead()
                        maybeFinishCleanup()
                    } else {
                        pollReapedAfterKill(remainingChecks: 10)
                    }
                }
                reapPollWork = fw
                queue.asyncAfter(deadline: .now() + 2.0, execute: fw)
                return
            }
            let pw = DispatchWorkItem { pollReapedAfterKill(remainingChecks: remainingChecks - 1) }
            reapPollWork = pw
            queue.asyncAfter(deadline: .now() + 0.1, execute: pw)
        }

        // agy 会冷启动 MCP 服务等子进程：超时强杀时连同已验明身份的子孙一起清理，避免孤儿进程长期占用 CPU / 内存

        func signalDescendants(_ sig: Int32) {
            captureDescendants()
            signalVerifiedDescendants(trackedDescendants, signal: sig)
        }

        func forceKillIfNeeded() {
            guard !exited else { maybeFinishCleanup(); return }
            signalDescendants(SIGKILL)
            if isRootStillSameProcess() {
                let kr = Darwin.kill(launchedPID, SIGKILL)
                if kr != 0 && errno == ESRCH && !p.isRunning {
                    exited = true
                    maybeFinishCleanup()
                    return
                }
            } else if !p.isRunning {
                exited = true
                maybeFinishCleanup()
                return
            }
            // 不立即释放锁：等待 terminationHandler 确认退出（辅以短轮询防止极少数未投递情况）
            pollReapedAfterKill(remainingChecks: 20)
        }

        func beginTermination(reason: String) {
            let capturedStderr = errBuffer
            cancelRead()
            emitOnce(RunResult(data: Data(), exitCode: nil, error: reason, stderrData: capturedStderr))
            if !exited {
                // 先记下子孙（父进程一死它们就被过继给 launchd，再也找不到）
                signalDescendants(SIGTERM)
                p.terminate()
                let kw = DispatchWorkItem { forceKillIfNeeded() }
                killWork = kw
                queue.asyncAfter(deadline: .now() + 2.0, execute: kw)
            } else {
                maybeFinishCleanup()
            }
        }

        func maybeFinishNormally() {
            guard exited else { return }
            if timedOut || oversized {
                maybeFinishCleanup()
                return
            }
            if eofReached && errEofReached {
                let finalData = buffer
                let finalErr = errBuffer
                let code = exitCode
                cancelRead()
                emitOnce(RunResult(data: finalData, exitCode: code, error: nil, stderrData: finalErr))
                maybeFinishCleanup()
            } else if drainWork == nil {
                // 若子孙进程继承了写端，父进程退出后短暂排空即取消读源，避免永久等 EOF
                let dw = DispatchWorkItem {
                    guard !timedOut, !oversized, !cleanedUp else { return }
                    let finalData = buffer
                    let finalErr = errBuffer
                    let code = exitCode
                    cancelRead()
                    emitOnce(RunResult(data: finalData, exitCode: code, error: nil, stderrData: finalErr))
                    maybeFinishCleanup()
                }
                drainWork = dw
                queue.asyncAfter(deadline: .now() + 0.25, execute: dw)
            }
        }

        readSource.setCancelHandler {
            _ = Darwin.close(readFD)
            readClosed = true
            maybeFinishCleanup()
        }

        errSource.setCancelHandler {
            _ = Darwin.close(errReadFD)
            errClosed = true
            maybeFinishCleanup()
        }

        readSource.setEventHandler {
            guard !readCancelled, !timedOut, !oversized else { return }
            captureDescendants()
            var temp = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = Darwin.read(readFD, &temp, temp.count)
                if n > 0 {
                    if buffer.count + n > maxBytes {
                        oversized = true
                        beginTermination(reason: "额度输出超出上限")
                        return
                    }
                    buffer.append(contentsOf: temp[0..<n])
                } else if n == 0 {
                    eofReached = true
                    if !readCancelled {
                        readCancelled = true
                        readSource.cancel()
                    }
                    maybeFinishNormally()
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    eofReached = true
                    if !readCancelled {
                        readCancelled = true
                        readSource.cancel()
                    }
                    maybeFinishNormally()
                    return
                }
            }
        }

        errSource.setEventHandler {
            guard !errCancelled, !timedOut, !oversized else { return }
            captureDescendants()
            // R4 修复：限制单次事件回调排空上限（64 KiB），防止高吞吐 stderr 饿死同一串行队列上的超时 watchdog
            let maxDrainPerCallback = 64 * 1024
            var drained = 0
            var temp = [UInt8](repeating: 0, count: 4096)
            while drained < maxDrainPerCallback {
                let n = Darwin.read(errReadFD, &temp, temp.count)
                if n > 0 {
                    drained += n
                    // 仅保留尾部最多 maxStderrBytes 字节，持续排空避免子进程写满 stderr 阻塞
                    errBuffer.append(contentsOf: temp[0..<n])
                    if errBuffer.count > maxStderrBytes {
                        errBuffer.removeFirst(errBuffer.count - maxStderrBytes)
                    }
                } else if n == 0 {
                    errEofReached = true
                    if !errCancelled {
                        errCancelled = true
                        errSource.cancel()
                    }
                    maybeFinishNormally()
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    errEofReached = true
                    if !errCancelled {
                        errCancelled = true
                        errSource.cancel()
                    }
                    maybeFinishNormally()
                    return
                }
            }
        }

        p.terminationHandler = { proc in
            let code = proc.terminationStatus
            queue.async {
                exited = true
                exitCode = code
                maybeFinishNormally()
                maybeFinishCleanup()
            }
        }

        queue.async {
            readSource.resume()
            errSource.resume()
            do {
                try p.run()
                launchedPID = p.processIdentifier
                launchedPIDStart = processStartTimestamp(pid: launchedPID)
                captureDescendants()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 0.04, repeating: 0.08)
                timer.setEventHandler {
                    guard !exited, !cleanedUp else {
                        timer.cancel()
                        return
                    }
                    captureDescendants()
                }
                descendantWatchTimer = timer
                timer.resume()
            } catch {
                try? writeHandle.close()
                try? errWriteHandle.close()
                exited = true
                cancelRead()
                emitOnce(RunResult(data: Data(), exitCode: nil, error: "无法启动命令行"))
                maybeFinishCleanup()
                return
            }
            // 关闭父进程持有的写端，确保子进程退出后管道正常收到 EOF
            try? writeHandle.close()
            try? errWriteHandle.close()

            let tw = DispatchWorkItem {
                guard !exited, !oversized, !cleanedUp else { return }
                timedOut = true
                beginTermination(reason: "同步超时")
            }
            timeoutWork = tw
            queue.asyncAfter(deadline: .now() + timeout, execute: tw)
        }
    }

    /// 查找本地 `agy` 可执行文件：绝对路径覆盖 → 缓存（手动刷新可跳过缺失负缓存）→ 常见位置 → 受限超时登录 shell
    static func findBinary(ignoreNegativeCache: Bool = false, completion: @escaping (String?) -> Void) {
        let fm = FileManager.default
        if let rawOverride = ProcessInfo.processInfo.environment["QUOTUM_AGY_BIN"] {
            let trimmed = rawOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            let valid = trimmed.hasPrefix("/") && fm.isExecutableFile(atPath: trimmed)
            completion(valid ? trimmed : nil)
            return
        }

        let cachedState: (path: String?, negCached: Bool) = queue.sync {
            if let c = cachedBinary, fm.isExecutableFile(atPath: c) { return (c, false) }
            cachedBinary = nil
            return (nil, !ignoreNegativeCache && Date() < missingUntil)
        }
        if let path = cachedState.path {
            completion(path)
            return
        }
        if cachedState.negCached {
            completion(nil)
            return
        }

        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            "/Applications/Gemini.app/Contents/Helpers/agy",
            "/Applications/Antigravity.app/Contents/Helpers/agy",
            "/Applications/Antigravity 中文版.app/Contents/Helpers/agy",
            "\(home)/Applications/Gemini.app/Contents/Helpers/agy",
            "\(home)/Applications/Antigravity.app/Contents/Helpers/agy",
            "\(home)/Applications/Antigravity 中文版.app/Contents/Helpers/agy",
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            queue.sync { cachedBinary = found; missingUntil = .distantPast }
            completion(found)
            return
        }

        // 受总超时、输出上限与受控非交互环境保护的登录 shell 查找（R3）
        runBounded(
            executable: "/bin/zsh",
            arguments: ["-lc", "command -v agy"],
            timeout: 3.0,
            maxBytes: 64 * 1024,
            environment: sanitizedShellProbeEnvironment(),
            currentDirectoryURL: FileManager.default.temporaryDirectory
        ) { res in
            let path = String(decoding: res.data, as: UTF8.self)
                .split(separator: "\n")
                .last
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            if res.error == nil, res.exitCode == 0, path.hasPrefix("/"), fm.isExecutableFile(atPath: path) {
                queue.sync { cachedBinary = path; missingUntil = .distantPast }
                completion(path)
            } else {
                queue.sync { missingUntil = Date().addingTimeInterval(negativeCacheTTL) }
                completion(nil)
            }
        }
    }

    /// 串行查询一次实时额度。仅当读端已关且进程已退出后才释放 `activeQuery` 并异步触发 `onIdle`。
    static func queryLive(binary: String,
                          timeout: TimeInterval = 25,
                          maxBytes: Int = maxOutputBytes,
                          onIdle: (() -> Void)? = nil,
                          done: @escaping (Any?, String?, Int) -> Void) {
        let started = Date()
        let acquired: Bool = queue.sync {
            guard !activeQuery else { return false }
            activeQuery = true
            return true
        }
        guard acquired else {
            DispatchQueue.global(qos: .utility).async {
                done(nil, "上次同步仍在收尾", 0)
            }
            return
        }

        let cliTimeoutSecs = max(1, Int(timeout.rounded(.down)) - 3)
        let releaseAndNotifyIdle = {
            // 必须在 queue 上调用，确保 activeQuery 释放与回调严格串行无竞态
            activeQuery = false
            if let onIdle {
                DispatchQueue.global(qos: .utility).async { onIdle() }
            }
        }
        let finishResponse: (RunResult) -> Void = { res in
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if let err = res.error {
                done(nil, err, ms)
                return
            }
            guard res.exitCode == 0 else {
                done(nil, "额度同步失败", ms)
                return
            }
            guard let obj = extractJSON(from: res.data) else {
                done(nil, "未返回有效额度数据", ms)
                return
            }
            done(obj, nil, ms)
        }
        let shouldFallbackToLegacy: (RunResult) -> Bool = { res in
            guard res.error == nil, res.exitCode != 0, extractJSON(from: res.data) == nil else {
                return false
            }
            let errLow = res.stderrText.lowercased()
            let explicitSubcommandReject = errLow.contains("unknown command: usage")
                || errLow.contains("unknown command 'usage'")
                || errLow.contains("unknown command \"usage\"")
                || errLow.contains("unknown subcommand: usage")
                || errLow.contains("unknown subcommand 'usage'")
                || errLow.contains("unknown subcommand \"usage\"")
                || errLow.contains("unrecognized command 'usage'")
                || errLow.contains("unrecognized command \"usage\"")
                || errLow.contains("unrecognized command: usage")
                || errLow.contains("unrecognized subcommand 'usage'")
                || errLow.contains("invalid subcommand 'usage'")
                || errLow.contains("no such command 'usage'")
                || errLow.contains("no such command: usage")
            let explicitFlagReject = errLow.contains("unknown flag: --json")
                || errLow.contains("unknown option '--json'")
                || errLow.contains("unknown option \"--json\"")
                || errLow.contains("unknown option: --json")
                || errLow.contains("unrecognized option '--json'")
                || errLow.contains("unrecognized option \"--json\"")
                || errLow.contains("unrecognized arguments: --json")
            return explicitSubcommandReject || explicitFlagReject
        }
        let launchLegacyCLI = {
            let remainingBudget = timeout - Date().timeIntervalSince(started)
            guard remainingBudget >= 1.0 else {
                releaseAndNotifyIdle()
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                DispatchQueue.global(qos: .utility).async {
                    done(nil, "超时（\(Int(timeout)) 秒未响应）", ms)
                }
                return
            }
            let legacyPrintSecs = max(1, min(cliTimeoutSecs, Int(remainingBudget.rounded(.down)) - 1))
            runBounded(
                executable: binary,
                arguments: ["--print", "/usage", "--output-format", "json", "--print-timeout", "\(legacyPrintSecs)s"],
                timeout: remainingBudget,
                maxBytes: maxBytes,
                environment: nonInteractiveEnvironment(forBinary: binary),
                onCleanup: releaseAndNotifyIdle,
                done: finishResponse
            )
        }
        // B1 修复：超时或无需回退的结果立即通过 finishResponse 返回（保留 SIGTERM->SIGKILL 收尾期间 isBusy 保护语义），
        // 而锁释放与旧版 CLI 回退启动严格在串行 queue 上等待 primaryCleaned 与 primaryResult 双双就绪后原子执行，彻底消除竞态。
        let launchCLI = {
            var primaryResult: RunResult?
            var primaryCleaned = false
            var settledCleanup = false
            func trySettleCleanupOnQueue() {
                guard !settledCleanup, primaryCleaned, let res = primaryResult else { return }
                settledCleanup = true
                if shouldFallbackToLegacy(res) {
                    launchLegacyCLI()
                } else {
                    releaseAndNotifyIdle()
                }
            }
            runBounded(
                executable: binary,
                arguments: ["usage", "--json"],
                timeout: timeout,
                maxBytes: maxBytes,
                environment: nonInteractiveEnvironment(forBinary: binary),
                onCleanup: {
                    primaryCleaned = true
                    trySettleCleanupOnQueue()
                }
            ) { res in
                if !shouldFallbackToLegacy(res) {
                    finishResponse(res)
                }
                queue.async {
                    primaryResult = res
                    trySettleCleanupOnQueue()
                }
            }
        }

        let customProbe = queue.sync { _preflightProbe }
        if customProbe != nil || shouldRunPreflight(for: binary) {
            let probe = customProbe ?? defaultPreflightOAuth
            var handled = false
            probe { reachable in
                let shouldProceed: Bool = queue.sync {
                    guard !handled else { return false }
                    handled = true
                    if !reachable { activeQuery = false }
                    return true
                }
                guard shouldProceed else { return }
                if reachable {
                    launchCLI()
                } else {
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    DispatchQueue.global(qos: .utility).async {
                        done(nil, "等待网络恢复", ms)
                        onIdle?()
                    }
                }
            }
        } else {
            launchCLI()
        }
    }

    /// 容错提取 stdout 中的 JSON 对象（忽略可能夹杂的提示行）
    static func extractJSON(from data: Data) -> Any? {
        if let obj = try? JSONSerialization.jsonObject(with: data) { return obj }
        let text = String(decoding: data, as: UTF8.self)
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8))
    }
}
