import SwiftUI
import UIKit

/// The speed check's button and result. scripts/fixed_run/ipad_speed_check.sh puts the video and
/// the case on the device and starts the check with a launch argument; the button repeats it
/// without a Mac.
struct SpeedCheckSection: View {
    /// The check is running: nothing else may use the models, or its times mean nothing.
    @Binding var isRunning: Bool
    /// Something else is using the models.
    let isBlocked: Bool

    @State private var didAutoStart = false
    @State private var text = ""

    private let check = SpeedCheck(folder: .documentsDirectory)

    var body: some View {
        Section("速度檢查") {
            Button {
                Task { await run(resultName: "speed_check_result.txt") }
            } label: {
                Label(isRunning ? "檢查中…" : "開始速度檢查", systemImage: "stopwatch")
            }
            .disabled(isRunning || isBlocked || !check.isReady)
            .onAppear(perform: runIfLaunchedForIt)
            if !check.isReady {
                Text("還沒有影片。先在 Mac 上跑 scripts/fixed_run/ipad_speed_check.sh")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !text.isEmpty {
                Text(text).font(.callout.monospacedDigit()).textSelection(.enabled)
            }
        }
    }

    /// Once per launch, however often the row scrolls in and out of view.
    private func runIfLaunchedForIt() {
        let arguments = ProcessInfo.processInfo.arguments
        guard !didAutoStart, let index = arguments.firstIndex(of: SpeedCheck.launchArgument) else { return }
        didAutoStart = true
        Task { await run(resultName: arguments.dropFirst(index + 1).first ?? "speed_check_result.txt") }
    }

    /// Runs the check, shows its summary and writes it to Documents/`resultName`, where the script
    /// waits for it; a failure is written too.
    @MainActor
    private func run(resultName: String) async {
        guard !isRunning, !isBlocked else { return }
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            isRunning = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
        do {
            text = try await check.run { message in
                Task { @MainActor in if isRunning { text = message } }
            }
        } catch {
            text = "停止：\(error)"
        }
        try? Data(text.utf8).write(to: .documentsDirectory.appendingPathComponent(resultName), options: .atomic)
    }
}
