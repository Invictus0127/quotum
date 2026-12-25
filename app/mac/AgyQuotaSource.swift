import Darwin
import Foundation

// MARK: Gemini（Antigravity）本地 CLI 额度来源
// 调用本机 `agy --print /usage --output-format json` 查询实时额度：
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

    /// 告知 `agy` 当前处于无终端的非交互后台环境，避免令牌刷新失败时拉起浏览器走交互式 OAuth
    static func nonInteractiveEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env["CI"] = "true"
        env["NO_BROWSER"] = "1"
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
    /// - 严格等到「读端已关闭 (`readClosed`) 且进程已确认退出 (`exited`)」后才触发 `onCleanup` 释放并发锁
    /// - `done` 与 `onCleanup` 的外部回调均在 `queue` 之外异步派发，且 `done` 至多触发一次
    static func runBounded(executable: String,
                           arguments: [String],
                           timeout: TimeInterval,
                           maxBytes: Int = maxOutputBytes,
                           environment: [String: String]? = nil,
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

        func maybeFinishCleanup() {
            guard !cleanedUp, exited, readClosed, errClosed else { return }
            cleanedUp = true
            timeoutWork?.cancel()
            killWork?.cancel()
            reapPollWork?.cancel()
            drainWork?.cancel()
            onCleanup?()
        }

        func pollReapedAfterKill(remainingChecks: Int) {
            guard !exited else { maybeFinishCleanup(); return }
            let stillAlive = launchedPID > 0 && (Darwin.kill(launchedPID, 0) == 0 || errno == EPERM)
            if !stillAlive && !p.isRunning {
                exited = true
                maybeFinishCleanup()
                return
            }
            guard remainingChecks > 0 else {
                if !p.isRunning {
                    exited = true
                    maybeFinishCleanup()
                    return
                }
                // 进程迟迟不被回收：再给 5 秒，之后强制释放并发锁，避免额度刷新永久停摆
                let fw = DispatchWorkItem {
                    guard !exited else { maybeFinishCleanup(); return }
                    if launchedPID > 0 { _ = Darwin.kill(launchedPID, SIGKILL) }
                    exited = true
                    cancelRead()
                    maybeFinishCleanup()
                }
                reapPollWork = fw
                queue.asyncAfter(deadline: .now() + 5.0, execute: fw)
                return
            }
            let pw = DispatchWorkItem { pollReapedAfterKill(remainingChecks: remainingChecks - 1) }
            reapPollWork = pw
            queue.asyncAfter(deadline: .now() + 0.1, execute: pw)
        }

        // agy 会冷启动 MCP 服务等子进程：超时强杀时连同子孙一起清理，避免孤儿进程长期占用 CPU / 内存
        var trackedDescendants: [pid_t] = []

        func signalDescendants(_ sig: Int32) {
            if launchedPID > 0 {
                for d in descendantPIDs(of: launchedPID) where !trackedDescendants.contains(d) {
                    trackedDescendants.append(d)
                }
            }
            for d in trackedDescendants { _ = Darwin.kill(d, sig) }
        }

        func forceKillIfNeeded() {
            signalDescendants(SIGKILL)
            guard !exited else { maybeFinishCleanup(); return }
            if launchedPID > 0 {
                let kr = Darwin.kill(launchedPID, SIGKILL)
                if kr != 0 && errno == ESRCH && !p.isRunning {
                    exited = true
                    maybeFinishCleanup()
                    return
                }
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
            var temp = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(errReadFD, &temp, temp.count)
                if n > 0 {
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

    /// 查找本地 `agy` 可执行文件：绝对路径覆盖 → 缓存 → 常见位置 → 受限超时登录 shell
    static func findBinary(completion: @escaping (String?) -> Void) {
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
            return (nil, Date() < missingUntil)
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

        // 受总超时和输出上限保护的登录 shell 查找
        runBounded(executable: "/bin/zsh", arguments: ["-lc", "command -v agy"], timeout: 3.0, maxBytes: 64 * 1024) { res in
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
        let launchLegacyCLI = {
            runBounded(
                executable: binary,
                arguments: ["--print", "/usage", "--output-format", "json", "--print-timeout", "\(cliTimeoutSecs)s"],
                timeout: max(4, timeout - Date().timeIntervalSince(started)),
                maxBytes: maxBytes,
                environment: nonInteractiveEnvironment(),
                onCleanup: releaseAndNotifyIdle,
                done: finishResponse
            )
        }
        // 参考 CodexBar：优先使用专用轻量命令 `agy usage --json`（无需启动交互式会话与 MCP 服务）；若旧版 CLI 不支持该子命令则自动回退
        let launchCLI = {
            var needsLegacyFallback = false
            runBounded(
                executable: binary,
                arguments: ["usage", "--json"],
                timeout: timeout,
                maxBytes: maxBytes,
                environment: nonInteractiveEnvironment(),
                onCleanup: {
                    if needsLegacyFallback {
                        launchLegacyCLI()
                    } else {
                        releaseAndNotifyIdle()
                    }
                }
            ) { res in
                if res.error == nil, res.exitCode != 0, extractJSON(from: res.data) == nil {
                    let errLow = res.stderrText.lowercased()
                    if errLow.contains("unknown") || errLow.contains("unrecognized") || errLow.contains("flag") {
                        needsLegacyFallback = true
                        return
                    }
                }
                if !needsLegacyFallback {
                    finishResponse(res)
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
