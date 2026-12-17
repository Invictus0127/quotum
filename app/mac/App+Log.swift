import Foundation

extension App {
    // MARK: 运行日志与时间/脱敏工具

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

    /// 脱敏子进程 stderr 或诊断摘要，确保绝不把 IP、主机名/别名、端口、用户名、本机路径、Token、Cookie 或密钥写入日志。
    static func sanitizeLogSummary(_ text: String,
                                   sensitiveLiterals: [String] = [],
                                   maxLength: Int = 200) -> String {
        var cleaned = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")

        for raw in sensitiveLiterals {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            cleaned = cleaned.replacingOccurrences(of: trimmed, with: "<redacted>", options: [.caseInsensitive])
        }

        let patterns: [(String, String)] = [
            // Bearer / API keys / tokens / cookies / passwords
            (#"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer <redacted>"),
            (#"\bsk-[A-Za-z0-9_-]{8,}\b"#, "<token>"),
            (#"\bgh[pousr]_[A-Za-z0-9_]{12,}\b"#, "<token>"),
            (#"(?i)\b(token|api[_-]?key|secret|password|passwd|cookie|authorization)\s*[:=]\s*\S+"#, "$1=<redacted>"),
            // user@host (含邮箱或 SSH 目标)
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9._:-]+"#, "<user>@<host>"),
            // IPv4 地址（含可选端口）
            (#"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?\b"#, "<host>"),
            // IPv6 地址
            (#"\b(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}\b"#, "<host>"),
            // 显式端口表述
            (#"(?i)\bport\s+\d{1,5}\b"#, "port <port>"),
            (#":\d{2,5}\b"#, ":<port>"),
            // 主机名/域名提示（ssh: connect to host xxx）
            (#"(?i)\b(connect to host|hostname|resolve hostname|for host)\s+\S+"#, "$1 <host>"),
            // 本机用户目录路径
            (#"/Users/[^/\s]+"#, "~"),
            // 多余空格收敛
            (#"\s{2,}"#, " ")
        ]

        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
                cleaned = regex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: replacement)
            }
        }

        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > maxLength {
            cleaned = String(cleaned.prefix(maxLength)) + "…"
        }
        return cleaned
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
