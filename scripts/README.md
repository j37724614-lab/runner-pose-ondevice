# scripts

開發用工具，Swift 套件本身不依賴這些腳本。所有指令都從 repo 根目錄執行。Python 依賴見 `requirements.txt`，風格檢查用根目錄的 `ruff.toml`：`ruff check scripts && ruff format --check scripts`。

| 路徑 | 用途 |
|---|---|
| `fetch_models.sh` | 收集 Core ML 模型到 `models/`，並把選定的模型放進套件 `Resources/` |
| `test_fetch_models_stage.sh` | `fetch_models.sh` 的測試：只放入指定的 YOLO 尺寸 |
| `requirements.txt` | 這些工具的 Python 依賴 |
| `bench/bench_delta.py` | 由 BenchReport JSON 產生 naive／optimized 與偵測器比較表 |
| `bench/make_ground_truth.py` | 用裝置自己的 bbox 跑桌機 HRNet，產生精度比對的基準 |
| `bench/compare_accuracy.py` | 比較手機關節點與桌機基準，輸出逐關節誤差與 PCK |
| `parity/dump_parity_fixtures.py` | 產生 `Tests/RunnerPoseKitTests/Fixtures/` 的 HRNet 對拍測資，案例見 `parity_cases.example.json` |
| `parity/make_prescan_reference.py` | 產生 S0 prescan 的偵測器對拍基準到 `testdata/prescan_reference/` |
| `parity/prescan_merge.py` | Prescan 區段合併邏輯，Python 端的唯一實作，與 Swift 測試共用案例 |
| `pose_models/` | 2D 骨架模型轉換、規格同步與 SimCC 測資，說明見 [pose_models/README.md](pose_models/README.md) |
| `motionagformer/motionagformer_coreml_spike.py` | MotionAGFormer 3D 模型轉 Core ML 的可行性實驗，紀錄見 [report](../report/motionagformer_coreml_spike.md) |
| `longjump/` | LongJumpKit 的 Linux 建置（`swift_linux.sh`）、Server 對拍測資與沙痕模型評估，說明見 [跳遠文件](../docs/longjump_on_device.md) |
