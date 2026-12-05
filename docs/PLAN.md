# 專案計畫

更新於 2026-12-05。跑步 Local 功能沿用 [Server／Local／Compare 整合計畫 v3](../report/integration_guide.md)。[規劃書 v0.2](plan.html) 保留早期 2D 設計、測試矩陣與驗收方法，原本的 hybrid 方案已由 v3 取代。

| 階段 | 已有成果 | 待驗收 |
|---|---|---|
| iOS 2D pose | YOLO26、HRNet WholeBody23、ROI、循序讀幀、BenchApp | 真實 crop／heatmap fixtures、正確率與 Release 裝置基準 |
| Local 整合 | RunnerAnalysisKit、型別化 Flutter bridge、manifest／SHA-256、單影片同步與結果頁 | 單相機現場錄影真機驗收、大檔分段續傳 |
| Server／Local Compare | 共用 RunSession、雙路徑結果與差異報告已有實作紀錄 | 同輸入真機 Compare、完整 timings／config snapshot |
| 下游分析 | MotionAGFormer 3D／角度、速度／距離、gait artifacts | 正式 2D 後處理、多相機 tracking、3D／速度／步態 golden parity |
| 跳遠 | LongJumpKit 核心完成。Linux 重跑 53 項測試，涵蓋 33 案完整結果 | Mac 測試、接入 Local engine／App、實機影片比對與沙痕分割 |
| 發布 | 有單影片真機基礎與 Debug 效能資料 | 完整產品輸出、Release 裝置矩陣、長片、thermal、背景、低磁碟與斷線情境 |

當前驗收細節見[待驗證項目](open_issues.md)。跳遠整合順序見[跳遠交接](longjump_on_device.md#下一步mac-上)。
