# 換 2D 骨架模型的工具

> 2026-11-19 建立

## 正式伺服器 Mix B

正式 backend 指定 `halpe26_mixb`，使用 RTMPose-L Halpe26 的 Mix B epoch 12。Core ML 移植讀取同一份模型規格，輸出 `simcc_x [1,26,576]` 與 `simcc_y [1,26,768]`，再映射到 WholeBody23，保留六個腳部關節。Mix B 的 Local gait 保留模型輸出的左右腿標示，與 Server 的關閉交換設定一致。

先用 pipeline 的 MMPose 環境，依下方 TorchScript 範例從這兩個檔案追蹤模型。輸入大小使用寬 288、高 384。

- Config `data/runner_wholebody23/halpe26_finetune/work_dirs/mix_b/rtmpose_l_halpe26_384x288_mix_b.py`
- Checkpoint `data/runner_wholebody23/halpe26_finetune/work_dirs/mix_b/epoch_12.pth`

在本 repo 根目錄，以安裝 PyTorch 和 coremltools 的環境執行。 `--spec` 保留正式模型的關節名稱與前後處理契約。

```bash
python scripts/pose_models/convert_rtmpose_to_coreml.py \
  --torchscript /path/to/mixb.pt \
  --spec ../runner-analysis-pipeline/core/pose_models/specs/rtmpose_l_halpe26_mixb.json \
  --out-dir models/coreml
scripts/fetch_models.sh --pose-model mixb --scales l
```

2026-12-05 在 Linux 轉出約 54 MiB 的 FP16 套件。重建的 TorchScript 與 SHA-256 相符的正式 FP32 ONNX 使用三組合成輸入及七組影片裁切輸入，SimCC 最大絕對差約 `5.63e-6`，argmax 全部一致。這項結果驗證轉檔前的模型來源。Mac／iPhone 仍需執行 Core ML 推論，核對關節、低信心點、FPS 與 peak memory。用相同影片測 Compare 時，也要記錄 Server 與 Local 選框及下游後處理的差異。

模型套件不隨 Git 傳輸。若在 Linux 轉出，複製 `models/coreml/rtmpose_l_halpe26_mixb.mlpackage` 到 Mac 同一路徑後，再執行 staging 和 iOS build。Local manifest 的 `engine.models` 應列出 `rtmpose_l_halpe26_mixb` 與實際模型 hash。

## 用途

手機端的 2D 模型以後可能從 HRNet 換成別的模型，例如 RTMPose（SimCC 類）。為了讓換模型時不必改 pipeline，每個模型用一份 **pose model spec**（JSON 描述檔）說明：

- 輸入大小與色彩；
- 輸出型態（heatmap 或 SimCC）；
- 關節怎麼對應到 WholeBody23；
- Core ML 套件的名稱。

這份格式的**正本在伺服器 repo**：`runner-analysis-pipeline/core/pose_models/`，說明文件是那邊的 `docs/developer/pose_model_spec.md`。手機端讀同一種 JSON（`Sources/RunnerPoseKit/PoseModel/PoseModelSpec.swift`），這個資料夾則是兩邊之間的工具。

## 檔案

| 檔案 | 用途 | 在 Linux 上能跑嗎 |
|---|---|---|
| `pipeline_specs.py` | 依檔案路徑載入 pipeline 的 `spec.py`、`simcc.py`，不需要整個伺服器環境。pipeline 的位置由 `$RUNNER_ANALYSIS_PIPELINE_ROOT` 指定，沒設定時用相鄰的 `../runner-analysis-pipeline` | 可以 |
| `sync_pose_specs.py` | 把 pipeline 裡手機能跑的描述檔（有 `coreml` 區段、而且不是 template）複製到 `Sources/RunnerPoseKit/Resources/PoseModels/`；`--check` 只檢查有沒有同步 | 可以 |
| `make_simcc_fixture.py` | 用 pipeline 的參考解碼器產生 `Tests/RunnerPoseKitTests/Fixtures/simcc/simcc_decode_cases.json`，供 `SimCCDecoderTests` 比對 Swift 解碼器 | 可以 |
| `convert_rtmpose_to_coreml.py` | 把 SimCC 模型（TorchScript）轉成 Core ML，並產生描述檔和轉檔報告；`--self-test` 用一個小型隨機模型檢查轉檔流程本身 | 可以轉檔；Core ML 推論比對只能在 macOS 上跑 |

2026-11-19 在 Linux 上驗證過：

