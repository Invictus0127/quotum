import Foundation

/// 纯白名单子进程日志模块名（严禁动态拼接外部输入）
enum SubprocessLogModule: String, Equatable {
    case sub2 = "sub2"
    case codex = "codex"
    case agy = "agy"
}

/// 纯白名单子进程错误分类（stderr 仅在内存中匹配映射至此固定枚举，严禁向日志写入任何原始或脱敏后的子进程输出字符）
enum SubprocessErrorCategory: String, Equatable {
    case invalidConfig = "invalid_config"
    case sshTimeout = "ssh_timeout"
    case sshAuthFailed = "ssh_auth_failed"
    case sshConnectionRefused = "ssh_connection_refused"
    case sshHostUnresolved = "ssh_host_unresolved"
    case sshNetworkUnreachable = "ssh_network_unreachable"
    case psqlQueryFailed = "psql_query_failed"
    case codexAuthRequired = "codex_auth_required"
    case codexOffline = "codex_offline"
    case codexBinaryMissing = "codex_binary_missing"
    case codexMethodUnsupported = "codex_method_unsupported"
    case codexEmptyWindows = "codex_empty_windows"
    case processTimeout = "process_timeout"
    case processLaunchFailed = "process_launch_failed"
    case nonzeroExit = "nonzero_exit"
    case invalidOutput = "invalid_output"
    case noData = "no_data"
    case unknownError = "unknown_error"
}

extension App {
    // MARK: 运行日志与时间工具

    static var currentVersion: String {
        (Bundle.main.infoDictionary?["CrossPetVersion"] as? String)
            ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? "dev"
    }

    static var logURL: URL {
        if let override = ProcessInfo.processInfo.environment["CROSSPET_LOG_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/CrossPet.log")
    }
    static let logQueue = DispatchQueue(label: "crosspet.log")

    static func clock(from d: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }

    /// 跨天时间格式化：今日仅显示 `HH:mm`，跨天必须带日期 `MM/dd HH:mm`，避免旧缓存伪装成当天读数。
    static func hm(_ d: Date, now: Date = Date(), timeZone: TimeZone = .autoupdatingCurrent) -> String {
        MenuQuotaWindow.formatConfirmedTime(d, now: now, timeZone: timeZone)
    }

    /// 构造纯白名单结构化子进程失败日志：仅允许固定模块名、固定错误类别名、退出码与耗时。
    static func formatSubprocessFailureLog(module: SubprocessLogModule,
                                           category: SubprocessErrorCategory,
                                           exitCode: Int32?,
                                           durationMs: Int) -> String {
        let exitText = exitCode.map(String.init) ?? "-"
        let safeMs = max(0, durationMs)
        return "[\(module.rawValue)] status=failed category=\(category.rawValue) exit=\(exitText) ms=\(safeMs)"
    }

    func appLogSubprocessFailure(module: SubprocessLogModule,
                                 category: SubprocessErrorCategory,
                                 exitCode: Int32?,
                                 durationMs: Int) {
        appLog(Self.formatSubprocessFailureLog(module: module, category: category, exitCode: exitCode, durationMs: durationMs))
    }

    func appLog(_ text: String) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let pid = ProcessInfo.processInfo.processIdentifier
        let line = "\(f.string(from: Date())) [\(pid)] \(text)\n"
        let url = Self.logURL
        Self.logQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
                try? fm.removeItem(at: url)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data(line.utf8))
                try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
