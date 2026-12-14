# PixelLab 项目文档与交接目录

本目录归档了 `ui-v2` 分支期间的全部**工程变更记录、实拍画质分析报告、影像算法迭代调优记录与视觉对比样张**，所有图片均使用相对路径引用，可直接随仓库迁移、归档或交接。

## 文档索引

| 文档 | 内容说明 |
| :--- | :--- |
| [changelog_ui_v2_and_imaging.md](changelog_ui_v2_and_imaging.md) | **完整工程交接文档**：涵盖双布局 UI、液态玻璃交互、并发处理管线、锁屏扩展同步、水印修复、多尺度局部色调映射算法、三段弹性白平衡/偏心球水平仪/峰值对焦与高光预览、构建/测试命令与文件改动清单 |
| [pipeline_benchmark.md](pipeline_benchmark.md) | **多帧 RAW 采集管线优化与真机耗时实测报告**：iPhone Air 实测 3 帧 RAW 连拍优化前（`1180ms` / 第 3 组卡顿 `2867ms`）vs 优化后（`289ms` 快门就绪 / `349ms` 连续无卡顿）完整毫秒数据 |
| [photo_analysis_20261214.md](photo_analysis_20261214.md) | **24 组实拍样张逐场景画质分析**：PixelLab 旧版 RAW (SDR) vs Apple 原生 ISP 逐张诊断与根因定位 |
| [ltm_tuning_report.md](ltm_tuning_report.md) | **LTM 影像算法多轮调优报告（v1 → v5.1）**：包含 5 组极端大光比 DNG 重冲洗三栏对比、室内人像肤色与中灰校准、以及与 Project Indigo 的 SDR 反差对齐记录 |

## 对比图资产（`assets/`）

- `assets/pair_sheets/sheet_1.jpg` ~ `sheet_4.jpg`：24 组旧版 PixelLab vs Apple 原生实拍对照拼图
- `assets/ltm_comparison_1.jpg` & `ltm_comparison_2.jpg`：5 组极端大光比 DNG 三栏对比（旧版 | LTM v2 | Apple）
- `assets/new_shots_sheet.jpg`：16:50–16:53 室内人像与环境实拍对照（LTM v2 vs Apple）
- `assets/v3_comparison.jpg` & `assets/v4_comparison.jpg`：中灰密度与线性光肤色校准迭代对比
- `assets/v5_desk_indigo.jpg` & `assets/v5_others.jpg`：17:03 桌面场景（v4 | v5 | Project Indigo）及人像/雪地/逆光综合验证
