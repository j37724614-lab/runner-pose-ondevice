# 跳遠分析移植到手機（LongJumpKit）

> 2026-11-19 建立。對應追趕計畫（cvat_upload/手機端與伺服器端差異與追趕計畫_2026-11-19.md）的階段 2（跳遠核心）與階段 3（沙痕）。

## 用途

伺服器的跳遠分析在 `runner-analysis-pipeline/core/longjump/`（Python）。它的輸入是骨架檔、影片第一幀和使用者點的沙坑校正，輸出踩板、離板、落沙、犯規、成績等結果。`Sources/LongJumpKit/` 是它的 Swift 版本，目標是**手機算出來的數字和伺服器一模一樣**。

LongJumpKit 只用 Foundation，不依賴 Core ML 或 AVFoundation，所以：

- iPhone 整合預計接在 RunnerPoseKit 產生的骨架後面。
- 在 Linux 上，可用 Docker 裡的 Swift 編譯和測試。

## 現況（2026-12-05）

| 項目 | 狀態 |
|---|---|
| 事件：片段修剪、騰空、落沙、踩板、離板 | 完成，33 案完全相同 |
| 起跳板偵測、起跳線、踩板位置判定 | 完成，33 案完全相同 |
| 起跳板被遮住時（只露出一小段）的判定 | 完成（session 9b749ffa） |
| 沙坑單應性、距離、助跑、失敗試跳 | 完成，完全相同 |
| 沙痕的搜尋邏輯（給定跑者輪廓） | 完成，5 個 session 完全相同 |
| 回顧圖形的資料（`_overlay`） | 完成，完全相同 |
| 整體分析 `LongJumpAnalysis.analyse` | 完成。33 案的整份結果都相同；唯一的差異是一條起跳線的繪圖座標差了 3e-12 px |
| 手機上的分割模型（Core ML） | 完成（`RunnerSegmenter`，2026-12-30），見「手機算輪廓」一節；App 還沒實機測 |
| 接進 RunnerAnalysisKit／App | 只用到事件偵測（見「成績先出來」）；規則仍由 Server 判定 |
| 檢查圖（landing_check.jpg 等） | 不移植。改成播放時再畫（計畫階段 4） |

2026-12-05 在 Linux Docker 重跑 Release 測試，53 項全數通過，含 33 案完整分析重播和 5 案沙痕搜尋。11 月移除 Server 已淘汰的 `slowestFootSpeed` 後，原 fixture 的舊欄位仍可讀取。

## 成績先出來（2026-12-28，2026-12-30 改成手機算輪廓）

拍沙坑的手機算完 2D 骨架，就先交出 `LandingPart`：全部骨架、落地前後每一幀的跑者輪廓，加上影片的第一幀
（找起跳板用）。Server 只靠這些就能找沙痕、量距離，不用自己的模型；3D、角度、助跑機的資料和完整影片之後才到。

- 要看哪些影格，由 `JumpEventDetection` 找到的落地決定：落地前 0.25 秒，到選手起身。
- 影片開頭是原檔的位元組（`VideoExcerpt`），不重新壓縮。Server 放回原來的位置，解出來的第一幀和完整影片相同。
- 這只決定看哪一段。犯規和距離用的是 Server 的規則；輪廓範圍不夠時 Server 不猜，等完整分析。
- 輪廓和 3D 同時算：輪廓用 Neural Engine，3D 用 CPU。輪廓算不出來時不送，分析照常做完。
- 速度、步幅和角度也不等影片：助跑機的 `CameraPart` 另外帶影片開頭（`videoStart`，約 0.5 MB），Server 用它讀影片尺寸和
  影格時間。兩台的 `CameraPart` 和落地結果都到齊，Server 就先算全部數值；影片到了再做完整分析，畫回顧影片和檢查圖。

## 手機上的 2D（2026-12-28）

和跑步相同：MobileOne-S4、每 2 幀找人、腳部跳點修正（`FootJumpRepair`）；影片一次讀完，找人和骨架同時進行
（`WholeTrackPass`）。修正後的骨架給 3D、角度和步點用；Server 的跳遠規則讀模型原本的骨架，和 Server 自己分析時一樣。

用手機的程式和 Server 的規則在 Linux 上比較（模型是 PyTorch／TensorRT 版，還沒用 iPad 驗證）：

| | Mix B，每幀找人 | S4，每 2 幀找人 |
|---|---|---|
| 27 跳人工標記：認得出試跳 | 23 | 23 |
| 踩板，平均差／最多差 | 1.04／14 幀 | 0.26／1 幀 |
| 離地，平均差／最多差 | 0.43／2 幀 | 0.30／1 幀 |
| 落沙，平均差／最多差 | 1.05／5 幀 | 0.82／4 幀 |
| 16 次存檔試跳：距離和 Server 差，中位數／最大 | 2.9／18.7 cm | 2.6／16.4 cm |

