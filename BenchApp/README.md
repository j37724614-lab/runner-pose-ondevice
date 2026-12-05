# BenchApp

以 SwiftUI 呼叫同一套 `RunnerPoseKit` 的原生 benchmark。可選本機影片、偵測器、compute unit、cadence 與 warmup 次數，查看進度、FPS、各階段耗時、裝置識別、峰值記憶體、thermal 與電量，並匯出 JSON／逐幀 CSV 和 2D overlay。 `Run Local Analysis` 可另外驗證高階 engine 與結果 bundle。

## 使用已提交的 Xcode 專案

在 repo 根目錄準備模型，再開啟專案。

```bash
scripts/fetch_models.sh --scales l
open BenchApp/BenchApp.xcodeproj
```

Xcode 專案和 `project.yml` 都從上一層的 `Package.swift` 引用 `RunnerPoseKit` 與 `RunnerAnalysisKit`。UltralyticsYOLO 由根套件的 SwiftPM 依賴解析。

## 實機量測

設定 development signing、選實機，並將 Run action 設為 Release。預設偵測器為 YOLO26L。比較 L／X 可先執行 `scripts/fetch_models.sh --scales l x`，再重建 App。只選已放入 app 資源的模型。 `maxInFlight` 與 variant 會寫入報告，目前推論逐幀循序執行。

要量測 RTMPose Mix B，使用 `scripts/fetch_models.sh --pose-model mixb --scales l` 重新打包。BenchApp 的影片分析與假輸入測試會使用同一個 2D 模型設定，並在 benchmark 的 `conditions.poseModelID` 記錄模型。歷史統計會依 2D 模型分組。JSON 的 `hrnet` 與 CSV 的 `hrnet_ms` 保留為 2D 模型推論耗時欄位。

[Mac／實機驗證指令](../docs/mac_verification_commands.md) · [效能紀錄](../report/performance.md)
