import Cocoa

extension App {
    // MARK: 平台开关与 GPT 通道解析

    var geminiQuotaEnabled: Bool { MenuQuotaWindow.geminiWeekly.isEnabled() }
    var claudeQuotaEnabled: Bool { MenuQuotaWindow.claudeWeekly.isEnabled() }
    var gptQuotaEnabled: Bool { MenuQuotaWindow.codexWeekly.isEnabled() }
    var anyAntigravityQuotaEnabled: Bool { geminiQuotaEnabled || claudeQuotaEnabled }

    enum ResolvedGptChannel: Equatable {
        case sub2(host: String, port: Int?, user: String?)
        case sub2MissingHost
        case sub2InvalidConfig
        case codex
    }

    static func resolveGptChannel(in store: UserDefaults = defaults) -> ResolvedGptChannel {
        let mode = GptSourceMode.current(in: store)
        let rawHost = store.string(forKey: "sub2QuotaHost")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawPort = store.string(forKey: "sub2QuotaPort")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawUser = store.string(forKey: "sub2QuotaUser")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        func buildSub2() -> ResolvedGptChannel {
            guard !rawHost.isEmpty else { return .sub2MissingHost }
            guard let host = Sub2WeeklyQuota.validatedHost(rawHost),
                  Sub2WeeklyQuota.isValidPortInput(rawPort),
                  Sub2WeeklyQuota.isValidUserInput(rawUser) else {
                return .sub2InvalidConfig
            }
            let port = rawPort.isEmpty ? nil : Sub2WeeklyQuota.validatedPort(rawPort)
            let user = rawUser.isEmpty ? nil : Sub2WeeklyQuota.validatedUser(rawUser)
            return .sub2(host: host, port: port, user: user)
        }

        switch mode {
        case .codex:
            return .codex
        case .sub2:
            return buildSub2()
        case .auto:
            return rawHost.isEmpty ? .codex : buildSub2()
        }
    }

    static func sub2CacheScope(host: String, port: Int?, user: String? = nil) -> String {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedUser = user.flatMap { Sub2WeeklyQuota.validatedUser($0) }
        let portPart = port.map(String.init) ?? "ssh-config"
        return "\(normalizedUser ?? "")@\(normalizedHost):\(portPart)"
    }

    /// 启动或切换数据源后，先恢复该通道上次已验证缓存（标 stale），避免冷启动期间状态栏显示 `--`。
    /// 仅当 `user == nil && port == nil` 时允许一次性回退读取历史仅含 `<host>` 的旧缓存键；
    /// 一旦显式指定了 `user` 或 `port`，严格按完整连接身份隔离，绝不回读旧键。
    func restoreCachedGptQuota(now: Date = Date(), store: UserDefaults = defaults) {
        guard MenuQuotaWindow.codexWeekly.isEnabled(in: store) else { return }
        codexExtraReadings = []
        switch Self.resolveGptChannel(in: store) {
        case .sub2(let host, let port, let user):
            let scope = Self.sub2CacheScope(host: host, port: port, user: user)
            let accountKey = "sub2AccountId." + scope
            let cachedAccountId = Sub2WeeklyQuota.validatedAccountId(store.string(forKey: accountKey))
            sub2ActiveAccountId[scope] = cachedAccountId
            let allowLegacyFallback = (user == nil && port == nil && cachedAccountId == nil)
            let fiveKey = "sub2FiveHourVerified." + scope
            let weekKey = "sub2WeeklyVerified." + scope

            var five = store.string(forKey: fiveKey).flatMap(Sub2WeeklyQuota.init(row:))
            if five == nil && allowLegacyFallback,
               let legacyFive = store.string(forKey: "sub2FiveHourVerified." + host).flatMap(Sub2WeeklyQuota.init(row:)) {
                five = legacyFive
                store.set(legacyFive.cacheRow, forKey: fiveKey)
            }

            var week = store.string(forKey: weekKey).flatMap(Sub2WeeklyQuota.init(row:))
            if week == nil && allowLegacyFallback {
                if let legacyWeek = store.string(forKey: "sub2WeeklyVerified." + host).flatMap(Sub2WeeklyQuota.init(row:)) {
                    week = legacyWeek
                    store.set(legacyWeek.cacheRow, forKey: weekKey)
                } else if let legacyOld = store.string(forKey: "sub2WeeklyQuota." + host).flatMap(Sub2WeeklyQuota.init(row:)),
                          legacyOld.used > 0 {
                    week = legacyOld
                    store.set(legacyOld.cacheRow, forKey: weekKey)
                }
            }

            var updates: [(MenuQuotaWindow, Double?, Date?, Date, Bool)] = []
            if let f = five {
                let pct = Sub2WeeklyQuota.displayPercent(for: f)
                updates.append((.codexFiveHour, Double(pct) / 100.0, f.resetsAt, f.sampledAt, true))
            }
            if let w = week {
                let pct = Sub2WeeklyQuota.displayPercent(for: w)
                updates.append((.codexWeekly, Double(pct) / 100.0, w.resetsAt, w.sampledAt, true))
            }
            if !updates.isEmpty {
                updateMenuQuotas(updates, now: now)
            }
        case .codex:
            let cached = CodexQuotaSource.loadCachedState(store: store, now: now)
            codexExtraReadings = cached.extras
            var changed = !cached.extras.isEmpty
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
        case .sub2MissingHost, .sub2InvalidConfig:
            break
        }
    }

