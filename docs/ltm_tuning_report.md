# 多尺度局部色调映射（LTM）与色彩/反差多轮调优报告（v1 → v5.1）

本文档完整记录了 `PixelLabCam/Kernels.metal`（`plLogLuma` + `plNaturalTone`）、`PixelLabCam/Developer.swift` 与 `PixelLabCam/Model.swift` 针对 **SDR 高光死白、中灰偏亮、室内肤色偏灰以及微信 SDR 反差发平** 等问题的 5 轮实拍迭代过程与定量/目视验证结果。

---

## 一、核心算法架构

1. **多尺度对数亮度金字塔（`Developer.naturalTone` + `plLogLuma`）**：
   - 将线性 Display P3 图像降采样至最大边 256px，计算对数亮度 `log2(y + 0.002)`，并分别做中尺度（`sigma = 3.0`）与广尺度（`sigma = 14.0`）高斯模糊（GPU 耗时约 1–2ms）。
   - 在对数域进行模糊可防止极亮太阳/灯光像素污染邻域均值，且差值直接对应曝光档位（EV）。
2. **双边边缘保持局部包络（消除 Halo 光晕）**：
   - 使用高斯范围权重 `wMid = exp(-0.5 * ((logY - eMid)/1.25)^2)` 与 `wBroad = exp(-0.5 * ((logY - eBroad)/1.85)^2)` 融合得到局部基底 `eLocal`，确保高反差窗框/天空交界处无亮边或黑边光晕。
3. **局部高光压缩（仅 SDR）+ 深暗部提亮（SDR/HDR 共享）**：
   - HDR 分支保留完整物理高光余量，不破坏 Dual Gain Map（ISO + Apple Legacy）在相册及第三方 App 中的 HDR 还原。
4. **更积极的自动高光包围（`Model.swift`）**：
   - `StackMode.auto` 触发 2 帧 `[0, -2]` 与 3 帧 `[0, -1.5, -3]` 的过曝像素阈值由 `0.2% / 0.6%` 下调至 `0.08% / 0.3%`。

---

## 二、迭代演进记录

### 阶段 1（v1 → v2）：攻克 5 组极端大光比 SDR 高光死白
- **验证样本**：`#1` 阳光门把手、`#15` 蓝天雪地、`#22` 公交逆光（3 帧）、`#23` 阳光黄板、`#24` 逆光走廊（3 帧）。
- **结果**：5 组极端场景高光死白（`clip >= 0.985`）全部降至 `0.0%`，窗外蓝天、路牌、建筑、黄板浮雕纹理完整找回且窗框零光晕。

![5 组极端 DNG 三栏对比 1（旧版 | LTM v2 | Apple）](assets/ltm_comparison_1.jpg)

![5 组极端 DNG 三栏对比 2（旧版 | LTM v2 | Apple）](assets/ltm_comparison_2.jpg)

---

### 阶段 2（v3 → v4）：修复室内人像中灰偏亮与肤色发灰
- **新实拍发现**（`16:53` 室内人像 `C99CE8A0`、`72797614`）：
  - `CIRAWFilter` 内部 `boostAmount = 1` 本身已做中灰提亮，v2 的 `shadowNeed` 从 `-2.1 EV` 起算造成中灰与肤色二次提亮（实测 `p50 = 0.614` vs Apple `0.472`）；
  - Bayer RAW 室内灯光下肤色 `R/G = 1.20`、`B/G = 0.875`（Apple 为 `1.24–1.29 / 0.85–0.867`），略偏冷发灰。
- **修复措施**：
  - 将暗部提亮严格收紧至深暗部（`smoothstep(-3.4, -6.2, eLocal)`），不再触碰中灰与肤色；
  - 引入线性光**亮度守恒肤色段微校准**（`skinHue * skinChroma * skinLuma` 门控，对白墙、中性灰、蓝天、绿叶零影响）；
  - 引入中灰密度幂次曲线压实 18% 中灰。
- **实测指标（`C99CE8A0`）**：肤色 `R/G` 从 `1.200` 校准至 `1.232`（Apple `1.238`），`B/G` 从 `0.873` 校准至 `0.867`（Apple `0.867`）。

![v2 vs v4 vs Apple 室内人像与户外综合对比](assets/v4_comparison.jpg)

---

### 阶段 3（v5 → v5.1 最终装机版）：对齐 Project Indigo，释放完整 SDR 反差
- **微信发送 SDR 发平根因定位**（`17:03` 桌面静物 `72A32E96` vs Project Indigo）：
  - 实测直方图分布：
    - **PixelLab v4**：`mean=0.496, std=0.249 | p75=0.678, p90=0.708, p99=0.747`（**顶部 25% 亮度空间完全闲置**，白墙与杯盖高光锁死在灰白）；
    - **Project Indigo**：`mean=0.582, std=0.288 | p75=0.811, p90=0.864, p99=0.919`（白墙干净、高光通透）。
- **最终甜点参数（v5.1，`Kernels.metal`）**：
  - `shoulder = 0.54`（对应约 `0.76 sRGB`，让白墙/白桌/白雪通透舒展至 `0.80–0.86`，镜面高光自然滚落至 `0.92–0.96`）；
  - `hlExcess = max(0.0, eLocal - (-0.40))`（高于漫反射白约 `0.76` 才启动局部高光压缩，兼顾桌面/白雪通透度与大逆光窗外蓝天层次）；
  - `density = pow(clamp(y, 0.08, 1.0), 0.18)`（压实中灰立体感的同时保护深暗部与白位）；
  - `roomBase = (0.72 + 0.14 * smoothstep(0.25, 1.15, y)) * density`、`outdoorBase = (0.86 + 0.12 * smoothstep(0.015, 0.09, y) * mid) * density`。

![17:03 桌面场景三栏对比（PixelLab v4 | PixelLab v5 | Project Indigo）](assets/v5_desk_indigo.jpg)

![v5 在室内人像、日光雪地与公交逆光场景的综合验证](assets/v5_others.jpg)

---

## 三、最终交付状态

- 已通过真机 iPhone Air 全部 21 项 `ImagingTests`（含 `testNaturalTone`、`testHighlightShoulder`、`testLocalToneMappingContrast`、`testHEIFGainMapDimensions`）。
- 已编译 **Release** 版本并安装至 iPhone Air。
