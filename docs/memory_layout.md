# Runner Pose On-Device 記憶體配置

| 階段 | 所有權與重用方式 |
|---|---|
| 影片解碼 | `VideoFrameReader.forEachFrame` 以 `AVAssetReaderTrackOutput` 讀取 BGRA `CVPixelBuffer`，並設 `alwaysCopiesSampleData = false`。讀完一幀，偵測、裁切後就讀下一幀，不等姿勢模型；最多 `maxInFlight` 幀同時處理中，等待的只有 crop。跑步每 2 幀找人，沒找人的那一幀會保留原始影格，等下一次找人後才裁切。Range cursor 根據 source frame index 篩選，reader 仍循序解碼整條 track。 |
| 偵測與裁切 | S0／S2 共用 detector。 `CropWarp` 透過 `CVPixelBufferPool` 重用 288×384 BGRA crop，並用 `BilinearWarp` 執行仿射變換。起跑前 `StartEndGate` 最多保留 7 張 crop（約 3 MB），確定會輸出的影格才送進姿勢模型。 |
| HRNet | `HRNetRunner` 重用 Float32 `[1, 23, 96, 72]` heatmap，約 621 KiB。 `outputBackings` 會在下一次推論覆寫，所以每次先完成解碼。未提交的 fast decode 改動以 strides 直接讀取 backing，省去每幀約 1.21 MiB 的 Double plane 暫存。 |
| 2D／3D 模型 | 同次 2D 分析共用 YOLO 和 HRNet，各相機按順序處理。Flutter Local 的 MotionAGFormer predictor 在 `pose3d` 才建立，並在該階段結束後釋放。 |
| 結果 | 未提交的 `PosePipeline` 改動會即時送出 poses 並保留計數和 per-frame rows。 `RunnerPoseEngine.analyze`、BenchApp 與 Local bundle adapter 仍會收集各自需要的姿態、幀資料或診斷。影片長度會影響 metadata 用量。 |
| 影片匯出 | 重新讀取原片、逐幀繪製與寫入。輸出從 `AVAssetWriterInputPixelBufferAdaptor.pixelBufferPool` 取 buffer。Prescan bbox overlay 會建立獨立 detector。 |

## 量測

`diagnostics/resource_trace.json` 每 250 ms 記錄分析階段、`phys_footprint`、thermal 和 memory warning。 `diagnostics/runner_pose_frames.csv` 記錄逐幀耗時與記憶體。報告的 `hrnet` 次數只算有輸出的影格；有起終點線時會少於 `detect`。 `maxInFlight` 預設 3：姿勢模型和下一幀的讀取、偵測、裁切同時進行；設 1 為逐幀循序。2026-12-25 以前的報告即使寫 3，實際仍是逐幀循序。

長影片的峰值可用 Instruments 分別量測分析、骨架 overlay、prescan overlay。歷史觀察與修正紀錄見 [IOSurface 診斷](../report/iosurface_memory_diagnosis.md)及 [修正紀錄](../report/iosurface_memory_fix_log.md)。