    /// 手动点击「立即刷新」或「保存并刷新」：无视休眠静默与节流，立即同步所有已开启平台。
    @objc func refreshAllNow() {
        agyWakeQuietUntil = .distantPast
        agyNextRetryAt = .distantPast
        if anyAntigravityQuotaEnabled {
            refreshAntigravityQuota(.now)
        }
        if gptQuotaEnabled {
            if codexInFlight {
                codexPendingFollowUp = true
            } else {
                refreshCodexQuota(.now)
            }
        }
        if quotaPopover?.isShown == true {
            refreshQuotaPopover()
        }
    }

    // MARK: GPT 额度（Sub2API 远端或本机 Codex）

    enum CodexWhy { case now, turnEnd, tick }

    func refreshCodexQuota(_ why: CodexWhy) {
        guard gptQuotaEnabled else { return }
        if codexInFlight {
            if why == .now { codexPendingFollowUp = true }
            return
        }
        if why == .tick && screensAsleep { return }
        let since = Date().timeIntervalSince(codexLiveAt)
        let askLive: Bool
        switch why {
        case .now: askLive = true
        case .turnEnd: askLive = since >= 20
        case .tick: askLive = Self.codexTickDue(since: since, busyAgo: codexBusyAt.map { Date().timeIntervalSince($0) })
        }
        if !askLive { return }

        let channel = Self.resolveGptChannel()
        switch channel {
        case .sub2MissingHost:
            gptSyncState = .failed("请先配置远端服务地址")
            codexNote = "请先配置远端服务地址"
            if quotaPopover?.isShown == true { refreshQuotaPopover() }
            return
        case .sub2InvalidConfig:
            gptSyncState = .failed(Sub2ErrorKind.invalidConfig.userFacingMessage)
            codexNote = Sub2ErrorKind.invalidConfig.userFacingMessage
            if quotaPopover?.isShown == true { refreshQuotaPopover() }
            return
        case .sub2(let host, let port, let user):
            codexLiveAt = Date()
            codexRequestGen &+= 1
            let gen = codexRequestGen
            codexActiveInFlightGen = gen
            gptSyncState = .syncing
            if quotaPopover?.isShown == true { refreshQuotaPopover() }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let result = Sub2WeeklyQuota.readWindowsDetailed(host: host, port: port, user: user)
                DispatchQueue.main.async {
                    self?.applySub2QuotaResult(result, host: host, port: port, user: user, gen: gen)
                }
            }
        case .codex:
            codexLiveAt = Date()
            codexRequestGen &+= 1
            let gen = codexRequestGen
            codexActiveInFlightGen = gen
            gptSyncState = .syncing
            if quotaPopover?.isShown == true { refreshQuotaPopover() }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let finish = { (rl: [String: Any]?, err: String?, category: SubprocessErrorCategory?, exitCode: Int32?, ms: Int) in
                    DispatchQueue.main.async {
                        self?.applyCodex(rateLimits: rl, error: err, errorCategory: category, exitCode: exitCode, ms: ms, gen: gen)
                    }
                }
                guard let bin = CodexQuotaSource.findBinary() else {
                    finish(nil, "没找到 codex 程序", .codexBinaryMissing, nil, 0)
                    return
                }
                CodexQuotaSource.queryLiveDetailed(binary: bin, done: finish)
            }
        }
    }

    /// 兼容旧调用与测试入口
    func applySub2Quota(_ incoming: Sub2QuotaSnapshot?, host: String, gen: UInt64, now: Date = Date()) {
        let result = Sub2FetchResult(
            snapshot: incoming,
            errorKind: incoming == nil ? .remoteCommandFailed : nil,
            errorCategory: incoming == nil ? .unknownError : nil,
            exitCode: nil,
            durationMs: 0
        )
        applySub2QuotaResult(result, host: host, port: nil, user: nil, gen: gen, now: now)
    }

    func applySub2QuotaResult(_ result: Sub2FetchResult,
                              host: String,
                              port: Int? = nil,
                              user: String? = nil,
                              gen: UInt64,
                              now: Date = Date()) {
        let matchesActiveInFlight = (codexActiveInFlightGen == gen)
        if matchesActiveInFlight {
            codexActiveInFlightGen = nil
        }
        defer {
            if matchesActiveInFlight {
                consumePendingCodexFollowUp()
            }
        }
        guard codexRequestGen == gen, gptQuotaEnabled else { return }
        if case .sub2(let currentHost, let currentPort, let currentUser) = Self.resolveGptChannel() {
            guard currentHost.lowercased() == host.lowercased()
                && currentPort == port
                && currentUser == user else { return }
        } else {
            return
        }

        codexExtraReadings = []
        let cacheScope = Self.sub2CacheScope(host: host, port: port, user: user)
        let accountKey = "sub2AccountId." + cacheScope
        let fiveKey = "sub2FiveHourVerified." + cacheScope
        let weekKey = "sub2WeeklyVerified." + cacheScope
        let incoming = result.snapshot
        let fetchErrMsg = result.errorKind?.userFacingMessage

        if incoming == nil {
            appLogSubprocessFailure(
                module: .sub2,
                category: result.errorCategory ?? .unknownError,
                exitCode: result.exitCode,
                durationMs: result.durationMs
            )
        }

        let incomingAccountId = Sub2WeeklyQuota.validatedAccountId(incoming?.accountId)
        let persistedAccountId = Sub2WeeklyQuota.validatedAccountId(defaults.string(forKey: accountKey))
        let previousAccountId = sub2ActiveAccountId[cacheScope] ?? persistedAccountId
        if sub2ActiveAccountId[cacheScope] == nil, let persistedAccountId {
            sub2ActiveAccountId[cacheScope] = persistedAccountId
        }
        // 已有账号来源标识（内存或持久化）时，严格拒收无 accountId 的匿名 4 列结果（以及非纯数字非法 accountId），绝不与原账号缓存混拼或覆盖
        let hasInvalidAccountId = (incoming?.accountId != nil && incomingAccountId == nil)
        let rejectedAnonymousIncoming = (incoming != nil && previousAccountId != nil && incomingAccountId == nil)
        let rejectedIncoming = hasInvalidAccountId || rejectedAnonymousIncoming
        let effectiveIncoming: Sub2QuotaSnapshot? = rejectedIncoming ? nil : incoming
        let effectiveFetchErrMsg: String? = rejectedIncoming
            ? Sub2ErrorKind.remoteCommandFailed.userFacingMessage
            : fetchErrMsg
        if rejectedIncoming {
            appLogSubprocessFailure(
                module: .sub2,
                category: .invalidOutput,
                exitCode: result.exitCode,
                durationMs: result.durationMs
            )
        }
        func isAcceptableSub2Sample(_ sample: Sub2WeeklyQuota?) -> Bool {
            guard let sample else { return false }
            return sample.sampledAt <= now.addingTimeInterval(60) && sample.resetsAt >= sample.sampledAt
        }
        let hasAcceptableIncoming = isAcceptableSub2Sample(effectiveIncoming?.fiveHour) || isAcceptableSub2Sample(effectiveIncoming?.weekly)
        var accountSwitched = false
        if let incomingAccountId, hasAcceptableIncoming {
            if previousAccountId != incomingAccountId {
                accountSwitched = true
                defaults.removeObject(forKey: fiveKey)
                defaults.removeObject(forKey: weekKey)
                sub2Pending[cacheScope] = nil
                sub2PendingFiveHour[cacheScope] = nil
            }
            sub2ActiveAccountId[cacheScope] = incomingAccountId
            defaults.set(incomingAccountId, forKey: accountKey)
        }
        let effectiveAccountId = sub2ActiveAccountId[cacheScope] ?? previousAccountId
        let allowLegacyFallback = (user == nil && port == nil && !accountSwitched && effectiveAccountId == nil)

        func reconcileWindow(
            sample: Sub2WeeklyQuota?,
            cacheKey: String,
            fallbackKey: String?,
            legacyKey: String?,
            pendingMap: inout [String: Sub2WeeklyQuota],
            label: String
        ) -> (latest: Sub2WeeklyQuota?, warning: String?, updated: Bool) {
            var latest = defaults.string(forKey: cacheKey).flatMap(Sub2WeeklyQuota.init(row:))
            if latest == nil, let fallbackKey {
                if let fallback = defaults.string(forKey: fallbackKey).flatMap(Sub2WeeklyQuota.init(row:)) {
                    latest = fallback
                    defaults.set(fallback.cacheRow, forKey: cacheKey)
                }
            }
            if latest == nil, let legacyKey,
               let legacy = defaults.string(forKey: legacyKey).flatMap(Sub2WeeklyQuota.init(row:)),
               legacy.used > 0 {
                latest = legacy
                defaults.set(legacy.cacheRow, forKey: cacheKey)
            }
            var warning: String? = effectiveFetchErrMsg ?? "暂未取得有效\(label)额度"
            var updated = false
            if let sample, sample.sampledAt >= (latest?.sampledAt ?? .distantPast),
               sample.sampledAt <= now.addingTimeInterval(60), sample.resetsAt >= sample.sampledAt {
                let pending = pendingMap[cacheScope]
                if sample.needsConfirmation(after: latest, pending: pending) {
                    if sample.sampledAt > (pending?.sampledAt ?? .distantPast) {
                        appLog("sub2 \(label)额度待确认：已用 \(Int(sample.used.rounded()))%，采样 \(Self.hm(sample.sampledAt, now: now))")
                        pendingMap[cacheScope] = sample
                    }
                    warning = "等待上游确认额度"
                } else {
                    pendingMap[cacheScope] = nil
                    latest = sample
                    defaults.set(sample.cacheRow, forKey: cacheKey)
                    defaults.set(now, forKey: "sub2QuotaCheckedAt")
                    warning = nil
                    updated = true
                }
            }
            return (latest, warning, updated)
        }

        let fiveRes = reconcileWindow(
            sample: effectiveIncoming?.fiveHour,
            cacheKey: fiveKey,
            fallbackKey: allowLegacyFallback ? ("sub2FiveHourVerified." + host) : nil,
            legacyKey: nil,
            pendingMap: &sub2PendingFiveHour,
            label: "5小时"
        )
        let weekRes = reconcileWindow(
            sample: effectiveIncoming?.weekly,
            cacheKey: weekKey,
            fallbackKey: allowLegacyFallback ? ("sub2WeeklyVerified." + host) : nil,
            legacyKey: allowLegacyFallback ? ("sub2WeeklyQuota." + host) : nil,
            pendingMap: &sub2Pending,
            label: "周"
        )

        if let effectiveFetchErrMsg, effectiveIncoming == nil {
            gptSyncState = .failed(effectiveFetchErrMsg)
        } else if fiveRes.updated || weekRes.updated {
            gptSyncState = .ok
        } else if let w = weekRes.warning ?? fiveRes.warning {
            gptSyncState = .failed(w)
        } else {
            gptSyncState = .ok
        }

        func windowUpdate(_ window: MenuQuotaWindow, res: (latest: Sub2WeeklyQuota?, warning: String?, updated: Bool)) -> (MenuQuotaWindow, Double?, Date?, Date, Bool) {
            guard let sample = res.latest else {
                return (window, nil, nil, now, !accountSwitched)
            }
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
        codexNote = effectiveFetchErrMsg ?? (badge["note"] as? String ?? "")
        lastGptQuota = "\(Self.clock(from: now)) sub2 · \(badge["text"] as? String ?? "")"
        if fiveRes.updated || weekRes.updated {
            let fText = MenuQuotaWindow.codexFiveHour.title(for: menuQuotaReadings[.codexFiveHour], now: now)
            let wText = MenuQuotaWindow.codexWeekly.title(for: menuQuotaReadings[.codexWeekly], now: now)
            appLog("GPT 额度（远端）：\(fText)，\(wText)")
        }
    }

    static func codexTickDue(since: TimeInterval, busyAgo: TimeInterval?) -> Bool {
        let busy = busyAgo.map { $0 < 600 } ?? false
        return since >= (busy ? 55 : 115)
    }

    func applyCodex(rateLimits: [String: Any]?,
                    error: String?,
                    errorCategory: SubprocessErrorCategory? = nil,
                    exitCode: Int32? = nil,
                    ms: Int,
                    gen: UInt64? = nil,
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
        guard gptQuotaEnabled, case .codex = Self.resolveGptChannel() else { return }

        let liveExtracted = rateLimits.map { CodexQuotaSource.extractWindows(from: $0) }
        let liveSucceeded = (liveExtracted?.hasAnyWindow == true)

        if let rl = rateLimits, let extracted = liveExtracted, liveSucceeded {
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

            if let week = extracted.weekly {
                let r = MenuQuotaReading(
                    remaining: week.remaining,
                    resetsAt: week.resetsAt,
                    sampledAt: now,
                    stale: false,
                    windowDurationMins: week.windowDurationMins
                ).rolledOver(now: now)
                menuQuotaReadings[.codexWeekly] = r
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
                return CodexExtraReading(durationMins: item.windowDurationMins, reading: r)
            }

            updateStatusBarButton(now: now)
            if quotaPopover?.isShown == true {
                refreshQuotaPopover(now: now)
            }

            CodexQuotaSource.saveCachedReadings(
                fiveHour: menuQuotaReadings[.codexFiveHour],
                weekly: menuQuotaReadings[.codexWeekly],
                extras: codexExtraReadings,
                now: now
            )
        } else {
            let effectiveCategory: SubprocessErrorCategory = (rateLimits != nil)
                ? .codexEmptyWindows
                : (errorCategory ?? CodexQuotaSource.classifyErrorCategory(error: error, exitCode: exitCode))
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

    enum AgyWhy: String { case now, turnEnd, tick, menuOpen }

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
            let reading = MenuQuotaReading(remaining: remaining, resetsAt: resetsAt, sampledAt: sampledAt, stale: true)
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
            lastAgyNote = ""
            agyLastResult = ""
            if agySyncState == .accountUnknown { agySyncState = .idle }

            let restored = loadAgyVerifiedCache(for: identity, now: now)
            let atomicUpdates: [(MenuQuotaWindow, Double?, Date?, Date, Bool)] = Self.agyAllWindows.map { w in
                if let r = restored[w] {
                    return (w, r.remaining, r.resetsAt, r.sampledAt, true)
                }
                return (w, nil, nil, now, false)
            }
            updateMenuQuotas(atomicUpdates, now: now)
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
            guard let r = menuQuotaReadings[w], w.isFresh(r, now: now) else { return true }
            if r.stale { return true }
            if r.resetsAt == nil && r.remaining >= 1.0 && now.timeIntervalSince(r.sampledAt) >= MenuQuotaReading.noResetProactiveRefreshAge {
                return true
            }
            return false
        }
    }

    private func canReplaceExisting(_ window: MenuQuotaWindow, with incomingSampledAt: Date, now: Date) -> Bool {
        guard let existing = menuQuotaReadings[window], window.isFresh(existing, now: now) else { return true }
        return incomingSampledAt >= existing.sampledAt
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

        guard let snap = PowertoolsQuotaCache.readSnapshot(now: now) else {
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
                lastAgyNote = ""
                agyLastResult = ""
            }
            hasPowertoolsLastScope = true
            powertoolsLastScope = snap.scope
        }

        powertoolsQuotaFingerprint = fp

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

        var projected = menuQuotaReadings
        for u in updates {
            if let rem = u.remaining {
                projected[u.window] = MenuQuotaReading(remaining: rem, resetsAt: u.resetsAt, sampledAt: u.sampledAt, stale: u.stale)
            } else if !u.stale {
                projected[u.window] = nil
            }
        }
        let targetWindows = activeAntigravityWindows()
        let fullyCovered = targetWindows.allSatisfy { w in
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
            if case .verified = snap.identity {
                persistAgyVerifiedCache(identity: snap.identity, now: now)
            }
            let logWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeWeekly].filter { $0.isEnabled() }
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

    func enqueueAgyFollowUp(_ why: AgyWhy) {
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
        guard anyAntigravityQuotaEnabled else { return }
        if why == .tick && screensAsleep { return }
        if agyWakeQuietUntil > now.addingTimeInterval(120) { agyWakeQuietUntil = now }
        if why == .tick && now < agyWakeQuietUntil { return }
        if agyInFlight || AgyQuotaSource.isBusy {
            if why == .turnEnd || why == .now { enqueueAgyFollowUp(why) }
            return
        }
        if syncAntigravityFromPowertoolsCache(now: now) { return }
        let (alignedIdentity, _) = reconcileAntigravityIdentity(now: now)
        if alignedIdentity == .invalid { return }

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

        agySyncState = state
        lastAgyNote = note

        let allWindows: [(window: MenuQuotaWindow, group: String, label: String)] = [
            (.geminiFiveHour, "Gemini", "Gemini 5小时"),
            (.geminiWeekly, "Gemini", "Gemini 本周"),
            (.claudeFiveHour, "Claude/GPT", "Claude/GPT 5小时"),
            (.claudeWeekly, "Claude/GPT", "Claude/GPT 本周")
        ]

        let cliObservedAt = min(cliStartedAt, now)
        var updates: [(window: MenuQuotaWindow, remaining: Double?, resetsAt: Date?, sampledAt: Date, stale: Bool)] = []
        var newNotReported: Set<MenuQuotaWindow> = []
        if let quota {
            agyConsecutiveFailures = 0
            agyLastSuccessAt = now
            let bars = quota["bars"] as? [[String: Any]] ?? []
            for entry in allWindows {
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
                        if let d = usableDisk {
                            updates.append((entry.window, d.remaining, d.resetsAt, d.sampledAt, false))
                        } else if canReplaceExisting(entry.window, with: cliObservedAt, now: now) {
                            updates.append((entry.window, 1.0, reset, cliObservedAt, true))
                        }
                    } else if let left = bar["left"] as? Double {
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
                    updates.append((entry.window, d.remaining, d.resetsAt, d.sampledAt, false))
                } else {
                    newNotReported.insert(entry.window)
                    updates.append((entry.window, nil, nil, now, true))
                }
            }
            agyNotReportedWindows = newNotReported
        } else {
            agyConsecutiveFailures += 1
            let backoff: TimeInterval = (state == .binaryMissing) ? 60 : Self.agyRetryBackoff(failures: agyConsecutiveFailures)
            agyNextRetryAt = now.addingTimeInterval(backoff)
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

        let logWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly].filter { $0.isEnabled() }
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

    /// 额度汇总或用户状态，哪种都认（汇总优先）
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
