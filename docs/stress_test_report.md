# PixelLab 全工程遍历审查与压力测试报告

- **日期**：2026-12-15
- **版本**：`v1.9.23 (35)`
- **审计范围**：全工程 23 个 Swift/Metal 文件（11,509 行代码），外加 63 秒真机手动录屏（128 条触控轨迹）与并发压力测试（`Tests/StressTests.swift`）

---

## 一、全工程静态审计与真机录屏发现的高危问题及修复

### 1. 图库、观片台与 RAW 冲洗（`Library.swift`）
| 严重级 | 问题 | 修复方案 |
|---|---|---|
| **P0** | 网格大图连续下滑 15 次失效（自定义双层 `UIScrollView` 阻断系统 `.zoom` 手势） | 改为 `.fullScreenCover(item: $openedPhoto)` + 原生 `TabView(.page)` + `.navigationTransition(.zoom)` |
| **P0** | 胶卷进冲洗瞬间弹回并锁死整个图库导航栈；从冲洗左滑返回跳过大图页（同一 `NavigationStack` 挂两个 `.navigationDestination(item:)`） | 彻底拆分导航栈：`PhotoLibrary` 仅保留胶卷→冲洗唯一 destination；`GridReviewPager` 拥有独立 `NavigationStack` |
| **P0** | 保存新版本 `_v2.heic` 后大图页停留在旧图/模糊图（`.task(id: currentID)` 未随 `displayURL` 重跑） | 改为 `.task(id: current?.displayURL ?? currentID)` |
| **P0** | `GridReviewPager` 版本胶囊与底部按钮双重叠加安全区（`.padding(.top, 108)` 将胶囊下推 200pt 遮挡画面） | 修正为 `.padding(.top, 8)` 与 `.padding(.bottom, 16)` |
| **P0** | `Review` 中 `AdjustmentPan` 在略偏竖向拖动时会抢走 `Slider` / `Switch` / `SegmentedControl` 的触控 | 在 `shouldReceive` 中直接放行 `UISlider`、`UISwitch`、`UISegmentedControl` |
| **P0** | `Review` 初始化 16ms 期间若 `.task` 被取消会导致调参抽屉永久卡在屏幕外 | 将 `if !entered` 动画逻辑移出 `if !ready` 块，并消除重复双渲染 |
| **P0** | `FilmTable.didMoveToWindow()` 推入冲洗返回后可能残留 `scroll.isScrollEnabled = false` 且画面偏移 ~50pt | `window == nil` 时同步恢复 `scroll.isScrollEnabled = target == nil`，回到窗口时立即 `setNeedsLayout()`；`animate()` 在 `window == nil` 时防 `CADisplayLink` 泄漏 |
| **P1** | `HDRLoader.cachedThumbnail` 在 SwiftUI `body` 和 120Hz `CADisplayLink` 中做同步磁盘读取；`thumbCache` 缺少字节上限且可能缓存 2400px 大图 | 拆出纯内存 `memoryCachedThumbnail`；设置 `totalCostLimit = 96MB` 并禁止缓存 `size > 512`；磁盘缓存文件名加入 `mtime` 防覆盖碰撞 |
| **P1** | `Renderer.render` 退出冲洗页后常驻缓存不释放，且闪光灯样张预览与导出不一致 | 增加 `clearCache()` 在 `onDisappear` 释放；同步 `Developer.didFlashFire(in:)` 逻辑 |
| **P1** | `LookPicker` 切后台仍以 15fps 轮询渲染缩略图；`PhotoLibrary` 初始化重复扫盘与全局污染 `UIAppearance` | `LookPicker` 绑定 `scenePhase == .active`；去掉全局 `UIAppearance` 污染与重复 `Shot.list()` |