- `--self-test` 產出的 `.mlpackage`：輸入是 `person_crop`（RGB 192×256），輸出是 `simcc_x` [1,23,384] 和 `simcc_y` [1,23,512]，描述檔通過 pipeline 的驗證；
- fixture 的期望值和另外重寫的 Swift 解碼規則逐值一致；
- `sync_pose_specs.py --check` 通過。

截至 2026-12-05，Mix B 已接上 iOS 的模型介面。Swift 與 Core ML 的 Apple 平台實測仍待驗收。

## 加一個 RTMPose 模型的步驟

1. **在 MMPose 環境匯出 TorchScript。** 模型要輸入「已正規化的 float crop」，輸出 `(simcc_x, simcc_y)`。下面是 MMPose 1.x 的寫法，**沒有在這台機器上驗證過**，請依你的 MMPose 版本調整：

   ```python
   import torch
   from mmpose.apis import init_model

   model = init_model(CONFIG, CHECKPOINT, device="cpu").eval()


   class SimCCOnly(torch.nn.Module):
       def __init__(self, m):
           super().__init__()
           self.m = m

       def forward(self, x):
           return self.m.head.forward(self.m.extract_feat(x))  # (simcc_x, simcc_y)


   W, H = 192, 256  # 照 config 的 input_size
   torch.jit.trace(SimCCOnly(model), torch.randn(1, 3, H, W)).save("rtmpose.torchscript.pt")
   ```

2. **轉成 Core ML**（`torch` 和 `coremltools` 9 在 `yolo_new` 環境裡都有）：

   ```bash
   python scripts/pose_models/convert_rtmpose_to_coreml.py \
       --torchscript rtmpose.torchscript.pt --id rtmpose_m_wholebody \
       --input-size 192 256 --split-ratio 2.0 --out-dir build/pose_models
   ```

   mean/std 會包進模型裡，所以 App 只要送 0～255 的影像。在 Mac 上執行時，還會比對 Core ML 和 PyTorch 的輸出。
3. **把描述檔放進 pipeline。** 產生的 `rtmpose_m_wholebody.json` 複製到 `runner-analysis-pipeline/core/pose_models/specs/`，那邊是正本。接著在 pipeline repo 跑 `pytest tests/test_pose_models.py`。
4. **同步到手機：** 執行 `python scripts/pose_models/sync_pose_specs.py`，再把 `.mlpackage` 放進 `Sources/RunnerPoseKit/Resources/`。
5. **評估：**
   - 用新模型跑一部影片，拿手機輸出的 `keypoints_2d.json` 跟伺服器 HRNet 的 `pose/keypoints_2d.json` 比較：

     ```bash
     # 在 runner-analysis-pipeline repo
     python -m scripts.eval.pose_model_compare <伺服器的 keypoints_2d.json> <手機的 keypoints_2d.json>
     ```

   - 驗收門檻：平均誤差 < 2 px、PCK@0.05 > 0.95；
   - 通過後，再看跳遠事件和判定有沒有改變。

## 手機端的介面

| 型別 | 檔案 | 做什麼 |
|---|---|---|
| `PoseModelSpec` | `PoseModel/PoseModelSpec.swift` | 讀取和驗證描述檔；`canonicalIndices`、`missingJoints`；`require(_:for:)` 用來檢查跳遠需要的腳部關節 |
| `PoseEstimator`（protocol） | `PoseModel/PoseEstimator.swift` | 輸入 crop，輸出 `PoseModelOutput`。HRNet 和 SimCC 的實作分別放在 `PoseModel/HRNet/` 和 `PoseModel/SimCC/` |
| `KeypointDecoder`（protocol） | `PoseModel/PoseEstimator.swift` | 解碼模型原始輸出。HRNet 使用 `HeatmapDecoder`，SimCC 使用 `SimCCKeypointDecoder` |
| `CanonicalJoints.map` | `PoseModel/PoseEstimator.swift` | 原生關節轉成標準 23 點；模型沒有的關節填 NaN、分數 0 |
| `PoseModelCatalog` | `PoseModel/PoseModelCatalog.swift` | 找出 App 內附的描述檔，並依描述檔建立對應的解碼器 |

## Mac 驗收

1. 執行 `swift build`、`swift test`，包含 `PoseModelSpecTests`、`SimCCDecoderTests` 和 gait 測試。
2. 用相同圖像與 bbox 比對 Mac Core ML／Server 的裁切、SimCC 峰值與 23 點原圖座標。
3. 在 iPhone 從 Flutter Local 入口跑一部影片，確認模型及描述檔能從 CocoaPods 資源包載入。
