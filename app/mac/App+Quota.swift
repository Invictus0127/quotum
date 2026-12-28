import Cocoa

extension App {
    // MARK: 平台开关与本机 Codex 额度同步

    var geminiQuotaEnabled: Bool { MenuQuotaWindow.geminiWeekly.isEnabled() }
    var claudeQuotaEnabled: Bool { MenuQuotaWindow.claudeWeekly.isEnabled() }
    var gptQuotaEnabled: Bool { MenuQuotaWindow.codexWeekly.isEnabled() }
    var anyAntigravityQuotaEnabled: Bool { geminiQuotaEnabled || claudeQuotaEnabled }

    /// 启动或重新开启 GPT 开关后，恢复本机 Codex 上次已验证缓存（标 stale）：
    /// B1 修复：仅当缓存中的稳定账号指纹与当前 `tokens.account_id` 指纹**均存在且不相等**时才丢弃缓存；
    /// 任一为空（如钥匙串存储、文件缺失或旧版缓存平滑升级）按未知处理，保留缓存以便查询失败时正常展示“暂显上次记录”。
    func restoreCachedGptQuota(now: Date = Date(), store: UserDefaults = defaults) {
        guard MenuQuotaWindow.codexWeekly.isEnabled(in: store) else { return }
        let cached = CodexQuotaSource.loadCachedState(store: store, now: now)
        let liveAuth = CodexQuotaSource.authFileDigest(store: store)
        if let cachedAuth = cached.authDigest, let liveAuth, cachedAuth != liveAuth {
            store.removeObject(forKey: CodexQuotaSource.cacheDefaultsKey)
            codexActiveAccountDigest = nil
            codexActiveAuthDigest = liveAuth
            codexNotReportedWindows = []
            return
        }
        codexActiveAuthDigest = liveAuth ?? cached.authDigest
        codexActiveAccountDigest = cached.accountDigest
        codexExtraReadings = cached.extras
        codexNotReportedWindows = cached.notReported
        var changed = !cached.extras.isEmpty || !cached.notReported.isEmpty
        for window in [MenuQuotaWindow.codexFiveHour, MenuQuotaWindow.codexWeekly] {
            if let reading = cached.windows[window] {
                menuQuotaReadings[window] = reading.rolledOver(now: now)
                changed = true
            }
        }
        if changed {
            updateStatusBarButton(now: now)
            if quotaPopover?.isShown == true {
                refreshQuotaPopover(now: now)
            }
        }
    }

    // MARK: GPT 额度（仅本机 Codex 登录态）

    enum CodexWhy { case now, menuOpen, turnEnd, tick }

    /// R2 修复：Codex 连续出错后的 `.tick` 退避间隔：
    /// - 找不到 Codex / 需先登录 / 版本不支持：直接 10 分钟起步，之后固定 15 分钟，避免每 30 秒空转拉起登录 shell 或后台服务；
    /// - 超时 / 断网等临时错误：30 秒 → 2 分钟 → 10 分钟 → 固定 15 分钟。
    static func codexRetryBackoff(failures: Int, category: SubprocessErrorCategory) -> TimeInterval {
        let n = max(1, failures)
        switch category {
        case .codexBinaryMissing, .codexAuthRequired, .codexMethodUnsupported:
            return n <= 1 ? 600 : 900
        default:
            switch n {
            case 1: return 30
            case 2: return 120
            case 3: return 600
            default: return 900
            }
        }
    }

