# PixelLab (`ui-v2`) 工程变更与影像算法交接文档

- **目标设备**：iPhone Air (`iPhone18,4`)
- **开发环境**：Xcode 27 Beta (`DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer`), iOS 27 SDK, XcodeGen
- **Bundle ID / Team**：`com.shaw.pixellab` / `ZF32KG88JP`
- **当前分支**：`ui-v2`（基线 `main` 为 `v1.7` 发布版 `6ad8dfd`）

---

## 一、核心工程变更总览

### 1. 双布局相机界面与液态玻璃视觉重构
- **改动文件**：`PixelLabCam/ContentView.swift`, `PixelLabCam/Dial.swift`, `PixelLabCam/OnboardingView.swift`, `PixelLabCam/LivePreview.swift`, `PixelLabCam/Model.swift`
- **主要内容**：
  - **灵动布局（`.island`）与经典布局（`.classic`）**：
    - 灵动布局在灵动岛两侧排布波形/直方图与两行时间+曝光读数；经典布局保持一致取景框高度与 124pt 固定宽度示波器。
    - 底部参数栏中心与硬件 `R=55pt` 圆角同心对齐；点击参数常驻波轮，直接拖动参数按钮自动弹出并在松手稳定后收回波轮（`DialBridge.onSettled`）；双击手动参数恢复自动；支持 `AF / AF-L / MF` 三态与对焦锁定。
  - **液态玻璃控件与旋转修复**：
    - 快门栏、拍摄/冲洗切换、相册缩略图采用液态玻璃圆形样式；新增 4 款快门按钮样式（纯白内核 + 液态玻璃光环）。
    - 仅旋转按钮内部图标而非外层 `.glassEffect` 容器，修复横竖屏切换及按下时玻璃缩放错位问题。
  - **顶部可自定义工具栏与零闪烁排序**：
    - 长按顶栏任意工具弹出 `TopBarCustomizerSheet`，采用 `ZStack` 绝对坐标定位拖拽排序，实时同步顶部图标顺序与开关状态；支持 RAW（切换 DNG 保留）、HDR、闪光灯、倒计时、九宫格、水平仪（无级灵敏度滑条）、水印可视化配置。
  - **设置页与下拉菜单修复**：
    - 在弹窗打开期间设置 `CameraEngine.uiPaused = true` 暂停 30Hz 传感器/KVO 刷新，并将 `SettingsSheet` 与 `@ObservedObject var cam` 解耦，使用纯原生 SwiftUI `Picker` 彻底消除菜单闪烁与点不中问题（已通过真机 XCUITest 验证）。
  - **首次启动引导与初始化重置**：
    - 新增 3 步 `OnboardingView`（权限引导 → 双布局可视化预览选择 → 基础默认项设置），设置页支持「恢复应用初始状态（保留图库）」。
  - **高分辨率示波器**：
    - `LivePreview.swift` 将波形图升级为 `128×48` 等密度 `CGImage` 渲染，消除低分辨率竖纹。

### 2. 四级并发拍摄与后台冲洗管线
- **改动文件**：`PixelLabCam/CameraEngine.swift`, `PixelLabCam/Developer.swift`
- **设计架构**：
  - 前台 `cam.busy` 仅覆盖硬件曝光/读出阶段（约 150ms），不阻塞连续拍摄与 UI 响应；
  - 后台引入串行 `.utility` 优先级冲洗队列，Metal `CIContext` 启用 `.priorityRequestLow: true`，避免后台 DNG 冲洗抢占前台实时预览帧率；
  - 相册缩略图角标实时显示后台待处理任务数 `cam.pendingJobs`。

### 3. 锁屏相机扩展配置完整同步
- **改动文件**：`PixelLabWidgets/OpenPixelLabIntent.swift`
- **内容**：扩展 `AppContext` 同步字段，覆盖九宫格、水平仪、闪光灯、倒计时、波形图模式、顶栏工具项与排序、快门样式及全部水印参数，确保锁屏相机按键启动与主 App 设置完全一致。

### 4. 白边水印修复与 1:1 实时预览
- **改动文件**：`PixelLabCam/Developer.swift`, `PixelLabCam/ContentView.swift`, `PixelLabCam/Library.swift`
- **内容**：
  - 修复上游 `clampedToExtent()` 无限边缘像素覆盖白边水印条的 Bug（先 `.cropped(to: ext)` 再平移叠加白边）；
  - 设置页与冲洗页均支持水印样式、位置、字体、缩放、内容开关与按当前照片比例的 1:1 灰底预览。

