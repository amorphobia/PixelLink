# PixelLink

PixelLink 是一个用 Flutter 编写的开源 DSLR 相机伴侣原型。第一阶段可在 Windows、Android 和 iOS 上运行同一个离线模拟器。目标机型为 Canon EOS Kiss X5（EOS 600D / Rebel T3i）。三个平台的 USB 实机接入均待验证。

## 从 Windows 开始

安装 Flutter **3.50.1**（自带 Dart 3.14）、Git，以及 Visual Studio 的「使用 C++ 的桌面开发」工作负载和 Windows SDK。将 Flutter 的 `bin` 加到 PATH。在 Windows 设置开启「开发者模式」，让 Flutter 为桌面插件创建符号链接。[Flutter SDK 下载](https://docs.flutter.dev/install/archive) · [Windows 工具链](https://docs.flutter.dev/platform-integration/windows/setup)

```powershell
git clone https://github.com/amorphobia/PixelLink.git
cd PixelLink
flutter doctor -v
flutter pub get --enforce-lockfile
flutter run -d windows
```

在终端按 `r` 热重载，按 `R` 重启应用。测试和构建可分别运行：

```powershell
flutter analyze
flutter test
flutter build windows --release
```

在 Windows 上调试 Android 时，先在 Android Studio 安装 SDK、命令行工具与模拟器，或连接已开启 USB 调试的手机。运行 `flutter doctor --android-licenses`、`flutter devices`，再用 `flutter run -d <设备ID>` 启动。开发 APK 可用 `flutter build apk --release` 构建，输出为 `build/app/outputs/flutter-apk/app-release.apk`。[Android 开发环境](https://docs.flutter.dev/platform-integration/android/setup)

## 用模拟相机试拍

1. 在拍摄页连接模拟相机。保持 Live View 关闭，触发模拟机身快门。新照片会进入卡片列表并自动显示，可打开大图放大检查。遥控快门走相同的新照片事件路径。
2. 打开 Live View，随后关闭。关闭会停止 Mock 帧源，之后仍可模拟机身拍摄。断开连接也会释放预览。
3. 在照片页多选并导入。数据按块写入应用文档目录的 `PixelLink/Imports`，成功后保留原文件名。断开相机后，在「已导入照片」仍可放大检查本地原件。可取消批次、模拟下一次传输失败并重试。再次选择同一张已成功导入的照片会跳过。应用没有删除卡上原件的接口。
4. 在地理标记页选择「使用示例轨迹」，保留时区 `+08:00` 和零秒校正。也可通过系统文件选择器打开自己的 GPX。更改时区或时钟误差后能立即查看坐标及匹配结果。
5. 在设置与诊断页检查连接、拍摄和传输日志并导出。Windows 和 Android 可选择输出文件，iOS 可在「文件 → 我的 iPhone → PixelLink」访问导出的文档。

三张 1536×1024 JPEG 是专为模拟器合成的风景样片。模拟卡从 2025 年 6 月 15 日 09:00 起每张递增一分钟，对应时间写入模拟 JPEG 的 EXIF `DateTimeOriginal`。每次重新启动会重置模拟卡片，已成功导入的文件保留在本机。Android 导入区属于应用私有存储，iOS 使用应用 Documents，Windows 使用当前用户文档目录。卸载移动应用可能同时删除应用数据。

## 构建与安装

Push、Pull Request、手动运行（Actions → PixelLink → Run workflow）都会执行静态分析、测试、Windows 桌面构建、Android APK 和 iOS IPA 构建。在一次成功运行的 **Artifacts** 区域下载并解压对应文件。推送 `v*` 标签时，所有检查成功后会创建或更新 GitHub Release 并附上 APK 与 IPA。普通分支、PR 和手动运行只生成构建产物。[构建工作流](.github/workflows/build.yml) · [Actions 运行记录](https://github.com/amorphobia/PixelLink/actions/workflows/build.yml)

| 产物 | 如何使用 |
| --- | --- |
| PixelLink-Windows | 解压整个目录，保留 DLL 与 data 文件夹，运行 `pixellink.exe`。 |
| PixelLink-Android | 把 APK 传到手机安装，或运行 `adb install -r PixelLink-android.apk`。第一阶段 APK 使用开发签名。不同 CI 任务生成的开发密钥可能不同，覆盖安装遇到签名冲突时先备份导入文件。 |
| PixelLink-iOS | macOS Runner 运行 `flutter build ios --release --no-codesign`，把设备版应用打包成 `Payload/Runner.app` 并校验压缩包。下载其中的 `PixelLink-unsigned.ipa`，用 SideStore 等工具个人签名后安装。 |

使用 SideStore 时，按其安装指南在 iPhone 上完成一次性设置，在「My Apps」点「+」选择 IPA。免费 Apple 账户受签名有效期和应用数量限制，需定期刷新。本仓库的构建无需 Apple ID、签名证书或 App Store Connect。[SideStore 安装指南](https://docs.sidestore.io/docs/installation/install.html) · [免费账户限制](https://docs.sidestore.io/docs/faq.html)

## 功能边界与后续开发

| 范围 | 第一阶段 |
| --- | --- |
| 相机 | Mock 设备发现、连接、快门、拍后回看、Live View 和分块下载。iOS ImageCaptureCore 和 Android USB Host 实现属于后续阶段。 |
| 文件 | 导入模拟 JPEG；照片模型预留 CR2。真实机身 JPEG/CR2 的枚举、缩略图、传输完整性尚待实测。 |
| 位置 | GPX 文件导入、UTC 时间换算、相机时钟校正和受限插值。坐标仅在当前会话预览。 |
| 后续地理标记 | 手机 GPS 记录与 GPX 导出、系统分享接收、位置持久化、手工改点、系统相册写入和导出 JPEG 的 EXIF GPS 验证。RAW 继续保留原件。 |

架构、依赖和下一阶段的真机验收步骤见[开发说明](docs/development.md)。

## 开源许可

Copyright © 2026 PixelLink contributors.

PixelLink 自有代码和模拟素材采用 GNU 通用公共许可证，仅限第 3 版（`GPL-3.0-only`）。Flutter 工程模板和第三方组件适用各自的许可证。[项目许可证全文](LICENSE) · [第三方依赖与许可](docs/development.md#依赖与许可)
