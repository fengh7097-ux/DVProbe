#if targetEnvironment(simulator)
import AVFoundation
import DVProbeCore
import Foundation
import UIKit

@MainActor enum PhoneLogSimulatorChecks {
    static func runIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--session-log-smoke-check") else { return }
        let run = RunLog(environment: "iPhone Simulator；DVProbe 构建检查")
        let failure = run.startSample(named: "失败样本.mkv")
        let player = DVNativePlayer(layer: AVSampleBufferDisplayLayer(), diagnostics: { _ in },
                                    history: PhoneLog.observer(for: failure, in: run))
        let url = URL(fileURLWithPath: "/dvprobe-ci-private-url.mkv")
        player.play(url: url, headers: ["X-DVProbe-CI": "dvprobe-ci-private-header"])

        let stopped = run.startSample(named: "已关闭样本.mkv")
        do {
            let player = DVNativePlayer(layer: AVSampleBufferDisplayLayer(), diagnostics: { _ in },
                                        history: PhoneLog.observer(for: stopped, in: run))
            player.stop()
            player.play(url: url, headers: [:])
        }
        for _ in 0..<80 {
            if (run.snapshot()?.text.components(separatedBy: "播放会话记录结束").count ?? 0) >= 3 { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let text = run.snapshot()?.text ?? ""
        let field = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 128))
        field.isEditable = false
        field.isSelectable = true
        PhoneLogText.update(text: text, in: field)
        let followsTail = field.selectedRange.location == (text as NSString).length
        field.selectedRange = NSRange(location: 0, length: 8)
        PhoneLogText.update(text: text + "新增诊断行\n", in: field)
        let preservesSelection = field.selectedRange == NSRange(location: 0, length: 8)
        PhoneLog.copyAll(run)
        let checked: [String: Bool] = [
            "app_metadata": text.contains("App 启动") && text.contains("构建检查"),
            "sample_separation": text.contains("失败样本.mkv") && text.contains("已关闭样本.mkv"),
            "native_failure": text.contains("原文件连接失败") && text.contains("原始 OSStatus=无；FFmpeg 返回码="),
            "after_stop": text.range(of: "播放视图已关闭").flatMap { stop in
                text.range(of: "播放会话记录结束", range: stop.upperBound..<text.endIndex)
            } != nil,
            "edr_baseline": text.contains("EDR headroom：播放前"),
            "no_request_data": !text.contains("dvprobe-ci-private") && !text.contains("X-DVProbe-CI:"),
            "timestamped_lines": text.split(separator: "\n").allSatisfy { $0.hasPrefix("[") },
            "follow_tail": followsTail,
            "selection_while_appending": preservesSelection,
            "clipboard_exact_full_text": UIPasteboard.general.string == text
        ]
        run.clear()
        let cleared = run.snapshot()?.text.isEmpty == true
        let report: [String: Any] = [
            "session_log": cleared && checked.values.allSatisfy { $0 } ? "passed" : "failed",
            "checks": checked.merging(["clear": cleared]) { first, _ in first }
        ]
        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("dvprobe-log-check.json")
        if let data = try? JSONSerialization.data(withJSONObject: report, options: .prettyPrinted) {
            try? data.write(to: path, options: .atomic)
        }
        player.stop()
    }
}
#endif
