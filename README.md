# PixelLink

PixelLink 是一个用 Flutter 编写的开源 DSLR 相机伴侣。已在 iPhone 上验证通过 USB 识别 Canon EOS Kiss X5（EOS 600D / Rebel T3i）、打开读卡会话、列出卡上文件和查看已有照片。构建 4 新增机身快门实验，用于验证保持 USB 连接时用光学取景器连续拍摄，并在手机上看到新增文件。Windows、Android 和 iOS 也可以使用同一个离线模拟器。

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

## 在 iPhone 上测试 USB 相机

1. 用 SideStore 安装本次 CI 生成的未签名 IPA。准备一张已有 JPEG 或 CR2 的存储卡，记下几个文件名。如果同时拍过 RAW+JPEG，可用同名、不同扩展名的一对文件核对目录。
2. 解锁 iPhone，在拍摄工作台的 USB 模式点「检测 USB 相机」。保持机身关机，通过相机转接器和支持数据传输的 Mini-USB 线接好两端，再打开机身电源，允许系统提示的访问请求。保持在检测页等待设备出现。佳能为 600D 给出的电脑连接顺序也是先接线再开机。[佳能 600D USB 连接说明](https://my.canon/en/support/8201001600) · [Apple 相机转接器说明](https://support.apple.com/en-gb/118280)
3. 在发现列表中选择自己的相机，等待会话打开及存储卡目录读完。在「照片」页核对相机中的真实文件名、格式及数量。首次测试也可观察空卡与大卡的界面状态。
4. 保持应用在前台，拔掉数据线，确认连接状态改变且旧卡片列表清空。重新接上同一台相机，检查目录是否重新读取；如果设备身份无法确认，重新选择机身。再试一次在目录加载期间拔线。
5. 若授权、识别、打开会话或重连失败，到「设置与诊断」导出日志，并记录 iPhone 型号、iOS 版本、相机型号、线材及转接器，以及故障发生在哪一步。若始终停在等待设备，可退出 PixelLink 后在系统「照片」中查看同一连线能否识别相机；这个结果有助于区分系统连线问题与 PixelLink 的设备识别问题。

### 保持 USB 连接测试机身快门

1. 先记下卡上最近的文件名。按上述顺序连接机身，选中设备并等目录就绪。在「机身快门实验」点「开始机身快门实验」，按 iOS 提示允许控制相机。准备期间等待应用检查机身支持的命令和当前拍摄存储目标。
2. 页面显示相机已接受联机模式且存储目标已验证后，保持 USB 插着、Live View 关闭。用光学取景器构图，按机身快门拍一张，等写卡完成后再拍第二张。记录每次快门是否实际动作，以及机身屏幕是否显示 `busy`。
3. 查看「Canon 对象通知」及「存储卡目录新增」。前者表示收到来自相机的对象事件，后者列出 iOS 在存储卡目录中实际看到的新增照片。RAW+JPEG 拍一次可能生成两个文件。可在「照片」页按文件名核对并点开预览。
4. 点「结束机身快门实验」，继续在当前 USB 会话中浏览照片。若准备失败、机身仍然忙或拍到了照片但目录未更新，请从「设置与诊断」导出日志并注明停在哪一步。若错误涉及存储目标，保留屏幕显示的值。

本轮用机身快门控制曝光。手机遥控快门、真机原件导入和 Live View 属于后续里程碑。

### 如果机身显示 busy

构建 3 在一台 Kiss X5 上两次读到卡上的 4 个文件，点开的预览均读取成功。两次结束读卡时 iOS 都确认关闭了会话，PixelLink 也停止了设备发现。保持插线时，机身仍显示 `busy`，实际拔线后快门恢复。相机先开机再接线时，这套设备未能在 PixelLink 中发现机身。

此次记录来自只读模式。构建 4 的联机实验会在现有会话上申请相机控制权限、切换 Canon 通信模式并监听事件，拍摄期间保持接线。遇到机身持续忙且无法继续时，先结束实验；上述测试中实际拔线可恢复机身。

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

| 范围 | 当前实现 |
| --- | --- |
| 相机 | Kiss X5 真机已验证识别、读卡和查看已有照片。构建 4 的 Canon 联机机身快门实验及意外拔线后自动重连待真机验收。模拟相机支持快门、拍后回看、Live View 和分块下载。Android USB Host 接入属于后续阶段。 |
| 文件 | iOS 从相机目录列出 JPEG 和 CR2。模拟模式可批量导入 JPEG；真机原件下载和字节完整性验证属于后续阶段。 |
| 位置 | GPX 文件导入、UTC 时间换算、相机时钟校正和受限插值。坐标仅在当前会话预览。 |
| 后续地理标记 | 手机 GPS 记录与 GPX 导出、系统分享接收、位置持久化、手工改点、系统相册写入和导出 JPEG 的 EXIF GPS 验证。RAW 继续保留原件。 |

架构、依赖和下一阶段的真机验收步骤见[开发说明](docs/development.md)。

## 开源许可

Copyright © 2026 PixelLink contributors.

PixelLink 自有代码和模拟素材采用 GNU 通用公共许可证，仅限第 3 版（`GPL-3.0-only`）。Flutter 工程模板和第三方组件适用各自的许可证。[项目许可证全文](LICENSE) · [第三方依赖与许可](docs/development.md#依赖与许可)
