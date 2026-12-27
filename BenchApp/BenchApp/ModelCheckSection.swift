import SwiftUI
import UIKit

/// The model check's button and result. scripts/fixed_run/ipad_model_check.sh puts the video and the
/// case on the device and starts the check with a launch argument; the button repeats it without a Mac.
struct ModelCheckSection: View {
    @State private var didAutoStart = false
    @State private var isRunning = false
    @State private var text = ""

    private let check = ModelCheck(folder: .documentsDirectory)

    var body: some View {
        Section("模型比較（MobileOne 對 Mix B）") {
            Button {
                Task { await run(resultStem: "model_check_result") }
            } label: {
                Label(isRunning ? "比較中…" : "開始模型比較", systemImage: "square.split.2x1")
            }
            .disabled(isRunning || !check.isReady)
            .onAppear(perform: runIfLaunchedForIt)
            if !check.isReady {
                Text("還沒有影片。先在 Mac 上跑 scripts/fixed_run/ipad_model_check.sh")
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
        guard !didAutoStart, let index = arguments.firstIndex(of: ModelCheck.launchArgument) else { return }
        didAutoStart = true
        Task { await run(resultStem: arguments.dropFirst(index + 1).first ?? "model_check_result") }
    }

    /// Runs the check, shows its summary and writes it to Documents/`resultStem`.txt, where the
    /// script waits for it (after the 2D JSON); a failure is written too.
    @MainActor
    private func run(resultStem: String) async {
        guard !isRunning else { return }
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            isRunning = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
        do {
            text = try await check.run(resultStem: resultStem) { message in
                Task { @MainActor in if isRunning { text = message } }
            }
        } catch {
            text = "停止：\(error)"
        }
        try? Data(text.utf8).write(
            to: .documentsDirectory.appendingPathComponent("\(resultStem).txt"), options: .atomic
        )
    }
}
