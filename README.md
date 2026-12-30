# runner-pose-ondevice

在 iPhone 上分析跑步影片的 Swift 套件。使用 YOLO26 找到跑者，以 2D 姿態模型輸出 WholeBody23 骨架，並可接續計算 3D 姿態、關節角度、速度與步態。Local 建置若包含 Server 的 RTMPose-L Halpe26 Mix B，會優先載入該模型。主 App 的 Local 模式在分析完成後會同步原始影片與結果，供歷史紀錄和回放使用。

## 目前進度

| 元件 | 狀態 |
|---|---|
| `RunnerPoseKit` | HRNet 基準已在 iPhone 跑通。Server 的 Mix B 已轉 Core ML 並接入 Local，待 Mac／iPhone 推論與數值驗收。 |
| `RunnerAnalysisKit` | 單影片 Local 選檔、分析、同步與結果頁有真機驗收紀錄。3D Core ML 推論已在真機執行，速度與步態已實作並輸出成果檔，仍待同輸入 Server 比對。 |
| Flutter iOS plugin | 主 App 使用 Pigeon 型別化 `RunnerAnalysis` API，傳遞檔案路徑、分析結果路徑、進度和取消。 |
| `LongJumpKit` | 純 Swift 跳遠規則，2026-12-30 更新到 Server 的版本，Linux 上 486 案和 Server 結果相同。已接進引擎和 App（拍沙坑的手機自己算距離和犯規），待 Mac 編譯和實機驗證。 |
| BenchApp | 原生 2D benchmark 與 Local bundle 驗證工具。效能紀錄目前以既有 Debug 真機資料為主。 |

## Mac 與 iOS

使用 Xcode，套件宣告 iOS 16／macOS 13 為最低部署版本。先準備 Core ML 模型，再測試 Swift 套件。

```bash
scripts/fetch_models.sh --scales l
swift build
swift test
```

2D 模型：跑步和跳遠都用 MobileOne-S4 並每 2 幀找人，Server 的 RTMPose Mix B 留作比較；不再打包 HRNet。執行前先把已轉出的 `rtmpose_mobileone_s4_halpe26_r6.mlpackage` 和 `rtmpose_l_halpe26_mixb.mlpackage` 放入 `models/coreml/`。比較偵測器時可指定 `--scales l x`。實機效能使用 [BenchApp](BenchApp/README.md) 的 Release 組態量測。模型資源與來源見[模型說明](models/README.md)。

## Linux

`Package.swift` 在 Linux 只提供不依賴 Apple SDK 的 `LongJumpKit`。可用 Docker 執行測試。

```bash
scripts/longjump/swift_linux.sh test -c release -Xswiftc -enable-testing
```

33 案的真實資料需另外放入 `testdata/longjump/` 或以 `LONGJUMP_FIXTURES` 指定。缺少資料時，相關測試會跳過。Linux 也能執行 `scripts/` 的模型轉換和測資工具。

## 文件

- [專案計畫](docs/PLAN.md)與[待驗證項目](docs/open_issues.md)
- [管線與輸出](docs/current_pipeline.md)及[記憶體配置](docs/memory_layout.md)
- [主 App 整合計畫](report/integration_guide.md)和 [Mac／實機驗證指令](docs/mac_verification_commands.md)
- [跳遠分析、測試資料與接線](docs/longjump_on_device.md)
- [效能量測](report/performance.md)及 [2D 模型替換工具](scripts/pose_models/README.md)

## 目錄分工

| 路徑 | 內容 |
|---|---|
| `Sources/RunnerPoseKit/` | 根層只放對外 API：`RunnerPoseEngine`、`RunnerPose`、`Config`、`RunnerPoseError` |
| `Sources/RunnerPoseKit/Pipeline/` | 共用的影片讀取、偵測、追蹤與逐幀分析 |
| `Sources/RunnerPoseKit/PoseModel/` | 模型描述、選擇和共用介面。各模型的載入與解碼集中在 `HRNet/` 或 `SimCC/` |
| `Sources/RunnerPoseKit/Export/`、`Bench/`、`Diagnostics/` | 骨架影片輸出、benchmark 量測、除錯與 dummy 推論 |
| `Sources/RunnerAnalysisKit/` | Local 流程：`Pipeline/` 2D→3D→速度與步態、`Contracts/` 結果契約、`Export/` 結果包、`Diagnostics/` 資源取樣 |
| `Sources/LongJumpKit/` | 純 Swift 跳遠分析，依事件、起跳板、距離、沙痕等分資料夾 |
| `BenchApp/`、`flutter/runner_pose/` | 實機量測工具、Flutter 與 iOS 接線 |
| `Tests/`、`testdata/` | 測試與可分享的小型 fixture 放 `Tests/`，大型影片和重播資料放 `testdata/` |
| `scripts/` | Linux／Mac 工具，依用途分資料夾，索引見 [scripts/README.md](scripts/README.md) |
| `models/`、`runs/` | 本機模型快取與測試匯出，Git 忽略。建置前把所選模型放進套件的 `Resources/` |
| `docs/`、`report/` | 架構與操作說明放 `docs/`，量測、診斷和實作紀錄放 `report/` |
| `design/` | App icon 等設計素材 |
| `notes/` | 個人筆記，只留在本機，Git 忽略 |

新程式放在負責該行為的套件內，沿用既有資料契約和模型介面。工具路徑以 repo 為基準。相鄰的 Server pipeline checkout 若放在其他位置，可用 `RUNNER_ANALYSIS_PIPELINE_ROOT` 指定。
