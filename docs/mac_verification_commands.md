# Mac／iOS 實機驗證

## Swift 套件

在本 repo 根目錄記錄測試版本，準備模型後執行測試。

```bash
git status -sb
git rev-parse HEAD
scripts/fetch_models.sh --scales l
swift test
```

真實 HRNet 比對需要[產生 fixtures](../Tests/RunnerPoseKitTests/Fixtures/README.md)。跳遠完整重播需要[真實案例資料](longjump_on_device.md#怎麼驗證)。保存測試摘要中的通過、失敗與略過案例。

驗收 2D 模型時，把已轉好的 `rtmpose_mobileone_s4_halpe26_r6.mlpackage`（跑步）和 `rtmpose_l_halpe26_mixb.mlpackage`（跳遠）放入 `models/coreml/`，再執行以下指令。確認 bundled model 推論測試有執行。接著重建主 App 並跑 Local，跑步的 manifest 應列出 `rtmpose_mobileone_s4_halpe26_r6`，跳遠應列出 `rtmpose_l_halpe26_mixb`。模型與權重來源見 [Mix B 指南](../scripts/pose_models/README.md#正式伺服器-mix-b)。

```bash
scripts/fetch_models.sh --pose-model mixb --scales l
swift test --filter 'PoseModelSpecTests|SimCCDecoderTests|GaitAndGroundPointTests'
```

## BenchApp Release

依 [BenchApp 說明](../BenchApp/README.md)開啟已提交的專案。在 Xcode 選實機，將 Run action 設為 Release。比較 YOLO26L／X 時，先執行 `scripts/fetch_models.sh --scales l x` 並重新建置。

使用同一影片、同一裝置與 compute unit，各跑三次。先採 cadence 1、warmup 3，比較漏檢、誤檢、detect mean/p90、effective FPS、peak memory 與 thermal。有需要時再對照 cadence 3、6。保留影片 hash、裝置／iOS、commit、模型版本與原始報告。

## Flutter 主 App

在前端 repo 的 App 目錄執行。先確認本機 plugin 依賴指向本次測試的 checkout。以下以環境變數帶入測試裝置 ID 和 backend URL。

```bash
flutter pub get
(cd ios && pod install)
flutter analyze
flutter test --concurrency=1
flutter devices
flutter run -d "$TEST_DEVICE_ID" --debug \
  --dart-define=ENABLE_LOCAL_ANALYSIS=true \
  --dart-define=ENABLE_COMPARE_ANALYSIS=false \
  --dart-define=API_BASE_URL="$TEST_API_BASE_URL"
```

### Local

1. 在 Upload All 選 Local 和一部跑步影片。設定錨點、實際距離與影片 FPS。
2. 完成分析並確認結果頁、影片回放及歷史紀錄上的 Local 標示。
3. 檢查 manifest 的模型名稱與 SHA-256。確認 `diagnostics/resource_trace.json`、`diagnostics/runner_pose_frames.csv`、`pose/keypoints_2d.json` 都存在。
4. 使用有 3D 模型和有效校正的跑步案例，檢查 `pose/keypoints_3d.json`、`angles.json`、`metrics.json` 與 `gait/` 下的 leg identity、contacts、steps。核對速度、步數、步幅、步頻與影片畫面。
5. 驗收單相機現場錄影時，另測錄影啟停、改鏡頭後重設錨點，以及同步失敗後重試。

### Compare

以同一指令重啟 App，把 `ENABLE_COMPARE_ANALYSIS` 設為 `true`。在 Upload All 選 Compare，使用前一筆 Local 的影片、FPS、相機順序、錨點與距離。確認共用 RunSession 中保留兩筆獨立結果、輸入 hash 相符，並記錄 2D／3D／角度／速度差異與分段耗時。現有 provisional tolerance 需用實測校準。

目前進度與待驗收條件見[整合計畫](../report/integration_guide.md)。