- **踩線很接近時判定會不同**：1080p 影片裡，S4 在判定那一幀的腳尖比 Mix B 偏後，中位數 1.8 px（約 2 cm）。Server 判犯規的
  5 跳中，有 2 跳（只超過 1 cm 多，Server 也標為不確定）變成有效。
- 距離由落地的人框和沙痕決定，換骨架模型不影響。
- 腳部跳點修正沒有改變任何一跳的踩板、離地、落沙。

## 手機算輪廓（2026-12-30）

模型是 `yolo26l-seg`，輸入 384 × 384，看的範圍是人框四邊各多半個框（`OutlineMath`、`RunnerSegmenter`）。

和人工標的沙痕比（25 段落地片段），iPad (3) 實測，看的範圍還是四邊各多一個框時。片段沒有自己的沙坑校正，所以差距
用像素（1080p，1 px 大約 1 cm）：

| 模型 | 檔案 | 一跳 | 平均差 | 最多差 |
|---|---|---|---|---|
| Server 現在的做法（`yolo26x-seg`，1280） | – | – | 4.6 px | 18 px |
| **l，384** | 54 MB | 0.6 秒 | 4.8 px | 19 px |
| s，640 | 21 MB | 0.7 秒 | 4.4 px | 18 px |
| x，384 | 121 MB | 1.1～1.3 秒 | 5.1 px | 20 px |
| x，640 | 121 MB | 3.1～3.3 秒 | 5.1 px | 19 px |
| n，640 | 5.5 MB | 0.4～0.5 秒 | 5.7 px | 19 px |
| iOS 內建，逐人分割 | – | 1.2 秒 | 8.6 px | 55 px，1 段找不到落點 |
| iOS 內建，一般人像 | – | 0.6～3 秒 | 12.8 px | 34 px，1 段找不到落點 |

- iOS 內建的分割會把噴起來的沙當成人。
- 範圍從一個框縮成半個框（Linux 上比較）：和 Server 在 15 次存檔試跳上的差，平均從 1.5 cm 變成 1.1 cm，最多都是
  3.9 cm；和人工標記的差，平均從 4.9 px 變成 5.2 px。

## 怎麼用

```swift
import LongJumpKit

let result = LongJumpAnalysis.analyse(
    keypointsJSON: keypointsData,      // RunnerPoseKit 輸出的 pose/keypoints_2d.json
    cameraIndex: nil,                  // nil = 最後一台相機（拍沙坑的那台）
    firstFrame: PixelImage(width: w, height: h, layout: .bgra, bytesPerRow: rowBytes, data: bytes),
    pit: PitCalibration(imagePoints: anchors, worldPoints: metres),   // 沒有校正就傳 nil
    sandMarks: segmenter               // RunnerMaskSource；還沒有分割模型就傳 nil
)
let publicDocument = LongJumpAnalysis.publicResult(result)   // = long_jump_result.json
let text = JSONValue.object(publicDocument).serialized()
```

- 輸出的欄位、null 和數字型別都和伺服器的 `long_jump_result.json` 相同，前端可以直接讀。
- `sandMarks` 傳 nil 時，結果會加上警告 `segmentation_unavailable`，成績改用腳跟落點。伺服器在分割模型不可用時也是這樣處理。

## 模組

| 資料夾 | 內容 | 對應的 Python |
|---|---|---|
| `Model/` | PoseTrack、事件與起跳板等型別、門檻參數、有序 JSON | detection.py 的資料類別 |
| `Numerics/` | numpy／scipy 的運算（含 numpy 的 pairwise 加總）、Python 與 numpy 兩種四捨五入 | — |
| `Events/` | 片段修剪、騰空、落沙、踩板／離板、`detectJumpEvents` | detection.py |
| `Image/` | BGR→HSV、形態學、連通區域、距離轉換、Huber 直線擬合，和 OpenCV 4.13 逐位元一致 | OpenCV |
| `Board/` | 起跳板偵測、起跳線、踩板位置、被遮住的起跳板 | detection.py、takeoff_board.py |
| `Pit/` | 沙坑單應性（重現 `cv2.findHomography` 的 DLT 和 LM） | pit_homography.py |
| `Distance/` | 距離、助跑、失敗試跳、起跳判定、輸出 | distance.py、approach.py、failed_attempt.py、takeoff_board.py、result_output.py |
| `SandMark/` | 沙痕搜尋，以及 `RunnerMaskSource` 協定、ROI、跑者選擇 | sand_mark.py |
| `Analysis/` | `LongJumpAnalysis.analyse` | analysis.py |

