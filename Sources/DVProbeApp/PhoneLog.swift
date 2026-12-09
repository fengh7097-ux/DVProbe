import Darwin
import DVProbeCore
import SwiftUI
import UIKit

enum PhoneLog {
    @MainActor static let run: RunLog = {
        let device = UIDevice.current
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        return RunLog(environment: "\(device.model)；硬件型号 \(hardwareModel)；\(device.systemName) \(device.systemVersion)；DVProbe \(version)（构建 \(build)）")
    }()

    @MainActor private static var hardwareModel: String {
#if targetEnvironment(simulator)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return model }
#endif
        var system = utsname()
        guard uname(&system) == 0 else { return "未知" }
        return withUnsafeBytes(of: &system.machine) { machine in
            String(decoding: machine.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func observer(for sample: RunLog.Sample, in run: RunLog) -> (String, DVNativeDiagnosticKind) -> Void {
        { text, kind in
            switch kind {
            case .snapshot: run.recordSnapshot(text, for: sample)
            case .forcedSnapshot: run.recordSnapshot(text, for: sample, force: true)
            case .format: run.recordFormat(text, for: sample)
            case .event: run.recordEvent(text, for: sample)
            case .finished: run.recordEvent(text, for: sample, finished: true)
            @unknown default: run.recordEvent(text, for: sample)
            }
        }
    }

    static func addressFailure(_ error: any Error) -> String {
        let message = "获取原文件播放地址失败"
        if let error = error as? ProbeError {
            switch error {
            case .network(_, let code, let attempts):
                return "\(message)；原始 OSStatus=无；URLError=\(code)（\(attempts) 次）"
            case .invalid(let reason):
                // These messages are authored by DVProbeCore and contain only fixed text or numeric codes.
                return "\(message)；\(reason)；原始 OSStatus=无；无独立应用码"
            }
        }
        if error is CancellationError { return "获取原文件播放地址已取消" }
        let error = error as NSError
        let status = error.domain == NSOSStatusErrorDomain ? String(error.code) : "无"
        return "\(message)；原始 OSStatus=\(status)；NSError \(error.domain) code=\(error.code)"
    }
    @MainActor static func copyAll(_ run: RunLog) {
        UIPasteboard.general.string = run.snapshot()?.text ?? ""
    }
}

struct PhoneLogView: View {
    let run: RunLog
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: RunLog.Snapshot?

    var body: some View {
        NavigationStack {
            PhoneLogText(text: snapshot?.text ?? "")
                .overlay {
                    if snapshot?.text.isEmpty != false {
                        Text("暂无日志").foregroundStyle(.secondary).allowsHitTesting(false)
                    }
                }
                .navigationTitle("日志")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button("复制全部") { PhoneLog.copyAll(run) }
                        Button("清空", role: .destructive) {
                            run.clear()
                            snapshot = run.snapshot()
                        }
                    }
                }
        }
        .task {
            while !Task.isCancelled {
                if let latest = run.snapshot(after: snapshot?.revision) { snapshot = latest }
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { break }
            }
        }
    }
}

struct PhoneLogText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.alwaysBounceVertical = true
        view.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .label
        view.backgroundColor = .systemBackground
        view.textContainerInset = UIEdgeInsets(top: 10, left: 12, bottom: 14, right: 12)
        view.accessibilityIdentifier = "phone-session-log-text"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        Self.update(text: text, in: view)
    }

    @MainActor static func update(text: String, in view: UITextView) {
        let oldText = view.text ?? ""
        guard text != oldText else { return }
        let old = oldText as NSString
        let new = text as NSString
        let selection = view.selectedRange.location == NSNotFound ? NSRange(location: 0, length: 0) : view.selectedRange
        let offset = view.contentOffset
        let follow = selection.length == 0 && !view.isDragging && !view.isDecelerating
        var nextSelection = selection

        if text.hasPrefix(oldText) {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: view.font ?? UIFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: UIColor.label
            ]
            view.textStorage.append(NSAttributedString(string: new.substring(from: old.length), attributes: attributes))
        } else {
            var prefix = 0
            let shortLength = min(old.length, new.length)
            while prefix < shortLength && old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
            var suffix = 0
            while suffix < shortLength - prefix &&
                old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) { suffix += 1 }
            if selection.location >= old.length - suffix {
                nextSelection.location += new.length - old.length
            } else if NSMaxRange(selection) > prefix {
                nextSelection = NSRange(location: min(prefix, new.length), length: 0)
            }
            view.text = text
        }

        if follow && new.length > 0 {
            view.selectedRange = NSRange(location: new.length, length: 0)
            view.layoutIfNeeded()
            view.scrollRangeToVisible(NSRange(location: new.length - 1, length: 1))
        } else {
            view.selectedRange = nextSelection
            view.setContentOffset(new.length == 0 ? .zero : offset, animated: false)
        }
    }
}
