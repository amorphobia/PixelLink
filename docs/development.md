# 开发说明

## 相机边界

| 代码 | 职责 |
| --- | --- |
| `lib/camera/` | 强类型设备、能力集、照片、事件、错误及相机接口。Mock 实现独立于页面，模拟机身按键仅存在于模拟器。 |
| `lib/app/` | 接收相机事件并更新页面，管理照片回看、批量导入、取消和诊断。存储层从分块下载流写入临时目录，核对字节数后再发布文件。 |
| `lib/geo/` | GPX 解析和时间匹配可脱离相机运行。页面使用系统选择器，也能加载随包的合成轨迹。 |
| `android/`、`ios/`、`windows/` | Flutter 原生宿主。Android 使用系统文档创建器导出诊断，iOS Documents 开启文件共享。 |
| `assets/`、`test/` | 确定性的模拟素材、相机生命周期及传输测试、GPX 时间边界测试和应用交互测试。 |

设备以能力集描述可用操作。新增型号时，从单一会话接入发现、状态、对象列表和下载，再按实测结果启用快门和 Live View。将 Canon 专用 PTP 操作放在后续的原生驱动层；页面只依赖接口与能力。设备对象标识与用户可见文件名分开处理，以免重名或重连时覆盖文件。

默认取景路径是「机身快门 → 新照片事件 → 自动回看」。Mock 的 Live View 使用有限大小的测试帧，停止操作会结束帧源。后续真机实现应等待机身确认退出取景，并在离开会话、应用切后台和设备拔出时释放资源。连续帧优先采用原生 texture 和单帧缓冲，平台通道仅传递控制和事件，避免为每一帧建立无限消息队列。

## 照片与轨迹时间

EXIF 的 `DateTimeOriginal` 记录相机的墙上时间。先减去用户选择的拍摄地 UTC 偏移，再减去相机快出的秒数。例如相机在 UTC+08:00 显示 09:00:30，快了 30 秒，轨迹匹配时间为 01:00:00Z。跨夏令时切换的素材应按拍摄时的实际 UTC 偏移分批检查。

GPX 的时间需要显式时区。先匹配已有定位点，仅当同一段内的前后定位时间相差至多 5 分钟时才插值。轨迹范围以外没有推算位置；记录间断或重叠的候选段交给人工确认。此阶段只预览匹配结果。进入元数据写入阶段时，使用导出副本，读回 EXIF 的纬度、经度和方向并核查；CR2 采用外部关联或 sidecar。

## iOS 真机验证顺序

1. 使用个人签名安装宿主，记录 iPhone、iOS、相机固件、Mini-USB 数据线、转接器和供电条件。加入与实际用途相符的 `NSCameraUsageDescription`，分别验证 ImageCaptureCore 的内容和控制授权、拒绝及重新授权。Apple 将 macOS 沙箱的 USB entitlement 与 iOS 用途说明分开描述。若遇到 entitlement 拒绝，记录系统错误和个人签名配置再判断可行性。[Apple ImageCaptureCore](https://developer.apple.com/documentation/imagecapturecore)
2. 用 `ICDeviceBrowser` 观察插拔和重新枚举，打开 `ICCameraDevice` 会话，记录实际 capabilities。先以只读方式列举存储卡、下载一对 JPEG/CR2，与读卡器取得的原件比较长度和 SHA-256。
3. 保持光学取景，按机身快门，测量从按下到新对象通知、缩略图与清晰预览可用的时间。验证连续拍摄及 RAW+JPEG 配对。记录对象首次出现时是否仍繁忙，设计有上限的重试。
4. 在报告支持 PTP 的设备上，验证遥控快门以及 Canon 特定的 Live View 开启和关闭。以镜面回落、光学取景器恢复、机身按键可用和帧流停止为验收条件；记录拔线、休眠、切后台后重新接入的行为。SDK 提供发送命令的入口，具体机身支持情况需逐项实测。[Apple PTP 接口](https://developer.apple.com/documentation/imagecapturecore/iccameradevice/requestsendptpcommand(_:outdata:completion:))
5. Android 接入复用已验证的操作语义，通过 USB Host 申请设备权限，检查接口、端点、事务标识、响应长度及超时。两端只在硬件验收通过后对外声明支持该能力。

## 依赖与许可

直接运行依赖均可离线工作，不使用付费服务。发布时通过 Flutter 的开源许可页面查看打包组件的声明。解析结果由 `pubspec.lock` 固定。

| 依赖 | 用途与许可 |
| --- | --- |
| Flutter / Dart | UI、异步状态与测试，BSD-3-Clause。[Flutter](https://github.com/flutter/flutter/blob/stable/LICENSE) · [Dart](https://github.com/dart-lang/sdk/blob/main/LICENSE) |
| material_ui | Flutter 官方 Material 组件库，3.50.1 标准应用模板采用此包，BSD-3-Clause。[组件库与许可](https://pub.dev/packages/material_ui) |
| file_selector | Flutter 团队维护的系统文件选择器，支持三个目标上的文件打开，Windows 可选保存位置。BSD-3-Clause。[支持矩阵与许可](https://pub.dev/packages/file_selector) |
| path_provider | Flutter 团队维护的应用文档目录访问。BSD-3-Clause。[支持矩阵与许可](https://pub.dev/packages/path_provider) |
| xml | 纯 Dart XML 解析器，MIT。[项目与许可](https://pub.dev/packages/xml) |

首阶段使用模拟素材，无需相机、照片图库或定位权限。系统选择器只访问用户选择的文件。未来如参考 libgphoto2 的协议实现，须单独审查许可证和移植方式。