## 怎麼驗證

每個 Swift 函式都會重播伺服器在真實案例上的每一次呼叫，用同樣的輸入比對同樣的輸出。

| 測試資料 | 怎麼產生 | 進 git 嗎 |
|---|---|---|
| `Tests/LongJumpKitTests/Fixtures/unit/` | `scripts/longjump/make_unit_fixtures.py`：numpy、scipy、OpenCV 在合成資料上的結果 | 是 |
| `testdata/longjump/` | `scripts/longjump/dump_longjump_fixtures.py`：伺服器跑 27 跳 GT 加 6 個後端 session，逐函式記錄（約 0.6 GB） | 否 |

```bash
# Linux（Docker 的 Swift 5.10，不需要 Mac）
scripts/longjump/swift_linux.sh test -c release -Xswiftc -enable-testing

# 伺服器的跳遠程式改了以後，重新記錄（需要 pipeline 環境和 TensorRT）
export LD_LIBRARY_PATH=$CONDA_PREFIX/lib:$TENSORRT_LIB_DIR
/home/jeter/.conda/envs/yolo_new/bin/python scripts/longjump/dump_longjump_fixtures.py
```

- **伺服器改了**：伺服器的跳遠規則一改，就重新記錄、重跑測試。不一致的地方就是手機要跟著改的地方。
- **Mac 上**：`swift test` 會一起跑這些測試。`testdata/longjump/` 要從 Linux 複製過去，或設定 `LONGJUMP_FIXTURES`，沒有的話相關測試會略過。

## 已知的細微差異

- **單應性**：5～6 個點的校正，矩陣只能和 OpenCV 一致到相對 1e-9 左右，因為 LM 收斂到一個很平的谷底。換算到世界座標差不到 1e-7 m，四捨五入後的成績完全相同。
- **數學函式庫**：直線擬合用到 `atan2`、`cos`、`sin`。iOS 的數學函式庫可能和 Linux glibc 差最後一位，要在 Mac 上跑一次測試確認。
- **影片解碼**：手機用 AVFoundation 解碼的第一幀，顏色換算可能和伺服器的 FFmpeg 略有不同（BT.601／709），起跳板的 HSV 門檻邊緣可能有少數像素不同。這要用實機拍的影片比對，Linux 上驗證不了。
- **錯誤訊息**：骨架檔讀不到時，警告寫成 `pose: <原因>`，不含檔案路徑。

## 沙痕：手機要用哪個分割模型（階段 3 量測）

`scripts/longjump/sand_mark_model_eval.py` 用伺服器自己的 `find_sand_mark`，換成手機可行的模型和輸入尺寸，在 30 個有落沙的案例上比較。結果存在 `~/runner-eval/longjump_port/sand_mark_eval.json`。

| 設定 | 5 個 session 的距離差 | GT 差超過 20 px | 身體部位相同 |
|---|---|---|---|
| x 1280 矩形（伺服器的同一個模型，PyTorch 版） | 0 | 0 | 23/23 |
| x 640 正方形 | 1.2–1.8 cm | 3 | 21/23 |
| s 640 正方形 | 1.8–3.0 cm | 5 | 16/23 |
| m 960 正方形 | 1.2–10.9 cm | 3 | 20/23 |
| n、l 和其他組合 | 部分 11–29 cm | 3–6 | 13–19/23 |

**結論：**

- 固定的正方形輸入或較小的模型，輪廓只要差一點，沙痕就可能從腳變成手或臀部，落點差到幾十公分。所以目前沒有一個手機設定能重現伺服器的沙痕。
- 伺服器本身在 25 跳有落地事件的 4K GT 裡，有 7 跳找不到沙痕，其中 4～5 跳小模型反而找得到。所以要用人工標註的真實沙痕來評估，而不是拿伺服器當答案。

**後來（2026-12-30）：** 有了沙痕的人工標註，規則也改成看落地後每一幀的輪廓。重新比較後，手機選了 l@384，見「手機算輪廓」。

## 下一步（Mac 上）

1. 跑 `swift build` 和 `swift test`，確認 Xcode 的 Swift 編譯器和 iOS 的數學函式庫結果一致。
2. 把 `LongJumpKit` 接進 RunnerAnalysisKit：
   - 跳遠模式下，在骨架之後呼叫 `LongJumpAnalysis.analyse`；
   - 結果寫成 `longjump/long_jump_result.json`；
   - Flutter 外掛的 Podfile 要加上 `pod 'LongJumpKit', :path => ...`。
3. 第一幀：用 AVAssetReader 讀第一幀（BGRA），再包成 `PixelImage`。
4. 拿實機拍的跳遠影片，比較手機和伺服器的結果。可以用前端的 Compare 模式。
