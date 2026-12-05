# 待驗證與整合項目

更新於 2026-12-05。主 App、backend 與 pipeline 的跨 repo 狀態依[整合計畫 v3](../report/integration_guide.md)中的最新紀錄。

| 範圍 | 目前缺口 |
|---|---|
| 2D 正確性 | 用真實 OpenCV warp／HRNet heatmap fixtures 確認仿射方向、DarkPose Gaussian border 與座標誤差。補正式輸出 schema fixture，確認 production prescan 參數。 |
| 跑者篩選與多相機 | 已有 ROI、IoU 與中心距離篩選，多影片也能循序處理。待驗證首幀多人、遮擋、跨鏡 identity、跨 gap 插值與 frame／bbox map。 |
| Compare 與下游 parity | 取得同影片、錨點與設定的真機 Compare，補 timings 與 config snapshot。逐項驗證 2D 後處理、3D／角度、帶校正的速度／距離及步態，確認左右腿修正應在 3D 前的順序。 |
| 效能與記憶體 | S1 主流程已用循序 reader 與 range cursor，影片仍逐幀解碼。待量測低 kept ratio 成本、獨立 decode latency、長影片 metadata／IOSurface、thermal 與不同 YOLO 規模及 cadence。 |
| App 與發布 | 單相機錄影 Local 已有整合紀錄，待真機驗收。仍需補完整 overlay／CSV／PDF、分段續傳、裝置端留存清理與發布裝置矩陣。 |
| 跳遠 | 33 案純 Swift 核心比對已通過。待接 RunnerAnalysisKit／Flutter、比較 AVFoundation 實機解碼與 Server 結果、驗證手機沙痕分割。 |

實機測試步驟見 [Mac／實機驗證指令](mac_verification_commands.md)。效能對照紀錄見[效能量測](../report/performance.md)，跳遠接線見[跳遠交接](longjump_on_device.md)。