### 5. Google HDR+ 风格多尺度局部色调映射（LTM）与色彩/反差校准
- **改动文件**：`PixelLabCam/Kernels.metal`, `PixelLabCam/Developer.swift`, `PixelLabCam/Stacker.swift`, `PixelLabCam/Model.swift`
- **详见专门报告**：[ltm_tuning_report.md](ltm_tuning_report.md)
- **核心改动**：
  - 新增 `plLogLuma` 与双尺度双边边缘保持局部色调映射 `plNaturalTone`；
  - 解决高反差场景 SDR 死白、边缘光晕、室内中灰偏亮、室内肤色发灰偏冷以及微信发送后 SDR 反差发平五大问题；
  - `StackMode.auto` 触发 2 帧 / 3 帧高光包围的阈值由 `0.2% / 0.6%` 下调至 `0.08% / 0.3%`；
  - 完整保留 ISO Gain Map + Apple Legacy HDRGainMap + MakerApple 33/48 双增益图兼容性。

### 6. 专业白平衡三段弹性波轮、俯仰拍偏心球水平仪、峰值对焦与高光预览
- **改动文件**：`PixelLabCam/ContentView.swift`, `PixelLabCam/Dial.swift`, `PixelLabCam/Model.swift`, `PixelLabCam/CameraEngine.swift`, `PixelLabCam/LivePreview.swift`, `PixelLabCam/Kernels.metal`
- **主要内容**：
  - **三段弹性白平衡波轮 + 灰度参考环**：左（白平衡档位预设：自动/钨丝/荧光/日光/闪光/阴天/阴影）、中（蓝↔黄渐变色温 K）、右（绿↔洋红渐变色调 ±50），点击或滑动任一段自动弹性放大并压缩其余两段；色温与色调保留彩色刻度和指针，去掉刻度下方的渐变横线。支持「灰环」开关在取景框叠加 4 档中性灰度（18% / 42% / 68% / 90%）参考环。
  - **俯仰拍偏心球水平仪 + 外圆指北针 `N`**：通过 `CMMotionManager` `.xMagneticNorthZVertical` 在俯拍/仰拍（`|g.z| >= 0.72`）时自动切换为二维偏心球水平仪，并在外圆实时旋转指示地磁北方向 `N`。
  - **实时峰值对焦与 HDR 高光预览**：在 `LivePreview` 独立高优先级 Metal 管线中新增 `plFocusPeaking`（Sobel 合焦边缘高亮，设置中可配「手动对焦自动开启」，对焦波轮旁提供独立手动开关）与 `plHighlightZebra`（45° 动态斑马纹，在顶栏 HDR 面板及设置页开关）。
  - **多帧 RAW 采集管线加速**：详见 [pipeline_benchmark.md](pipeline_benchmark.md)。

