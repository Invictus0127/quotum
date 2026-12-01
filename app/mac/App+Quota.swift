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
                let sample = Sub2WeeklyQuota.read(host: host)
                DispatchQueue.main.async { self?.applySub2Quota(sample, host: host, gen: gen) }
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

    func applySub2Quota(_ incoming: Sub2WeeklyQuota?, host: String, gen: UInt64) {
        codexInFlight = false
        defer { consumePendingCodexFollowUp() }
        guard codexRequestGen == gen,
              defaults.bool(forKey: "gptQuota"),
              defaults.string(forKey: "sub2QuotaHost") == host else { return }
        let now = Date()
        let cacheKey = "sub2WeeklyVerified." + host
        var latest = defaults.string(forKey: cacheKey).flatMap(Sub2WeeklyQuota.init(row:))
        if latest == nil, let legacy = defaults.string(forKey: "sub2WeeklyQuota." + host).flatMap(Sub2WeeklyQuota.init(row:)), legacy.used > 0 {
            latest = legacy
        }
        var warning: String? = "暂未取得有效周额度"
        if let incoming, incoming.sampledAt >= (latest?.sampledAt ?? .distantPast),
           incoming.sampledAt <= now.addingTimeInterval(60), incoming.resetsAt > now {
            let pending = sub2Pending[host]
            if incoming.needsConfirmation(after: latest, pending: pending) {
                if incoming.sampledAt > (pending?.sampledAt ?? .distantPast) {
                    appLog("sub2 周额度待确认：已用 \(incoming.used)%，采样 \(Self.hm(incoming.sampledAt))")
                    sub2Pending[host] = incoming
                }
                warning = "等上游确认额度"
            } else {
                sub2Pending[host] = nil
                latest = incoming
                defaults.set(incoming.cacheRow, forKey: cacheKey)
                defaults.set(now, forKey: "sub2QuotaCheckedAt")
                warning = nil
            }
        }
        let badge = Sub2WeeklyQuota.badge(latest, warning: warning, now: now)
        let bar = (badge["bars"] as? [[String: Any]])?.first
        let isStale = badge["stale"] as? Bool ?? false
        updateMenuQuota(.codexWeekly,
                        remaining: bar?["left"] as? Double,
                        resetsAt: latest?.resetsAt,
                        sampledAt: latest?.sampledAt ?? now,
                        stale: isStale)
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
        let weekly = ["primary", "secondary"].compactMap { codexLast?.rateLimits[$0] as? [String: Any] }
            .first { ($0["windowDurationMins"] as? NSNumber)?.intValue == 10080 }
        let remaining = (weekly?["usedPercent"] as? NSNumber).map { (100 - $0.doubleValue) / 100 }
        let reset = (weekly?["resetsAt"] as? NSNumber).flatMap { $0.doubleValue > 0 ? Date(timeIntervalSince1970: $0.doubleValue) : nil }
        updateMenuQuota(.codexWeekly,
                        remaining: remaining,
                        resetsAt: reset,
                        sampledAt: codexLast?.at ?? now,
                        stale: rateLimits == nil)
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

    // MARK: Gemini 额度（可选，默认关）
    // 通过本机 Antigravity CLI（agy --print /usage --output-format json）自动查询实时额度：
    // 不对话、0 token 消耗、不碰账号凭据、不需要辅助功能权限，也无需手动点击按钮。

    enum AgyWhy { case now, turnEnd, tick, menuOpen }

    /// Gemini 定时刷新节奏：`agy` CLI 体积较大且会冷启动已配置的 MCP 服务，
    /// 单独按 5 分钟（活跃）/ 15 分钟（空闲）节流，避免每分钟反复冷启动导致高负载。
    static func agyTickDue(since: TimeInterval, busyAgo: TimeInterval?) -> Bool {
        let busy = busyAgo.map { $0 < 600 } ?? false
        return since >= (busy ? 295 : 895)
    }

    /// 优先零开销读取 `agy-powertools` 的本地实时缓存并逐窗口应用新鲜样本：
    /// - 仅当同一账号下 4 个反重力窗口均已由缓存命中，或缺失窗口是「先前 CLI 明确确认的非 stale 满额 100%（无倒计时且未过 30 分钟有效期）」时返回 true 跳过 CLI；
    /// - 账号时间线或快照账号 scope 发生变化时，立即同时清掉旧读数与 lastAgyRawQuota，绝不跨账号混拼或合回旧条目。
    @discardableResult
    func syncAntigravityFromPowertoolsCache(now: Date = Date(), onlyIfFileChanged: Bool = false) -> Bool {
        guard defaults.bool(forKey: "agyQuota"), !agyInFlight else { return false }
        let fp = PowertoolsQuotaCache.fingerprint()
        let agyWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly]

        func isConfirmedFullReading(_ window: MenuQuotaWindow) -> Bool {
            guard let r = menuQuotaReadings[window],
                  !r.stale,
                  r.resetsAt == nil,
                  r.remaining >= 1.0,
                  window.isFresh(r, now: now),
                  now.timeIntervalSince(r.sampledAt) < MenuQuotaReading.noResetProactiveRefreshAge else { return false }
            return true
        }

        func clearAntigravityCachedState() {
            lastAgyRawQuota = nil
            lastAgyNote = ""
            agyLastResult = ""
            updateMenuQuotas(agyWindows.map { ($0, nil, nil, now, false) }, now: now)
        }

        func applySnapshot(_ snap: PowertoolsQuotaCache.Snapshot, sameConfirmedScope: Bool) -> Bool {
            if !sameConfirmedScope {
                clearAntigravityCachedState()
            }
            hasPowertoolsLastScope = true
            powertoolsLastScope = snap.scope

            // 逐窗口立即应用所有新鲜有效样本（绝不因同组另一窗口缺失而丢弃已变化的读数）
            var updates: [(window: MenuQuotaWindow, remaining: Double?, resetsAt: Date?, sampledAt: Date, stale: Bool)] = []
            for window in agyWindows {
                if let r = snap.readings[window] {
                    updates.append((window, r.remaining, r.resetsAt, r.sampledAt, false))
                }
            }
            if !updates.isEmpty {
                updateMenuQuotas(updates, now: now)
                // 仅在已确认同一账号时保留非冲突池，首次未知归属或切账号一律不合回旧 bars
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
                agySyncState = .ok
                lastAgyNote = ""
                let logWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeWeekly]
                let result = logWindows.map { $0.title(for: menuQuotaReadings[$0], now: now) }.joined(separator: "，")
                if result != agyLastResult {
                    agyLastResult = result
                    appLog("Antigravity 额度：\(result)")
                }
                syncGeminiWebQuota(rawQuota: lastAgyRawQuota, now: now)
            }

            // 只有全部 4 个窗口都被本次快照覆盖，或缺失窗口是已确认同一账号且仍在提前续期阈值内的满额 100%，才跳过 CLI；
            // 绝不用本地缓存命中时间覆盖 agyLiveAt，避免一旦窗口临近过期或重置时被 CLI 节流白白拦住 5~15 分钟。
            let fullyCovered = agyWindows.allSatisfy { w in
                snap.readings[w] != nil || (sameConfirmedScope && isConfirmedFullReading(w))
            }
            return fullyCovered
        }

        if onlyIfFileChanged {
            guard let fp else { return false }
            let timelineChanged = hasObservedPowertoolsTimeline && fp.timeline != powertoolsObservedTimeline
            if !timelineChanged && fp == powertoolsQuotaFingerprint { return false }
            if !hasObservedPowertoolsTimeline {
                hasObservedPowertoolsTimeline = true
                powertoolsObservedTimeline = fp.timeline
            }
            guard let snap = PowertoolsQuotaCache.readSnapshot(now: now) else {
                // 解析失败不推进 powertoolsQuotaFingerprint，允许后续样本修复后重试；若时间线切换则清旧态并补同步
                if timelineChanged {
                    clearAntigravityCachedState()
                    powertoolsObservedTimeline = fp.timeline
                    hasPowertoolsLastScope = false
                    powertoolsLastScope = nil
                    refreshAntigravityQuota(.now)
                }
                return false
            }
            let sameConfirmedScope = !timelineChanged && hasPowertoolsLastScope && snap.scope == powertoolsLastScope
            powertoolsQuotaFingerprint = fp
            hasObservedPowertoolsTimeline = true
            powertoolsObservedTimeline = fp.timeline
            let fullyCovered = applySnapshot(snap, sameConfirmedScope: sameConfirmedScope)
            if !sameConfirmedScope && !fullyCovered {
                refreshAntigravityQuota(.now)
            }
            return fullyCovered
        }

        let timelineChanged = hasObservedPowertoolsTimeline && fp?.timeline != powertoolsObservedTimeline
        guard let snap = PowertoolsQuotaCache.readSnapshot(now: now) else {
            if timelineChanged {
                clearAntigravityCachedState()
                if let fp { powertoolsObservedTimeline = fp.timeline }
                hasPowertoolsLastScope = false
                powertoolsLastScope = nil
            }
            return false
        }
        let sameConfirmedScope = !timelineChanged && hasPowertoolsLastScope && snap.scope == powertoolsLastScope
        powertoolsQuotaFingerprint = fp
        if let fp {
            hasObservedPowertoolsTimeline = true
            powertoolsObservedTimeline = fp.timeline
        }
        return applySnapshot(snap, sameConfirmedScope: sameConfirmedScope)
    }

    func refreshAntigravityQuota(_ why: AgyWhy = .now, timeout: TimeInterval = 25) {
        guard defaults.bool(forKey: "agyQuota") else { return }
        if why == .tick && screensAsleep { return }
        if agyInFlight || AgyQuotaSource.isBusy {
            // 轮次刚结束或手动触发时若旧查询/清理还在进行，记一次补偿刷新；等进程完全退出回收后由 onIdle 触发，不丢失不死循环
            if why == .turnEnd || why == .now { agyPendingFollowUp = true }
            return
        }
        if syncAntigravityFromPowertoolsCache() { return }
        let since = Date().timeIntervalSince(agyLiveAt)
        let shouldAsk: Bool
        switch why {
        case .now: shouldAsk = true
        case .turnEnd: shouldAsk = since >= 180
        case .menuOpen: shouldAsk = since >= 45
        case .tick: shouldAsk = Self.agyTickDue(since: since, busyAgo: agyBusyAt.map { Date().timeIntervalSince($0) })
        }
        guard shouldAsk else { return }
        agyLiveAt = Date()
        agyInFlight = true
        agySyncState = .syncing
        let cliStartFingerprint = PowertoolsQuotaCache.fingerprint()
        let cliStartHadScope = hasPowertoolsLastScope
        let cliStartScope = powertoolsLastScope
        if quotaPopover?.isShown == true { refreshQuotaPopover() }

        AgyQuotaSource.findBinary { [weak self] binary in
            guard let self else { return }
            guard let binary else {
                DispatchQueue.main.async {
                    self.applyAntigravityQuota(nil,
                                               state: .binaryMissing,
                                               note: "未找到 Antigravity 命令行",
                                               checkMidFlightSwitch: true,
                                               startedFingerprint: cliStartFingerprint,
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
                                                   checkMidFlightSwitch: true,
                                                   startedFingerprint: cliStartFingerprint,
                                                   startedHadScope: cliStartHadScope,
                                                   startedScope: cliStartScope)
                    } else {
                        let reason = error ?? "暂时无法同步"
                        self.applyAntigravityQuota(nil,
                                                   state: .failed(reason),
                                                   note: reason,
                                                   checkMidFlightSwitch: true,
                                                   startedFingerprint: cliStartFingerprint,
                                                   startedHadScope: cliStartHadScope,
                                                   startedScope: cliStartScope)
                    }
                }
            }
        }
    }

    private func consumePendingAgyFollowUp() {
        guard agyPendingFollowUp, defaults.bool(forKey: "agyQuota"), !agyInFlight, !AgyQuotaSource.isBusy else { return }
        agyPendingFollowUp = false
        refreshAntigravityQuota(.now)
    }

    private func applyAntigravityQuota(_ quota: [String: Any]?,
                                       state: AgySyncState,
                                       note: String,
                                       preserveClaudeIfAbsent: Bool = false,
                                       checkMidFlightSwitch: Bool = false,
                                       startedFingerprint: PowertoolsQuotaCache.FileFingerprint? = nil,
                                       startedHadScope: Bool = false,
                                       startedScope: String? = nil) {
        agyInFlight = false
        guard defaults.bool(forKey: "agyQuota") else {
            agyPendingFollowUp = false
            return
        }
        let now = Date()
        if checkMidFlightSwitch {
            let current = PowertoolsQuotaCache.fingerprint()
            let cacheAvailabilityDrifted = (current == nil) != (startedFingerprint == nil)
            let timelineDrifted = current?.timeline != startedFingerprint?.timeline
            let scopeDrifted: Bool = {
                guard current?.samples != startedFingerprint?.samples else { return false }
                guard let snap = PowertoolsQuotaCache.readSnapshot(now: now) else { return startedHadScope }
                return !startedHadScope || snap.scope != startedScope
            }()
            if cacheAvailabilityDrifted || timelineDrifted || scopeDrifted {
                // CLI 执行期间缓存可用性、账号时间线或快照归属发生变化，丢弃旧返回并安排按新账号立刻重同步
                let agyWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly]
                agySyncState = .idle
                lastAgyNote = ""
                agyLastResult = ""
                lastAgyRawQuota = nil
                updateMenuQuotas(agyWindows.map { ($0, nil, nil, now, false) }, now: now)
                hasPowertoolsLastScope = false
                powertoolsLastScope = nil
                agyPendingFollowUp = true
                syncGeminiWebQuota(rawQuota: nil, now: now)
                if !AgyQuotaSource.isBusy {
                    consumePendingAgyFollowUp()
                }
                return
            }
        }
        agySyncState = state
        lastAgyNote = note
        if let quota {
            if preserveClaudeIfAbsent,
               let oldBars = lastAgyRawQuota?["bars"] as? [[String: Any]],
               let newBars = quota["bars"] as? [[String: Any]],
               !newBars.contains(where: { ($0["group"] as? String) == "Claude/GPT" }) {
                let keptOther = oldBars.filter { ($0["group"] as? String) != "Gemini" }
                var merged = quota
                merged["bars"] = newBars + keptOther
                lastAgyRawQuota = merged
            } else {
                lastAgyRawQuota = quota
            }
        }

        let bars = quota?["bars"] as? [[String: Any]] ?? []
        let allWindows: [(window: MenuQuotaWindow, group: String, label: String)] = [
            (.geminiFiveHour, "Gemini", "Gemini 5小时"),
            (.geminiWeekly, "Gemini", "Gemini 本周"),
            (.claudeFiveHour, "Claude/GPT", "Claude/GPT 5小时"),
            (.claudeWeekly, "Claude/GPT", "Claude/GPT 本周")
        ]
        var updates: [(window: MenuQuotaWindow, remaining: Double?, resetsAt: Date?, sampledAt: Date, stale: Bool)] = []
        for entry in allWindows {
            if preserveClaudeIfAbsent && entry.group == "Claude/GPT" {
                continue
            }
            let bar = bars.first { $0["group"] as? String == entry.group && $0["label"] as? String == entry.label }
            let reset = (bar?["reset"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            let validBar = reset.map { $0 > now } ?? true
            let left = validBar ? (bar?["left"] as? Double) : nil
            updates.append((entry.window, left, validBar ? reset : nil, now, quota == nil))
        }
        updateMenuQuotas(updates, now: now)

        let logWindows: [MenuQuotaWindow] = [.geminiFiveHour, .geminiWeekly, .claudeWeekly]
        let result = quota == nil ? note : logWindows.map { $0.title(for: menuQuotaReadings[$0], now: now) }.joined(separator: "，")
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
        for (window, group, label) in pairs {
            guard let reading = menuQuotaReadings[window], window.isFresh(reading, now: now) else { continue }
            var bar: [String: Any] = ["label": label, "group": group, "left": reading.remaining]
            if let reset = reading.resetsAt { bar["reset"] = Int(reset.timeIntervalSince1970) }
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

    /// 定时清理已过重置时间的窗口读数：只要有任一 Antigravity 或 GPT 窗口过期，立即同步更新菜单栏、已打开弹层与桌宠网页。
    func purgeExpiredQuotaDisplay(now: Date = Date()) {
        var popoverNeedsRefresh = false
        if defaults.bool(forKey: "agyQuota") {
            var changed = false
            for window in [MenuQuotaWindow.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly] {
                if let r = menuQuotaReadings[window], !window.isFresh(r, now: now) {
                    menuQuotaReadings[window] = nil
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
        if defaults.bool(forKey: "gptQuota"),
           let codex = menuQuotaReadings[.codexWeekly],
           !MenuQuotaWindow.codexWeekly.isFresh(codex, now: now) {
            menuQuotaReadings[.codexWeekly] = nil
            updateOpenQuotaRow(.codexWeekly, now: now)
            updateStatusBarButton(now: now)
            quotaJS("gpt", defaults.string(forKey: "sub2QuotaHost") != nil ? "setQuota('gpt', null)" : "setCodexQuota(null)")
            popoverNeedsRefresh = true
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
                if let d = c.reset { bar["reset"] = Int(d.timeIntervalSince1970) }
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
