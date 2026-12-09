import Foundation

/// Process-local history. Native workers can write even after a playback view has gone away.
public final class RunLog: @unchecked Sendable {
    public struct Sample: Sendable {
        fileprivate let id = UUID()
        fileprivate let name: String
        fileprivate let startedAt: Date
    }

    public struct Snapshot: Sendable {
        public let revision: UInt64
        public let text: String
    }

    private struct Section {
        let sample: Sample
        var format: String?
        var entries: [String] = []
        var lastReport: String?
        var lastReportUptime: TimeInterval?
    }

    private let lock = NSLock()
    private let clock: ISO8601DateFormatter
    private let appHeader: String
    private let environment: String
    private var sections: [Section] = []
    private var sectionIndexes: [UUID: Int] = [:]
    // Formats survive Clear only while their worker can still report.
    private var activeFormats: [UUID: String] = [:]
    private var showAppHeader = true
    private var revision: UInt64 = 0
    private var cachedText: String?

    public init(environment: String, startedAt: Date = Date()) {
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        clock.timeZone = .current
        self.clock = clock
        self.environment = environment
        self.appHeader = Self.stamp("App 启动 · \(environment)", at: startedAt, using: clock)
    }

    public func startSample(named name: String, at date: Date = Date()) -> Sample {
        let singleLine = name.components(separatedBy: .newlines).joined(separator: " ")
        let safeName = singleLine.replacingOccurrences(
            of: #"(?i)[a-z][a-z0-9+.-]*://\S+|\b(?:authorization|cookie|referer|access_token|refresh_token|token)\s*[:=].*$"#,
            with: "[已隐藏]",
            options: .regularExpression
        )
        let sample = Sample(name: safeName, startedAt: date)
        lock.lock()
        defer { lock.unlock() }
        _ = section(for: sample)
        changed()
        return sample
    }

    public func recordFormat(_ text: String, for sample: Sample, at date: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        let index = section(for: sample)
        let value = Self.stamp(text, at: date, using: clock)
        sections[index].format = value
        activeFormats[sample.id] = value
        changed()
    }

    public func recordEvent(_ text: String, for sample: Sample, finished: Bool = false, at date: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        let index = section(for: sample)
        sections[index].entries.append(Self.stamp(text, at: date, using: clock))
        if finished { activeFormats.removeValue(forKey: sample.id) }
        changed()
    }

    public func recordSnapshot(_ text: String, for sample: Sample, force: Bool = false,
                               at date: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        let index = section(for: sample)
        if let last = sections[index].lastReportUptime, !force, uptime - last < 5 { return }
        guard sections[index].lastReport != text else { return }
        sections[index].lastReport = text
        sections[index].lastReportUptime = uptime
        sections[index].entries.append(Self.stamp(text, at: date, using: clock))
        changed()
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        showAppHeader = false
        sections.removeAll()
        sectionIndexes.removeAll()
        changed()
    }

    public func snapshot(after previousRevision: UInt64? = nil) -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard revision != previousRevision else { return nil }
        if let cachedText { return Snapshot(revision: revision, text: cachedText) }
        var lines: [String] = showAppHeader ? [appHeader] : []
        for section in sections {
            let sample = section.sample
            lines.append(Self.stamp("──── 文件：\(sample.name) ────", at: sample.startedAt, using: clock))
            lines.append(section.format ?? Self.stamp("编码 / P / CC / level / 尺寸：未取得", at: sample.startedAt, using: clock))
            lines.append(Self.stamp("样本开始 · \(environment)", at: sample.startedAt, using: clock))
            lines.append(contentsOf: section.entries)
        }
        let text = lines.joined(separator: "")
        cachedText = text
        return Snapshot(revision: revision, text: text)
    }

    private func section(for sample: Sample) -> Int {
        if let index = sectionIndexes[sample.id] { return index }
        let index = sections.count
        sectionIndexes[sample.id] = index
        sections.append(Section(sample: sample, format: activeFormats[sample.id]))
        showAppHeader = true
        return index
    }

    private func changed() {
        revision &+= 1
        cachedText = nil
    }

    private static func stamp(_ text: String, at date: Date, using clock: ISO8601DateFormatter) -> String {
        let time = "[\(clock.string(from: date))] "
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return lines.map { time + $0 + "\n" }.joined()
    }
}