### 7. 闪光灯提速、多画幅裁切、高速 HDR RAW 冲洗、多版本管理与播片台胶卷集图库
- **改动文件**：`PixelLabCam/CameraEngine.swift`, `PixelLabCam/ContentView.swift`, `PixelLabCam/Developer.swift`, `PixelLabCam/Library.swift`, `PixelLabCam/Model.swift`
- **主要内容**：
  - **闪光灯提速与对照图同步闪光**：关闭自动防红眼预闪延迟、闪光拍摄优先 `.speed`，并将 `job.flashMode` 同步至系统对照图（`_apple.heic`）使对照拍摄同步触发闪光。
  - **水平仪与白平衡细节打磨**：偏心球外圆在 `N` 两侧留空并将 `N` 嵌入线条中；新增偏心球灵敏度（`0.8×–3.0×`）与触发倾角（默认 `18°`，可调 `8°–35°`）；灰度参考环改为无边框、4 灰块直接相邻、加宽至 `24pt`；白平衡标题改为「白平衡」且快门行保持稳定不顶起。
  - **多画幅比例切换**：新增 `PhotoAspect`（默认 **`3:2`**，支持 `4:3 / 16:9 / 21:9`），取景器底部与设置页均可一键切换并按机身方向自动裁切。
  - **高速缓存 RAW 冲洗 + 真 HDR 预览 + 多版本分组**：
    - `HDRImageView` 基于 `UIImageReader(prefersHighDynamicRange: true)` + `preferredImageDynamicRange = .high`，在图库、胶卷浏览器与 RAW 实时编辑中全面启用真 EDR/HDR 预览；
    - `Renderer` 缓存降采样后的线性半精度 DNG 纹理，拖动影调/风格/高光/锐化/水印滑条跳过 DNG 重新解码与对齐，响应缩短至 ~20ms（防抖 `45ms`）；
    - 重新冲洗输出 `<原文件名>_v2.heic` + `_v2.json`，所有版本归并到同一张照片下并严格按原始拍摄时间排序，打开可随时切换各版本并保留该版本的完整调参。
  - **播片台胶卷集图库（`GalleryStyle.filmstrip`）与观片省电优化**：
    - 可在设置页或图库左上角切换「网格 / 胶卷集」；进入图库时自动暂停后台 `AVCaptureSession` 取景流以节省 GPU 与电量，返回即恢复；
    - 总览（网格与胶卷集）统一采用 `NSCache` 缓存的高速 SDR 缩略图，点开单张后再启用真 EDR/HDR 预览（网格点开支持左右滑动切换）；
    - 两种图库轻微缩放并交叉淡化，开启减弱动态效果时仅淡化。网格多选支持整格点选、横向起拖连续勾选或取消，回拖还原越过的项目，竖向起拖保留滚动。两种总览共用底部安全区布局，切换时复用已解码的缩略图。切换图库样式保留已选照片，取消多选清空勾选。
    - 胶卷总览使用 UIScrollView 的原生横向惯性，松手后可自由停在任意位置，不吸附整列。每列根据可用高度排列完整帧，iPhone Air 竖屏一屏两列、每列四帧，短屏自动减少帧数。灯板延伸至屏幕底边，分享和冲洗按钮保留在安全区。多选时选中帧亮起，其他帧保留弱光，可分享已选照片。
    - 总览、选中区域和单张灯窗统一使用同一暖白光色。灯窗与多选背光复用柔边渐变，背光与照片高光的过渡宽度同步收至初版的四分之一，背景背光和 HDR 遮罩共用一张 1536 × 1536 纹理和同一个灯窗，开合时以当前照片为中心移动，灯窗不跟随缩放，光晕位于所有底片下方。
    - 所有底片共用竖向 3:2 片窗。横向照片仅在显示时转为竖向，其他比例在片窗内按原比例显示，未曝光部分露出连续的棕黑色片基，避免片窗边缘透光。
    - 点开底片时，原列的片基、齿孔与画面一起放大，开合全程复用同一组 FilmFrame。背光固定在中央，上滑看下一帧，下滑看上一帧。左滑、右滑或点「总览」缩回当前帧所在位置。收起时按剩余距离调整时长，跳过画面外的胶片变换。
    - 网格与胶卷在首次点开照片时用 0.42 秒渐显 HDR 高光，返回手势按进度淡回同一张高清图的 SDR 版本，取消返回则恢复。胶卷返回时先用同图 SDR 逐渐遮盖保持不透明的 HDR，最后 20% 的行程再过渡至缩略图。普通网格保留当前和相邻两页的解码图像，左右翻页不重播渐亮。
    - 过片时，当前帧和相邻帧预载 HDR 图像。每帧的 SDR 和 HDR 显示共用同一解码结果，CADisplayLink 同步更新片基、照片和灯窗位置。柔边光窗与当前照片对齐整个窗口的中心（包含导航栏区域），片窗在它下方移动。灯外仅显示低亮度 SDR，灯内随位置逐渐显出高光。松手吸附时保持相同的光照规则。
    - 普通网格从缩略图放大到全屏，左右翻页后下滑缩回当前照片所在格。下滑时照片按自身比例跟手移动，黑色底幕原位淡出，短拖取消时原位恢复。单张快速下滑只退回网格，网格顶部再次下滑才返回相机。胶卷总览也可下滑返回相机，放大胶卷后下滑只过片。
    - 从图库返回时保留上次取景画面，等相机恢复、连续帧亮度稳定后再更新预览，减少曝光调整时的闪暗。
  - **画幅比例移至顶栏并支持自定义显示比例**：`TopBarItem.aspect` 放入顶部工具栏，长按可勾选快捷循环中包含的画幅（`3:2 / 4:3 / 16:9 / 21:9`）。
    - 切换画幅时，Metal 预览和点按对焦使用完整相机画幅，只有取景边界和构图辅助线改变。渲染目标跟随实际纹理尺寸，编码失败时不提交空帧。

