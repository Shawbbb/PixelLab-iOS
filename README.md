# PixelLab for iOS

为 iPhone Air 写的 RAW 相机。拍摄 Bayer RAW，在本机冲洗成带或不带 HDR 增益图的 HEIF，可选理光 GR 色彩。

## 功能

- **成像管线**：RAW（传感器原始数据，本机冲洗）、ProRAW（前置）、系统 ISP、系统 ISP 轻处理
- **输出**：HDR（SDR 底图 + ISO 21496-1 / Apple 增益图）或 SDR，均为 10-bit HEIF；可同时保存 DNG
- **RAW 冲洗**：默认不锐化、轻度降噪；饱和度和曝光补偿按同场景 Apple 成片拟合
- **高光堆栈**：包围曝光后在 RAW 线性空间对齐合成，恢复过曝高光
- **前置画幅**：方形传感器可切换竖向 3:4 / 横向 4:3
- **手动控制**：EV、ISO、快门、色温、对焦，以及 RAW 冲洗参数，用统一刻度的调参轮调节
- **理光 GR 风格**：12 种影像控制，实时取景预览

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
