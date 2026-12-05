# RunnerPoseKit 效能紀錄

Fill from `scripts/bench/bench_delta.py` output + `BenchResultStore` export (規劃書 §04 / §06 / §09).
Format follows `ultralytics/yolo-ios-app` `docs/performance.md`.

## iPhone 17 Debug 參考

2026-10-04 的三筆 YOLO26L／cadence 1／Debug 量測平均 18.149 FPS、26.449 秒、峰值記憶體 292.712 MB。最高一筆為 337.909 MB，三次 thermal 均維持 nominal。此批資料缺完整電量差與 Release 基準。輸入影片細節和原始條件見[執行紀錄](local_pipeline_execution_log.md#iphone-benchapp-暫定-baselinedebug--yolo26l)。

以下表格保留給 Release 同影片與同裝置量測。驗收欄為 v0.2 2D 規劃門檻。

## Device inventory

| device | chip / ANE gen | iOS | RAM | role |
|---|---|---|---|---|
| (fill) | | | | main |
| (fill) | | | | old-device floor |

## Isolated latency (Xcode Core ML Performance Report)

| model | device | compute | median ms | ANE op % |
|---|---|---|---|---|
| HRNet-W48 wb23 | | .all | | |
| HRNet-W48 wb23 | | .cpuAndNeuralEngine | | |

## In-app, per stage (optimized)

| device | compute | prescan (once) | decode | detect μ | warp μ | **hrnet μ/p90** | postproc μ | eff. FPS |
|---|---|---|---|---|---|---|---|---|
| | .cpuAndNeuralEngine | | | | | | | |

## naive → optimized (main device)

| metric | naive | optimized | Δ |
|---|---|---|---|
| effective FPS | | | |
| hrnet ms (p90) | | | |
| peak memory MB | | | |
| ANE utilisation % | | | |

## Detector selection (§08 先導, main device)

| model | cadence | detect μ ms | bbox IoU vs x | keypoint Δ px | .mlpackage MB |
|---|---|---|---|---|---|
| yolo26n | 1 | | | | |
| yolo26n | 6 | | | | |
| yolo26s | 6 | | | | |
| yolo26m | 6 | | | | |
| yolo26l | 6 | | | | |
| yolo26x | 1 | | | | |
| yolo26x | 3 | | | | |
| yolo26x | 6 | | | | |

**Chosen:** ____ — reason: ____

## Acceptance (§09)

| item | target | result | verdict |
|---|---|---|---|
| HRNet single-frame (ANE, in-app) | ≤ isolated × 1.5 | | |
| effective FPS | ≥ 15 | | |
| mean per-joint error vs Python | < 2 px | | |
| PCK@0.05 | > 0.95 | | |
| peak memory | < 400 MB (device-dependent) | | |
| long-video thermal | no `serious`, or latency +<30% | | |