### 8. UI 架构重构与 60/120fps 流畅度专项优化（`v1.9.5`）
- **改动文件**：`PixelLabCam/CameraStates.swift`（新增）、`PixelLabCam/ViewfinderOverlays.swift`（新增）、`PixelLabCam/TopBarCustomizerSheet.swift`（新增）、`PixelLabCam/SettingsSheet.swift`（新增）、`PixelLabCam/ContentView.swift`、`PixelLabCam/CameraEngine.swift`、`PixelLabCam/LivePreview.swift`、`PixelLabCam/Dial.swift`
- **主要内容**：
  - **消除 90Hz 全屏 SwiftUI 重绘风暴**：将高频运动/水平仪、示波器直方图/波形图与 KVO 曝光读数从 `CameraEngine` 的 `@Published` 广播中彻底拆离为独立 `@Observable` 子状态（`MotionState` / `ScopeState` / `LiveReadoutState`），并由 `LiveLevelOverlayView`、`LiveScopeView` 局部订阅；水平仪关闭时完全跳过姿态/罗盘高频更新。
  - **离主线程 60fps Metal 取景渲染**：`LivePreview` 直接在 `.userInteractive` 专用预览队列向 `CAMetalLayer` 编码并呈现取景画面，不再回主线程与 SwiftUI 布局争抢帧预算；直方图模式下跳过 128×48 波形图缓冲区与 `CGImage` 分配。
  - **波轮真实帧间隔惯性**：`DialRuler` 惯性滑行改用 `CACurrentMediaTime()` 真实 `dt` 与帧率无关衰减 `pow(0.94, dt * 120)`，对齐 ProMotion 120Hz 刷新。
  - **模块化拆解**：3,067 行的 `ContentView.swift` 拆分为 `ContentView.swift`（~1,650 行）、`ViewfinderOverlays.swift`、`TopBarCustomizerSheet.swift`、`SettingsSheet.swift` 与 `CameraStates.swift`。

### 9. 高速 P 核冲洗与后台续算保障（`v1.9.6`）
- **改动文件**：`PixelLabCam/Developer.swift`、`PixelLabCam/CameraEngine.swift`、`PixelLabCam/ContentView.swift`
- **主要内容**：
  - **恢复大核 + 全速 GPU 冲洗**：因 `LivePreview` 已独立使用 `.userInteractive` Metal 渲染队列，移除了 `Developer.ctx` 的 `.priorityRequestLow: true` 并将后台冲洗任务从 `.utility`（E 核）提回 `.userInitiated`（P 核），显著加快 3 帧 RAW 对齐与 HEIF 编码速度。
  - **退后台安全落盘 + 回前台自动全速续算（`v1.9.8` 修正）**：由于 iOS 软渲染 `CIContext(.useSoftwareRenderer: true)` 不支持执行自定义 Metal `CIKernel`（`default.metallib`），会导致退后台后 `.heic` 渲染返回 `nil` 或卡住。现改为进入后台时立即将未冲洗的 DNG 与 `.pending.json` 配方安全落盘（~15ms，零丢片），灵动岛提示「已存 RAW · 回前台继续冲洗」，回到前台瞬间自动拉起全速 Metal GPU 完成冲洗并播放灵动岛完成动画。

### 10. 灵动岛实时活动：未完成冲洗进度与完成自动消隐动画（`v1.9.7`）
- **改动文件**：`PixelLabWidgets/DevelopActivityAttributes.swift`（新增）、`PixelLabWidgets/PixelLabWidgets.swift`、`PixelLabCam/CameraEngine.swift`、`project.yml`
- **主要内容**：
  - 启用 `NSSupportsLiveActivities = YES`，在 `PixelLabWidgets` 中注册 `DevelopLiveActivityWidget`（支持灵动岛紧凑态、展开态、最小态与锁屏实时活动卡片）。
  - 后台有未完成冲洗任务时自动上岛显示剩余张数与进度条；全部算完后切换为绿色勾选完成动画（`symbolEffect(.replace)` + 100% 绿色进度条 + `完成` 提示），展示 `2.2s` 后自动消失；期间如继续拍摄则无缝延续当前实时活动。

