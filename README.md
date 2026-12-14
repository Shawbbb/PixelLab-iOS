# PixelLab for iOS

面向 iPhone Air 和 iPhone 15 Pro 的 RAW 相机。拍摄 Bayer RAW，在本机冲洗成带或不带 HDR 增益图的 HEIF，可选理光 GR 色彩。

## 功能

- **成像管线**：RAW（传感器原始数据，本机冲洗）、ProRAW（按当前镜头能力显示）、系统 ISP、系统 ISP 轻处理
- **输出**：HDR（8-bit Display P3 SDR 底图 + ISO 21496-1 / Apple 传统双增益图）或 SDR；可同时保存 DNG
- **RAW 冲洗**：默认不锐化、轻度降噪；饱和度和曝光补偿按同场景 Apple 成片拟合
- **高光堆栈**：包围曝光后在 RAW 线性空间对齐合成，恢复过曝高光
- **前置画幅**：iPhone Air 的方形传感器可切换竖向 3:4 / 横向 4:3，iPhone 15 Pro 使用常规前置画幅
- **手动控制**：EV、ISO、快门、色温、对焦，以及 RAW 冲洗参数，用统一刻度的调参轮调节
- **理光 GR 风格**：12 种影像控制，实时取景预览

## iPhone 15 Pro 适配

