import Darwin
import Foundation

// MARK: GPT（Codex）本地 CLI 额度来源
// 起 `codex app-server`，问 account/rateLimits/read——Codex 用它自己的登录状态向 OpenAI 查实时额度
// （不对话、不耗额度；CrossPet 不碰凭据）。
enum CodexQuotaSource {
    struct WindowReading: Equatable {
        let usedPercent: Double
        let remaining: Double
        let resetsAt: Date?
        let windowDurationMins: Int?
    }

    static let cacheDefaultsKey = "codexQuotaCache.v1"
    static var cachedBinary: String?

    /// 找 codex 程序：测试覆盖 → 缓存 → PATH → Homebrew/usr-local 正式版 → 登录 shell → ChatGPT.app 内嵌兜底
    static func findBinary() -> String? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        if let o = env["CROSSPET_CODEX_BIN"] {
            return fm.isExecutableFile(atPath: o) ? o : nil
        }
        if let c = cachedBinary, fm.isExecutableFile(atPath: c) { return c }
        cachedBinary = nil
        let found = resolveBinary(
            env: env,
            homeDir: fm.homeDirectoryForCurrentUser.path,
            isExecutable: { fm.isExecutableFile(atPath: $0) },
            shellLookup: { loginShellWhich("codex") }
        )
        cachedBinary = found
        return found
    }

    /// 可单元测试的二进制查找顺序实现：优先 PATH / Homebrew / `/usr/local/bin/codex` 正式版，最后兜底 ChatGPT.app 内嵌版。
    static func resolveBinary(env: [String: String] = ProcessInfo.processInfo.environment,
                              homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
                              isExecutable: (String) -> Bool,
                              shellLookup: () -> String?) -> String? {
        if let override = env["CROSSPET_CODEX_BIN"] {
            let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!trimmed.isEmpty && isExecutable(trimmed)) ? trimmed : nil
        }
        // 1. 当前环境变量 PATH 中的正式安装版本
        if let pathEnv = env["PATH"], !pathEnv.isEmpty {
            for dir in pathEnv.split(separator: ":") {
                let candidate = String(dir).hasSuffix("/") ? "\(dir)codex" : "\(dir)/codex"
                if isExecutable(candidate) { return candidate }
            }
        }
        // 2. 常见正式安装目录
        let standardCandidates = [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "\(homeDir)/.local/bin/codex"
        ]
        if let found = standardCandidates.first(where: isExecutable) {
            return found
        }
        // 3. 登录 shell 中的 PATH（如 nvm / volta 安装的正式版）
        if let shellPath = shellLookup(), isExecutable(shellPath) {
            return shellPath
        }
        // 4. 最后兜底 ChatGPT.app 内嵌版
        let bundled = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
        return isExecutable(bundled) ? bundled : nil
    }

    /// 从 Codex rateLimits 响应中提取 5 小时与周/长窗口读数：
    /// - 周窗口放宽为 `windowDurationMins >= 10080` 或非 5h 的次级长窗口；
    /// - `usedPercent` 统一夹紧到 `[0, 100]`。
    static func extractWindows(from rateLimits: [String: Any]) -> (fiveHour: WindowReading?, weekly: WindowReading?) {
        let maxValidEpochSec = PowertoolsQuotaCache.maxValidEpochMs / 1000.0
        func parsePool(_ raw: [String: Any]) -> WindowReading? {
            guard let usedNum = raw["usedPercent"] as? NSNumber,
                  CFGetTypeID(usedNum) != CFBooleanGetTypeID(),
                  usedNum.doubleValue.isFinite else { return nil }
            let clampedUsed = max(0.0, min(100.0, usedNum.doubleValue))
            let remaining = max(0.0, min(1.0, (100.0 - clampedUsed) / 100.0))
            let mins = (raw["windowDurationMins"] as? NSNumber).flatMap {
                CFGetTypeID($0) != CFBooleanGetTypeID() ? $0.intValue : nil
            }
            let reset = (raw["resetsAt"] as? NSNumber).flatMap { n -> Date? in
                guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
                let d = n.doubleValue
                return (d.isFinite && d > 0 && d <= maxValidEpochSec) ? Date(timeIntervalSince1970: d) : nil
            }
            return WindowReading(usedPercent: clampedUsed, remaining: remaining, resetsAt: reset, windowDurationMins: mins)
        }

        let orderedKeys = ["primary", "secondary"]
        var parsedPools: [(index: Int, reading: WindowReading)] = []
        for (idx, key) in orderedKeys.enumerated() {
            if let dict = rateLimits[key] as? [String: Any], let reading = parsePool(dict) {
                parsedPools.append((idx, reading))
            }
        }
        guard !parsedPools.isEmpty else { return (nil, nil) }

        let fiveMatch = parsedPools.first(where: { $0.reading.windowDurationMins == 300 })
            ?? parsedPools.first(where: {
                guard let m = $0.reading.windowDurationMins else { return false }
                return m > 0 && m < 1440
            })

        let weeklyMatch = parsedPools.first(where: {
            guard $0.index != fiveMatch?.index, let m = $0.reading.windowDurationMins else { return false }
            return m >= 10080
        }) ?? parsedPools.first(where: {
            guard $0.index != fiveMatch?.index else { return false }
            if let m = $0.reading.windowDurationMins {
                return m > 300
            }
            return true
        })

        return (fiveMatch?.reading, weeklyMatch?.reading)
    }

    /// 跨重启持久化缓存（仅存数值与时间戳，绝不存账号标识或凭据）。
    static func saveCachedReadings(fiveHour: MenuQuotaReading?,
                                   weekly: MenuQuotaReading?,
                                   store: UserDefaults = defaults,
                                   now: Date = Date()) {
        var winPayload: [String: [String: Any]] = [:]
        func encode(_ r: MenuQuotaReading?) -> [String: Any]? {
            guard let r, r.remaining.isFinite, r.sampledAt <= now.addingTimeInterval(60) else { return nil }
            var dict: [String: Any] = [
                "remaining": max(0.0, min(1.0, r.remaining)),
                "sampledAt": r.sampledAt.timeIntervalSince1970
            ]
            if let reset = r.resetsAt {
                dict["resetsAt"] = reset.timeIntervalSince1970
            }
            return dict
        }
        if let f = encode(fiveHour) { winPayload["fiveHour"] = f }
        if let w = encode(weekly) { winPayload["weekly"] = w }
        if winPayload.isEmpty {
            store.removeObject(forKey: cacheDefaultsKey)
            return
        }
        let payload: [String: Any] = ["version": 1, "windows": winPayload]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            store.set(data, forKey: cacheDefaultsKey)
        }
    }

    static func loadCachedReadings(store: UserDefaults = defaults,
                                   now: Date = Date()) -> [MenuQuotaWindow: MenuQuotaReading] {
        guard let data = store.data(forKey: cacheDefaultsKey),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (root["version"] as? NSNumber)?.intValue == 1,
              let windows = root["windows"] as? [String: [String: Any]] else { return [:] }
        let maxValidEpochSec = PowertoolsQuotaCache.maxValidEpochMs / 1000.0
        func decode(_ item: [String: Any]?) -> MenuQuotaReading? {
            guard let item,
                  let rawRem = (item["remaining"] as? NSNumber)?.doubleValue, rawRem.isFinite,
                  let sampledEpoch = (item["sampledAt"] as? NSNumber)?.doubleValue,
                  sampledEpoch.isFinite, sampledEpoch > 0, sampledEpoch <= maxValidEpochSec else { return nil }
            let sampledAt = Date(timeIntervalSince1970: sampledEpoch)
            guard sampledAt <= now.addingTimeInterval(60) else { return nil }
            var resetsAt: Date? = nil
            if let rawReset = item["resetsAt"] as? NSNumber, CFGetTypeID(rawReset) != CFBooleanGetTypeID() {
                let d = rawReset.doubleValue
                guard d.isFinite, d > 0, d <= maxValidEpochSec else { return nil }
                resetsAt = Date(timeIntervalSince1970: d)
            }
            let reading = MenuQuotaReading(remaining: max(0.0, min(1.0, rawRem)), resetsAt: resetsAt, sampledAt: sampledAt, stale: true)
            return reading.rolledOver(now: now)
        }
        var out: [MenuQuotaWindow: MenuQuotaReading] = [:]
        if let f = decode(windows["fiveHour"]) { out[.codexFiveHour] = f }
        if let w = decode(windows["weekly"]) { out[.codexWeekly] = w }
        return out
    }

    /// 把原始错误归纳为面向用户的简短中文提示，不暴露裸英文报错。
    static func humanErrorMessage(from rawError: String?) -> String {
        let low = (rawError ?? "").lowercased()
        if low.contains("authentication") || low.contains("unauthorized") || low.contains("login") || low.contains("auth") {
            return "需先登录本机 Codex"
        }
        if low.contains("没找到 codex") || low.contains("not found") {
            return "未找到本机 Codex"
        }
        if low.contains("超时") || low.contains("timeout") {
            return "本机 Codex 响应超时"
        }
        return "本机 Codex 暂不可用"
    }

    /// 先 SIGTERM，2 秒后仍活着就 SIGKILL，避免忽略 SIGTERM 的子进程一直挂着
    static func terminateWithFallback(_ p: Process) {
        guard p.isRunning else { return }
        let pid = p.processIdentifier
        p.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if p.isRunning { _ = kill(pid, SIGKILL) }
        }
    }

    /// GUI 程序的 PATH 不全（npm / nvm 装的找不到），问一次登录 shell
    static func loginShellWhich(_ name: String) -> String? {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-lc", "command -v \(name)"]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(5)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { terminateWithFallback(p); return nil }
        let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return s.hasPrefix("/") ? s : nil
    }

    /// 问一次额度。done 在后台线程调用且只调一次：(rateLimits, error, 毫秒)
    static func queryLive(binary: String, timeout: TimeInterval = 15, done: @escaping ([String: Any]?, String?, Int) -> Void) {
        queryLiveDetailed(binary: binary, timeout: timeout) { rl, err, _, ms in
            done(rl, err, ms)
        }
    }

    /// 带脱敏 stderr 尾部摘要的查询入口。
    static func queryLiveDetailed(binary: String,
                                  timeout: TimeInterval = 15,
                                  done: @escaping ([String: Any]?, String?, String?, Int) -> Void) {
        let started = Date()
        let p = Process(); p.executableURL = URL(fileURLWithPath: binary); p.arguments = ["app-server"]
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = errPipe
        let lock = NSLock(); var finished = false; var buffer = Data(); var errBuffer = Data()
        func finish(_ rl: [String: Any]?, _ err: String?) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let capturedErr = errBuffer
            lock.unlock()
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            if p.isRunning { terminateWithFallback(p) }
            let rawErrText = String(decoding: capturedErr, as: UTF8.self)
            let sanitizedErr = App.sanitizeLogSummary(rawErrText)
            done(rl, err, sanitizedErr.isEmpty ? nil : sanitizedErr, Int(Date().timeIntervalSince(started) * 1000))
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            guard !chunk.isEmpty else {
                h.readabilityHandler = nil
                return
            }
            lock.lock()
            errBuffer.append(chunk)
            if errBuffer.count > 4096 {
                errBuffer.removeFirst(errBuffer.count - 4096)
            }
            lock.unlock()
        }
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty { finish(nil, "Codex 服务提前退出"); return }
            lock.lock()
            buffer.append(chunk)
            var matchedLine: Data?
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                if let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any], (msg["id"] as? Int) == 2 {
                    matchedLine = line
                    break
                }
            }
            lock.unlock()
            if let line = matchedLine,
               let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                if let e = msg["error"] as? [String: Any] { finish(nil, e["message"] as? String ?? "Codex 服务返回错误"); return }
                let r = msg["result"] as? [String: Any]
                let rl = (r?["rateLimitsByLimitId"] as? [String: Any])?["codex"] as? [String: Any] ?? r?["rateLimits"] as? [String: Any]
                finish(rl, rl == nil ? "Codex 服务没给额度" : nil); return
            }
        }
        do { try p.run() } catch { finish(nil, "起不来 Codex：\(error.localizedDescription)"); return }
        let send = { (o: [String: Any]) in
            if let d = try? JSONSerialization.data(withJSONObject: o) { try? inPipe.fileHandleForWriting.write(contentsOf: d + Data([0x0A])) }
        }
        send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "crosspet", "version": "1"]]])
        send(["method": "initialized"])
        send(["id": 2, "method": "account/rateLimits/read"])
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil, "超时（\(Int(timeout)) 秒没回）") }
    }

    /// 运行状态里的简写：5小时已用 3%，本周已用 40%
    static func brief(_ rl: [String: Any]) -> String {
        ["primary", "secondary"].compactMap { k -> String? in
            guard let w = rl[k] as? [String: Any], let u = w["usedPercent"] as? NSNumber, u.doubleValue.isFinite else { return nil }
            let clamped = max(0.0, min(100.0, u.doubleValue))
            let mins = (w["windowDurationMins"] as? NSNumber)?.intValue ?? 0
            return "\(mins >= 10080 ? "本周" : mins >= 1440 ? "今日" : "\(max(1, mins / 60))小时")已用 \(Int(clamped.rounded()))%"
        }.joined(separator: "，")
    }

    /// 给 CLI 探针的 payload（不含账号标识）
    static func payload(source: String, rateLimits: [String: Any]?, error: String?, ms: Int) -> [String: Any] {
        var p: [String: Any] = ["source": source, "ms": ms, "at": Date().timeIntervalSince1970]
        if let rl = rateLimits { p["rateLimits"] = rl }
        if let e = error { p["error"] = e }
        return p
    }
}
