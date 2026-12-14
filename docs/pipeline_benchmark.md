# 多帧 RAW 采集管线优化与真机耗时实测报告

- **测试设备**：iPhone Air (`iPhone18,4`, iOS 27 Beta)
- **测试负载**：3 帧 Bayer RAW 包围曝光 `[0, -1.5, -3]`（单次约 `30–32.8 MB` 未压缩 DNG）

---

## 一、核心优化措施

1. **启用 AVFoundation 响应式管线与快速采集优先**（`CameraEngine.swift`）：
   - 开启 `photoOutput.isResponsiveCaptureEnabled = true` 与 `photoOutput.isFastCapturePrioritizationEnabled = true`，允许上一组 3 帧 DNG 仍在序列化打包时直接承接下一次快门，消除连续多帧连拍时的缓冲区阻塞卡顿。
2. **硬件曝光完成即刻释放快门（`didCapturePhotoFor`）**（`CameraEngine.swift`）：
   - 旧版在 `didFinishCaptureFor`（3×10MB DNG 全部打包交付完成后）才解除 `busy = false`；
   - 优化后在 `photoOutput(_:didCapturePhotoFor:)`（传感器硬件读出完成瞬间）即刻解除 `busy = false`，提前约 `19–25ms` 开放下一张拍摄，同时记录 `lastCaptureTiming` 毫秒遥测。
3. **按快门速度智能启用 OIS 防抖稳定**（`CameraEngine.swift`）：
   - 仅在慢快门（`t0 >= 1/45s`）时开启 `b.isLensStabilizationEnabled = true`，避免晴天/亮室内高速快门额外支付 OIS 复位等待。
4. **系统对照图优先级降噪优化**（`CameraEngine.swift`）：
   - 开启「同时保存系统对照图」时，对照图采用 `.balanced` 而非阻塞式的 `.quality` Deep Fusion，大幅降低连拍等待。
5. **前后台 Metal `CIContext` 物理隔离**（`LivePreview.swift`）：
   - 将 `LivePreview` 的实时渲染从共享的 `.priorityRequestLow: true` `Developer.ctx` 拆离，独立分配高优先级 `CIContext`，保证后台 3 帧 RAW 堆栈（约 `1.6s/组`）与前台 60fps 取景、峰值对焦、斑马纹互不抢占。

---

## 二、真机实测耗时对比（iPhone Air）

### 1. 连续 3 组 3 帧 RAW 连拍（冷启动/连续压力测试）

| 模式 | 第 1 组 | 第 2 组 | 第 3 组 | 平均耗时 | 备注 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **优化前（Legacy）** | `368 ms` | `306 ms` | **`2867 ms`**（阻塞卡顿） | **`1180 ms`** | 第 3 组触发非响应式队列缓冲阻塞 |
| **优化后（Optimized）** | `385 ms` | `335 ms` | **`329 ms`** | **`349 ms`** | **连续连拍提速 3.38×，零队列卡顿** |

### 2. 稳态单组 3 帧 RAW 采集（硬件可连拍 vs 完整 DNG 交付）

| 阶段 | 第 1 组 | 第 2 组 | 第 3 组 | 平均耗时 | 说明 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **优化后快门就绪 (`didCapturePhotoFor`)** | `319 ms` | `276 ms` | `272 ms` | **`289 ms`** | 此时已可按下一次快门（比完整交付提前约 `19 ms`） |
| **优化后完整交付 (`didFinishCaptureFor`)** | `339 ms` | `295 ms` | `291 ms` | `308 ms` | 3 帧总计 `32.8 MB` DNG 全部送入后台低优先级冲洗队列 |
| **后台 3 帧堆栈 + LTM 冲洗（不阻塞前台）** | — | — | — | `~1670 ms` | 在 `.utility` 串行队列 + 低优先级 Metal GPU 异步完成 |