- 按 [Apple 的 iPhone 15 Pro 规格](https://support.apple.com/en-us/111829)提供 0.5× 超广角、1× 主摄、2× 主摄裁切和 3× 长焦。点按、横滑和双指缩放共用当前设备可用的焦段列表。切回后置时恢复上次使用的焦段。
- 每次更换物理摄像头后重新查询 RAW、ProRAW 和包围曝光能力。0.5× 与 3× 保持镜头原生视场。冲洗配方记录镜头标识，兼容旧配方。
- 当前工程最低系统为 iOS 27。模拟器仅用于界面和控制逻辑验证，不能验证真实镜头切换、成像质量或 HDR 屏幕效果。iPhone 15 Pro 尚未完成真机验证。

## 1.7 双增益图 HDR 兼容、手势与界面重构

- **HDR 跨应用兼容**：主图改为 8-bit Display P3 HEIF，同时写入 ISO 21496-1 与 Apple 传统 `HDRGainMap` 双增益图及 `MakerApple` 33/48 标签，兼容系统相册、微信（原图）与小红书。
- **界面与交互重构**：设置页重组为「拍摄 / 输出与画质 / RAW 冲洗 / 存储与采集」并持久化偏好；快门栏对称整合设置与立体方块风格入口；「再次冲洗 RAW」改为「影调 / 细节 / 输出」分栏；照片库支持原生下滑退出与启动即加载缩略图；统一重力旋转规范。
- **手势与实时示波器**：对焦后支持上下调 EV、左右调白平衡；支持变焦条滑动、双指捏合切换 1×/2×、快门栏上滑打开设置；直方图提速至高帧率并支持点击切换 64×24 亮度波形图；修复点按对焦后 S/ISO 读数锁死问题；风格选择预览改用独立 GPU Atlas 单次渲染。
- **真机对照采集**：开启「同时保存系统对照图」时，先拍纯 RAW，紧接着自动补拍一张完整 Apple Smart HDR + Deep Fusion 对照图。

## 1.6 HEIF 质量与 HDR 增益图

- 在设置的「输出」和「再次冲洗 RAW」中选择 HEIF 质量。新拍默认均衡（85%），拍摄设置会保留。旧配方沿用精细（95%）。
- 均衡及节省空间（75%）使用宽高各减半的增益图，精细使用全尺寸增益图。主图维持原输出尺寸和 10 位编码。缩小增益图失败时回退到全尺寸，SDR 不附加增益图。
- 系统 ISP 无修改直出保留原文件。此设置不改变 DNG 和包围曝光副帧的存储。

## 1.5 手持与逆光人像

- 前置 RAW 新拍默认开启「逆光人像补光」。在本机用 Vision 检测最大人脸，根据面部与背景亮度决定补光，最高 1.85 EV。仅影响冲洗成片。旧配方需在重新冲洗时手动开启。
- 自适应降噪在 ISO 250 以上增加暗部亮度与色彩处理，按局部结构保护细线。关闭自适应后使用手动降噪值。

## 1.4 高光纹理

- RAW 堆栈提前过渡到短曝光，在显影前按邻域亮度差保留亮面纹理。由「高光压制」控制，设为零时关闭局部处理。
- 自动堆栈在预览接近纯白的采样比例超过 0.2% 时使用两帧，达到 0.6% 且设备支持时使用三帧（0、−1.5、−3 EV）。多拍一帧需要更长的采集时间和更多存储空间。

## 1.3 高光与自动去色边

- RAW 冲洗增加「高光压制」（新拍默认 75%），柔化灯具和亮墙的过渡，保留中灰。HDR 峰值上限仍为 4.8×。
- 「自动去色边」默认开启，根据边缘两侧的颜色抑制局部紫边和青绿边，保持亮度和构图。强边缘减弱锐化，多帧合成降低错位暗影。
- 可在重新冲洗时调整。旧配方缺省时保留原有设置。系统直出与实时取景不应用这两项处理。

## 1.2 自然 HDR

- RAW 与 ProRAW 的默认高光上限为 4.8×，可在设置和二次冲洗中调整到 1.5× 至 6×。上限相对于 SDR 参考白，文件实际余量随内容而变。系统管线继续采用相机原生动态范围。
- 用 iPhone Air 1× 的窗外晚霞和室内桌面两组系统 ISP 样张作参考。将 ISO × 曝光秒数作为场景亮度的近似值，在两条曲线之间连续插值。手动曝光、前置相机和其他机型可能需要另行标定。
- 增益图和 SDR 底图从同一份线性显影结果生成。单帧和堆栈使用同一个解码强度。HDR 上限不改变 SDR 底图。1.1 旧 JSON 没有 hdrPeak，默认保留旧曲线，进入再次冲洗后可选择新映射。
- 回看使用 SDR 缩略图。请在支持 HDR 的显示器上用照片应用查看原始 HEIC，比较天空、窗框和阴影。

## 1.1 拍摄与回看

- 后置 Bayer RAW 保持 1× 采集。2× 取景、对焦、测光点和直方图使用画面中央区域，保留全幅 DNG，HEIC 裁切一次。12 MP 输入在 2× 下输出约 3 MP。
- 参数栏左侧按钮在拍摄与冲洗之间切换。收起刻度盘可看取景亮度直方图。风格选择器按当前画面定期刷新缩略图。实时预览基于系统视频，最终 RAW 的噪声、白平衡、亮度与 HDR 显示会有差异。
- 自适应模式按 ISO 调整明度降噪，在高亮区域减弱额外饱和度。锐化仅作用于有明显边缘的中间调，默认关闭。保存提示根据输出文件实际增益图显示 HDR 或 SDR。
- 点左下角打开本应用 Documents 中的照片，双指缩放，双击复位。保留 DNG 的照片支持重调参数、对照原图、另存 HEIC。新拍摄会把冲洗参数和各帧曝光记录在同名 JSON。迁移时保留同名 DNG、JSON、HEIC 和所有 _bN.dng 文件。旧照片缺少配方时按默认参数显影。
- 二次冲洗的预览是 SDR，导出使用原始像素重新显影。副本不重复存储 DNG，请保留原始拍摄组。

## 回归测试

在已签名 iPhone Air 上，先用当前版本拍摄后置 1× 单帧，2× HDR 和 SDR，再强制三档包围曝光拍一组。运行 PixelLabTests 可验证裁切、直方图、Metal、降噪、配方、增益图和包围曝光回放。缺少样张的用例会跳过。真机 UI 快门测试需显式启用 PL_CAPTURE_TEST=1，测试时相机朝向测试场景。测试导出文件保留在应用的 Documents。

## 构建

需要 Xcode 27 beta（iOS 27 SDK）、Metal Toolchain 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```sh
xcodebuild -downloadComponent MetalToolchain   # 首次
xcodegen generate
xcodebuild -project PixelLabCam.xcodeproj -scheme PixelLab -sdk iphoneos -configuration Release \
  CODE_SIGNING_ALLOWED=NO build
```

模拟器没有相机时会进入演示模式，用内置照片代替取景画面。环境变量 `PL_DEMO_PARAM`、`PL_DEMO_FRONT`、`PL_DEMO_LANDSCAPE`、`PL_DEMO_LOOK`、`PL_DEMO_BENCH` 可控制演示状态；`PL_DEMO_BENCH=1` 会自动拖动调参轮并把帧间隔写入 `Documents/dial_bench.txt`。

## 重新生成 GR LUT

`PixelLabCam/GR/*.lut` 由 `Tools/bake-gr-luts.ts` 从 GR Color Engine 源码烘焙：

```sh
git clone --depth 1 https://github.com/fspseva/gr-color-engine /tmp/grsrc/gr-color-engine
npx tsx Tools/bake-gr-luts.ts PixelLabCam/GR
```

## 第三方内容

GR 风格基于 **GR Color Engine by callmeSeva**（https://callmeseva.cc/recipelab）。代码采用 PolyForm Noncommercial 1.0.0，标定数据采用 CC BY-NC 4.0，仅限非商业使用。许可证见 `PixelLabCam/GR/LICENSE-GRColorEngine.txt`。本项目与理光无关。