### 2. 相机主界面、拨盘与设置（`ContentView.swift`, `Dial.swift`, `OnboardingView.swift`, `SettingsSheet.swift`, `TopBarCustomizerSheet.swift`, `ViewfinderOverlays.swift`）
| 严重级 | 问题 | 修复方案 |
|---|---|---|
| **P0** | `CameraEngine ↔ LivePreview` 强引用循环 + `DialBench.shared.drive` 单例泄漏整个相机管线 | 改为 `[weak preview]` / `[weak cam]`；`DialRuler.onDisappear` 清理并仅在 `-PLBench` 下挂载 |
| **P0** | 启动引导 `TabView(.page)` 允许未授相机权限时横向滑动绕过权限直接进相机 | 替换为不可横滑的 `switch step`，所有步骤均校验 `cameraGranted`，并在 `scenePhase == .active` 时自动刷新权限 |
| **P0** | `isoTable` / `shutterTable` 为空时 `DialRuler` 访问 `t[0]` 越界崩溃 | 增加 `t.indices.contains($0)` 与 `spec.steps > 0` 防护 |
| **P1** | 引导页显示时物理快门仍可触发拍照；倒计时在进图库/切后台后继续执行拍摄 | `captureEnabled` 增加 `&& !shouldShowOnboarding`；切换前台状态或打开图库/设置时立即 `cancelCountdown()` |
| **P1** | 取景框横滑无视白平衡锁定（`wbLocked`）且未清除 `wbPreset` / `evFromDial` 状态 | 锁定白平衡时拦截取景框拖动并提示，非锁定时同步重置 `wbPreset = .auto` |
| **P1** | `DialRuler` 惯性滑行期间点「自动/重置」会被下一帧滑行覆写；`LiveLevelOverlayView` 漏监听 `levelBallY` 俯仰轴震动 | 在 `.onChange(of: active)` / `.onChange(of: tick)` 中止 `coast`；补齐 `levelBallY` 对齐震动检测 |
| **P2** | iOS 27 Liquid Glass 下 `SettingsSheet` / `TopBarCustomizerSheet` `.confirmationAction` 白字黄底对比度低；竖屏 `16:9`/`21:9` 水印预览撑爆 460pt 弹窗 | 改用 `.topBarTrailing` + `.tint(.yellow)`；约束水印预览宽高不超过弹窗安全高度 |

### 3. 相机引擎与显影管线（`CameraEngine.swift`, `LivePreview.swift`, `Developer.swift`, `Stacker.swift`, `Looks.swift`）
| 严重级 | 问题 | 修复方案 |
|---|---|---|
| **P0** | `LivePreview` 存在非线程安全 `lazy var`、主线程 `draw(in:)` 与渲染队列并发竞争 `CAMetalLayer`，且未拦截后台 Metal 提交 | 改为 `init()` 预先初始化 `let` Metal 对象；`draw(in:)` 转发至 `redraw()`；`warm()` 与 `renderToMetalLayer()` 校验 `!Developer.isInBackground` |
| **P0** | 包围曝光 `CMTime` / ISO 未钳位上限，极端光照下可能触发 `NSInvalidArgumentException` 闪退 | 严格钳位 `minExposureDuration...maxExposureDuration` 与 `minISO...maxISO` |
| **P0** | 锁屏扩展（`APP_EXTENSION`）中触发重度 Metal RAW 堆栈易触发 Jetsam OOM | 锁屏扩展下仅落盘 `.dng` + `.pending.json`，回主 App 后统一队列显影 |
| **P0** | `GRLooks.cube(_:)` 持锁读盘且未校验字节长度与对齐风险 | 释放锁执行读盘，校验字节数并用 `loadUnaligned` 安全读取 |
| **P1** | `startDrainIfNeeded()` 存在唤醒丢失窗口与 `bgTaskID` 数据竞争 | 将 `developBgTask` 收归 `@MainActor` 管理，退出循环前在 `MainActor` 原子复检待处理队列 |
| **P1** | `Stacker.align` 非零原点变换顺序错误且缺少 0 尺寸防护；`Developer.outputDirectory` 缺少锁保护 | 修正为先平移后缩放并加 0 尺寸防护；`outputDirectory` 加 `bgLock` 同步 |

---

## 二、压力测试验证（`Tests/StressTests.swift`）
- `testHDRLoaderConcurrentStress`：60 路并发缩略图解码（零死锁、缓存命中）
- `testGRLooksConcurrentCubeSafety`：8 线程并发加载全部 GR LUT（零越界、字节校验通过）
- `testStackerAlignNonZeroOriginAndEmptySafety`：空图与非零原点对齐防崩溃验证
- `testDevelopSettingsAndFlashHelper`：`DevelopSettings` 编解码与 EXIF 闪光灯判定验证