### 11. 磁盘优先恒定内存连拍队列 + `autoreleasepool` 彻底解决多连拍卡死（`v1.9.9`）
- **改动文件**：`PixelLabCam/Developer.swift`、`PixelLabCam/CameraEngine.swift`
- **根因**：Swift Concurrency 协作线程池不会在 `async` 任务间自动释放 Objective-C `autoreleasepool`，且连拍 14 张时每张 `CaptureJob` 在内存中滞留 `11–33 MB` 原始 DNG；连拍约 6–7 张后 CoreImage/Metal 缓冲区累计超限导致 `heifRepresentation` 返回 `nil`。
- **修复**：改为**磁盘优先单消费循环（Disk-First Drain Queue）**——拍摄回调后立刻将 DNG + `.pending.json` 落盘并清空内存 `rawFrames`，单循环逐张在显式 `autoreleasepool` 内完成冲洗并调用 `ctx.clearCaches()`，无论连拍 14 张还是 50 张内存恒定不涨、不卡死、不丢片。

---

## 二、测试与验证清单

### 单元测试（`Tests/ImagingTests.swift`）
真机 iPhone Air 运行全部 21 项单元测试 **100% 通过**：
- `testNaturalTone`：验证全亮度区间严格单调性与 HDR 峰值上限；
- `testHighlightShoulder`：验证高光保护单调性与中灰不变性；
- `testLocalToneMappingContrast`：验证局部高光细节保留与高反差边界零暗光晕；
- `testAutoBracketSelection`：验证新包围曝光阈值；
- `testHEIFGainMapDimensions`：验证 8-bit Display P3 + 双增益图 + MakerApple 33/48 元数据。

### UI 自动化测试（`UITests/DialTests.swift`）
- `testGalleryNavigation` 使用已有的至少三张照片验证总览竖滑、多选、上下过片、右滑返回和网格下滑返回。
- `testSettingsDropdownAndTopBarReorder`：真机验证原生设置下拉菜单交互与顶栏 7 工具拖拽排序无闪烁。

---

## 三、常用构建、测试与真机安装命令

```bash
# 从 Xcode 的 Devices and Simulators 窗口复制目标设备的 Identifier
export DEVICE_UDID="你的设备 UDID"

# 1. 运行核心影像单元测试（真机 iPhone Air）
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
xcodebuild test -project PixelLabCam.xcodeproj -scheme PixelLab \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -only-testing:PixelLabTests/ImagingTests

# 2. 编译 Release 包
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
xcodebuild -project PixelLabCam.xcodeproj -scheme PixelLab \
  -configuration Release -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ~/Library/Developer/Xcode/DerivedData/PixelLabCam-release build

# 3. 安装并启动到有线连接的 iPhone Air
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
xcrun devicectl device install app --device "$DEVICE_UDID" \
  ~/Library/Developer/Xcode/DerivedData/PixelLabCam-release/Build/Products/Release-iphoneos/PixelLab.app

DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
xcrun devicectl device process launch --device "$DEVICE_UDID" com.shaw.pixellab
```

---

## 四、版本递增与发布规范（强制）

1. **每次发版 / 打包必增版本号**：
   - 必须同步更新 `project.yml` 与 `PixelLabCam.xcodeproj/project.pbxproj` 中全部 3 个 Target（`PixelLab`、`PixelLabWidgets`、`PixelLabCapture`）的版本号：
     - `MARKETING_VERSION`：每次功能更新或修复至少递增一个小版本号（例如 `1.8` → `1.8.1` 或 `1.9`）；
     - `CURRENT_PROJECT_VERSION`：每次打包单调递增 `+1`（当前为 `9`）。
2. **IPA 产物与 GitHub Release 规范**：
   - `.gitignore` 中保留 `*.ipa`，避免将大体积二进制包提交进 Git 源码历史；
   - 打包出的 `PixelLab-<version>.ipa` 必须通过 `gh release create v<version> PixelLab-<version>.ipa` 上传至对应版本号的 **GitHub Release**，确保 tag、工程 `MARKETING_VERSION` 与 IPA 文件名三者严格一致。

---

## 五、后续可继续推进的方向
1. **Git 提交与发布**：当前改动均保留在本地 `ui-v2` 分支未提交，确认满意后可 commit 并合并/打 tag 发布。
2. **CoreML HDRNet（ANE 神经引擎）**：若后续希望进一步逼近或超越 Apple Smart HDR / Project Indigo 的局部影调与复杂光源白平衡，可利用手机已积累的 `DNG + Apple/Indigo 对照` 配对数据训练轻量双边网格 HDRNet 模型部署至 ANE。
