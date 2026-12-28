import Darwin
import Foundation

// MARK: GPT（Codex）本地 CLI 额度来源
// 起 `codex app-server`，问 account/rateLimits/read——Codex 用它自己的登录状态向 OpenAI 查实时额度
// （不对话、不耗额度；若需辅助识别切换账号，仅从本机 auth.json 读取稳定的 `tokens.account_id` 计算一次性随机盐单向摘要，绝不读取/存储/打印/外发任何令牌或凭据字段）。
enum CodexQuotaSource {
    struct WindowReading: Equatable {
        let usedPercent: Double
        let remaining: Double
        let resetsAt: Date?
        let windowDurationMins: Int?

        var periodLabel: String {
            if let mins = windowDurationMins, mins > 0 {
                return MenuQuotaWindow.formatDurationLabel(minutes: mins)
            }
            return "当前周期"
        }

        var displayTitle: String {
            "GPT \(periodLabel)"
        }
    }

    struct ExtractedWindows: Equatable {
        let fiveHour: WindowReading?
        let weekly: WindowReading?
        let others: [WindowReading]
        var malformedPoolCount: Int = 0
        var malformedFiveHour: Bool = false
        var malformedWeekly: Bool = false

        var hasAnyWindow: Bool {
            fiveHour != nil || weekly != nil || !others.isEmpty
        }

        var hasMalformedPool: Bool {
            malformedPoolCount > 0
        }
    }

    static let legacyV1CacheDefaultsKey = "codexQuotaCache.v1"
    static let cacheDefaultsKey = "codexQuotaCache.v2"
    static let maxOutputBytes = 1_048_576
    /// 持久化缓存最长保留 7 天，避免跨周陈旧数据无限驻留
    static let maxCachedSampleAge: TimeInterval = 7 * 86_400
    static let negativeBinaryCacheTTL: TimeInterval = 60
    static let loginNodeRetryInterval: TimeInterval = 300
    private static let binaryCacheLock = NSLock()
    private static var _cachedBinary: String?
    private static var binaryMissingUntil = Date.distantPast
    static var cachedBinary: String? {
        get { binaryCacheLock.lock(); defer { binaryCacheLock.unlock() }; return _cachedBinary }
        set { binaryCacheLock.lock(); defer { binaryCacheLock.unlock() }; _cachedBinary = newValue; if newValue != nil { binaryMissingUntil = .distantPast } }
    }
    private static let nodePathLock = NSLock()
    private static var cachedLoginNodeDir: String?
    private static var loginNodeProbeInFlight = false
    private static var loginNodeNextRetryAt = Date.distantPast
    /// 供测试注入自定义的登录 shell `node` 查找闭包；生产默认 `nil`（走 `loginShellWhich("node")`）
    static var loginShellNodeLookup: (() -> String?)? {
        get { nodePathLock.lock(); defer { nodePathLock.unlock() }; return _loginShellNodeLookup }
        set { nodePathLock.lock(); defer { nodePathLock.unlock() }; _loginShellNodeLookup = newValue }
    }
    private static var _loginShellNodeLookup: (() -> String?)?

    /// 供测试重置二进制与 node PATH 缓存
    static func resetCacheForTesting() {
        binaryCacheLock.lock()
        _cachedBinary = nil
        binaryMissingUntil = .distantPast
        binaryCacheLock.unlock()
        nodePathLock.lock()
        cachedLoginNodeDir = nil
        loginNodeProbeInFlight = false
        loginNodeNextRetryAt = .distantPast
        _loginShellNodeLookup = nil
        nodePathLock.unlock()
    }

    /// 参考 `steipete/CodexBar` 的 `PathBuilder.effectivePATH(purposes: [.rpc, .nodeTooling])`：
    /// macOS 通过访达 / `open` / 开机自启拉起 GUI 应用时，`PATH` 仅有 `/usr/bin:/bin:/usr/sbin:/sbin`，
    /// 而 Homebrew / npm / nvm / volta / fnm / bun / asdf / mise / MacPorts 安装的 `codex` 是 `#!/usr/bin/env node` 脚本；
    /// 必须把 `binary` 所在目录及常见 Node / CLI 工具目录注入子进程 `PATH`，避免 `/usr/bin/env node` 报 `exit 127`。
    /// - `allowLoginShellNodeLookup`：为 `true` 且常见目录均无 `node` 时，非阻塞在后台问登录 shell（绝不持锁等待，失败 5 分钟后可重试）；
    ///   `AgyQuotaSource` 传 `false`，只做纯目录拼接，绝不触发登录 shell 查询。
    static func effectivePATH(forBinary binary: String?,
                              base: [String: String] = ProcessInfo.processInfo.environment,
                              homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
                              allowLoginShellNodeLookup: Bool = true,
                              now: Date = Date()) -> String {
        let fm = FileManager.default
        var dirs: [String] = []
        func appendDir(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !dirs.contains(trimmed) else { return }
            dirs.append(trimmed)
        }

        if let binary, !binary.isEmpty {
            let url = URL(fileURLWithPath: binary)
            appendDir(url.deletingLastPathComponent().path)
            let resolved = url.resolvingSymlinksInPath()
            appendDir(resolved.deletingLastPathComponent().path)
        }

        let standardToolDirs = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
            "/opt/local/bin",
            "\(homeDir)/.volta/bin",
            "\(homeDir)/.bun/bin",
            "\(homeDir)/.local/bin",
            "\(homeDir)/.asdf/shims",
            "\(homeDir)/.local/share/mise/shims",
            "\(homeDir)/.fnm/aliases/default/bin",
            "\(homeDir)/Library/Application Support/fnm/aliases/default/bin"
        ]
        for d in standardToolDirs {
            appendDir(d)
        }

