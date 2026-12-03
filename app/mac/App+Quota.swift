import Carbon
import Cocoa
import ServiceManagement
import WebKit

extension App {
    // MARK: GPT 额度（可选，默认关）：什么时候拿、从哪拿（来源见 CodexQuotaSource / Sub2WeeklyQuota）
    enum CodexWhy { case now, turnEnd, tick }

    /// 打开额度显示 / 页面就绪：马上问；Codex 回完一轮：隔 20 秒以上才问；定时：见 codexTickDue。
    /// 桌宠隐藏时菜单栏仍显示额度，屏幕休眠期间暂停定时查询。
    func refreshCodexQuota(_ why: CodexWhy) {
        guard defaults.bool(forKey: "gptQuota"), !codexInFlight else { return }
        if why == .tick && screensAsleep { return }
        let since = Date().timeIntervalSince(codexLiveAt)
        let askLive: Bool
        switch why {
        case .now: askLive = true
        case .turnEnd: askLive = since >= 20
        case .tick: askLive = Self.codexTickDue(since: since, busyAgo: codexBusyAt.map { Date().timeIntervalSince($0) })
        }
        if !askLive { return }
        codexLiveAt = Date()
        codexInFlight = true
        codexRequestGen &+= 1
        let gen = codexRequestGen
        if let host = defaults.string(forKey: "sub2QuotaHost") {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let snapshot = Sub2WeeklyQuota.readWindows(host: host)
                DispatchQueue.main.async { self?.applySub2Quota(snapshot, host: host, gen: gen) }
            }
            return
        }
        // 找程序可能要起一次登录 shell，放到后台，别卡住桌宠。程序被更新挪走的话 findBinary 下次会发现路径不在、重新找
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let finish = { (rl: [String: Any]?, err: String?, ms: Int) in
                DispatchQueue.main.async {
                    self?.applyCodex(rateLimits: rl, error: err, ms: ms, gen: gen)
                }
            }
            guard let bin = CodexQuotaSource.findBinary() else { finish(nil, "没找到 codex 程序", 0); return }
            CodexQuotaSource.queryLive(binary: bin, done: finish)
        }
    }

    func applySub2Quota(_ incoming: Sub2QuotaSnapshot?, host: String, gen: UInt64, now: Date = Date()) {
        codexInFlight = false
        defer { consumePendingCodexFollowUp() }
        guard codexRequestGen == gen,
              defaults.bool(forKey: "gptQuota"),
              defaults.string(forKey: "sub2QuotaHost") == host else { return }

        func reconcileWindow(
            sample: Sub2WeeklyQuota?,
            cacheKey: String,
            legacyKey: String?,
            pendingMap: inout [String: Sub2WeeklyQuota],
            label: String
        ) -> (latest: Sub2WeeklyQuota?, warning: String?) {
            var latest = defaults.string(forKey: cacheKey).flatMap(Sub2WeeklyQuota.init(row:))
            if latest == nil, let legacyKey,
               let legacy = defaults.string(forKey: legacyKey).flatMap(Sub2WeeklyQuota.init(row:)),
               legacy.used > 0 {
                latest = legacy
            }
            var warning: String? = "暂未取得有效\(label)额度"
            if let sample, sample.sampledAt >= (latest?.sampledAt ?? .distantPast),
               sample.sampledAt <= now.addingTimeInterval(60), sample.resetsAt > now {
                let pending = pendingMap[host]
                if sample.needsConfirmation(after: latest, pending: pending) {
                    if sample.sampledAt > (pending?.sampledAt ?? .distantPast) {
                        appLog("sub2 \(label)额度待确认：已用 \(sample.used)%，采样 \(Self.hm(sample.sampledAt))")
                        pendingMap[host] = sample
                    }
                    warning = "等上游确认额度"
                } else {
                    pendingMap[host] = nil
                    latest = sample
                    defaults.set(sample.cacheRow, forKey: cacheKey)
                    defaults.set(now, forKey: "sub2QuotaCheckedAt")
                    warning = nil
                }
            }
            return (latest, warning)
        }

        let fiveRes = reconcileWindow(
            sample: incoming?.fiveHour,
            cacheKey: "sub2FiveHourVerified." + host,
            legacyKey: nil,
            pendingMap: &sub2PendingFiveHour,
            label: "5小时"
        )
        let weekRes = reconcileWindow(
            sample: incoming?.weekly,
            cacheKey: "sub2WeeklyVerified." + host,
            legacyKey: "sub2WeeklyQuota." + host,
            pendingMap: &sub2Pending,
            label: "周"
        )

        func windowUpdate(_ window: MenuQuotaWindow, res: (latest: Sub2WeeklyQuota?, warning: String?)) -> (MenuQuotaWindow, Double?, Date?, Date, Bool) {
            // 没有可用样本：保留已有读数（标「上次」），绝不清空成 --
            guard let sample = res.latest else {
                return (window, nil, nil, now, true)
            }
            // Sub2 只在有流量时更新样本：过了重置时刻由 updateMenuQuotas 统一回满为 100%（待确认），不再清空
            let pct = Sub2WeeklyQuota.displayPercent(for: sample)
            let stale = res.warning != nil || sample.resetsAt <= now || now.timeIntervalSince(sample.sampledAt) > 900
            return (window, Double(pct) / 100.0, sample.resetsAt, sample.sampledAt, stale)
        }

        updateMenuQuotas([
            windowUpdate(.codexFiveHour, res: fiveRes),
            windowUpdate(.codexWeekly, res: weekRes)
        ], now: now)

        let badge = Sub2WeeklyQuota.badge(
            fiveHour: fiveRes.latest,
            weekly: weekRes.latest,
            fiveWarning: fiveRes.warning,
            weeklyWarning: weekRes.warning,
            now: now
        )
        codexNote = badge["note"] as? String ?? ""
        lastGptQuota = "\(Self.clock()) sub2 · \(badge["text"] as? String ?? "")"
        pushSettings()
        if let data = try? JSONSerialization.data(withJSONObject: badge), let arg = String(data: data, encoding: .utf8) {
            quotaJS("gpt", "setQuota('gpt', \(arg))")
        }
    }

    /// 定时到点时要不要问：Codex 在干活（10 分钟内有不是 Stop 的事件，长命令中途可能好几分钟没事件）1 分钟一次，
    /// 闲着 2 分钟一次（别处用了 Codex 也能较快跟上）。实测一次约 0.15 秒 CPU，每分钟一次平均约 0.25% 一个核心。
    /// 定时器每 60 秒一跳会有一两秒误差，门槛各留 5 秒（tests/codex_quota_probe.sh 测）
    static func codexTickDue(since: TimeInterval, busyAgo: TimeInterval?) -> Bool {
        let busy = busyAgo.map { $0 < 600 } ?? false
        return since >= (busy ? 55 : 115)
    }

    /// 交给网页：问到了就是 live；没问到、但以前问到过，就接着显示最后一次的数（stale，网页标上是几点的数据）；从没问到过就不显示
    func applyCodex(rateLimits: [String: Any]?, error: String?, ms: Int, gen: UInt64? = nil) {
        codexInFlight = false
        defer { consumePendingCodexFollowUp() }
        if let gen, gen != codexRequestGen { return }
        guard defaults.bool(forKey: "gptQuota"), defaults.string(forKey: "sub2QuotaHost") == nil else { return }   // 查的途中关掉或切到 sub2
        let now = Date()
        if let rl = rateLimits { codexLast = (rl, now); codexNote = "" }
        else if codexLast == nil { codexNote = "问不到 Codex：\(error ?? "原因不明")" }
        if rateLimits == nil { appLog("GPT 额度查询失败：\(error ?? "原因不明")") }
        let tag = rateLimits != nil ? "Codex 服务，\(String(format: "%.1f", Double(ms) / 1000)) 秒" : "没问到：\(error ?? "原因不明")"
        lastGptQuota = "\(Self.clock()) （\(tag)）" + (codexLast.map { (rateLimits == nil ? "沿用 \(Self.hm($0.at)) 的数：" : "") + CodexQuotaSource.brief($0.rateLimits) } ?? "")
        let pools = ["primary", "secondary"].compactMap { codexLast?.rateLimits[$0] as? [String: Any] }
        let fiveHour = pools.first { ($0["windowDurationMins"] as? NSNumber)?.intValue == 300 }
            ?? pools.first {
                guard let m = ($0["windowDurationMins"] as? NSNumber)?.intValue else { return false }
                return m > 0 && m < 1440
            }
        let weekly = pools.first { ($0["windowDurationMins"] as? NSNumber)?.intValue == 10080 }
        let maxValidEpochSec = PowertoolsQuotaCache.maxValidEpochMs / 1000.0
        func codexReading(_ w: [String: Any]?) -> (remaining: Double?, reset: Date?) {
            let rem = (w?["usedPercent"] as? NSNumber).map { (100 - $0.doubleValue) / 100 }
            let rst = (w?["resetsAt"] as? NSNumber).flatMap { n -> Date? in
                let d = n.doubleValue
                return (d.isFinite && d > 0 && d <= maxValidEpochSec) ? Date(timeIntervalSince1970: d) : nil
            }
            return (rem, rst)
        }
        let fiveVal = codexReading(fiveHour)
        let weekVal = codexReading(weekly)
        let sampledAt = codexLast?.at ?? now
        updateMenuQuotas([
            // 响应里缺某个窗口时按「沿用上次」处理，不清空
            (.codexFiveHour, fiveVal.remaining, fiveVal.reset, sampledAt, rateLimits == nil || fiveVal.remaining == nil),
            (.codexWeekly, weekVal.remaining, weekVal.reset, sampledAt, rateLimits == nil || weekVal.remaining == nil)
        ], now: now)
        pushSettings()
        guard let last = codexLast else { quotaJS("gpt", "setCodexQuota(null)"); return }
        var p = CodexQuotaSource.payload(source: rateLimits != nil ? "live" : "stale", rateLimits: last.rateLimits, error: error, ms: ms)
        p["at"] = last.at.timeIntervalSince1970
        guard let d = try? JSONSerialization.data(withJSONObject: p), let arg = String(data: d, encoding: .utf8) else { return }
        quotaJS("gpt", "setCodexQuota(\(arg))")   // 额外那只是 GPT、显示额度：也拿一份
    }

    private func consumePendingCodexFollowUp() {
        guard codexPendingFollowUp, defaults.bool(forKey: "gptQuota"), !codexInFlight else { return }
        codexPendingFollowUp = false
        refreshCodexQuota(.now)
    }

    // MARK: Gemini / Antigravity 额度（可选，默认关）
    // 优先零开销直读 `agy-powertools` 本地实时缓存；缺失窗口或临近到期时通过 `agy --print /usage --output-format json` 低频补齐。
    // 不对话、0 token 消耗、不碰账号凭据、不需要辅助功能权限，也无需手动点击按钮。

    enum AgyWhy: String { case now, turnEnd, tick, menuOpen }

    static let agyAllWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly]

    /// 正常健康状态下的定时刷新节奏：`agy` CLI 体积较大且会冷启动已配置的 MCP 服务，
    /// 仅在确实需要兜底时按 5 分钟（活跃）/ 15 分钟（空闲）节流，避免频繁冷启动导致高负载。
    static func agyTickDue(since: TimeInterval, busyAgo: TimeInterval?) -> Bool {
        let busy = busyAgo.map { $0 < 600 } ?? false
        return since >= (busy ? 295 : 895)
    }

    /// 超时或失败后的有界指数退避（30 秒 → 2 分钟 → 5 分钟 → 封顶 15 分钟），
    /// 既能在单次冷启动超时后 30 秒迅速恢复 Claude，又绝不会在 CLI 异常时死循环轰炸进程。
    static func agyRetryBackoff(failures: Int) -> TimeInterval {
        switch failures {
        case ...1: return 30
        case 2: return 120
        case 3: return 300
        default: return 900
        }
    }

    // MARK: 严格按账号隔离的已验证持久化缓存（跨重启保留上次确认的满额/有效读数，绝不跨账号复用）

    private struct VerifiedAgyCacheEntry {
        let email: String
        let sinceMs: Double
        let windows: [MenuQuotaWindow: MenuQuotaReading]
    }

    private static let agyCacheKeyMap: [(MenuQuotaWindow, String)] = [
        (.geminiFiveHour, "geminiFiveHour"),
        (.geminiWeekly, "geminiWeekly"),
        (.claudeFiveHour, "claudeFiveHour"),
        (.claudeWeekly, "claudeWeekly")
    ]

    private func agyVerifiedCacheDefaultsKey() -> String? {
        guard let ns = PowertoolsQuotaCache.cacheNamespace() else { return nil }
        var hash: UInt64 = 14695981039346656037
        for b in ns.utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return String(format: "agyVerifiedQuotaCache.v1.%016llx", hash)
    }

    /// 邮箱的加盐指纹（盐随机生成、只存本机）：持久化缓存只存指纹，不在偏好设置里留明文邮箱
    func agyEmailDigest(_ email: String) -> String {
        let salt: String
        if let s = defaults.string(forKey: "agyCacheSalt"), !s.isEmpty {
            salt = s
        } else {
            salt = UUID().uuidString
            defaults.set(salt, forKey: "agyCacheSalt")
        }
        var hash: UInt64 = 14695981039346656037
        for b in (salt + "|" + email).utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return String(format: "%016llx", hash)
    }

    private func persistAgyVerifiedCache(identity: PowertoolsQuotaCache.AccountIdentity, now: Date) {
        guard case .verified(let email, let sinceMs) = identity,
              let key = agyVerifiedCacheDefaultsKey() else { return }
        let digest = agyEmailDigest(email)
        var winPayload: [String: [String: Any]] = [:]
        for (window, wireKey) in Self.agyCacheKeyMap {
            guard let r = menuQuotaReadings[window],
                  window.isFresh(r, now: now),
                  r.sampledAt <= now.addingTimeInterval(60),
                  r.remaining.isFinite, (0.0...1.0).contains(r.remaining) else { continue }
            var item: [String: Any] = [
                "remaining": r.remaining,
                "sampledAt": r.sampledAt.timeIntervalSince1970
            ]
            if let reset = r.resetsAt {
                item["resetsAt"] = reset.timeIntervalSince1970
            }
            winPayload[wireKey] = item
        }
        if winPayload.isEmpty {
            // 空结果必须同步清理当前身份的旧缓存，避免重启复活已被撤销或已过期的读数
            if let existingData = defaults.data(forKey: key),
               let existingRoot = (try? JSONSerialization.jsonObject(with: existingData)) as? [String: Any],
               (existingRoot["emailDigest"] as? String) == digest || (existingRoot["email"] as? String) == email,
               (existingRoot["sinceMs"] as? NSNumber)?.doubleValue == sinceMs {
                defaults.removeObject(forKey: key)
            }
            return
        }
        let payload: [String: Any] = [
            "version": 2,
            "emailDigest": digest,
            "sinceMs": sinceMs,
            "windows": winPayload
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            defaults.set(data, forKey: key)
        }
    }

    private func loadAgyVerifiedCache(for identity: PowertoolsQuotaCache.AccountIdentity, now: Date) -> [MenuQuotaWindow: MenuQuotaReading] {
        guard case .verified(let email, let sinceMs) = identity,
              let key = agyVerifiedCacheDefaultsKey(),
              let data = defaults.data(forKey: key),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (root["version"] as? NSNumber)?.intValue == 2,
              (root["emailDigest"] as? String) == agyEmailDigest(email),
              let cachedSince = (root["sinceMs"] as? NSNumber)?.doubleValue,
              cachedSince == sinceMs,
              let winPayload = root["windows"] as? [String: [String: Any]] else { return [:] }

        let maxValidEpochSec = PowertoolsQuotaCache.maxValidEpochMs / 1000.0
        var restored: [MenuQuotaWindow: MenuQuotaReading] = [:]
        for (window, wireKey) in Self.agyCacheKeyMap {
            guard let item = winPayload[wireKey],
                  let remaining = (item["remaining"] as? NSNumber)?.doubleValue,
                  remaining.isFinite, (0.0...1.0).contains(remaining),
                  let sampledEpoch = (item["sampledAt"] as? NSNumber)?.doubleValue,
                  sampledEpoch.isFinite, sampledEpoch >= 0, sampledEpoch <= maxValidEpochSec else { continue }
            let sampledAt = Date(timeIntervalSince1970: sampledEpoch)
            // 防止系统时间回拨造出未来样本
            guard sampledAt <= now.addingTimeInterval(60) else { continue }
            var resetsAt: Date? = nil
            if let rawReset = item["resetsAt"] {
                guard let resetNum = rawReset as? NSNumber,
                      CFGetTypeID(resetNum) != CFBooleanGetTypeID() else { continue }
                let resetEpoch = resetNum.doubleValue
                guard resetEpoch.isFinite, resetEpoch >= 0, resetEpoch <= maxValidEpochSec else { continue }
                resetsAt = Date(timeIntervalSince1970: resetEpoch)
            }
            // 重启恢复始终标记 stale = true（显示「上次确认」且保留原始采样时刻，不伪装成刚同步的实时值）
            let reading = MenuQuotaReading(remaining: remaining, resetsAt: resetsAt, sampledAt: sampledAt, stale: true)
            if window.isFresh(reading, now: now) {
                restored[window] = reading
            }
        }
        return restored
    }

    /// 独立对齐当前账号身份（不阻塞于 `agyInFlight`，也不因同账号 timeline 原子重写而误清数据）。
    /// 返回 `(identity, identitySwitched)`：仅当确认发生真实账号切换、时间线失效或首次身份绑定时返回 `identitySwitched = true`。
    /// 时间线读坏/消失多久才当真（agy-powertools 用 writeFileSync 非原子写入，偶尔会读到空文件或半截 JSON）
    static let agyIdentityGrace: TimeInterval = 10

    @discardableResult
    func reconcileAntigravityIdentity(now: Date = Date()) -> (identity: PowertoolsQuotaCache.AccountIdentity, switched: Bool) {
        let identity = PowertoolsQuotaCache.currentIdentity()
        switch identity {
        case .verified, .missing:
            // 文件不存在是真实状态变化（非原子写入只会截断、不会删除），照常处理
            agyIdentityBadSince = nil
        case .invalid:
            // 已有确认身份时，短暂读坏（空文件/半截 JSON）视为瞬时故障：保留身份与读数，不清空显示、不丢在途结果
            if let kept = agyVerifiedIdentity {
                if agyIdentityBadSince == nil || agyIdentityBadSince! > now { agyIdentityBadSince = now }
                if now.timeIntervalSince(agyIdentityBadSince!) < Self.agyIdentityGrace {
                    return (kept, false)
                }
            }
        }
        switch identity {
        case .invalid:
            let hadState = agyVerifiedIdentity != nil || hasPowertoolsLastScope || Self.agyAllWindows.contains { menuQuotaReadings[$0] != nil }
            agyVerifiedIdentity = nil
            hasPowertoolsLastScope = false
            powertoolsLastScope = nil
            agySyncState = .accountUnknown
            if hadState {
                agyRequestGen &+= 1
                lastAgyRawQuota = nil
                lastAgyNote = ""
                agyLastResult = ""
                agyNotReportedWindows.removeAll()
                updateMenuQuotas(Self.agyAllWindows.map { ($0, nil, nil, now, false) }, now: now)
                syncGeminiWebQuota(rawQuota: nil, now: now)
                appLog("Antigravity 账号身份暂不可确认（时间线异常），已隐藏旧显示")
            }
            return (.invalid, hadState)

        case .verified(let email, _):
            if agyVerifiedIdentity == identity {
                // 同一账号 + 同一激活 epoch：即使 account-timeline.json 被原子重写也绝不清数据
                return (identity, false)
            }
            let wasDifferentVerified = agyVerifiedIdentity != nil
            agyVerifiedIdentity = identity
            hasPowertoolsLastScope = true
            powertoolsLastScope = email
            agyRequestGen &+= 1
            agyConsecutiveFailures = 0
            agyNextRetryAt = .distantPast
            agyNotReportedWindows.removeAll()
            lastAgyRawQuota = nil
            lastAgyNote = ""
            agyLastResult = ""
            if agySyncState == .accountUnknown { agySyncState = .idle }

            // 仅恢复严格匹配同一 (email, sinceMs) 且仍在有效期内的已验证缓存（标记 stale = true，保留原始 sampledAt）
            let restored = loadAgyVerifiedCache(for: identity, now: now)
            let atomicUpdates: [(MenuQuotaWindow, Double?, Date?, Date, Bool)] = Self.agyAllWindows.map { w in
                if let r = restored[w] {
                    return (w, r.remaining, r.resetsAt, r.sampledAt, true)
                }
                return (w, nil, nil, now, false)
            }
            updateMenuQuotas(atomicUpdates, now: now)
            syncGeminiWebQuota(rawQuota: nil, now: now)
            if wasDifferentVerified {
                appLog("Antigravity 检测到账号切换（\(identity.anonymizedTag)），已原子切换状态")
            } else if !restored.isEmpty {
                appLog("Antigravity 已恢复同账号上次确认缓存（\(identity.anonymizedTag)，\(restored.count) 项）")
            }
            return (identity, wasDifferentVerified)

        case .missing:
            if agyVerifiedIdentity != nil {
                // 原本有已验证时间线，现时间线文件被移除：视为身份变化，清旧显示并递增代次
                agyVerifiedIdentity = nil
                hasPowertoolsLastScope = false
                powertoolsLastScope = nil
                agyRequestGen &+= 1
                agyConsecutiveFailures = 0
                agyNextRetryAt = .distantPast
                agyNotReportedWindows.removeAll()
                lastAgyRawQuota = nil
                lastAgyNote = ""
                agyLastResult = ""
                updateMenuQuotas(Self.agyAllWindows.map { ($0, nil, nil, now, false) }, now: now)
                syncGeminiWebQuota(rawQuota: nil, now: now)
                return (.missing, true)
            }
            return (.missing, false)
        }
    }

    private func isConfirmedFullReading(_ window: MenuQuotaWindow, now: Date) -> Bool {
        guard let r = menuQuotaReadings[window],
              !r.stale,
              r.resetsAt == nil,
              r.remaining >= 1.0,
              window.isFresh(r, now: now),
              now.timeIntervalSince(r.sampledAt) < MenuQuotaReading.noResetProactiveRefreshAge else { return false }
        return true
    }

    /// 是否存在任一 Antigravity 窗口缺数、已标旧（含重启恢复/超时沿用）或满额无倒计时已达 24 分钟提前续期线。
    func antigravityNeedsRecovery(now: Date = Date()) -> Bool {
        Self.agyAllWindows.contains { w in
            guard let r = menuQuotaReadings[w], w.isFresh(r, now: now) else { return true }
            if r.stale { return true }
            if r.resetsAt == nil && r.remaining >= 1.0 && now.timeIntervalSince(r.sampledAt) >= MenuQuotaReading.noResetProactiveRefreshAge {
                return true
            }
            return false
        }
    }

    /// 严格时间单调保护：仅当新观测时刻不早于内存中仍在有效期内的现有读数时才允许覆盖（无论现有读数是否暂被标 stale）。
    private func canReplaceExisting(_ window: MenuQuotaWindow, with incomingSampledAt: Date, now: Date) -> Bool {
        guard let existing = menuQuotaReadings[window], window.isFresh(existing, now: now) else { return true }
        return incomingSampledAt >= existing.sampledAt
    }

    /// 优先零开销读取 `agy-powertools` 的本地实时缓存并逐窗口应用新鲜样本：
    /// - 账号身份检查在最前面执行，不被 `agyInFlight` 阻塞，也不因同账号 timeline 原子重写而误清；
    /// - 仅当同一账号下 4 个反重力窗口均已由新鲜样本覆盖，或缺失窗口是「当前已确认同账号且仍在 24 分钟提前续期阈值内的非 stale 满额 100%」时返回 true 跳过 CLI。
    @discardableResult
    func syncAntigravityFromPowertoolsCache(now: Date = Date(), onlyIfFileChanged: Bool = false) -> Bool {
        guard defaults.bool(forKey: "agyQuota") else { return false }
        let (identity, identitySwitched) = reconcileAntigravityIdentity(now: now)
        if identity == .invalid { return false }

        if agyInFlight {
            if identitySwitched {
                enqueueAgyFollowUp(.now)
            }
            return false
        }

        let fp = PowertoolsQuotaCache.fingerprint()
        if onlyIfFileChanged {
            guard let fp else { return false }
            if !identitySwitched && fp == powertoolsQuotaFingerprint { return false }
        }

        guard let snap = PowertoolsQuotaCache.readSnapshot(now: now) else {
            // 仅在真实切号后且无法读出新样本时主动补查一次；同账号下 samples 暂不可读或超时不做误清
            if onlyIfFileChanged && identitySwitched {
                refreshAntigravityQuota(.now, now: now)
            }
            return false
        }

        // 防两次文件读取之间发生切号竞态：快照归属身份必须与当前对齐身份完全一致，否则丢弃并重新对齐
        if snap.identity != identity {
            // 快照读取那一刻时间线恰好读坏（非原子写入）：本轮跳过即可，不当成切号、不冷启动 CLI
            if case .verified = identity, snap.identity == .invalid {
                return false
            }
            let (latestIdentity, _) = reconcileAntigravityIdentity(now: now)
            if onlyIfFileChanged && latestIdentity != .invalid {
                refreshAntigravityQuota(.now, now: now)
            }
            return false
        }

        // 已验证身份经 reconcileAntigravityIdentity 对齐后，内存必已属于当前 identity（已清旧或恢复本号缓存）；
        // 无 timeline（legacy）模式则按单账号 scope 校验切换
        var legacyScopeSwitched = false
        let sameConfirmedScope: Bool
        if case .verified = identity {
            sameConfirmedScope = true
        } else {
            sameConfirmedScope = hasPowertoolsLastScope && snap.scope == powertoolsLastScope
            if hasPowertoolsLastScope && snap.scope != powertoolsLastScope {
                legacyScopeSwitched = true
                agyRequestGen &+= 1
                agyConsecutiveFailures = 0
                agyNextRetryAt = .distantPast
                agyNotReportedWindows.removeAll()
                lastAgyRawQuota = nil
                lastAgyNote = ""
                agyLastResult = ""
            }
            hasPowertoolsLastScope = true
            powertoolsLastScope = snap.scope
        }

        powertoolsQuotaFingerprint = fp

        // 合并本轮快照：同账号下严格按观测时间单调覆盖，绝不让更老磁盘样本压回较新读数（无论旧读数是否标 stale）
        var updates: [(window: MenuQuotaWindow, remaining: Double?, resetsAt: Date?, sampledAt: Date, stale: Bool)] = []
        for window in Self.agyAllWindows {
            if let incoming = snap.readings[window] {
                if sameConfirmedScope && !canReplaceExisting(window, with: incoming.sampledAt, now: now) {
                    continue
                }
                agyNotReportedWindows.remove(window)
                updates.append((window, incoming.remaining, incoming.resetsAt, incoming.sampledAt, false))
            } else if !sameConfirmedScope {
                updates.append((window, nil, nil, now, false))
            }
        }

        // 先计算合并后的覆盖度，再决定是否推进 agySyncState（绝不在 Claude 仍缺数时用 Gemini 命中把 .failed/.syncing 覆盖成 .ok）
        var projected = menuQuotaReadings
        for u in updates {
            if let rem = u.remaining {
                projected[u.window] = MenuQuotaReading(remaining: rem, resetsAt: u.resetsAt, sampledAt: u.sampledAt, stale: u.stale)
            } else if !u.stale {
                projected[u.window] = nil
            }
        }
        let fullyCovered = Self.agyAllWindows.allSatisfy { w in
            if snap.readings[w] != nil { return true }
            guard sameConfirmedScope,
                  let r = projected[w],
                  !r.stale,
                  r.resetsAt == nil,
                  r.remaining >= 1.0,
                  w.isFresh(r, now: now),
                  now.timeIntervalSince(r.sampledAt) < MenuQuotaReading.noResetProactiveRefreshAge else { return false }
            return true
        }

        if fullyCovered {
            agySyncState = .ok
            lastAgyNote = ""
        } else if agySyncState == .accountUnknown {
            agySyncState = .idle
        }

        if !updates.isEmpty {
            updateMenuQuotas(updates, now: now)
            if sameConfirmedScope,
               let oldBars = lastAgyRawQuota?["bars"] as? [[String: Any]],
               let newBars = snap.summary["bars"] as? [[String: Any]] {
                let updatedLabels = Set(newBars.compactMap { $0["label"] as? String })
                let kept = oldBars.filter { b in
                    guard let label = b["label"] as? String else { return false }
                    return !updatedLabels.contains(label)
                }
                var merged = snap.summary
                merged["bars"] = newBars + kept
                lastAgyRawQuota = merged
            } else {
                lastAgyRawQuota = snap.summary
            }
            if case .verified = snap.identity {
                persistAgyVerifiedCache(identity: snap.identity, now: now)
            }
            let logWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeWeekly]
            let result = logWindows.map { $0.title(for: menuQuotaReadings[$0], now: now) }.joined(separator: "，")
            if result != agyLastResult {
                agyLastResult = result
                appLog("Antigravity 额度（缓存 \(identity.anonymizedTag)）：\(result)")
            }
            syncGeminiWebQuota(rawQuota: lastAgyRawQuota, now: now)
        }

        if onlyIfFileChanged && (identitySwitched || legacyScopeSwitched) && !fullyCovered {
            refreshAntigravityQuota(.now, now: now)
        }
        return fullyCovered
    }

    private func enqueueAgyFollowUp(_ why: AgyWhy) {
        // 保留原始触发原因（.now 优先级高于 .turnEnd），绝不把 .turnEnd 静默升级为无条件 .now 绕过重试退避预算
        if agyPendingFollowUpWhy == .now { return }
        agyPendingFollowUpWhy = why
    }

    /// 电脑刚唤醒时 Wi-Fi 与代理隧道通常需要数秒重建：先零开销同步本地缓存并刷新到期展示，
    /// 延迟 `delay` 秒再尝试 `agy` 补齐，避免断网瞬间刷新令牌超时触发浏览器交互登录。
    func scheduleAntigravityPostWakeRefresh(delay: TimeInterval = App.agyWakeQuietInterval, now: Date = Date()) {
        let target = now.addingTimeInterval(max(0, delay))
        if target > agyWakeQuietUntil { agyWakeQuietUntil = target }
        agyWakeWorkItem?.cancel()
        agyWakeWorkItem = nil
        purgeExpiredQuotaDisplay(now: now)
        _ = syncAntigravityFromPowertoolsCache(now: now)
        guard delay > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.agyWakeWorkItem = nil
            guard !self.screensAsleep else { return }
            self.agyNextRetryAt = .distantPast
            self.refreshAntigravityQuota(.now)
        }
        agyWakeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func refreshAntigravityQuota(_ why: AgyWhy = .now, timeout: TimeInterval = 25, now: Date = Date()) {
        guard defaults.bool(forKey: "agyQuota") else { return }
        if why == .tick && screensAsleep { return }
        if agyWakeQuietUntil > now.addingTimeInterval(120) { agyWakeQuietUntil = now }
        if why == .tick && now < agyWakeQuietUntil { return }
        if agyInFlight || AgyQuotaSource.isBusy {
            // 仅主动/切号/轮次结束合并记一次补偿刷新，等进程完全退出回收后由 onIdle 按原触发原因评估，不丢失也不绕过退避
            if why == .turnEnd || why == .now { enqueueAgyFollowUp(why) }
            return
        }
        if syncAntigravityFromPowertoolsCache(now: now) { return }
        // 请求发起前必须以「与内存已对齐的身份和代次」为准，避免两次读取间隙内存仍是 A 却以 B 发起请求
        let (alignedIdentity, _) = reconcileAntigravityIdentity(now: now)
        if alignedIdentity == .invalid { return }

        // 防系统时间回拨导致重试门槛或节流时间戳卡死在未来
        if agyNextRetryAt > now.addingTimeInterval(900) { agyNextRetryAt = now }
        if agyLiveAt > now.addingTimeInterval(60) { agyLiveAt = .distantPast }

        let since = max(0, now.timeIntervalSince(agyLiveAt))
        let needsRecovery = antigravityNeedsRecovery(now: now)
        let retryReady = now >= agyNextRetryAt

        let shouldAsk: Bool
        switch why {
        case .now:
            shouldAsk = true
        case .menuOpen:
            shouldAsk = needsRecovery ? (retryReady && since >= 15) : (since >= 45)
        case .turnEnd:
            shouldAsk = needsRecovery ? (retryReady && since >= 30) : (since >= 180)
        case .tick:
            if needsRecovery {
                // 缺数、沿用上次或满额满 24 分钟需要提前续期：按独立有界退避预算触发，不被 295/895s 健康节流阻拦
                shouldAsk = retryReady
            } else {
                shouldAsk = Self.agyTickDue(since: since, busyAgo: agyBusyAt.map { now.timeIntervalSince($0) })
            }
        }
        guard shouldAsk else { return }

        agyLiveAt = now
        agyInFlight = true
        agySyncState = .syncing
        let gen = agyRequestGen
        let cliStartedAt = now
        let cliStartIdentity = alignedIdentity
        let cliStartHadScope = hasPowertoolsLastScope
        let cliStartScope = powertoolsLastScope
        if quotaPopover?.isShown == true { refreshQuotaPopover(now: now) }

        AgyQuotaSource.findBinary { [weak self] binary in
            guard let self else { return }
            guard let binary else {
                DispatchQueue.main.async {
                    self.applyAntigravityQuota(nil,
                                               state: .binaryMissing,
                                               note: "未找到 Antigravity 命令行",
                                               gen: gen,
                                               why: why,
                                               cliStartedAt: cliStartedAt,
                                               checkMidFlightSwitch: true,
                                               startedIdentity: cliStartIdentity,
                                               startedHadScope: cliStartHadScope,
                                               startedScope: cliStartScope)
                }
                return
            }
            AgyQuotaSource.queryLive(
                binary: binary,
                timeout: timeout,
                onIdle: { [weak self] in
                    DispatchQueue.main.async { self?.consumePendingAgyFollowUp() }
                }
            ) { obj, error, _ in
                let parsed = obj.flatMap { Self.antigravityParse($0) }
                DispatchQueue.main.async {
                    if let parsed {
                        self.applyAntigravityQuota(parsed,
                                                   state: .ok,
                                                   note: "",
                                                   gen: gen,
                                                   why: why,
                                                   cliStartedAt: cliStartedAt,
                                                   checkMidFlightSwitch: true,
                                                   startedIdentity: cliStartIdentity,
                                                   startedHadScope: cliStartHadScope,
                                                   startedScope: cliStartScope)
                    } else {
                        let reason = error ?? "暂时无法同步"
                        self.applyAntigravityQuota(nil,
                                                   state: .failed(reason),
                                                   note: reason,
                                                   gen: gen,
                                                   why: why,
                                                   cliStartedAt: cliStartedAt,
                                                   checkMidFlightSwitch: true,
                                                   startedIdentity: cliStartIdentity,
                                                   startedHadScope: cliStartHadScope,
                                                   startedScope: cliStartScope)
                    }
                }
            }
        }
    }

    private func consumePendingAgyFollowUp() {
        guard let pendingWhy = agyPendingFollowUpWhy,
              defaults.bool(forKey: "agyQuota"),
              !agyInFlight, !AgyQuotaSource.isBusy else { return }
        agyPendingFollowUpWhy = nil
        refreshAntigravityQuota(pendingWhy)
    }

    func applyAntigravityQuota(_ quota: [String: Any]?,
                               state: AgySyncState,
                               note: String,
                               gen: UInt64? = nil,
                               why: AgyWhy = .now,
                               cliStartedAt: Date = Date(),
                               checkMidFlightSwitch: Bool = false,
                               startedIdentity: PowertoolsQuotaCache.AccountIdentity? = nil,
                               startedHadScope: Bool = false,
                               startedScope: String? = nil,
                               now: Date = Date()) {
        agyInFlight = false
        if let gen, gen != agyRequestGen {
            if !AgyQuotaSource.isBusy { consumePendingAgyFollowUp() }
            return
        }
        guard defaults.bool(forKey: "agyQuota") else {
            agyPendingFollowUpWhy = nil
            return
        }

        // 经去抖对齐的身份：时间线瞬时读坏不会被误判为账号漂移
        let currentIdentity = reconcileAntigravityIdentity(now: now).identity
        let liveSnap: PowertoolsQuotaCache.Snapshot? = {
            guard currentIdentity != .invalid,
                  let snap = PowertoolsQuotaCache.readSnapshot(now: now) else { return nil }
            if case .verified = currentIdentity, snap.identity == .invalid { return nil }
            return snap
        }()
        let snapMatchesCurrentIdentity: Bool = {
            guard let snap = liveSnap, snap.identity == currentIdentity else { return false }
            if case .verified = currentIdentity { return true }
            return !hasPowertoolsLastScope || snap.scope == powertoolsLastScope
        }()

        if checkMidFlightSwitch {
            let expectedIdentity = startedIdentity ?? .missing
            let alignedMemoryIdentity = agyVerifiedIdentity ?? .missing
            var identityDrifted = (currentIdentity != expectedIdentity)
                || (currentIdentity == .invalid)
                || (alignedMemoryIdentity != currentIdentity)
            if !identityDrifted, let snap = liveSnap, snap.identity != currentIdentity {
                identityDrifted = true
            }
            if !identityDrifted, case .missing = currentIdentity {
                // 无 timeline（legacy）模式下：若样本作用域发生跨号变化或新冒出具名账号，丢弃旧返回并重同步
                if let snap = liveSnap {
                    if startedHadScope ? (snap.scope != startedScope) : (snap.scope != nil) {
                        identityDrifted = true
                    }
                }
            }
            if identityDrifted {
                appLog("Antigravity CLI 返回因账号变化被丢弃（why=\(why.rawValue) \(expectedIdentity.anonymizedTag)->\(currentIdentity.anonymizedTag)）")
                reconcileAntigravityIdentity(now: now)
                if currentIdentity != .invalid {
                    enqueueAgyFollowUp(.now)
                }
                if !AgyQuotaSource.isBusy {
                    consumePendingAgyFollowUp()
                }
                return
            }
        }

        agySyncState = state
        lastAgyNote = note

        let allWindows: [(window: MenuQuotaWindow, group: String, label: String)] = [
            (.geminiFiveHour, "Gemini", "Gemini 5小时"),
            (.geminiWeekly, "Gemini", "Gemini 本周"),
            (.claudeFiveHour, "Claude/GPT", "Claude/GPT 5小时"),
            (.claudeWeekly, "Claude/GPT", "Claude/GPT 本周")
        ]

        // 保守采用 CLI 发起时刻作为本次观测时间戳：既不偏晚压过在途期间写入的较新 Powertools 样本，也不伪造超前时钟
        let cliObservedAt = min(cliStartedAt, now)
        var updates: [(window: MenuQuotaWindow, remaining: Double?, resetsAt: Date?, sampledAt: Date, stale: Bool)] = []
        var newNotReported: Set<MenuQuotaWindow> = []
        if let quota {
            agyConsecutiveFailures = 0
            agyLastSuccessAt = now
            let bars = quota["bars"] as? [[String: Any]] ?? []
            for entry in allWindows {
                // 仅当同账号磁盘样本新鲜且观测时间不早于现有内存读数时，才具备替换资格
                let usableDisk: MenuQuotaReading? = {
                    guard snapMatchesCurrentIdentity,
                          let d = liveSnap?.readings[entry.window],
                          entry.window.isFresh(d, now: now),
                          canReplaceExisting(entry.window, with: d.sampledAt, now: now) else { return nil }
                    return d
                }()
                if let bar = bars.first(where: { $0["group"] as? String == entry.group && $0["label"] as? String == entry.label }) {
                    let reset = (bar["reset"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                    if let reset, reset <= now {
                        // 明确已过重置时刻：若有不早于内存的磁盘新一轮有效样本则采纳；否则额度已回满，按 100% 待确认显示（不再清空成 --）
                        if let d = usableDisk {
                            updates.append((entry.window, d.remaining, d.resetsAt, d.sampledAt, false))
                        } else if canReplaceExisting(entry.window, with: cliObservedAt, now: now) {
                            updates.append((entry.window, 1.0, nil, min(reset, now), true))
                        }
                    } else if let left = bar["left"] as? Double {
                        // 磁盘与 CLI 均遵循严格时间单调：较新的同账号磁盘样本优先于较慢的 CLI，较慢的 CLI 亦不回退较新内存
                        if let d = usableDisk, d.sampledAt > cliObservedAt {
                            updates.append((entry.window, d.remaining, d.resetsAt, d.sampledAt, false))
                            continue
                        }
                        if !canReplaceExisting(entry.window, with: cliObservedAt, now: now) {
                            continue
                        }
                        updates.append((entry.window, left, reset, cliObservedAt, false))
                    } else if let d = usableDisk {
                        updates.append((entry.window, d.remaining, d.resetsAt, d.sampledAt, false))
                    } else {
                        newNotReported.insert(entry.window)
                        updates.append((entry.window, nil, nil, now, true))
                    }
                } else if let d = usableDisk {
                    // 部分 CLI 响应缺该窗口，但同账号磁盘已有不早于内存的新鲜样本 -> 直接采纳为 live，不误标缺报
                    updates.append((entry.window, d.remaining, d.resetsAt, d.sampledAt, false))
                } else {
                    // 部分响应未返回该窗口：绝不硬删同账号仍在有效期内的历史值，仅标 stale 保留并记入未返回集合
                    newNotReported.insert(entry.window)
                    updates.append((entry.window, nil, nil, now, true))
                }
            }
            agyNotReportedWindows = newNotReported

            // 合并 rawQuota 的 bars，保留部分响应中未覆盖的已有未过期条
            if let oldBars = lastAgyRawQuota?["bars"] as? [[String: Any]], !bars.isEmpty {
                let updatedLabels = Set(bars.compactMap { $0["label"] as? String })
                let kept = oldBars.filter { b in
                    guard let label = b["label"] as? String else { return false }
                    return !updatedLabels.contains(label)
                }
                var merged = quota
                merged["bars"] = bars + kept
                lastAgyRawQuota = merged
            } else if !bars.isEmpty || lastAgyRawQuota == nil {
                lastAgyRawQuota = quota
            }
        } else {
            agyConsecutiveFailures += 1
            let backoff: TimeInterval = (state == .binaryMissing) ? 60 : Self.agyRetryBackoff(failures: agyConsecutiveFailures)
            agyNextRetryAt = now.addingTimeInterval(backoff)
            // 失败/超时时：仅当同账号磁盘样本不早于内存现有读数时才保持 live；否则保留现有较新读数并标 stale
            for entry in allWindows {
                if snapMatchesCurrentIdentity,
                   let fresh = liveSnap?.readings[entry.window],
                   entry.window.isFresh(fresh, now: now),
                   canReplaceExisting(entry.window, with: fresh.sampledAt, now: now) {
                    updates.append((entry.window, fresh.remaining, fresh.resetsAt, fresh.sampledAt, false))
                } else {
                    updates.append((entry.window, nil, nil, now, true))
                }
            }
        }

        updateMenuQuotas(updates, now: now)

        if quota != nil {
            // 按提交后的实际可用窗口决定下次重试时间：CLI 刚刚成功返回但仍有缺报/待重置窗口时，
            // 遵循与正常健康节流一致的 5 分钟（活跃）/ 15 分钟（空闲）冷却，避免因后端长期返回 1970 占位时间导致每 2 分钟反复冷启动
            if !newNotReported.isEmpty || antigravityNeedsRecovery(now: now) {
                let busy = agyBusyAt.map { now.timeIntervalSince($0) < 600 } ?? false
                agyNextRetryAt = now.addingTimeInterval(busy ? 300 : 900)
            } else {
                agyNextRetryAt = .distantPast
            }
            if case .verified = currentIdentity {
                persistAgyVerifiedCache(identity: currentIdentity, now: now)
            }
        }

        let logWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly]
        let result: String
        if quota == nil {
            let nextSec = max(0, Int(agyNextRetryAt.timeIntervalSince(now).rounded()))
            result = "\(note)（why=\(why.rawValue) \(currentIdentity.anonymizedTag) 第 \(agyConsecutiveFailures) 次失败，\(nextSec)s 后重试）"
        } else {
            result = "（why=\(why.rawValue) \(currentIdentity.anonymizedTag)）" + logWindows.map { $0.title(for: menuQuotaReadings[$0], now: now) }.joined(separator: "，")
        }
        if result != agyLastResult {
            agyLastResult = result
            appLog("Antigravity 额度：\(result)")
        }

        syncGeminiWebQuota(rawQuota: lastAgyRawQuota, now: now)

        // 若进程已完成退出回收，立刻消费补查标志；若仍在超时强杀宽限期，则留给 onIdle 在真正退出后恰好补查一次
        if !AgyQuotaSource.isBusy {
            consumePendingAgyFollowUp()
        }
    }

    /// 统一从当前有效读数生成桌宠网页载荷：剔除已过期窗口并保留其他未过期池，同步 stale 标记；旧格式无 bars 时保留原文字退路。
    func syncGeminiWebQuota(rawQuota: [String: Any]? = nil, now: Date = Date()) {
        let sourceRaw = rawQuota ?? lastAgyRawQuota
        if let sourceRaw, (sourceRaw["bars"] as? [[String: Any]])?.isEmpty != false,
           let text = sourceRaw["text"] as? String, !text.isEmpty,
           let json = try? JSONSerialization.data(withJSONObject: sourceRaw),
           let arg = String(data: json, encoding: .utf8) {
            quotaJS("gemini", "setQuota('gemini', \(arg))")
            return
        }
        let pairs: [(MenuQuotaWindow, String, String)] = [
            (.geminiFiveHour, "Gemini", "Gemini 5小时"),
            (.geminiWeekly, "Gemini", "Gemini 本周"),
            (.claudeFiveHour, "Claude/GPT", "Claude/GPT 5小时"),
            (.claudeWeekly, "Claude/GPT", "Claude/GPT 本周")
        ]
        var freshBars: [[String: Any]] = []
        var anyStale = false
        var minLeft = 1.0
        let maxValidEpochSec = PowertoolsQuotaCache.maxValidEpochMs / 1000.0
        for (window, group, label) in pairs {
            guard let reading = menuQuotaReadings[window], window.isFresh(reading, now: now) else { continue }
            var bar: [String: Any] = ["label": label, "group": group, "left": reading.remaining]
            if let reset = reading.resetsAt {
                let sec = reset.timeIntervalSince1970
                if sec.isFinite && sec >= 0 && sec <= maxValidEpochSec {
                    bar["reset"] = Int(sec)
                }
            }
            freshBars.append(bar)
            if reading.stale { anyStale = true }
            minLeft = min(minLeft, reading.remaining)
        }
        // 保留其他未过期额度池（例如 Argon），避免单窗口过期误删合并视图里的其他池
        var otherBars: [[String: Any]] = []
        if let rawBars = sourceRaw?["bars"] as? [[String: Any]] {
            for b in rawBars {
                let grp = b["group"] as? String
                guard grp != "Gemini" && grp != "Claude/GPT" else { continue }
                let reset = (b["reset"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                if reset.map({ $0 > now }) ?? true {
                    otherBars.append(b)
                    if let l = (b["left"] as? NSNumber)?.doubleValue { minLeft = min(minLeft, l) }
                }
            }
        }
        let allBars = freshBars + otherBars
        guard !allBars.isEmpty else {
            lastAgyRawQuota = nil
            quotaJS("gemini", "setQuota('gemini', null)")
            return
        }
        let geminiText = pairs.compactMap { window, _, _ -> String? in
            guard let r = menuQuotaReadings[window], window.isFresh(r, now: now) else { return nil }
            return window.title(for: r, now: now)
        }.joined(separator: " ｜ ")
        let otherText = otherBars.compactMap { b -> String? in
            guard let label = b["label"] as? String, let left = (b["left"] as? NSNumber)?.doubleValue else { return nil }
            return "\(label) 剩余 \(Self.clampedPercent(left))%"
        }.joined(separator: " ｜ ")
        let text = geminiText.isEmpty ? otherText : geminiText
        var payload: [String: Any] = ["text": text, "low": minLeft <= 0.1, "bars": allBars]
        if anyStale { payload["stale"] = true }
        if let json = try? JSONSerialization.data(withJSONObject: payload),
           let arg = String(data: json, encoding: .utf8) {
            quotaJS("gemini", "setQuota('gemini', \(arg))")
        }
    }

    /// 定时把已过重置时间的窗口转成「满额 100%、待确认」（额度到点就回满了），同步更新菜单栏、已打开弹层与桌宠网页，并触发后台补查。
    func purgeExpiredQuotaDisplay(now: Date = Date()) {
        var popoverNeedsRefresh = false
        if defaults.bool(forKey: "agyQuota") {
            var changed = false
            for window in [MenuQuotaWindow.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly] {
                if let r = menuQuotaReadings[window], !window.isFresh(r, now: now) {
                    menuQuotaReadings[window] = r.rolledOver(now: now)
                    updateOpenQuotaRow(window, now: now)
                    changed = true
                }
            }
            if changed {
                updateStatusBarButton(now: now)
                syncGeminiWebQuota(rawQuota: lastAgyRawQuota, now: now)
                popoverNeedsRefresh = true
            }
        }
        if defaults.bool(forKey: "gptQuota") {
            var gptChanged = false
            for window in [MenuQuotaWindow.codexFiveHour, .codexWeekly] {
                if let r = menuQuotaReadings[window], !window.isFresh(r, now: now) {
                    menuQuotaReadings[window] = r.rolledOver(now: now)
                    updateOpenQuotaRow(window, now: now)
                    gptChanged = true
                }
            }
            if gptChanged {
                updateStatusBarButton(now: now)
                popoverNeedsRefresh = true
            }
        }
        if popoverNeedsRefresh && quotaPopover?.isShown == true {
            refreshQuotaPopover(now: now)
        }
    }

    // MARK: 严格数值解析（先校验有限性与 [0,1] 范围，再做整数百分比转换）

    private enum ParsedFraction {
        case missing
        case invalid
        case value(Double)
    }

    private static func parseFraction(_ dict: [String: Any], keys: [String]) -> ParsedFraction {
        var raw: Any?
        for key in keys where dict.keys.contains(key) {
            raw = dict[key]
            break
        }
        guard let raw else { return .missing }
        guard !(raw is NSNull), let num = raw as? NSNumber else { return .invalid }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return .invalid }
        let value = num.doubleValue
        guard value.isFinite, (0.0...1.0).contains(value) else { return .invalid }
        return .value(value)
    }

    private static func clampedPercent(_ left: Double) -> Int {
        guard left.isFinite else { return 0 }
        let clamped = max(0.0, min(1.0, left))
        return Int((clamped * 100).rounded())
    }

    /// 额度汇总或用户状态，哪种都认（汇总优先）
    static func antigravityParse(_ obj: Any) -> [String: Any]? { antigravitySummary(obj) ?? antigravityQuota(obj) }

    static func antigravityResetTime(_ stamp: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
            ?? (try? Date.ISO8601FormatStyle().parse(stamp))
    }

    /// 仅当额度满额 100% 且重置时间精确等于 Unix epoch 零值（1970-01-01T00:00:00Z）时视为“尚未开启倒计时”
    static func normalizedAntigravityReset(_ date: Date?, remaining: Double) -> Date? {
        guard let date else { return nil }
        if remaining >= 1.0 && date == Date(timeIntervalSince1970: 0) {
            return nil
        }
        return date
    }

    /// 额度汇总（支持 `RetrieveUserQuotaSummary` 与官方 CLI `agy --print /usage --output-format json`）：
    /// - text：关闭「合并显示各家额度」时用的，每组一行，一个组只留一个窗口，用「｜」隔开
    /// - bars：结构化的额度条：每个窗口一项 {label, left, reset?, group}，同一个池的窗口挨着排（短窗口在前）
    static func antigravitySummary(_ obj: Any) -> [String: Any]? {
        let root = obj as? [String: Any]
        let responseGroups = (root?["response"] as? [String: Any])?["groups"] as? [[String: Any]]
        let cliGroups = ((root?["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]]
        guard let groups = responseGroups ?? cliGroups else { return nil }
        let fmt = DateFormatter()
        typealias Cell = (label: String, left: Double, reset: Date?)
        func piece(_ c: Cell) -> String {
            var s = "\(c.label) 剩余 \(clampedPercent(c.left))%"
            if let d = c.reset {
                fmt.dateFormat = d.timeIntervalSinceNow < 86400 ? "HH:mm" : "M/d"
                s += " · \(fmt.string(from: d)) 重置"
            }
            return s
        }
        var rows: [Cell] = []
        var bars: [[String: Any]] = []
        let sorted = groups.enumerated().sorted { a, b in
            let nameA = (a.element["displayName"] as? String) ?? (a.element["name"] as? String) ?? ""
            let nameB = (b.element["displayName"] as? String) ?? (b.element["name"] as? String) ?? ""
            let ga = nameA.contains("Gemini") ? 0 : 1, gb = nameB.contains("Gemini") ? 0 : 1
            return ga != gb ? ga < gb : a.offset < b.offset
        }.map { $0.element }
        for g in sorted {
            let title = (g["displayName"] as? String) ?? (g["name"] as? String) ?? ""
            let isGemini = title.lowercased() == "gemini models" || title == "Gemini 模型"
            let isGPT = !isGemini && (title.contains("Claude") || title.contains("GPT"))
            let name = isGemini ? "Gemini" : isGPT ? "Claude/GPT" : title
            let buckets = g["buckets"] as? [[String: Any]] ?? []
            var cands: [(win: String, window: String, left: Double, reset: Date?)] = []
            for b in buckets {
                let win = (b["window"] as? String ?? "").lowercased()
                let fallbackLabel = ((b["displayName"] as? String) ?? (b["name"] as? String)).flatMap { $0.isEmpty ? nil : $0 } ?? win
                let window = ["weekly": "本周", "daily": "今日", "5h": "5小时"][win] ?? fallbackLabel
                let resetStamp = (b["resetTime"] as? String) ?? (b["reset_time"] as? String)
                let rawResetDate = resetStamp.flatMap(antigravityResetTime)
                let hasIdentity = !win.isEmpty || !window.isEmpty || (b["id"] as? String)?.isEmpty == false || rawResetDate != nil

                let left: Double
                switch parseFraction(b, keys: ["remainingFraction", "remaining_fraction"]) {
                case .value(let v):
                    left = v
                case .missing:
                    // protobuf 转 JSON 会省略 0.0，仅在 bucket 本身具备有效窗口标识时视为 0%
                    guard hasIdentity else { continue }
                    left = 0.0
                case .invalid:
                    continue
                }
                let resetDate = normalizedAntigravityReset(rawResetDate, remaining: left)
                cands.append((win, window, left, resetDate))
            }
            let tightest = cands.reduce(nil as (win: String, window: String, left: Double, reset: Date?)?) { best, c in
                guard let b = best else { return c }
                return c.left < b.left || (c.left == b.left && (c.reset ?? .distantPast) > (b.reset ?? .distantPast)) ? c : b
            }
            guard let t = tightest else { continue }
            let five = cands.first { $0.win == "5h" }
            let pick = t.left > 0.1 && five != nil && five!.left < 1 ? five! : t
            rows.append((cands.count > 1 ? "\(name) \(pick.window)" : name, pick.left, pick.reset))
            let pool = isGemini ? "Gemini" : isGPT ? "Claude/GPT" : title.replacingOccurrences(of: "^Gemini\\s+(\\d+\\s+)?", with: "", options: .regularExpression)
            let order = ["5h": 0, "daily": 1, "weekly": 2]
            for c in cands.sorted(by: { (order[$0.win] ?? 3) < (order[$1.win] ?? 3) }) {
                var bar: [String: Any] = ["label": "\(pool) \(c.window)", "left": c.left, "group": pool]
                if let d = c.reset {
                    let sec = d.timeIntervalSince1970
                    if sec.isFinite && sec >= 0 && sec <= PowertoolsQuotaCache.maxValidEpochMs / 1000.0 {
                        bar["reset"] = Int(sec)
                    }
                }
                bars.append(bar)
            }
        }
        guard !rows.isEmpty else { return nil }
        return ["text": rows.map(piece).joined(separator: " ｜ "), "low": (rows.map { $0.left }.min() ?? 1) <= 0.1, "bars": bars]
    }

    /// 用户状态（GetUserStatus，旧格式退路）
    static func antigravityQuota(_ obj: Any) -> [String: Any]? {
        guard let st = (obj as? [String: Any])?["userStatus"] as? [String: Any],
              let cfg = st["cascadeModelConfigData"] as? [String: Any],
              let models = cfg["clientModelConfigs"] as? [[String: Any]] else { return nil }
        var groups: [(name: String, left: Double, reset: Date?)] = []
        for m in models {
            guard let qi = m["quotaInfo"] as? [String: Any] else { continue }
            if m["disabled"] as? Bool == true { continue }
            let reset = ((qi["resetTime"] as? String) ?? (qi["reset_time"] as? String)).flatMap(antigravityResetTime)
            let left: Double
            switch parseFraction(qi, keys: ["remainingFraction", "remaining_fraction"]) {
            case .value(let v):
                left = v
            case .missing:
                guard reset != nil else { continue }
                left = 0.0
            case .invalid:
                continue
            }
            let name = (m["label"] as? String ?? "").hasPrefix("Gemini") ? "Gemini" : "Claude/GPT"
            if let i = groups.firstIndex(where: { $0.name == name }) {
                if left < groups[i].left { groups[i].left = left; groups[i].reset = reset ?? groups[i].reset }
            } else {
                groups.append((name, left, reset))
            }
        }
        guard !groups.isEmpty else { return nil }
        groups.sort { ($0.name == "Gemini" ? 0 : 1) < ($1.name == "Gemini" ? 0 : 1) }
        let minLeft = groups.map { $0.left }.min() ?? 1
        let fmt = DateFormatter()
        let parts = groups.enumerated().map { i, g -> String in
            var piece = "\(g.name) 剩余 \(clampedPercent(g.left))%"
            if i == 0 || g.left <= 0.1, let d = g.reset {
                fmt.dateFormat = d.timeIntervalSinceNow < 86400 ? "HH:mm" : "M/d"
                piece += " · \(fmt.string(from: d)) 重置"
            }
            return piece
        }
        return ["text": parts.joined(separator: " ｜ "), "low": minLeft <= 0.1]
    }
}
