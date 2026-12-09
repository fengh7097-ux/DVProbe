import XCTest
@testable import DVProbeCore

final class RunLogTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private var log: RunLog { RunLog(environment: "iPhone；iPhone16,2；iOS 18；构建 4", startedAt: start) }

    func testSnapshotsSampleCountersAndPreserveForcedMultilineReports() throws {
        let log = log
        let sample = log.startSample(named: "P7.mkv", at: start)
        func snapshot(_ text: String, uptime: TimeInterval, force: Bool = false) {
            log.recordSnapshot(text, for: sample, force: force, at: start, uptime: uptime)
        }
        snapshot("转换计数=1", uptime: 1)
        snapshot("转换计数=2", uptime: 1.5)
        snapshot("转换计数=3", uptime: 6)
        snapshot("转换计数=3", uptime: 11)
        snapshot("新增探针（未来标题）\n分支 A 原始 OSStatus=-12909\n分支 B 应用码=-1", uptime: 11.1, force: true)

        let snapshot = try XCTUnwrap(log.snapshot())
        let lines = snapshot.text.split(separator: "\n")
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("[") })
        XCTAssertTrue(snapshot.text.contains("转换计数=1"))
        XCTAssertFalse(snapshot.text.contains("转换计数=2"))
        XCTAssertEqual(lines.filter { $0.hasSuffix("转换计数=3") }.count, 1)
        XCTAssertTrue(snapshot.text.contains("新增探针（未来标题）"))
        XCTAssertTrue(snapshot.text.contains("分支 A 原始 OSStatus=-12909"))
        XCTAssertTrue(snapshot.text.contains("分支 B 应用码=-1"))
        XCTAssertNil(log.snapshot(after: snapshot.revision))
    }

    func testLateWorkerReportStaysInItsOwnSample() throws {
        let log = log
        let first = log.startSample(named: "first.mkv", at: start)
        log.recordFormat("编码：HEVC；P7 / CC6 / level 9；3840×2160\n转换：P7 → P8.1", for: first, at: start)
        let second = log.startSample(named: "second.mkv", at: start)
        log.recordEvent("第二个样本开始工作", for: second, at: start)
        log.recordEvent("EDR headroom：播放前 1.000；播放中 1.750", for: first, at: start)
        log.recordEvent("第一个 worker 关闭后的最终错误", for: first, finished: true, at: start)

        let lines = try XCTUnwrap(log.snapshot()).text.split(separator: "\n")
        let firstHeader = try XCTUnwrap(lines.firstIndex { $0.contains("first.mkv") })
        XCTAssertTrue(lines[firstHeader + 1].contains("HEVC；P7 / CC6 / level 9；3840×2160"))
        XCTAssertTrue(lines[firstHeader + 2].contains("转换：P7 → P8.1"))
        let late = try XCTUnwrap(lines.firstIndex { $0.contains("关闭后的最终错误") })
        let secondHeader = try XCTUnwrap(lines.firstIndex { $0.contains("second.mkv") })
        XCTAssertLessThan(late, secondHeader)
        XCTAssertEqual(lines.filter { $0.contains("构建 4") }.count, 3)
    }

    func testClearDiscardsHistoryAndResumesAnActiveSampleWithItsFormat() throws {
        let log = log
        let sample = log.startSample(named: "active.mkv", at: start)
        log.recordFormat("编码：HEVC；P5", for: sample, at: start)
        log.recordSnapshot("旧快照", for: sample, at: start, uptime: 1)
        let revision = try XCTUnwrap(log.snapshot()).revision
        log.clear()
        XCTAssertEqual(log.snapshot(after: revision)?.text, "")

        log.recordSnapshot("新快照", for: sample, at: start, uptime: 1.1)
        let text = try XCTUnwrap(log.snapshot()).text
        XCTAssertTrue(text.contains("active.mkv"))
        XCTAssertTrue(text.contains("编码：HEVC；P5"))
        XCTAssertTrue(text.contains("新快照"))
        XCTAssertFalse(text.contains("旧快照"))
    }

    func testSampleNamesCannotAddUnstampedLinesOrExposeSignedAddresses() throws {
        let log = log
        _ = log.startSample(named: "movie.mkv\nhttps://host.invalid/a?token=secret", at: start)

        let text = try XCTUnwrap(log.snapshot()).text
        XCTAssertTrue(text.contains("movie.mkv"))
        XCTAssertFalse(text.contains("host.invalid"))
        XCTAssertFalse(text.contains("secret"))
        XCTAssertTrue(text.split(separator: "\n").allSatisfy { $0.hasPrefix("[") })
    }
}