        // 兼容 NVM / mise 安装的 node（按版本号倒序取最新可用 bin 目录）
        for versionRoot in ["\(homeDir)/.nvm/versions/node", "\(homeDir)/.local/share/mise/installs/node"] {
            if let versions = try? fm.contentsOfDirectory(atPath: versionRoot) {
                for v in versions.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }) {
                    let candidate = "\(versionRoot)/\(v)/bin"
                    if fm.isExecutableFile(atPath: "\(candidate)/node") {
                        appendDir(candidate)
                        break
                    }
                }
            }
        }

        if let existingPATH = base["PATH"], !existingPATH.isEmpty {
            for part in existingPATH.split(separator: ":") {
                appendDir(String(part))
            }
        }
        for sys in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] {
            appendDir(sys)
        }

        // R3 修复：若目标是真实存在的原生可执行文件（非 `#!` 脚本包装器），无需为它额外拉起登录 shell 查找 node
        let binaryIsNativeExecutable: Bool = {
            guard let binary, !binary.isEmpty,
                  let fh = FileHandle(forReadingAtPath: binary) else { return false }
            defer { try? fh.close() }
            guard let head = try? fh.read(upToCount: 2), head.count == 2 else { return false }
            return !(head[0] == 0x23 && head[1] == 0x21) // '#' '!'
        }()

        // 若允许登录 shell 兜底且已知目录均无 node：仅读取已缓存目录，缺失时非阻塞后台探测（失败/超时后 5 分钟可重试，绝不持锁阻塞）
        if allowLoginShellNodeLookup {
            nodePathLock.lock()
            let cachedDir = cachedLoginNodeDir
            let customLookup = _loginShellNodeLookup
            let hasNodeInDirs = dirs.contains { fm.isExecutableFile(atPath: "\($0)/node") }
            let isTestOverride = (base["QUOTUM_CODEX_BIN"]?.isEmpty == false) || (base["QUOTUM_TEST_DEFAULTS_SUITE"]?.isEmpty == false)
            let allowProbe = (customLookup != nil) || (!binaryIsNativeExecutable && !hasNodeInDirs && !isTestOverride)
            let shouldSpawnProbe = (cachedDir == nil) && allowProbe && !loginNodeProbeInFlight && (now >= loginNodeNextRetryAt)
            if shouldSpawnProbe {
                loginNodeProbeInFlight = true
            }
            nodePathLock.unlock()

            if let cachedDir, !cachedDir.isEmpty {
                dirs.removeAll { $0 == cachedDir }
                dirs.insert(cachedDir, at: 0)
            }
            if shouldSpawnProbe {
                let probeStart = now
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .utility).async {
                    let foundNode = customLookup != nil ? customLookup!() : loginShellWhich("node")
                    let resolvedDir = foundNode.flatMap { raw -> String? in
                        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard t.hasPrefix("/") else { return nil }
                        return URL(fileURLWithPath: t).deletingLastPathComponent().path
                    }
                    nodePathLock.lock()
                    loginNodeProbeInFlight = false
                    if let resolvedDir, !resolvedDir.isEmpty {
                        cachedLoginNodeDir = resolvedDir
                        loginNodeNextRetryAt = .distantPast
                    } else {
                        loginNodeNextRetryAt = probeStart.addingTimeInterval(loginNodeRetryInterval)
                    }
                    nodePathLock.unlock()
                    sem.signal()
                }
                // R-a 优化：后台线程首次查 node 最多同步等 1 秒（绝不持锁、绝不阻塞主线程），让自定义 node 路径首次查询即可直接命中；超时则立即按已有目录继续
                if !Thread.isMainThread, sem.wait(timeout: .now() + 1.0) == .success {
                    nodePathLock.lock()
                    let freshDir = cachedLoginNodeDir
                    nodePathLock.unlock()
                    if let freshDir, !freshDir.isEmpty {
                        dirs.removeAll { $0 == freshDir }
                        dirs.insert(freshDir, at: 0)
                    }
                }
            }
        }

        return dirs.joined(separator: ":")
    }

    static func subprocessEnvironment(forBinary binary: String,
                                      base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env["NO_UPDATE_NOTIFIER"] = "1"
        env["PATH"] = effectivePATH(forBinary: binary, base: base)
        return env
    }

    /// 计算非敏感加盐账号摘要（仅用于检测本机 Codex 账号切换以自动清空旧账号缓存，绝不落盘原始标识或凭据）
    static func accountDigest(for rawAccountId: String?, store: UserDefaults = defaults) -> String? {
        guard let raw = rawAccountId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return saltedDigest(prefix: "codex-id", bytes: Array(raw.utf8), store: store)
    }

    private static func saltedDigest(prefix: String, bytes: [UInt8], store: UserDefaults = defaults) -> String {
        let salt: String
        if let s = store.string(forKey: "agyCacheSalt"), !s.isEmpty {
            salt = s
        } else {
            salt = UUID().uuidString
            store.set(salt, forKey: "agyCacheSalt")
        }
        var hash: UInt64 = 14695981039346656037
        for b in (salt + "|" + prefix + "|").utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        for b in bytes {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return String(format: "%016llx", hash)
    }

    /// 判断当前运行环境是否启用本机 `auth.json` 登录态校验（生产环境或显式指定 `QUOTUM_CODEX_AUTH_FILE` 时启用；无测试 auth 文件的纯隔离单测跳过宿主机文件）。
    static func isAuthFileCheckActive(env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if let override = env["QUOTUM_CODEX_AUTH_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return true
        }
        if let binOverride = env["QUOTUM_CODEX_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !binOverride.isEmpty {
            return false
        }
        if let testSuite = env["QUOTUM_TEST_DEFAULTS_SUITE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !testSuite.isEmpty {
            return false
        }
        return true
    }

    /// 仅解析本机 `~/.codex/auth.json`（或 `CODEX_HOME/auth.json`）中稳定的 `tokens.account_id` 字段并计算加盐摘要（B1 修复）：
    /// - 不对整文件算指纹，避免 Codex 刷新 `access_token` / `last_refresh` 时误判换号清空缓存；
    /// - 找不到该字段（文件不存在、钥匙串存储、API Key 登录或解析失败）一律返回 `nil`（表示“未知”，不视为退登）。
    static func authFileDigest(store: UserDefaults = defaults,
                               env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard isAuthFileCheckActive(env: env) else { return nil }
        let authURL: URL = {
            if let override = env["QUOTUM_CODEX_AUTH_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
                return URL(fileURLWithPath: override)
            }
            if let codexHome = env["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !codexHome.isEmpty {
                return URL(fileURLWithPath: codexHome, isDirectory: true).appendingPathComponent("auth.json")
            }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/auth.json")
        }()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: authURL.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0, size <= 131_072,
              let data = try? Data(contentsOf: authURL), !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let rawAccountId = (tokens["account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawAccountId.isEmpty else {
            return nil
        }
        return saltedDigest(prefix: "codex-auth-acct", bytes: Array(rawAccountId.utf8), store: store)
    }

    /// 找 codex 程序：测试覆盖 → 缓存 / 60 秒缺失负缓存（手动刷新传 `ignoreNegativeCache: true` 跳过）→ PATH → Homebrew/usr-local 正式版 → 登录 shell → ChatGPT.app 内嵌兜底
    static func findBinary(now: Date = Date(),
                           env: [String: String] = ProcessInfo.processInfo.environment,
                           ignoreNegativeCache: Bool = false,
                           isExecutable: ((String) -> Bool)? = nil,
                           shellLookup: (() -> String?)? = nil) -> String? {
        let fm = FileManager.default
        let checkExec = isExecutable ?? { fm.isExecutableFile(atPath: $0) }
        if let o = env["QUOTUM_CODEX_BIN"] {
            let trimmed = o.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!trimmed.isEmpty && checkExec(trimmed)) ? trimmed : nil
        }
        let cachedState: (path: String?, negCached: Bool) = {
            binaryCacheLock.lock()
            defer { binaryCacheLock.unlock() }
            if let c = _cachedBinary, checkExec(c) { return (c, false) }
            _cachedBinary = nil
            return (nil, !ignoreNegativeCache && now < binaryMissingUntil)
        }()
        if let path = cachedState.path { return path }
        if cachedState.negCached { return nil }

        let found = resolveBinary(
            env: env,
            homeDir: fm.homeDirectoryForCurrentUser.path,
            isExecutable: checkExec,
            shellLookup: shellLookup ?? { loginShellWhich("codex") }
        )
        binaryCacheLock.lock()
        if let found {
            _cachedBinary = found
            binaryMissingUntil = .distantPast
        } else {
            _cachedBinary = nil
            binaryMissingUntil = now.addingTimeInterval(negativeBinaryCacheTTL)
        }
        binaryCacheLock.unlock()
        return found
    }

    /// 可单元测试的二进制查找顺序实现：优先 PATH / Homebrew / `/usr/local/bin/codex` 正式版，最后兜底 ChatGPT.app 内嵌版。
    static func resolveBinary(env: [String: String] = ProcessInfo.processInfo.environment,
                              homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
                              isExecutable: (String) -> Bool,
                              shellLookup: () -> String?) -> String? {
        if let override = env["QUOTUM_CODEX_BIN"] {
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

    /// 严格无损正整数解析（实时 JSON 解析与 v2 缓存恢复共用）：
    /// - 拒绝 `Bool` / `CFBoolean`、`0`、负数、`NaN`/`Inf`、超界值及任何非整数小数（含高精度十进制小数如 `10080.0000000000000001`，绝不先转 `Double` 导致 53-bit 精度丢失）；
    /// - 仅接受精确正整数（`Int`、无小数部分的 `Decimal` / `NSDecimalNumber`、整数型 `CFNumber` 或无小数部分的有限正浮点数 `Int(exactly:)`）。
    static func strictPositiveInt(_ value: Any?) -> Int? {
        guard let value else { return nil }
        if type(of: value) == Bool.self { return nil }
        if type(of: value) == Int.self, let i = value as? Int {
            return i > 0 ? i : nil
        }

        func exactPositiveInt(from decimal: Decimal) -> Int? {
            var dec = decimal
            guard !dec.isNaN, dec.isFinite, dec > 0, dec <= Decimal(Int.max) else { return nil }
            var rounded = Decimal()
            NSDecimalRound(&rounded, &dec, 0, .plain)
            guard rounded == dec else { return nil }
            let str = NSDecimalString(&rounded, nil)
            guard let exact = Int(str), exact > 0, Decimal(exact) == dec else { return nil }
            return exact
        }

        if let dec = value as? Decimal {
            return exactPositiveInt(from: dec)
        }
        if let decNum = value as? NSDecimalNumber {
            guard CFGetTypeID(decNum as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
            return exactPositiveInt(from: decNum.decimalValue)
        }
        if let num = value as? NSNumber {
            guard CFGetTypeID(num as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
            if CFGetTypeID(num) == CFNumberGetTypeID(), !CFNumberIsFloatType(num) {
                var v: Int64 = 0
                if CFNumberGetValue(num, .sInt64Type, &v), v > 0, let exact = Int(exactly: v) {
                    return exact
                }
                return nil
            }
            let d = num.doubleValue
            guard d.isFinite, d > 0, d.rounded(.towardZero) == d, d <= Double(Int.max),
                  let exact = Int(exactly: d), exact > 0 else {
                return nil
            }
            return exact
        }
        return nil
    }

    /// 从 Codex rateLimits 响应中按真实时长严格精确提取窗口：
    /// - `fiveHour` 严格仅匹配 300 分钟窗口；
    /// - `weekly` 严格仅匹配 10080 分钟（7 天）周窗口；
    /// - 其余一切时长（包括 240 / 360 / 9900 / 10260 / 60 / 1440 / 20160 或未知/非整数时长）全部放入 `others`，按真实时长动态展示，绝不冒充「5 小时 / 本周」；
    /// - `usedPercent` 统一夹紧到 `[0, 100]`。
    static func extractWindows(from rateLimits: [String: Any]) -> ExtractedWindows {
        let maxValidEpochSec = PowertoolsQuotaCache.maxValidEpochMs / 1000.0
        func parsePool(_ raw: [String: Any]) -> WindowReading? {
            guard let usedNum = raw["usedPercent"] as? NSNumber,
                  CFGetTypeID(usedNum) != CFBooleanGetTypeID(),
                  usedNum.doubleValue.isFinite else { return nil }
            let clampedUsed = max(0.0, min(100.0, usedNum.doubleValue))
            let remaining = max(0.0, min(1.0, (100.0 - clampedUsed) / 100.0))
            let mins = strictPositiveInt(raw["windowDurationMins"])
            let reset = (raw["resetsAt"] as? NSNumber).flatMap { n -> Date? in
                guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
                let d = n.doubleValue
                return (d.isFinite && d > 0 && d <= maxValidEpochSec) ? Date(timeIntervalSince1970: d) : nil
            }
            return WindowReading(usedPercent: clampedUsed, remaining: remaining, resetsAt: reset, windowDurationMins: mins)
        }

        let orderedKeys = ["primary", "secondary"]
        var parsedPools: [(index: Int, reading: WindowReading)] = []
        var malformedPoolCount = 0
        var malformedFiveHour = false
        var malformedWeekly = false
        for (idx, key) in orderedKeys.enumerated() {
            if let dict = rateLimits[key] as? [String: Any] {
                if let reading = parsePool(dict) {
                    parsedPools.append((idx, reading))
                } else {
                    // R-02 修复：记录存在但字段损坏的窗口对象，防止将其误判为「该套餐无此窗口」并持久化隐藏
                    malformedPoolCount += 1
                    let mins = strictPositiveInt(dict["windowDurationMins"])
                    if mins == MenuQuotaWindow.fiveHourDurationMins { malformedFiveHour = true }
                    if mins == MenuQuotaWindow.weeklyDurationMins { malformedWeekly = true }
                }
            }
        }
        guard !parsedPools.isEmpty else {
            return ExtractedWindows(
                fiveHour: nil,
                weekly: nil,
                others: [],
                malformedPoolCount: malformedPoolCount,
                malformedFiveHour: malformedFiveHour,
                malformedWeekly: malformedWeekly
            )
        }

        let fiveMatch = parsedPools.first(where: { $0.reading.windowDurationMins == MenuQuotaWindow.fiveHourDurationMins })
        let weeklyMatch = parsedPools.first(where: {
            $0.index != fiveMatch?.index && $0.reading.windowDurationMins == MenuQuotaWindow.weeklyDurationMins
        })

        let usedIndices = Set([fiveMatch?.index, weeklyMatch?.index].compactMap { $0 })
        let others = parsedPools
            .filter { !usedIndices.contains($0.index) }
            .map(\.reading)

        return ExtractedWindows(
            fiveHour: fiveMatch?.reading,
            weekly: weeklyMatch?.reading,
            others: others,
            malformedPoolCount: malformedPoolCount,
            malformedFiveHour: malformedFiveHour,
            malformedWeekly: malformedWeekly
        )
    }

    /// 跨重启持久化缓存 v2（仅存数值、经校验的真实时长与时间戳，绝不存账号标识或凭据；顺带清理旧版 v1 无时长缓存）。
    static func saveCachedReadings(fiveHour: MenuQuotaReading?,
                                   weekly: MenuQuotaReading?,
                                   extras: [CodexExtraReading] = [],
                                   notReportedWindows: Set<MenuQuotaWindow> = [],
                                   accountDigest: String? = nil,
                                   authDigest: String? = nil,
                                   store: UserDefaults = defaults,
                                   now: Date = Date()) {
        if store.object(forKey: legacyV1CacheDefaultsKey) != nil {
            store.removeObject(forKey: legacyV1CacheDefaultsKey)
        }
        var winPayload: [String: [String: Any]] = [:]
        var encodedExtras: [[String: Any]] = []
        func encode(_ r: MenuQuotaReading?, durationOverride: Int? = nil) -> [String: Any]? {
            guard let r, r.remaining.isFinite, r.sampledAt <= now.addingTimeInterval(60) else { return nil }
            var dict: [String: Any] = [
                "remaining": max(0.0, min(1.0, r.remaining)),
                "sampledAt": r.sampledAt.timeIntervalSince1970
            ]
            if let reset = r.resetsAt {
                dict["resetsAt"] = reset.timeIntervalSince1970
            }
            if let mins = durationOverride ?? r.windowDurationMins, mins > 0 {
                dict["windowDurationMins"] = mins
            }
            if r.rolledOverFromReset {
                dict["rolledOver"] = true
            }
            if r.blockedByWeeklyLimit {
                dict["blockedByWeekly"] = true
            }
            return dict
        }
        if let f = fiveHour, let mins = f.windowDurationMins, mins > 0 {
            if mins == MenuQuotaWindow.fiveHourDurationMins {
                if let encoded = encode(f, durationOverride: mins) {
                    winPayload["fiveHour"] = encoded
                }
            } else if let encoded = encode(f, durationOverride: mins) {
                encodedExtras.append(encoded)
            }
        }
        if let w = weekly, let mins = w.windowDurationMins, mins > 0 {
            if mins == MenuQuotaWindow.weeklyDurationMins {
                if let encoded = encode(w, durationOverride: mins) {
                    winPayload["weekly"] = encoded
                }
            } else if let encoded = encode(w, durationOverride: mins) {
                encodedExtras.append(encoded)
            }
        }
        encodedExtras.append(contentsOf: extras.compactMap { encode($0.reading, durationOverride: $0.durationMins) })

        if winPayload.isEmpty && encodedExtras.isEmpty {
            store.removeObject(forKey: cacheDefaultsKey)
            return
        }
        var payload: [String: Any] = ["version": 2, "windowStructureVersion": 3, "windows": winPayload]
        if !encodedExtras.isEmpty {
            payload["others"] = encodedExtras
        }
        let encodedNotReported: [String] = notReportedWindows.compactMap { w in
            switch w {
            case .codexFiveHour: return "fiveHour"
            case .codexWeekly: return "weekly"
            default: return nil
            }
        }.sorted()
        if !encodedNotReported.isEmpty {
            payload["notReported"] = encodedNotReported
        }
        if let accountDigest, !accountDigest.isEmpty {
            payload["accountDigest"] = accountDigest
        }
        if let authDigest, !authDigest.isEmpty {
            payload["authDigest"] = authDigest
            payload["authDigestVersion"] = 2
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            store.set(data, forKey: cacheDefaultsKey)
        }
    }

    static func loadCachedState(store: UserDefaults = defaults,
                                now: Date = Date()) -> (windows: [MenuQuotaWindow: MenuQuotaReading], extras: [CodexExtraReading], notReported: Set<MenuQuotaWindow>, accountDigest: String?, authDigest: String?) {
        // 冷启动遇到旧版无验证时长的 v1 缓存直接忽略并清理，绝不恢复进「5 小时 / 本周」固定槽位
        if store.object(forKey: legacyV1CacheDefaultsKey) != nil {
            store.removeObject(forKey: legacyV1CacheDefaultsKey)
        }
        guard let data = store.data(forKey: cacheDefaultsKey),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              strictPositiveInt(root["version"]) == 2 else { return ([:], [], [], nil, nil) }
        let cachedDigest = (root["accountDigest"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // 兼容升级：仅识别带 `authDigestVersion == 2` 的稳定 account_id 指纹；旧版整文件指纹按未知（nil）处理，首次成功查询后平滑覆盖
        let cachedAuthDigest: String? = (strictPositiveInt(root["authDigestVersion"]) == 2)
            ? (root["authDigest"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            : nil
        let maxValidEpochSec = PowertoolsQuotaCache.maxValidEpochMs / 1000.0
        func decode(_ item: [String: Any]?) -> MenuQuotaReading? {
            guard let item,
                  let remNum = item["remaining"] as? NSNumber,
                  CFGetTypeID(remNum) != CFBooleanGetTypeID(),
                  remNum.doubleValue.isFinite,
                  let sampledNum = item["sampledAt"] as? NSNumber,
                  CFGetTypeID(sampledNum) != CFBooleanGetTypeID(),
                  sampledNum.doubleValue.isFinite,
                  sampledNum.doubleValue > 0, sampledNum.doubleValue <= maxValidEpochSec else { return nil }
            let rawRem = remNum.doubleValue
            let sampledEpoch = sampledNum.doubleValue
            let sampledAt = Date(timeIntervalSince1970: sampledEpoch)
            guard sampledAt <= now.addingTimeInterval(60),
                  now.timeIntervalSince(sampledAt) <= maxCachedSampleAge else { return nil }
            var resetsAt: Date? = nil
            if let rawReset = item["resetsAt"] as? NSNumber, CFGetTypeID(rawReset) != CFBooleanGetTypeID() {
                let d = rawReset.doubleValue
                guard d.isFinite, d > 0, d <= maxValidEpochSec else { return nil }
                resetsAt = Date(timeIntervalSince1970: d)
            }
            let mins = strictPositiveInt(item["windowDurationMins"])
            let rolled = (item["rolledOver"] as? Bool) ?? false
            let blockedByWeekly = (item["blockedByWeekly"] as? Bool) ?? false
            let reading = MenuQuotaReading(
                remaining: max(0.0, min(1.0, rawRem)),
                resetsAt: resetsAt,
                sampledAt: sampledAt,
                stale: true,
                windowDurationMins: mins,
                rolledOverFromReset: rolled,
                blockedByWeeklyLimit: blockedByWeekly
            )
            return reading.rolledOver(now: now)
        }
        var out: [MenuQuotaWindow: MenuQuotaReading] = [:]
        var extras: [CodexExtraReading] = []
        if let windows = root["windows"] as? [String: [String: Any]] {
            if let f = decode(windows["fiveHour"]), let m = f.windowDurationMins {
                if m == MenuQuotaWindow.fiveHourDurationMins {
                    out[.codexFiveHour] = f
                } else {
                    extras.append(CodexExtraReading(durationMins: m, reading: f))
                }
            }
            if let w = decode(windows["weekly"]), let m = w.windowDurationMins {
                if m == MenuQuotaWindow.weeklyDurationMins {
                    out[.codexWeekly] = w
                } else {
                    extras.append(CodexExtraReading(durationMins: m, reading: w))
                }
            }
        }
        if let rawOthers = root["others"] as? [[String: Any]] {
            for item in rawOthers {
                if let r = decode(item) {
                    extras.append(CodexExtraReading(durationMins: r.windowDurationMins, reading: r))
                }
            }
        }
        // R-04 修复：旧版 v2 缓存（无 windowStructureVersion >= 3）在周额度归零时可能为无 5h 套餐合成过无标记的假 5h 0% 读数；
        // 若检测到未标记 blockedByWeekly 的 0% 5h 与 0% 周共享同一重置点，保守丢弃该未证实的 5h 样本等待首次实时回包确认。
        let hasV3Structure = (strictPositiveInt(root["windowStructureVersion"]) ?? 0) >= 3
        if !hasV3Structure,
           let f = out[.codexFiveHour],
           let w = out[.codexWeekly],
           !f.blockedByWeeklyLimit,
           !f.rolledOverFromReset,
           !w.rolledOverFromReset,
           f.remaining <= 0,
           w.remaining <= 0,
           f.resetsAt == w.resetsAt {
            out[.codexFiveHour] = nil
        }
        // R-03 修复：若所有持久化额度样本均已超过 7 天过期或为空，必须同步丢弃 notReported 隐藏标记，防止仅非常规周期套餐冷启动出现空 GPT 区域
        guard !out.isEmpty || !extras.isEmpty else {
            return ([:], [], [], cachedDigest, cachedAuthDigest)
        }
        var notReported: Set<MenuQuotaWindow> = []
        if let rawNotReported = root["notReported"] as? [String] {
            for key in rawNotReported {
                if key == "fiveHour", out[.codexFiveHour] == nil { notReported.insert(.codexFiveHour) }
                if key == "weekly", out[.codexWeekly] == nil { notReported.insert(.codexWeekly) }
            }
        }
        return (out, extras, notReported, cachedDigest, cachedAuthDigest)
    }

    static func loadCachedReadings(store: UserDefaults = defaults,
                                   now: Date = Date()) -> [MenuQuotaWindow: MenuQuotaReading] {
        loadCachedState(store: store, now: now).windows
    }

    /// R1 / S-c 修复：仅匹配明确的“需要登录”短语或 HTTP/状态码 401 组合（杜绝单独 `auth`/`login`/`401ms` 等误判清缓存）。
    static func isExplicitAuthRequiredMessage(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return false }
        let low = raw.lowercased()
        if low.contains("authentication required")
            || low.contains("not logged in")
            || low.contains("login required")
            || low.contains("unauthorized")
            || low.contains("unauthenticated") {
            return true
        }
        return low.contains("http 401")
            || low.contains("http/1.1 401")
            || low.contains("http/2 401")
            || low.contains("status 401")
            || low.contains("status: 401")
            || low.contains("status=401")
            || low.contains("statuscode 401")
            || low.contains("status_code: 401")
            || low.contains("code 401")
            || low.contains("code: 401")
    }

    /// 仅在内存中将错误与子进程 stderr 归纳为固定白名单错误枚举，绝不透传或落盘任何原始文本。
    /// R1 修复：分类顺序严格为 超时 → 断网 → 明确需要登录 → 其他，防止“刷新令牌时断网/超时”被误判为退登。
    static func classifyErrorCategory(error: String?,
                                      stderr: String = "",
                                      exitCode: Int32? = nil) -> SubprocessErrorCategory {
        let low = ((error ?? "") + " " + stderr).lowercased()
        if low.contains("超时") || low.contains("timeout") || low.contains("timed out")
            || low.contains("etimedout") || low.contains("deadline") {
            return .processTimeout
        }
        if low.contains("offline") || low.contains("network") || low.contains("dns")
            || low.contains("enotfound") || low.contains("eai_again")
            || low.contains("econnrefused") || low.contains("econnreset")
            || low.contains("ehostunreach") || low.contains("enetunreach")
            || low.contains("connection refused") || low.contains("connection reset")
            || low.contains("could not resolve") || low.contains("failed to connect")
            || low.contains("unable to connect") || low.contains("socket hang up")
            || low.contains("fetch failed") || low.contains("no internet")
            || low.contains("tls") || low.contains("ssl") {
            return .codexOffline
        }
        if isExplicitAuthRequiredMessage(low) {
            return .codexAuthRequired
        }
        if low.contains("method not found") || low.contains("not supported") || low.contains("unsupported") {
            return .codexMethodUnsupported
        }
        if low.contains("没找到 codex") {
            return .codexBinaryMissing
        }
        if low.contains("enoent") || low.contains("no such file") || low.contains("command not found") {
            return (exitCode != nil) ? .processLaunchFailed : .codexBinaryMissing
        }
        if low.contains("没给额度") || low.contains("empty_windows") {
            return .codexEmptyWindows
        }
        if low.contains("起不来 codex") {
            return .processLaunchFailed
        }
        if low.contains("提前退出") || (exitCode != nil && exitCode != 0) {
            return .nonzeroExit
        }
        return .unknownError
    }

    static func humanErrorMessage(for category: SubprocessErrorCategory) -> String {
        switch category {
        case .codexAuthRequired: return "需先登录本机 Codex"
        case .codexBinaryMissing: return "未找到本机 Codex"
        case .processTimeout: return "本机 Codex 响应超时"
        case .codexOffline: return "本机 Codex 网络未连接"
        case .codexMethodUnsupported: return "当前本机 Codex 版本不支持额度查询"
        case .codexEmptyWindows: return "未获取到有效额度窗口"
        case .processLaunchFailed: return "无法启动本机 Codex"
        case .nonzeroExit: return "本机 Codex 异常退出"
        default: return "本机 Codex 暂不可用"
        }
    }

    /// 把原始错误归纳为面向用户的简短中文提示，不暴露裸英文报错。
    static func humanErrorMessage(from rawError: String?, category: SubprocessErrorCategory? = nil) -> String {
        let resolved = category ?? classifyErrorCategory(error: rawError)
        return humanErrorMessage(for: resolved)
    }

    /// 先 SIGTERM，2 秒后复核进程启动时间再 SIGKILL（连同衍生后代一并清理，防止包装器异常退出后残留孤儿进程或 PID 复用误杀）
    static func terminateWithFallback(_ p: Process) {
        guard p.isRunning else { return }
        let pid = p.processIdentifier
        let expectedRootStart = AgyQuotaSource.processStartTimestamp(pid: pid)
        var trackedDescendants: [pid_t: UInt64] = [:]
        for d in AgyQuotaSource.descendantPIDs(of: pid) {
            if let st = AgyQuotaSource.processStartTimestamp(pid: d) {
                trackedDescendants[d] = st
                _ = kill(d, SIGTERM)
            }
        }
        p.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if p.isRunning, let expectedRootStart,
               let cur = AgyQuotaSource.processStartTimestamp(pid: pid), cur == expectedRootStart {
                _ = kill(pid, SIGKILL)
            }
            for (d, expectedStart) in trackedDescendants {
                if let cur = AgyQuotaSource.processStartTimestamp(pid: d), cur == expectedStart {
                    _ = kill(d, SIGKILL)
                }
            }
        }
    }

    /// GUI 程序的 PATH 不全（npm / nvm 装的找不到），通过非阻塞受限管道问一次登录 shell（R3/R5 修复：非交互环境 + 安全工作目录 + 输出上限 + 3 秒硬超时）
    static func loginShellWhich(_ name: String) -> String? {
        let sem = DispatchSemaphore(value: 0)
        var resolved: String?
        AgyQuotaSource.runBounded(
            executable: "/bin/zsh",
            arguments: ["-lc", "command -v \(name)"],
            timeout: 3.0,
            maxBytes: 64 * 1024,
            environment: AgyQuotaSource.sanitizedShellProbeEnvironment(),
            currentDirectoryURL: FileManager.default.temporaryDirectory
        ) { res in
            if res.error == nil, res.exitCode == 0 {
                let s = String(decoding: res.data, as: UTF8.self)
                    .split(separator: "\n")
                    .last
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                if s.hasPrefix("/") { resolved = s }
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 4.0)
        return resolved
    }

    struct LiveQueryResult {
        let rateLimits: [String: Any]?
        let accountId: String?
        let error: String?
        let errorCategory: SubprocessErrorCategory?
        /// 仅当 JSON-RPC 错误消息本身明确返回“需要登录”时为 `true`（仅 stderr 命中时为 `false`，用于保护缓存不被误清）
        let rpcAuthRequired: Bool
        let exitCode: Int32?
        let durationMs: Int
    }

    /// 问一次额度。done 在后台线程调用且只调一次：(rateLimits, error, 毫秒)
    static func queryLive(binary: String, timeout: TimeInterval = 15, done: @escaping ([String: Any]?, String?, Int) -> Void) {
        queryLiveResult(binary: binary, timeout: timeout) { res in
            done(res.rateLimits, res.error, res.durationMs)
        }
    }

    /// 兼容原有 6 参数回调签名
    static func queryLiveDetailed(binary: String,
                                  timeout: TimeInterval = 15,
                                  done: @escaping ([String: Any]?, String?, String?, SubprocessErrorCategory?, Int32?, Int) -> Void) {
        queryLiveResult(binary: binary, timeout: timeout) { res in
            done(res.rateLimits, res.accountId, res.error, res.errorCategory, res.exitCode, res.durationMs)
        }
    }

    /// 带纯白名单错误分类、RPC 明确退登标志与非敏感账号摘要的完整查询入口：
    /// - B5 修复：仅在 `p.run()` 真正成功（`processLaunched == true`）后才访问 `p.isRunning` / `p.terminationStatus`；
    /// - R1 修复：区分 JSON-RPC 错误消息与仅 stderr 噪声，只有前者明确命中退登才置 `rpcAuthRequired = true`；
    /// - R4 修复：所有 stdin 写入与关闭均在 `lock` 内串行执行，杜绝与超时关闭发生 fd 竞态；
    /// - R5 修复：stdout 缓冲区严格限制 `maxOutputBytes` 上限。
    static func queryLiveResult(binary: String,
                                timeout: TimeInterval = 15,
                                done: @escaping (LiveQueryResult) -> Void) {
        let started = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["app-server"]
        p.environment = subprocessEnvironment(forBinary: binary)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = errPipe
        let lock = NSLock()
        var finished = false
        var processLaunched = false
        var stdinClosed = false
        var sentRateLimitsRead = false
        var totalStdoutBytes = 0
        var buffer = Data()
        var errBuffer = Data()

        let sendLocked = { (o: [String: Any]) in
            guard !finished, !stdinClosed,
                  let d = try? JSONSerialization.data(withJSONObject: o) else { return }
            try? inPipe.fileHandleForWriting.write(contentsOf: d + Data([0x0A]))
        }

        func finish(_ rl: [String: Any]?, _ rawAccountId: String?, _ err: String?, fromRpcError: Bool = false) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let wasLaunched = processLaunched
            let capturedErr = errBuffer
            if !stdinClosed {
                stdinClosed = true
                try? inPipe.fileHandleForWriting.close()
            }
            lock.unlock()
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let exitCode: Int32?
            if wasLaunched {
                exitCode = p.isRunning ? nil : p.terminationStatus
                if p.isRunning { terminateWithFallback(p) }
            } else {
                exitCode = nil
            }
            let rawErrText = String(decoding: capturedErr, as: UTF8.self)
            let category: SubprocessErrorCategory? = (rl == nil)
                ? classifyErrorCategory(error: err, stderr: rawErrText, exitCode: exitCode)
                : nil
            let rpcAuthRequired = (rl == nil)
                && fromRpcError
                && (category == .codexAuthRequired)
                && isExplicitAuthRequiredMessage(err)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            done(LiveQueryResult(
                rateLimits: rl,
                accountId: rawAccountId,
                error: err,
                errorCategory: category,
                rpcAuthRequired: rpcAuthRequired,
                exitCode: exitCode,
                durationMs: ms
            ))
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
            if chunk.isEmpty { finish(nil, nil, "Codex 服务提前退出"); return }
            lock.lock()
            totalStdoutBytes += chunk.count
            if totalStdoutBytes > maxOutputBytes || buffer.count + chunk.count > maxOutputBytes {
                lock.unlock()
                finish(nil, nil, "Codex 输出超出上限")
                return
            }
            buffer.append(chunk)
            var initErrorMsg: String?
            var matchedLine: Data?
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let msgId = msg["id"] as? Int else { continue }
                if msgId == 1 {
                    if let e = msg["error"] as? [String: Any] {
                        initErrorMsg = (e["message"] as? String) ?? "Codex 初始化失败"
                        break
                    } else if !sentRateLimitsRead {
                        sentRateLimitsRead = true
                        sendLocked(["method": "initialized"])
                        sendLocked(["id": 2, "method": "account/rateLimits/read"])
                    }
                } else if msgId == 2 {
                    matchedLine = line
                    break
                }
            }
            lock.unlock()
            if let initErrorMsg {
                finish(nil, nil, initErrorMsg, fromRpcError: true)
                return
            }
            if let line = matchedLine,
               let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                if let e = msg["error"] as? [String: Any] {
                    finish(nil, nil, e["message"] as? String ?? "Codex 服务返回错误", fromRpcError: true)
                    return
                }
                let r = msg["result"] as? [String: Any]
                let acctObj = r?["account"] as? [String: Any]
                let acctId = (r?["accountId"] as? String)
                    ?? (acctObj?["id"] as? String)
                    ?? (acctObj?["accountId"] as? String)
                    ?? (acctObj?["email"] as? String)
                    ?? (r?["userId"] as? String)
                    ?? (r?["email"] as? String)
                let rl = (r?["rateLimitsByLimitId"] as? [String: Any])?["codex"] as? [String: Any] ?? r?["rateLimits"] as? [String: Any]
                finish(rl, acctId, rl == nil ? "Codex 服务没给额度" : nil); return
            }
        }
        lock.lock()
        do {
            try p.run()
            processLaunched = true
            sendLocked(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "quotum", "version": "2"]]])
            lock.unlock()
        } catch {
            lock.unlock()
            finish(nil, nil, "起不来 Codex")
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil, nil, "超时（\(Int(timeout)) 秒没回）") }
    }

    /// 运行状态里的简写：按真实周期展示（如 5 小时已用 3%，本周已用 40%，24 小时已用 60%）
    static func brief(_ rl: [String: Any]) -> String {
        ["primary", "secondary"].compactMap { k -> String? in
            guard let w = rl[k] as? [String: Any],
                  let u = w["usedPercent"] as? NSNumber,
                  CFGetTypeID(u) != CFBooleanGetTypeID(),
                  u.doubleValue.isFinite else { return nil }
            let clamped = max(0.0, min(100.0, u.doubleValue))
            let mins = strictPositiveInt(w["windowDurationMins"]) ?? 0
            let label = MenuQuotaWindow.formatDurationLabel(minutes: mins)
            return "\(label)已用 \(Int(clamped.rounded()))%"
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