    func refreshCodexQuota(_ why: CodexWhy, now: Date = Date()) {
        guard gptQuotaEnabled else { return }
        if codexInFlight {
            if why == .now { codexPendingFollowUp = true }
            return
        }
        if why == .tick && screensAsleep { return }
        if codexNextRetryAt > now.addingTimeInterval(900) { codexNextRetryAt = now }
        if codexLiveAt > now.addingTimeInterval(60) { codexLiveAt = .distantPast }
        let since = max(0, now.timeIntervalSince(codexLiveAt))
        let askLive: Bool
        switch why {
        case .now:
            codexNextRetryAt = .distantPast
            askLive = true
        case .menuOpen:
            // Pro / Pro Lite 等单周期套餐已确认不包含 5 小时窗口时，不把该缺失槽位当作「漏数」反复触发 10 秒高频同步
            let expectedWindows = [MenuQuotaWindow.codexFiveHour, MenuQuotaWindow.codexWeekly].filter { !codexNotReportedWindows.contains($0) }
            let missingOrStale: Bool
            if expectedWindows.isEmpty {
                missingOrStale = codexExtraReadings.isEmpty || codexExtraReadings.contains { $0.reading.stale }
            } else {
                missingOrStale = expectedWindows.contains { w in
                    guard let r = menuQuotaReadings[w], w.isFresh(r, now: now) else { return codexExtraReadings.isEmpty }
                    return r.stale
                }
            }
            askLive = missingOrStale ? (since >= 10) : (since >= 25)
        case .turnEnd:
            askLive = since >= 20
        case .tick:
            if codexConsecutiveFailures > 0 || { if case .failed = gptSyncState { return true }; return false }() {
                askLive = (now >= codexNextRetryAt)
            } else {
                askLive = Self.codexTickDue(since: since, busyAgo: codexBusyAt.map { now.timeIntervalSince($0) })
            }
        }
        if !askLive { return }

        codexLiveAt = now
        codexRequestGen &+= 1
        let gen = codexRequestGen
        codexActiveInFlightGen = gen
        gptSyncState = .syncing
        // B3 修复：发起请求前先快照当前认证摘要，回包时复核以防止请求途中换号将旧账号额度写入新账号缓存
        let startedAuthDigest = CodexQuotaSource.authFileDigest()
        if quotaPopover?.isShown == true { refreshQuotaPopover(now: now) }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let finish = { (res: CodexQuotaSource.LiveQueryResult) in
                DispatchQueue.main.async {
                    self?.applyCodex(
                        rateLimits: res.rateLimits,
                        accountId: res.accountId,
                        error: res.error,
                        errorCategory: res.errorCategory,
                        rpcAuthRequired: res.rpcAuthRequired,
                        exitCode: res.exitCode,
                        ms: res.durationMs,
                        gen: gen,
                        checkMidFlightAuthSwitch: true,
                        startedAuthDigest: startedAuthDigest
                    )
                }
            }
            guard let bin = CodexQuotaSource.findBinary(ignoreNegativeCache: why == .now) else {
                finish(CodexQuotaSource.LiveQueryResult(
                    rateLimits: nil,
                    accountId: nil,
                    error: "没找到 codex 程序",
                    errorCategory: .codexBinaryMissing,
                    rpcAuthRequired: false,
                    exitCode: nil,
                    durationMs: 0
                ))
                return
            }
            CodexQuotaSource.queryLiveResult(binary: bin, done: finish)
        }
    }

    static func codexTickDue(since: TimeInterval, busyAgo: TimeInterval?) -> Bool {
        let busy = busyAgo.map { $0 < 600 } ?? false
        return since >= (busy ? 55 : 115)
    }

    func applyCodex(rateLimits: [String: Any]?,
                    accountId: String? = nil,
                    error: String?,
                    errorCategory: SubprocessErrorCategory? = nil,
                    rpcAuthRequired: Bool? = nil,
                    exitCode: Int32? = nil,
                    ms: Int,
                    gen: UInt64? = nil,
                    checkMidFlightAuthSwitch: Bool = false,
                    startedAuthDigest: String? = nil,
                    now: Date = Date()) {
        let matchesActiveInFlight = (gen == nil) || (codexActiveInFlightGen == gen)
        if matchesActiveInFlight {
            codexActiveInFlightGen = nil
        }
        defer {
            if matchesActiveInFlight {
                consumePendingCodexFollowUp()
            }
        }
        if let gen, gen != codexRequestGen { return }
        guard gptQuotaEnabled else { return }

        // B1 + R1 + B3 修复：
        // 1. 指纹为空表示“未知”，绝不当作“已退登”清空旧读数或缓存；仅当两边指纹均非空且不同时才认定换号并清理；
        // 2. 退登清理仅在 JSON-RPC 错误本身明确命中“需要登录”短语时触发（仅 stderr 命中只影响提示文案，不抹掉缓存）；
        // 3. 若请求发起前与回包时的 auth 摘要均已知且不一致（请求途中换号），立即清空旧状态、丢弃该回包并排队重查，严禁将旧账号额度写入新账号缓存。
        let liveExtracted = rateLimits.map { CodexQuotaSource.extractWindows(from: $0) }
        let liveSucceeded = (liveExtracted?.hasAnyWindow == true)

        let effectiveCategoryForClear: SubprocessErrorCategory? = liveSucceeded
            ? nil
            : (rateLimits != nil ? .codexEmptyWindows : (errorCategory ?? CodexQuotaSource.classifyErrorCategory(error: error, exitCode: exitCode)))
        let confirmedRpcAuthRequired: Bool = {
            guard !liveSucceeded, effectiveCategoryForClear == .codexAuthRequired else { return false }
            if let rpcAuthRequired { return rpcAuthRequired }
            return CodexQuotaSource.isExplicitAuthRequiredMessage(error)
        }()

        let incomingRpcDigest = confirmedRpcAuthRequired ? nil : CodexQuotaSource.accountDigest(for: accountId)
        let incomingAuthDigest = confirmedRpcAuthRequired ? nil : CodexQuotaSource.authFileDigest()
        let clearPreviousCodexState = {
            self.codexLast = nil
            self.codexExtraReadings = []
            self.codexNotReportedWindows = []
            self.menuQuotaReadings[.codexFiveHour] = nil
            self.menuQuotaReadings[.codexWeekly] = nil
            defaults.removeObject(forKey: CodexQuotaSource.cacheDefaultsKey)
        }
        let midFlightAuthSwitched = (startedAuthDigest != nil && incomingAuthDigest != nil && startedAuthDigest != incomingAuthDigest)
            || (checkMidFlightAuthSwitch && startedAuthDigest == nil && incomingAuthDigest != nil && incomingRpcDigest == nil)
        let rpcSwitched = (codexActiveAccountDigest != nil && incomingRpcDigest != nil && codexActiveAccountDigest != incomingRpcDigest)
        let authSwitched = (codexActiveAuthDigest != nil && incomingAuthDigest != nil && codexActiveAuthDigest != incomingAuthDigest)

        if midFlightAuthSwitched {
            clearPreviousCodexState()
            codexActiveAuthDigest = incomingAuthDigest
            codexActiveAccountDigest = nil
            codexNote = ""
            gptSyncState = .syncing
            codexPendingFollowUp = true
            updateStatusBarButton(now: now)
            if quotaPopover?.isShown == true { refreshQuotaPopover(now: now) }
            return
        }

        if confirmedRpcAuthRequired {
            clearPreviousCodexState()
            codexActiveAccountDigest = nil
            codexActiveAuthDigest = nil
        } else if rpcSwitched || authSwitched {
            clearPreviousCodexState()
            if let incomingRpcDigest {
                codexActiveAccountDigest = incomingRpcDigest
            } else if authSwitched {
                codexActiveAccountDigest = nil
            }
            if let incomingAuthDigest {
                codexActiveAuthDigest = incomingAuthDigest
            } else if rpcSwitched {
                codexActiveAuthDigest = nil
            }
        } else {
            if let incomingRpcDigest {
                codexActiveAccountDigest = incomingRpcDigest
            }
            if let incomingAuthDigest {
                codexActiveAuthDigest = incomingAuthDigest
            }
        }

        if let rl = rateLimits, let extracted = liveExtracted, liveSucceeded {
            codexConsecutiveFailures = 0
            codexLastFailureCategory = nil
            codexNextRetryAt = .distantPast
            codexLast = (rl, now)
            codexNote = ""
            gptSyncState = .ok

            if let five = extracted.fiveHour {
                let r = MenuQuotaReading(
                    remaining: five.remaining,
                    resetsAt: five.resetsAt,
                    sampledAt: now,
                    stale: false,
                    windowDurationMins: five.windowDurationMins
                ).rolledOver(now: now)
                menuQuotaReadings[.codexFiveHour] = r
            } else {
                menuQuotaReadings[.codexFiveHour] = nil
            }

            var weeklyExhaustedReset: Date? = nil
            var isWeeklyExhausted = false
            if let week = extracted.weekly {
                let r = MenuQuotaReading(
                    remaining: week.remaining,
                    resetsAt: week.resetsAt,
                    sampledAt: now,
                    stale: false,
                    windowDurationMins: week.windowDurationMins
                ).rolledOver(now: now)
                menuQuotaReadings[.codexWeekly] = r
                // R8 修复：仅对真实存在的短周期窗口施加周限额封顶，绝不为只有「1 小时 + 本周」等套餐凭空合成不存在的 5 小时窗口
                if !r.rolledOverFromReset && r.remaining <= 0 {
                    isWeeklyExhausted = true
                    weeklyExhaustedReset = r.resetsAt
                    if let five = extracted.fiveHour {
                        menuQuotaReadings[.codexFiveHour] = MenuQuotaReading(
                            remaining: 0.0,
                            resetsAt: r.resetsAt,
                            sampledAt: now,
                            stale: false,
                            windowDurationMins: five.windowDurationMins,
                            blockedByWeeklyLimit: true
                        )
                    }
                }
            } else {
                menuQuotaReadings[.codexWeekly] = nil
            }

            codexExtraReadings = extracted.others.map { item in
                let r = MenuQuotaReading(
                    remaining: item.remaining,
                    resetsAt: item.resetsAt,
                    sampledAt: now,
                    stale: false,
                    windowDurationMins: item.windowDurationMins
                ).rolledOver(now: now)
                if isWeeklyExhausted, let mins = item.windowDurationMins, mins < MenuQuotaWindow.weeklyDurationMins {
                    let capped = MenuQuotaReading(
                        remaining: 0.0,
                        resetsAt: weeklyExhaustedReset,
                        sampledAt: now,
                        stale: false,
                        windowDurationMins: mins,
                        blockedByWeeklyLimit: true
                    )
                    return CodexExtraReading(durationMins: mins, reading: capped)
                }
                return CodexExtraReading(durationMins: item.windowDurationMins, reading: r)
            }

            codexNotReportedWindows = []
            if extracted.fiveHour == nil && (extracted.weekly != nil || !extracted.others.isEmpty) {
                codexNotReportedWindows.insert(.codexFiveHour)
            }
            if extracted.weekly == nil && (extracted.fiveHour != nil || !extracted.others.isEmpty) {
                codexNotReportedWindows.insert(.codexWeekly)
            }

            updateStatusBarButton(now: now)
            if quotaPopover?.isShown == true {
                refreshQuotaPopover(now: now)
            }

            CodexQuotaSource.saveCachedReadings(
                fiveHour: menuQuotaReadings[.codexFiveHour],
                weekly: menuQuotaReadings[.codexWeekly],
                extras: codexExtraReadings,
                notReportedWindows: codexNotReportedWindows,
                accountDigest: codexActiveAccountDigest,
                authDigest: codexActiveAuthDigest,
                now: now
            )

            let summary = [MenuQuotaWindow.codexFiveHour, MenuQuotaWindow.codexWeekly]
                .compactMap { menuQuotaReadings[$0] != nil ? $0.title(for: menuQuotaReadings[$0], now: now) : nil }
                .joined(separator: "，")
            if !summary.isEmpty && summary != codexLastLoggedSummary {
                codexLastLoggedSummary = summary
                appLog("Codex 额度：\(summary)")
            }
        } else {
            let effectiveCategory: SubprocessErrorCategory = effectiveCategoryForClear ?? .unknownError
            if codexLastFailureCategory == effectiveCategory {
                codexConsecutiveFailures += 1
            } else {
                codexLastFailureCategory = effectiveCategory
                codexConsecutiveFailures = 1
            }
            codexNextRetryAt = now.addingTimeInterval(Self.codexRetryBackoff(failures: codexConsecutiveFailures, category: effectiveCategory))
            let friendly = CodexQuotaSource.humanErrorMessage(for: effectiveCategory)
            codexNote = friendly
            gptSyncState = .failed(friendly)
            appLogSubprocessFailure(module: .codex, category: effectiveCategory, exitCode: exitCode, durationMs: ms)

            codexExtraReadings = codexExtraReadings.map { extra in
                var rolled = extra.reading.rolledOver(now: now)
                rolled.stale = true
                return CodexExtraReading(durationMins: extra.durationMins, reading: rolled)
            }
            updateMenuQuotas([
                (.codexFiveHour, nil, nil, now, true),
                (.codexWeekly, nil, nil, now, true)
            ], now: now)
        }

        let tag = liveSucceeded ? "Codex 服务，\(String(format: "%.1f", Double(ms) / 1000)) 秒" : "未获取到：\(codexNote)"
        lastGptQuota = "\(Self.clock(from: now))（\(tag)）"
            + (codexLast.map { (!liveSucceeded ? "沿用 \(Self.hm($0.at, now: now))：" : "") + CodexQuotaSource.brief($0.rateLimits) } ?? "")
    }

    private func consumePendingCodexFollowUp() {
        guard codexPendingFollowUp, gptQuotaEnabled, !codexInFlight else { return }
        codexPendingFollowUp = false
        refreshCodexQuota(.now)
    }

    // MARK: Gemini / Claude（Antigravity）额度

    enum AgyWhy: String { case manual, now, turnEnd, tick, menuOpen }

    static let agyAllWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly]

    static func agyTickDue(since: TimeInterval, busyAgo: TimeInterval?) -> Bool {
        let busy = busyAgo.map { $0 < 600 } ?? false
        return since >= (busy ? 295 : 895)
    }

    static func agyRetryBackoff(failures: Int) -> TimeInterval {
        switch failures {
        case ...1: return 30
        case 2: return 120
        case 3: return 300
        default: return 900
        }
    }

    // MARK: 严格按账号隔离的已验证持久化缓存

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
        // R2 修复：仅当底层时间线文件此刻真实处于 verified 且身份一致时才允许落盘持久化（10s 异常宽限期内只保旧显示，绝不写缓存）
        guard case .verified(let email, let sinceMs) = identity,
              PowertoolsQuotaCache.currentIdentity() == identity,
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
            if r.blockedByWeeklyLimit {
                item["blockedByWeeklyLimit"] = true
            }
            // R1 修复：保存本地跨过重置点的推算标志，防止重启后把未确认推算值当成已确认满额
            if r.rolledOverFromReset {
                item["rolledOver"] = true
            }
            winPayload[wireKey] = item
        }
        if winPayload.isEmpty {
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
            guard sampledAt <= now.addingTimeInterval(60) else { continue }
            var resetsAt: Date? = nil
            if let rawReset = item["resetsAt"] {
                guard let resetNum = rawReset as? NSNumber,
                      CFGetTypeID(resetNum) != CFBooleanGetTypeID() else { continue }
                let resetEpoch = resetNum.doubleValue
                guard resetEpoch.isFinite, resetEpoch >= 0, resetEpoch <= maxValidEpochSec else { continue }
                resetsAt = Date(timeIntervalSince1970: resetEpoch)
            }
            let blocked = (item["blockedByWeeklyLimit"] as? Bool) == true
            let rolled = (item["rolledOver"] as? Bool) == true
            let reading = MenuQuotaReading(
                remaining: remaining,
                resetsAt: resetsAt,
                sampledAt: sampledAt,
                stale: true,
                rolledOverFromReset: rolled,
                blockedByWeeklyLimit: blocked
            ).rolledOver(now: now)
            if window.isFresh(reading, now: now) {
                restored[window] = reading
            }
        }
        return restored
    }

    static let agyIdentityGrace: TimeInterval = 10

    @discardableResult
    func reconcileAntigravityIdentity(now: Date = Date()) -> (identity: PowertoolsQuotaCache.AccountIdentity, switched: Bool) {
        let identity = PowertoolsQuotaCache.currentIdentity()
        switch identity {
        case .verified, .missing:
            agyIdentityBadSince = nil
        case .invalid:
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
                lastAgyNote = ""
                agyLastResult = ""
                agyNotReportedWindows.removeAll()
                agyDisabledAt.removeAll()
                updateMenuQuotas(Self.agyAllWindows.map { ($0, nil, nil, now, false) }, now: now)
                appLog("Antigravity 账号身份暂不可确认（时间线异常），已隐藏旧显示")
            }
            return (.invalid, hadState)

        case .verified(let email, _):
            if agyVerifiedIdentity == identity {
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
            agyDisabledAt.removeAll()
            lastAgyNote = ""
            agyLastResult = ""
            if agySyncState == .accountUnknown { agySyncState = .idle }

            let restored = loadAgyVerifiedCache(for: identity, now: now)
            let atomicUpdates: [QuotaWindowUpdate] = Self.agyAllWindows.map { w in
                if let r = restored[w] {
                    return QuotaWindowUpdate(
                        window: w,
                        remaining: r.remaining,
                        resetsAt: r.resetsAt,
                        sampledAt: r.sampledAt,
                        stale: true,
                        rolledOverFromReset: r.rolledOverFromReset,
                        blockedByWeeklyLimit: r.blockedByWeeklyLimit
                    )
                }
                return QuotaWindowUpdate(window: w, remaining: nil, resetsAt: nil, sampledAt: now, stale: false)
            }
            applyQuotaWindowUpdates(atomicUpdates, now: now)
            if wasDifferentVerified {
                appLog("Antigravity 检测到账号切换（\(identity.anonymizedTag)），已原子切换状态")
            } else if !restored.isEmpty {
                appLog("Antigravity 已恢复同账号上次确认缓存（\(identity.anonymizedTag)，\(restored.count) 项）")
            }
            return (identity, wasDifferentVerified)

        case .missing:
            if agyVerifiedIdentity != nil {
                agyVerifiedIdentity = nil
                hasPowertoolsLastScope = false
                powertoolsLastScope = nil
                agyRequestGen &+= 1
                agyConsecutiveFailures = 0
                agyNextRetryAt = .distantPast
                agyNotReportedWindows.removeAll()
                agyDisabledAt.removeAll()
                lastAgyNote = ""
                agyLastResult = ""
                updateMenuQuotas(Self.agyAllWindows.map { ($0, nil, nil, now, false) }, now: now)
                return (.missing, true)
            }
            return (.missing, false)
        }
    }

    private func activeAntigravityWindows() -> [MenuQuotaWindow] {
        Self.agyAllWindows.filter { $0.isEnabled() }
    }

    func antigravityNeedsRecovery(now: Date = Date()) -> Bool {
        let targets = activeAntigravityWindows()
        guard !targets.isEmpty else { return false }
        return targets.contains { w in
            if agyNotReportedWindows.contains(w) { return false }
            guard let r = menuQuotaReadings[w], w.isFresh(r, now: now) else { return true }
            if r.stale { return true }
            if r.resetsAt == nil && !r.blockedByWeeklyLimit && r.remaining >= 1.0 && now.timeIntervalSince(r.sampledAt) >= MenuQuotaReading.noResetProactiveRefreshAge {
                return true
            }
            // R2 修复：有重置时间的读数超过采样时效（360s）后应进入后台恢复，不再空等 15 分钟
            if r.resetsAt != nil && now.timeIntervalSince(r.sampledAt) >= MenuQuotaReading.staleSampleRefreshAge {
                return true
            }
            return false
        }
    }

    private func canReplaceExisting(_ window: MenuQuotaWindow, with incomingSampledAt: Date, now: Date) -> Bool {
        if let disAt = agyDisabledAt[window], now.timeIntervalSince(disAt) <= 7 * 86_400, incomingSampledAt < disAt {
            return false
        }
        guard let existing = menuQuotaReadings[window], window.isFresh(existing, now: now) else { return true }
        return incomingSampledAt >= existing.sampledAt
    }

    private func recordDisabledWindow(_ window: MenuQuotaWindow, at disabledAt: Date) {
        if let prev = agyDisabledAt[window], prev > disabledAt { return }
        agyDisabledAt[window] = disabledAt
    }

    private static let powertoolsReadQueue = DispatchQueue(label: "quotum.powertools.read", qos: .userInitiated)

    /// R7 修复：在后台串行队列完成 Powertools 文件指纹校验与 JSON 解析，回到主线程后再经身份/代次核验合并，绝不阻塞弹窗交互或动画
    func syncAntigravityFromPowertoolsCacheAsync(onlyIfFileChanged: Bool = false,
                                                 completion: ((Bool) -> Void)? = nil) {
        guard anyAntigravityQuotaEnabled else {
            completion?(false)
            return
        }
        let knownFp = powertoolsQuotaFingerprint
        let knownIdentity = agyVerifiedIdentity
        Self.powertoolsReadQueue.async { [weak self] in
            let now = Date()
            let currentIdentity = PowertoolsQuotaCache.currentIdentity()
            let identityChanged = (currentIdentity != knownIdentity)
            let fp = PowertoolsQuotaCache.fingerprint()
            if onlyIfFileChanged {
                guard let fp else {
                    DispatchQueue.main.async { completion?(false) }
                    return
                }
                if !identityChanged && fp == knownFp {
                    DispatchQueue.main.async { completion?(false) }
                    return
                }
            }
            let snap = PowertoolsQuotaCache.readSnapshot(now: now)
            DispatchQueue.main.async {
                guard let self else {
                    completion?(false)
                    return
                }
                let covered = self.applyPowertoolsCacheSnapshot(
                    snap,
                    fingerprint: fp,
                    onlyIfFileChanged: onlyIfFileChanged,
                    now: now
                )
                completion?(covered)
            }
        }
    }

    @discardableResult
    func syncAntigravityFromPowertoolsCache(now: Date = Date(), onlyIfFileChanged: Bool = false) -> Bool {
        guard anyAntigravityQuotaEnabled else { return false }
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

        let snap = PowertoolsQuotaCache.readSnapshot(now: now)
        return applyPowertoolsCacheSnapshot(
            snap,
            fingerprint: fp,
            onlyIfFileChanged: onlyIfFileChanged,
            reconciled: (identity, identitySwitched),
            now: now
        )
    }

    private func applyPowertoolsCacheSnapshot(_ snap: PowertoolsQuotaCache.Snapshot?,
                                              fingerprint fp: PowertoolsQuotaCache.FileFingerprint?,
                                              onlyIfFileChanged: Bool,
                                              reconciled: (PowertoolsQuotaCache.AccountIdentity, Bool)? = nil,
                                              now: Date) -> Bool {
        guard anyAntigravityQuotaEnabled else { return false }
        let (identity, identitySwitched) = reconciled ?? reconcileAntigravityIdentity(now: now)
        if identity == .invalid { return false }

        if agyInFlight {
            if identitySwitched {
                enqueueAgyFollowUp(.now)
            }
            return false
        }

        guard let snap else {
            if onlyIfFileChanged && identitySwitched {
                refreshAntigravityQuota(.now, now: now)
            }
            return false
        }

        if snap.identity != identity {
            if case .verified = identity, snap.identity == .invalid {
                return false
            }
            let (latestIdentity, _) = reconcileAntigravityIdentity(now: now)
            if onlyIfFileChanged && latestIdentity != .invalid {
                refreshAntigravityQuota(.now, now: now)
            }
            return false
        }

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
                agyDisabledAt.removeAll()
                lastAgyNote = ""
                agyLastResult = ""
            }
            hasPowertoolsLastScope = true
            powertoolsLastScope = snap.scope
        }

        powertoolsQuotaFingerprint = fp

        var updates: [QuotaWindowUpdate] = []
        var acceptedFromSnap = Set<MenuQuotaWindow>()
        for window in Self.agyAllWindows {
            if let incoming = snap.readings[window] {
                if sameConfirmedScope && !canReplaceExisting(window, with: incoming.sampledAt, now: now) {
                    continue
                }
                agyDisabledAt[window] = nil
                agyNotReportedWindows.remove(window)
                acceptedFromSnap.insert(window)
                updates.append(QuotaWindowUpdate(
                    window: window,
                    remaining: incoming.remaining,
                    resetsAt: incoming.resetsAt,
                    sampledAt: incoming.sampledAt,
                    stale: false,
                    blockedByWeeklyLimit: incoming.blockedByWeeklyLimit
                ))
            } else if let disabledAt = snap.disabledWindows[window] {
                if sameConfirmedScope && !canReplaceExisting(window, with: disabledAt, now: now) {
                    continue
                }
                recordDisabledWindow(window, at: disabledAt)
                agyNotReportedWindows.insert(window)
                acceptedFromSnap.insert(window)
                updates.append(QuotaWindowUpdate(window: window, remaining: nil, resetsAt: nil, sampledAt: disabledAt, stale: false))
            } else if !sameConfirmedScope {
                agyDisabledAt[window] = nil
                updates.append(QuotaWindowUpdate(window: window, remaining: nil, resetsAt: nil, sampledAt: now, stale: false))
            }
        }
        enforceAntigravityFamilyWeeklyCap(on: &updates, notReported: &agyNotReportedWindows, now: now)

        var projected = menuQuotaReadings
        for u in updates {
            if let rem = u.remaining {
                projected[u.window] = MenuQuotaReading(
                    remaining: rem,
                    resetsAt: u.resetsAt,
                    sampledAt: u.sampledAt,
                    stale: u.stale,
                    blockedByWeeklyLimit: u.blockedByWeeklyLimit
                )
            } else if !u.stale {
                projected[u.window] = nil
            }
        }
        let targetWindows = activeAntigravityWindows()
        // R1 修复：依据最终合并后的有效状态判定覆盖率，不再只凭原始快照键名短路：
        // 1. 本轮已合入快照的窗口：需最终状态非空或明确为不适用；
        // 2. 快照含该窗口但因内存已有更新读数被拒绝：需同账号且最终合并后的内存读数仍然有效、非 stale 且未超采样时效（R1 解除周封顶置 nil 后必为 false）；
        // 3. 快照缺失该窗口：仅允许同账号新鲜的满额无倒计时读数豁免。
        let fullyCovered = targetWindows.allSatisfy { w in
            if acceptedFromSnap.contains(w) {
                return projected[w] != nil || agyNotReportedWindows.contains(w)
            }
            if snap.readings[w] != nil || snap.disabledWindows[w] != nil {
                guard sameConfirmedScope else { return false }
                if agyNotReportedWindows.contains(w) { return true }
                guard let r = projected[w],
                      !r.stale,
                      w.isFresh(r, now: now),
                      now.timeIntervalSince(r.sampledAt) < MenuQuotaReading.staleSampleRefreshAge else { return false }
                return true
            }
            guard sameConfirmedScope,
                  let r = projected[w],
                  !r.stale,
                  r.resetsAt == nil,
                  !r.blockedByWeeklyLimit,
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
            applyQuotaWindowUpdates(updates, now: now)
            if case .verified = snap.identity {
                persistAgyVerifiedCache(identity: snap.identity, now: now)
            }
            let logWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly].filter { $0.isEnabled() }
            let result = logWindows.map { $0.title(for: menuQuotaReadings[$0], now: now) }.joined(separator: "，")
            if result != agyLastResult {
                agyLastResult = result
                appLog("Antigravity 额度（缓存 \(identity.anonymizedTag)）：\(result)")
            }
        }

        if onlyIfFileChanged && (identitySwitched || legacyScopeSwitched) && !fullyCovered {
            refreshAntigravityQuota(.now, now: now)
        }
        return fullyCovered
    }

    /// 统一在应用层收口同家族周额度归零封顶不变量：
    /// 无论来源是本地缓存还是 CLI（也无论 5h 返回 active、disabled 还是直接缺失），只要同家族本周额度处于有效周期内的 0%，5 小时窗口必须统一封顶为 0% 并绑定周重置时间。
    private func enforceAntigravityFamilyWeeklyCap(on updates: inout [QuotaWindowUpdate],
                                                   notReported: inout Set<MenuQuotaWindow>,
                                                   now: Date) {
        let families: [(weekly: MenuQuotaWindow, fiveHour: MenuQuotaWindow)] = [
            (.geminiWeekly, .geminiFiveHour),
            (.claudeWeekly, .claudeFiveHour)
        ]
        for pair in families {
            let effectiveWeekly: (remaining: Double, resetsAt: Date?, sampledAt: Date, stale: Bool, rolledOver: Bool)? = {
                if let idx = updates.lastIndex(where: { $0.window == pair.weekly }) {
                    let u = updates[idx]
                    if let rem = u.remaining {
                        if let rst = u.resetsAt, rst <= now {
                            return (1.0, nil, u.sampledAt, true, true)
                        }
                        return (rem, u.resetsAt, u.sampledAt, u.stale, u.rolledOverFromReset)
                    } else if u.stale, let existing = menuQuotaReadings[pair.weekly]?.rolledOver(now: now) {
                        return (existing.remaining, existing.resetsAt, existing.sampledAt, true, existing.rolledOverFromReset)
                    }
                    return nil
                }
                if let existing = menuQuotaReadings[pair.weekly]?.rolledOver(now: now) {
                    return (existing.remaining, existing.resetsAt, existing.sampledAt, existing.stale, existing.rolledOverFromReset)
                }
                return nil
            }()
            guard let wk = effectiveWeekly else { continue }
            if !wk.rolledOver && wk.remaining <= 0 {
                agyDisabledAt[pair.fiveHour] = nil
                notReported.remove(pair.fiveHour)
                let capped = QuotaWindowUpdate(
                    window: pair.fiveHour,
                    remaining: 0.0,
                    resetsAt: wk.resetsAt,
                    sampledAt: wk.sampledAt,
                    stale: wk.stale,
                    rolledOverFromReset: false,
                    blockedByWeeklyLimit: true
                )
                if let idx = updates.firstIndex(where: { $0.window == pair.fiveHour }) {
                    updates[idx] = capped
                } else {
                    updates.append(capped)
                }
            } else if wk.remaining > 0 {
                // R1 修复：周额度恢复为正数时，若 5h 窗口仍残留旧的合成周封顶（且本轮没有新的非封顶 5h 读数覆盖它），主动解除封顶并交由下轮同步确认
                let hasIncomingFiveHour = updates.contains(where: { $0.window == pair.fiveHour && ($0.remaining != nil ? !$0.blockedByWeeklyLimit : true) })
                let existingBlocked = menuQuotaReadings[pair.fiveHour]?.blockedByWeeklyLimit == true
                if !hasIncomingFiveHour && existingBlocked {
                    notReported.remove(pair.fiveHour)
                    updates.removeAll { $0.window == pair.fiveHour }
                    updates.append(QuotaWindowUpdate(
                        window: pair.fiveHour,
                        remaining: nil,
                        resetsAt: nil,
                        sampledAt: wk.sampledAt,
                        stale: false
                    ))
                }
            }
        }
    }

    func enqueueAgyFollowUp(_ why: AgyWhy) {
        if agyPendingFollowUpWhy == .manual { return }
        if why == .manual { agyPendingFollowUpWhy = .manual; return }
        if agyPendingFollowUpWhy == .now { return }
        agyPendingFollowUpWhy = why
    }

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

    /// R5 修复：合并同一轮系统唤醒 + 屏幕唤醒触发的 Codex 刷新，避免连续并发发出两次 `.now` 查询
    func scheduleCodexPostWakeRefresh(delay: TimeInterval = 2.0, now: Date = Date()) {
        guard gptQuotaEnabled else { return }
        codexWakeWorkItem?.cancel()
        codexWakeWorkItem = nil
        guard delay > 0 else {
            refreshCodexQuota(.now, now: now)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.codexWakeWorkItem = nil
            guard !self.screensAsleep, self.gptQuotaEnabled else { return }
            self.codexNextRetryAt = .distantPast
            self.refreshCodexQuota(.now)
        }
        codexWakeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func refreshAntigravityQuota(_ why: AgyWhy = .now, timeout: TimeInterval = 25, now: Date = Date(), precomputedCacheCovered: Bool? = nil) {
        guard anyAntigravityQuotaEnabled else { return }
        if why == .tick && screensAsleep { return }
        if agyWakeQuietUntil > now.addingTimeInterval(120) { agyWakeQuietUntil = now }
        if why == .tick && now < agyWakeQuietUntil { return }
        if agyInFlight || AgyQuotaSource.isBusy {
            if why == .turnEnd || why == .now || why == .manual { enqueueAgyFollowUp(why) }
            return
        }
        let cacheFullyCovered = precomputedCacheCovered ?? syncAntigravityFromPowertoolsCache(now: now)
        // 本地 agy-powertools 缓存已完整且在有效期内时，所有自动/打开弹窗触发 (.now / .menuOpen / .tick / .turnEnd) 均零子进程直接返回，
        // 避免无谓拉起 `agy` 触发 macOS 授权弹窗。
        if cacheFullyCovered && why != .manual {
            return
        }
        // R5 修复：唤醒静默期内允许读本地缓存，但 `.menuOpen` 同样延迟发起 CLI，避免刚唤醒网络未稳时抢跑
        if why == .menuOpen && now < agyWakeQuietUntil { return }
        let (alignedIdentity, _) = reconcileAntigravityIdentity(now: now)
        // R2 修复：10 秒时间线损坏宽限期内（agyIdentityBadSince != nil）仅维持旧显示，暂停发起新的 CLI 查询
        if alignedIdentity == .invalid || agyIdentityBadSince != nil { return }

        if agyNextRetryAt > now.addingTimeInterval(900) { agyNextRetryAt = now }
        if agyLiveAt > now.addingTimeInterval(60) { agyLiveAt = .distantPast }

        let since = max(0, now.timeIntervalSince(agyLiveAt))
        let needsRecovery = antigravityNeedsRecovery(now: now)
        let retryReady = now >= agyNextRetryAt

        let shouldAsk: Bool
        switch why {
        case .manual, .now:
            shouldAsk = true
        case .menuOpen:
            shouldAsk = needsRecovery ? (retryReady && since >= 15) : (since >= 30)
        case .turnEnd:
            shouldAsk = needsRecovery ? (retryReady && since >= 30) : (since >= 180)
        case .tick:
            if needsRecovery {
                shouldAsk = retryReady
            } else {
                shouldAsk = Self.agyTickDue(since: since, busyAgo: agyBusyAt.map { now.timeIntervalSince($0) })
            }
        }
        guard shouldAsk else { return }

        agyLiveAt = now
        agyRequestGen &+= 1
        let gen = agyRequestGen
        agyActiveInFlightGen = gen
        agySyncState = .syncing
        let cliStartedAt = now
        let cliStartIdentity = alignedIdentity
        let cliStartHadScope = hasPowertoolsLastScope
        let cliStartScope = powertoolsLastScope
        if quotaPopover?.isShown == true { refreshQuotaPopover(now: now) }

        AgyQuotaSource.findBinary(ignoreNegativeCache: why == .manual) { [weak self] binary in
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
              anyAntigravityQuotaEnabled,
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
        let matchesActiveInFlight = (gen == nil) || (agyActiveInFlightGen == gen)
        if matchesActiveInFlight {
            agyActiveInFlightGen = nil
        }
        if let gen, gen != agyRequestGen {
            if matchesActiveInFlight && !AgyQuotaSource.isBusy { consumePendingAgyFollowUp() }
            return
        }
        guard anyAntigravityQuotaEnabled else {
            agyPendingFollowUpWhy = nil
            return
        }

        let currentIdentity = reconcileAntigravityIdentity(now: now).identity
        // R2 修复：时间线损坏的 10 秒宽限期内只保留旧显示，暂停接受任何新返回的 CLI 结果或写入缓存；同时复位 .syncing 并挂起待恢复刷新
        if agyIdentityBadSince != nil {
            if agySyncState == .syncing { agySyncState = .idle }
            enqueueAgyFollowUp(.now)
            if quotaPopover?.isShown == true { refreshQuotaPopover(now: now) }
            appLog("Antigravity CLI 返回处于账号身份宽限期，暂不合入（why=\(why.rawValue)）")
            return
        }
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

        let allWindows: [(window: MenuQuotaWindow, group: String, label: String)] = [
            (.geminiFiveHour, "Gemini", "Gemini 5小时"),
            (.geminiWeekly, "Gemini", "Gemini 本周"),
            (.claudeFiveHour, "Claude/GPT", "Claude/GPT 5小时"),
            (.claudeWeekly, "Claude/GPT", "Claude/GPT 本周")
        ]

        let cliObservedAt = min(cliStartedAt, now)
        var updates: [QuotaWindowUpdate] = []
        var newNotReported: Set<MenuQuotaWindow> = []
        // B4 修复：菜单栏按分窗口进度条消费，仅当返回载荷包含非空结构化 `bars` 时才算有效同步；
        // 若意外收到不含 `bars` 的旧版无周期载荷，降级按同步失败保留既有缓存（标 stale），绝不假报 `.ok` 并把全部窗口置为未返回。
        let structuredBars = (quota?["bars"] as? [[String: Any]]).flatMap { $0.isEmpty ? nil : $0 }
        let effectiveState: AgySyncState = (quota != nil && structuredBars == nil) ? .failed("未返回分窗口额度数据") : state
        let effectiveNote: String = (quota != nil && structuredBars == nil) ? "未返回分窗口额度数据" : note
        agySyncState = effectiveState
        lastAgyNote = effectiveNote

        if let bars = structuredBars {
            agyConsecutiveFailures = 0
            agyLastSuccessAt = now
            for entry in allWindows {
                let usableDisk: MenuQuotaReading? = {
                    guard snapMatchesCurrentIdentity,
                          let d = liveSnap?.readings[entry.window],
                          entry.window.isFresh(d, now: now),
                          canReplaceExisting(entry.window, with: d.sampledAt, now: now) else { return nil }
                    return d
                }()
                if let bar = bars.first(where: { $0["group"] as? String == entry.group && $0["label"] as? String == entry.label }) {
                    if bar["unknown"] as? Bool == true {
                        // B2 修复：上游新版 CLI 明确省略 remaining_fraction 表示当前额度未知（绝非 0%）；
                        // 有新鲜磁盘快照优先采用，否则保留旧值并标记 stale，不判为不适用也不触发周归零封顶。
                        if let d = usableDisk {
                            agyDisabledAt[entry.window] = nil
                            updates.append(QuotaWindowUpdate(window: entry.window, remaining: d.remaining, resetsAt: d.resetsAt, sampledAt: d.sampledAt, stale: false, blockedByWeeklyLimit: d.blockedByWeeklyLimit))
                        } else {
                            updates.append(QuotaWindowUpdate(window: entry.window, remaining: nil, resetsAt: nil, sampledAt: now, stale: true))
                        }
                        continue
                    }
                    if bar["disabled"] as? Bool == true && bar["blockedByWeekly"] as? Bool != true {
                        // 上游显式标记该桶未启用（且非周限额耗尽封顶）：若本地快照有更新的可用记录按时间优先，否则记录禁用时间戳并清空旧虚假读数
                        if snapMatchesCurrentIdentity, let d = usableDisk, d.sampledAt > cliObservedAt {
                            agyDisabledAt[entry.window] = nil
                            updates.append(QuotaWindowUpdate(window: entry.window, remaining: d.remaining, resetsAt: d.resetsAt, sampledAt: d.sampledAt, stale: false, blockedByWeeklyLimit: d.blockedByWeeklyLimit))
                        } else if canReplaceExisting(entry.window, with: cliObservedAt, now: now) {
                            recordDisabledWindow(entry.window, at: cliObservedAt)
                            newNotReported.insert(entry.window)
                            updates.append(QuotaWindowUpdate(window: entry.window, remaining: nil, resetsAt: nil, sampledAt: cliObservedAt, stale: false))
                        } else {
                            newNotReported.insert(entry.window)
                        }
                        continue
                    }
                    let isBlocked = (bar["blockedByWeekly"] as? Bool) == true
                    let reset = (bar["reset"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                    if snapMatchesCurrentIdentity, let disAt = liveSnap?.disabledWindows[entry.window], disAt > cliObservedAt {
                        recordDisabledWindow(entry.window, at: disAt)
                        newNotReported.insert(entry.window)
                        updates.append(QuotaWindowUpdate(window: entry.window, remaining: nil, resetsAt: nil, sampledAt: disAt, stale: false))
                        continue
                    }
                    if let reset, reset <= now {
                        if let d = usableDisk {
                            agyDisabledAt[entry.window] = nil
                            updates.append(QuotaWindowUpdate(window: entry.window, remaining: d.remaining, resetsAt: d.resetsAt, sampledAt: d.sampledAt, stale: false, blockedByWeeklyLimit: d.blockedByWeeklyLimit))
                        } else if canReplaceExisting(entry.window, with: cliObservedAt, now: now) {
                            agyDisabledAt[entry.window] = nil
                            updates.append(QuotaWindowUpdate(window: entry.window, remaining: 1.0, resetsAt: reset, sampledAt: cliObservedAt, stale: true))
                        } else if agyDisabledAt[entry.window] != nil {
                            newNotReported.insert(entry.window)
                        }
                    } else if let left = bar["left"] as? Double {
                        if let d = usableDisk, d.sampledAt > cliObservedAt {
                            agyDisabledAt[entry.window] = nil
                            updates.append(QuotaWindowUpdate(window: entry.window, remaining: d.remaining, resetsAt: d.resetsAt, sampledAt: d.sampledAt, stale: false, blockedByWeeklyLimit: d.blockedByWeeklyLimit))
                            continue
                        }
                        if !canReplaceExisting(entry.window, with: cliObservedAt, now: now) {
                            if agyDisabledAt[entry.window] != nil { newNotReported.insert(entry.window) }
                            continue
                        }
                        agyDisabledAt[entry.window] = nil
                        updates.append(QuotaWindowUpdate(window: entry.window, remaining: left, resetsAt: reset, sampledAt: cliObservedAt, stale: false, blockedByWeeklyLimit: isBlocked))
                    } else if let d = usableDisk {
                        agyDisabledAt[entry.window] = nil
                        updates.append(QuotaWindowUpdate(window: entry.window, remaining: d.remaining, resetsAt: d.resetsAt, sampledAt: d.sampledAt, stale: false, blockedByWeeklyLimit: d.blockedByWeeklyLimit))
                    } else {
                        newNotReported.insert(entry.window)
                        updates.append(QuotaWindowUpdate(window: entry.window, remaining: nil, resetsAt: nil, sampledAt: now, stale: true))
                    }
                } else if snapMatchesCurrentIdentity, let disAt = liveSnap?.disabledWindows[entry.window], canReplaceExisting(entry.window, with: disAt, now: now) {
                    recordDisabledWindow(entry.window, at: disAt)
                    newNotReported.insert(entry.window)
                    updates.append(QuotaWindowUpdate(window: entry.window, remaining: nil, resetsAt: nil, sampledAt: disAt, stale: false))
                } else if let d = usableDisk {
                    agyDisabledAt[entry.window] = nil
                    updates.append(QuotaWindowUpdate(window: entry.window, remaining: d.remaining, resetsAt: d.resetsAt, sampledAt: d.sampledAt, stale: false, blockedByWeeklyLimit: d.blockedByWeeklyLimit))
                } else {
                    newNotReported.insert(entry.window)
                    updates.append(QuotaWindowUpdate(window: entry.window, remaining: nil, resetsAt: nil, sampledAt: now, stale: true))
                }
            }
            enforceAntigravityFamilyWeeklyCap(on: &updates, notReported: &newNotReported, now: now)
            agyNotReportedWindows = newNotReported
        } else {
            agyConsecutiveFailures += 1
            let backoff: TimeInterval = (state == .binaryMissing) ? 60 : Self.agyRetryBackoff(failures: agyConsecutiveFailures)
            agyNextRetryAt = now.addingTimeInterval(backoff)
            for entry in allWindows {
                if snapMatchesCurrentIdentity,
                   let disAt = liveSnap?.disabledWindows[entry.window],
                   canReplaceExisting(entry.window, with: disAt, now: now) {
                    recordDisabledWindow(entry.window, at: disAt)
                    agyNotReportedWindows.insert(entry.window)
                    updates.append(QuotaWindowUpdate(window: entry.window, remaining: nil, resetsAt: nil, sampledAt: disAt, stale: false))
                } else if snapMatchesCurrentIdentity,
                          let fresh = liveSnap?.readings[entry.window],
                          entry.window.isFresh(fresh, now: now),
                          canReplaceExisting(entry.window, with: fresh.sampledAt, now: now) {
                    agyDisabledAt[entry.window] = nil
                    agyNotReportedWindows.remove(entry.window)
                    updates.append(QuotaWindowUpdate(window: entry.window, remaining: fresh.remaining, resetsAt: fresh.resetsAt, sampledAt: fresh.sampledAt, stale: false, blockedByWeeklyLimit: fresh.blockedByWeeklyLimit))
                } else {
                    updates.append(QuotaWindowUpdate(window: entry.window, remaining: nil, resetsAt: nil, sampledAt: now, stale: true))
                }
            }
            enforceAntigravityFamilyWeeklyCap(on: &updates, notReported: &agyNotReportedWindows, now: now)
        }

        applyQuotaWindowUpdates(updates, now: now)

        if structuredBars != nil {
            if antigravityNeedsRecovery(now: now) {
                let busy = agyBusyAt.map { now.timeIntervalSince($0) < 600 } ?? false
                agyNextRetryAt = now.addingTimeInterval(busy ? 300 : 900)
            } else {
                agyNextRetryAt = .distantPast
            }
            if case .verified = currentIdentity {
                persistAgyVerifiedCache(identity: currentIdentity, now: now)
            }
        }

        let logWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly].filter { $0.isEnabled() }
        let result: String
        if structuredBars == nil {
            let nextSec = max(0, Int(agyNextRetryAt.timeIntervalSince(now).rounded()))
            result = "\(effectiveNote)（why=\(why.rawValue) \(currentIdentity.anonymizedTag) 第 \(agyConsecutiveFailures) 次失败，\(nextSec)s 后重试）"
        } else {
            result = "（why=\(why.rawValue) \(currentIdentity.anonymizedTag)）" + logWindows.map { $0.title(for: menuQuotaReadings[$0], now: now) }.joined(separator: "，")
        }
        if result != agyLastResult {
            agyLastResult = result
            appLog("Antigravity 额度：\(result)")
        }

        if !AgyQuotaSource.isBusy {
            consumePendingAgyFollowUp()
        }
    }

    /// 定时把已过重置时间的窗口转成「满额 100%、待刷新确认」，同步更新菜单栏与已打开弹层。
    func purgeExpiredQuotaDisplay(now: Date = Date()) {
        var changed = false
        for window in enabledQuotaWindows() {
            if let r = menuQuotaReadings[window], !window.isFresh(r, now: now) {
                menuQuotaReadings[window] = r.rolledOver(now: now)
                changed = true
            }
        }
        if gptQuotaEnabled && !codexExtraReadings.isEmpty {
            for idx in codexExtraReadings.indices {
                let r = codexExtraReadings[idx].reading
                if let reset = r.resetsAt, reset <= now {
                    codexExtraReadings[idx] = codexExtraReadings[idx].rolledOver(now: now)
                    changed = true
                }
            }
        }
        if changed {
            updateStatusBarButton(now: now)
            if quotaPopover?.isShown == true {
                refreshQuotaPopover(now: now)
            }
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

    static func antigravityParse(_ obj: Any) -> [String: Any]? { antigravitySummary(obj) ?? antigravityQuota(obj) }

    static func antigravityResetTime(_ stamp: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
            ?? (try? Date.ISO8601FormatStyle().parse(stamp))
    }

    static func normalizedAntigravityReset(_ date: Date?, remaining: Double) -> Date? {
        guard let date else { return nil }
        if remaining >= 1.0 && date == Date(timeIntervalSince1970: 0) {
            return nil
        }
        return date
    }

    static func antigravitySummary(_ obj: Any) -> [String: Any]? {
        let root = obj as? [String: Any]
        let responseGroups = (root?["response"] as? [String: Any])?["groups"] as? [[String: Any]]
        let cliGroups = ((root?["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]]
        let isModernCliPayload = (responseGroups == nil && cliGroups != nil)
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
            let pool = isGemini ? "Gemini" : isGPT ? "Claude/GPT" : title.replacingOccurrences(of: "^Gemini\\s+(\\d+\\s+)?", with: "", options: .regularExpression)
            let buckets = g["buckets"] as? [[String: Any]] ?? []
            var activeCands: [(win: String, window: String, left: Double, reset: Date?)] = []
            var disabledBuckets: [(win: String, window: String, reset: Date?)] = []
            var unknownBuckets: [(win: String, window: String)] = []

            for b in buckets {
                let win = (b["window"] as? String ?? "").lowercased()
                let fallbackLabel = ((b["displayName"] as? String) ?? (b["name"] as? String)).flatMap { $0.isEmpty ? nil : $0 } ?? win
                let window = ["weekly": "本周", "daily": "今日", "5h": "5小时"][win] ?? fallbackLabel
                let resetStamp = (b["resetTime"] as? String) ?? (b["reset_time"] as? String)
                let rawResetDate = resetStamp.flatMap(antigravityResetTime)
                let isDisabled = (b["disabled"] as? Bool) == true

                if isDisabled {
                    // 参考 CodexBar：disabled 为 true 的桶（如周额度耗尽后 5h 返回 disabled:true, remaining_fraction:1）绝不可当作有效 100% 满额
                    disabledBuckets.append((win, window, rawResetDate))
                    continue
                }

                let hasIdentity = !win.isEmpty || !window.isEmpty || (b["id"] as? String)?.isEmpty == false || rawResetDate != nil
                let left: Double
                switch parseFraction(b, keys: ["remainingFraction", "remaining_fraction"]) {
                case .value(let v):
                    left = v
                case .missing:
                    guard hasIdentity else { continue }
                    if isModernCliPayload {
                        // B2 修复：agy >= 1.5.28 在额度数据不可获取时会省略 remaining_fraction / remaining_amount，
                        // 必须按「未知」保留旧值并标记过期，严禁误判为 0% 或错误封顶同家族 5 小时窗口！
                        unknownBuckets.append((win, window))
                        continue
                    }
                    left = 0.0
                case .invalid:
                    continue
                }
                let resetDate = normalizedAntigravityReset(rawResetDate, remaining: left)
                activeCands.append((win, window, left, resetDate))
            }

            let exhaustedWeekly = activeCands.first { $0.win == "weekly" && $0.left <= 0 }
            let tightest = activeCands.reduce(nil as (win: String, window: String, left: Double, reset: Date?)?) { best, c in
                guard let b = best else { return c }
                return c.left < b.left || (c.left == b.left && (c.reset ?? .distantPast) > (b.reset ?? .distantPast)) ? c : b
            }
            if let t = tightest {
                let five = activeCands.first { $0.win == "5h" }
                let pick = t.left > 0.1 && five != nil && five!.left < 1 ? five! : t
                let totalKnownSlots = activeCands.count + (exhaustedWeekly != nil && disabledBuckets.contains(where: { $0.win == "5h" }) ? 1 : 0)
                rows.append((totalKnownSlots > 1 ? "\(name) \(pick.window)" : name, pick.left, pick.reset))
            } else if disabledBuckets.isEmpty && unknownBuckets.isEmpty {
                continue
            }

            var groupBars: [(win: String, dict: [String: Any])] = []
            for c in activeCands {
                if c.win == "5h", let wk = exhaustedWeekly {
                    // 同家族周额度已耗尽但上游仍将 5h 作为 active 返回时，同样强制封顶为 0% 并绑定周重置时间
                    var bar: [String: Any] = [
                        "label": "\(pool) \(c.window)",
                        "left": 0.0,
                        "group": pool,
                        "blockedByWeekly": true
                    ]
                    if let d = wk.reset {
                        let sec = d.timeIntervalSince1970
                        if sec.isFinite && sec >= 0 && sec <= PowertoolsQuotaCache.maxValidEpochMs / 1000.0 {
                            bar["reset"] = Int(sec)
                        }
                    }
                    groupBars.append((c.win, bar))
                    continue
                }
                var bar: [String: Any] = ["label": "\(pool) \(c.window)", "left": c.left, "group": pool]
                if let d = c.reset {
                    let sec = d.timeIntervalSince1970
                    if sec.isFinite && sec >= 0 && sec <= PowertoolsQuotaCache.maxValidEpochMs / 1000.0 {
                        bar["reset"] = Int(sec)
                    }
                }
                groupBars.append((c.win, bar))
            }
            for db in disabledBuckets {
                if db.win == "5h", let wk = exhaustedWeekly {
                    var bar: [String: Any] = [
                        "label": "\(pool) \(db.window)",
                        "left": 0.0,
                        "group": pool,
                        "disabled": true,
                        "blockedByWeekly": true
                    ]
                    // B3 修复：周额度归零封顶的 5h 窗口严格绑定周重置时间 `wk.reset`（绝不回退被禁用的 `db.reset`，杜绝提前 rolledOver 回满 100%）
                    if let d = wk.reset {
                        let sec = d.timeIntervalSince1970
                        if sec.isFinite && sec >= 0 && sec <= PowertoolsQuotaCache.maxValidEpochMs / 1000.0 {
                            bar["reset"] = Int(sec)
                        }
                    }
                    groupBars.append((db.win, bar))
                } else {
                    groupBars.append((db.win, [
                        "label": "\(pool) \(db.window)",
                        "group": pool,
                        "disabled": true
                    ]))
                }
            }
            for ub in unknownBuckets {
                groupBars.append((ub.win, [
                    "label": "\(pool) \(ub.window)",
                    "group": pool,
                    "unknown": true
                ]))
            }
            let order = ["5h": 0, "daily": 1, "weekly": 2]
            for item in groupBars.sorted(by: { (order[$0.win] ?? 3) < (order[$1.win] ?? 3) }) {
                bars.append(item.dict)
            }
        }
        guard !rows.isEmpty else { return nil }
        return ["text": rows.map(piece).joined(separator: " ｜ "), "low": (rows.map { $0.left }.min() ?? 1) <= 0.1, "bars": bars]
    }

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
