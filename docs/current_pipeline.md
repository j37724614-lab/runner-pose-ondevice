# Runner Pose On-Device Pipeline — Data Flow

> 本頁 S3–S5 的 HRNet 圖例保留作基準。App 的跑步和跳遠都用 MobileOne-S4、每 2 幀找人（`RunnerPose2DAdapter.appConfig`）；Mix B 是 Server 的模型，留作比較。兩個模型都是 288×384 RGB、SimCC 解碼及 Halpe26 → WholeBody23 映射。模型比較與實機驗收方式見 [Mix B 指南](../scripts/pose_models/README.md#正式伺服器-mix-b)。

## 概覽

```
原始影片（磁碟）
    │
    ▼ S0  Prescan          ← YOLO 抽樣，找有跑者的幀範圍
    │
    ▼ S1  VideoFrameReader ← 循序解碼，只送出 prescan 範圍內的幀
    │
    ▼ S2  PersonDetector   ← 每幀跑 YOLO（cadence=1 預設）
    │
    ▼ S3  CropWarp         ← affine 裁切到 288×384
    │
    ▼ S4  HRNetRunner      ← Core ML 推論 → heatmap
    │
    ▼ S5  HeatmapDecoder   ← fast argmax / DarkPose → joint 像素座標
    │
    ▼ Local pose3d         ← MotionAGFormer → 3D 骨架與角度（模型可用時）
    │
    ▼ S6  Kinematics       ← bbox ground point 穩定化 → homography → speed
    │
    ▼ S7  Gait             ← leg identity → touchdown/toe-off → step/stride/cadence
    │
    ├──▶ RunnerPose[]      ← per-frame 結果（含 valid:false gate-skip 幀）
    │
    ├──▶ BenchReport       ← 整體效能統計
    │
    └──▶ exportOverlayVideo() → 輸出影片（只含 prescan 有效幀）
```

---

## S0：Prescan（預掃描）

**目的：** 找出影片中跑者出現的幀範圍，讓後續管線完全跳過空白段。

**實作：** `PrescanFilter.scan(url:)`

| 參數 | 預設值 | 說明 |
|---|---|---|
| `prescanStride` | 15 | 每隔幾幀抽一幀送進 YOLO |
| `prescanBufferSec` | 0.5 s | 有效範圍前後各加的緩衝秒數，尾端另加 stride - 1 幀 |
| `prescanMaxGapSec` | 1.0 s | 兩段 hit 之間允許的最大間隔（自動合併） |
| `detectorConf` | 0.45 | S0／S2 共用信心度門檻 |
| `minBoxHeight` | 40 px | bbox 高度最小值（源像素） |

**流程：**
```
讀全片 → 每 stride 幀送 YOLO → 記錄 hitFrames[]
→ mergeHitFrames()
    ├─ 合併間距 ≤ maxGapFrames 的 hit
    ├─ 每段前後加 bufferFrames
    └─ 再次合併重疊段
→ [FrameRange] = [(startFrame, endFrame), ...]
```

**輸出：** `PrescanFilter.Result`
- `ranges: [FrameRange]` — 有效幀範圍
- `keptRatio` — 保留比例（kept / total）
- `elapsed` — 掃描耗時

---

## S1：VideoFrameReader（幀解碼）

**實作：** `VideoFrameReader.forEachFrame(url:in:_:)` 用 range cursor 在讀取後篩選 source frame。當前幀偵測、裁切後就讀下一幀，不等姿勢模型（`maxInFlight` 設 1 時才等）。空 ranges 會放行全片，AVAssetReader 目前仍循序解碼整條 track。

每次交給下游一筆 `DecodedFrame`。
```swift
struct DecodedFrame {
    var pixelBuffer: CVPixelBuffer  // BGRA，IOSurface-backed
    var frameIndex: Int
    var timestamp: CMTime
    var frameSize: CGSize
}
```

---

## S2：PersonDetector（人體偵測）

**目的：** 每幀取得跑者的 bounding box。

**實作：** `YOLO26Detector` / `VisionHumanDetector`（由 `DetectorFactory.make` 工廠建立）

**cadence 機制（`PosePipeline.swift`）：**
```swift
let detectionGap = max(1, min(config.detectorCadence, config.trackerStalenessLimit))
if gate.hasStarted, tracker.isLocked, let last = tracker.lastFrame,
   frame.frameIndex - last < detectionGap { /* 先留著，等下一次偵測 */ }
```

- `detectorCadence = 1`（預設）→ 每幀都跑 YOLO，無 gap
- `detectorCadence > 1` → 起跑確認後，且同一位跑者連續偵測到 5 次，才隔幀偵測；漏掉或換人就回到每幀偵測，再重新累計。
- 沒偵測的幀先保留（最多 `detectorCadence - 1` 張原始影格），下一次偵測到同一位跑者時，bbox 取前後兩次的內插（`BBoxTracker`），`bboxExtrapolated` 為 `true`。
- 下一次沒偵測到同一位跑者，或影片結束時，追蹤器退回保留前的狀態，把保留的幀補偵測一次，等同每幀偵測。
- 骨架模型每幀都跑。

**跳遠（`runnerSelection = .wholeTrack`，`WholeTrackPass.swift`）：** 沙坑機沒有起跑線，旁邊又常有教練和裁判，要看完整段影片
才知道誰是跑者。所以邊讀邊追蹤畫面上的每一個人，同時先算「到目前為止移動最遠的人」的骨架；看完後由 `RunnerTrackChoice`
選出跑者，猜錯的影格才重讀。結果和「先追蹤整段、再讀一次算骨架」相同。隔幀找人時，要前後兩次偵測到的是同一批人才內插，否則補偵測。

**邊錄邊算（只有跳遠，`LiveVideo.swift`、`LivePrescan`）：** `RunnerPoseEngine.analyze(live:fps:…)` 在錄影時就開始。相機每秒寫一段
`.part`，`LiveVideo` 把它接到同一個檔案後面，`VideoFrameReader` 只讀新增的影格；單獨一段不能直接讀，因為 HEVC 每段開頭有 3 幀
要靠前一段才解得開。S0 改成邊讀邊判斷，最多晚 `prescanBufferSec` 決定要不要一幀，其餘步驟和讀完整影片時是同一份程式，
結果也相同。手機過熱時，錄影中先不算，停止後再補。

**`pickRunner` 篩選條件（兩者皆需滿足）：**
1. `confidence >= detectorConf`（0.45）
2. `box.height >= minBoxHeight`（40 px）
3. 設定 ROI 時，bbox 底部中心需通過跑道區域檢查。

**`pickRunner` 主跑者選擇策略：**
- 有 `tracker.lastBox` 時，先選 IoU 最大的候選框。
- 若最大 IoU `>= trackerMinIoU`（0.05），視為同一位跑者並採用該 bbox。
- 若 IoU 太低，改選中心點距離上一個 bbox 最近的候選框。
- 若最近候選框距離仍超過 `trackerMaxCenterDistanceRatio`（0.25）× 畫面對角線，回傳 `nil`，避免 track 跳到背景人物。
- 沒有 `tracker.lastBox` 時，預設選高度最大的合格 bbox。使用起終點 ROI 時，起跑前優先選接近起點的跑者，連續三幀往終點前進才確認起跑，最多回補五幀。

**gate-skip：** YOLO 無結果或不過篩選 → `tracker.reset()` → 發出 `RunnerPose(valid:false, bbox:nil, joints:[])`

**輸出：** `BBox?`（源像素座標）

---

## S3：CropWarp（裁切與仿射變換）

**目的：** 將全幀 + bbox 變換為 HRNet 所需的 288×384 輸入圖。

**實作：** 用 `PoseCropBoxTracker` 平滑裁切框，再呼叫 `CropWarp.makeCrop(from:box:frameSize:)`。輸出 bbox 與後續速度量測保留原始偵測框。

**流程：**
```
boxToCenterScale(box, inputWidth=288, inputHeight=384)
    → center（bbox 中心）
    → scale（bbox 尺寸 / 200，再 ×1.25 加 25% 邊距）

affineTransform(center, scale, outputSize=288×384)
    → 前向仿射矩陣

BilinearWarp.warpBGRA(src, dst, forward)   ← 和 Server 的 cv2.warpAffine(INTER_LINEAR) 逐位元相同
    → 288×384 BGRA pixel buffer
```

裁切比例依 HRNet 輸入的寬高比 288/384 計算。仿射座標方向仍需比對 OpenCV fixtures。

**輸出：** `(crop: CVPixelBuffer, info: WarpInfo)`
- `crop`：288×384 BGRA，送入 HRNet
- `info.center / .scale`：供 S5 做逆仿射

---

## S4：HRNetRunner（姿態推論）

**目的：** 對裁切後的人體圖執行 HRNet Core ML 模型，輸出 heatmap。

**實作：** `HRNetRunner.predict(crop:)`

**模型契約：**
- 輸入：288×384 RGB（normalization 已 bake 進模型）
- 輸出：72×96 heatmap（23 個關節）

**輸出：** heatmap tensor（shape: 23×96×72）

---

## S5：HeatmapDecoder（關節解碼）

**目的：** 從 heatmap 解出每個關節的像素座標（源幀空間）。

**實作：** `HeatmapDecoder.decode(heatmap:center:scale:)`

**流程：**
```
fastHeatmapDecode（預設）：argmax + quarter-pixel refinement
可選 DarkPose：Gaussian blur + log + Taylor refinement
    → heatmap 空間關節座標（72×96 內）
→ affineTransform(inverse:true)
    → 源幀像素座標
```

**輸出：** `[Joint]`（23 個）
```swift
struct Joint {
    var name: JointName
    var x, y: Double    // 源幀像素
    var score: Double   // heatmap 峰值信心度
}
```

---

## 管線輸出：RunnerPose

```swift
struct RunnerPose {
    var frameIndex: Int
    var timestamp: CMTime
    var bbox: BBox?         // nil → gate-skip（S2 未通過）
    var joints: [Joint]     // 空 → gate-skip
    var valid: Bool         // false → 此幀無骨架
    var bboxExtrapolated: Bool  // true → Tracker 外插（非 YOLO 新鮮偵測）
}
```

---

## Local 3D 與角度

Flutter iOS Local 有模型時會在 2D 後載入 MotionAGFormer small/81（`motionagformer-s-ap3d`，與 Server 相同）。將 WholeBody23 整理成 H36M17，照 Server 清理 2D 後，以固定 81-frame 輸入分段推論並保留原始影格識別，輸出 `pose/keypoints_3d.json` 與 `angles.json`。模型缺失時，manifest 將 3D 標為 skipped。

## S6：速度量測

`GroundPointStabilizer` 在校正投影前檢查五幀 bbox 視窗。單幀中心／底部跳動且伴隨異常縮放時，
以相鄰有效點插值，將量測 confidence 降為 `0.25`；正常單調移動不變。修正後才執行既有的
pixel/homography 距離、3.5 Hz 雙向 Butterworth 與 Kalman。Server 的 bbox-map 速度路徑使用同一規則。

每幀的位置和 Server 的 `core/speed.py` 一樣：x 用骨盆（左右髖中點，兩邊信心都要到 0.3，否則用人物框中心），
再投到**選手實際踩的線**上（`CameraGeometry.moveToOwnLane`：標定範圍內各觸地腳尖的世界 Y 取中位數，少於
3 步時用跑道中線）。選手離中線越遠，用中線算的速度偏差越大：相機約 9 m 遠時，每偏 10 cm 約差 1%。

## 腳部跳點修正

`FootJumpRepair` 在左右腳校正（`LegIdentityKalman`）之後、3D／速度／步態之前執行。只用在 Local 的跑步分析，Server 沒有，跳遠還沒驗證。
2D 模型的 x、y 分開判讀，雙腳交錯時腳踝、腳跟或腳趾偶爾會有一兩幀跳到另一隻腳。骨頭長度不合理，
或該幀明顯偏離前後幀，而且離推算位置超過人高 10%（長度合理時 15%）才算跳點；用前後正常幀補回偏掉的
座標，最多連續 3 幀。`pose/keypoints_2d.json` 仍保留模型原本的輸出。

## S7：落地與步態

`ServerAlignedGaitProcessor` 依序執行：

1. temporal leg identity 與左右腿來源紀錄；
2. ankle/heel/toe 缺值插值及 6 Hz 雙向低通；
3. lower-ankle local-max touchdown、raw-peak rescue 與短步去重；
4. heel/toe/ankle 接觸點選擇及 toe-off；
5. camera calibration 世界座標、step length、stride length、contact time 與 cadence。

Local bundle 固定輸出：

- `gait/leg_identity.json`
- `gait/contacts.json`
- `gait/steps.json`

summary 同步填入 `detected_steps`、`average_cadence_spm` 與 `average_step_length_m`。

---

## 效能統計：BenchReport

每次 `analyze()` 結束產生一份 `BenchReport`，記錄：

| 欄位 | 內容 |
|---|---|
| `wallClockSeconds` | 總耗時 |
| `effectiveFPS` | 輸出幀數 / wall |
| `framesProcessed` | valid:true 幀數 |
| `framesSkippedByGate` | gate-skip 幀數 |
| `prescanKeptRatio` | prescan 保留比例 |
| `detectionFrames` | YOLO 新鮮偵測次數 |
| `extrapolatedFrames` | Tracker 外插次數 |
| `stages["prescan/detect/warp/hrnet/postproc"]` | 各階段 mean/p50/p90/max ms |
| `memory.peakMB` | 峰值記憶體 |
| `memory.samplesMB` | 2D pipeline 每 250 ms 的 `phys_footprint` 樣本 |
| `memory.receivedMemoryWarning` | iOS 實際送出的 memory-warning 狀態 |
| `thermal` | 熱狀態轉換記錄 |

完整 Flutter Local bundle 另外包含：

- `diagnostics/resource_trace.json`：從 request validation、2D 模型建立與 warmup、pose2d、pose3d、speed 到 export 的 250 ms 記憶體與 thermal 軌跡，並附 memory-warning 時間與階段。
- `diagnostics/runner_pose_bench.json` 的 `model_setup`：這次分析準備 2D 模型的情形。App 一開啟，plugin 就在背景載入偵測與 2D 模型（`RunnerPose2DAdapter.preload()`），之後的分析沿用（`KeptModel`；App 收到 memory warning 時放掉，設定不同時重新載入）；預載還沒完成時開始的分析會等它，不會再載一次。`reused` 為 true 表示模型不是這次分析載入的，`preloaded` 表示是 App 開啟時載入的；`seconds` 是這次分析等模型的時間；`build_seconds`、`warm_up_seconds`、`fingerprint_seconds` 是載入那一次建立模型、暖機、算模型檔 SHA-256 的時間。這段時間不在 pose2d 階段的 `duration_seconds` 裡，pose2d 從開始到 pose3d 開始的實際時間要看 `resource_trace.json` 各階段第一個樣本。
- `diagnostics/runner_pose_frames.csv`：每個輸出 frame 的 detect／warp／HRNet／postprocess 時間、thermal 與 `footprint_mb`。

MotionAGFormer 使用 on-demand lifecycle：進入 `pose3d` 才載入，該階段返回後釋放，不與 YOLO／HRNet 的 2D 推論生命週期重疊。

---

## 影片輸出：RunnerPoseVideoExporter

### HRNet overlay 影片

```
poses[] → validFrames = Set(poses.map { $0.frameIndex })

重新讀原始影片（第二次讀取）：
  frameIndex ∈ validFrames → 疊骨架 → 寫入（outputTime 順序累加）
  frameIndex ∉ validFrames → 丟棄

輸出：依 pose 記錄的 frame index 選取，可能包含沒有骨架的 gate-skip 幀
```

> **為何要重新讀？** Pipeline 處理完每幀後立即釋放 pixel buffer，`RunnerPose` 只保留座標。重讀磁碟換取記憶體效率（1-2 幀 vs 整片 ~3GB）。

### Prescan bbox 影片

```
獨立跑一次 YOLO prescan → [FrameRange] + overlays{}
重新讀原始影片：
  frameIndex ∈ 有效範圍 → 疊 YOLO bbox → 寫入
  frameIndex ∉ 有效範圍 → 丟棄

輸出：只含 prescan 有效幀
```

---

## 已知問題與限制

| 問題 | 原因 | 建議方向 |
|---|---|---|
| 部分幀無 bbox（cadence=1 下） | 偵測未通過 confidence、bbox 高度、ROI 或主跑者選擇 | 用同影片對比 L／X 的漏檢與誤檢，記錄 threshold、cadence 及效能 |
| overlay bbox 有時包不住完整跑者 | YOLO 生出力未加邊距；HRNet crop 有 25% padding 但 bbox 繪製無 | 繪製時將 bbox 擴大 25% |
| cadence > 1 時 YOLO 漏偵測後產生 gap | Tracker reset 後外插資料清空，需等下一個偵測幀 | 預設 cadence=1 每幀偵測，單幀仍可能漏檢 |
| Gait temporal identity 尚未回寫到 MotionAGFormer 輸入 | 目前 gait 在 3D 之後執行 | 進行 Server golden parity 時調整 stage 順序並重算 3D/angles |
