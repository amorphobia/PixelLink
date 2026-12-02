# 开发说明

## 相机边界

| 代码 | 职责 |
| --- | --- |
| `lib/camera/` | 强类型设备、能力集、照片、事件及错误。iOS 后端通过平台通道接收发现与会话事件；模拟机身按键仅存在于 Mock 后端。 |
| `lib/app/` | 接收相机事件并更新页面，管理照片回看、批量导入、取消和诊断。存储层从分块下载流写入临时目录，核对字节数后再发布文件。 |
| `lib/geo/` | GPX 解析和时间匹配可脱离相机运行。页面使用系统选择器，也能加载随包的合成轨迹。 |
| `android/`、`ios/`、`windows/` | Flutter 原生宿主。iOS 用 ImageCaptureCore 浏览 USB 相机，并通过 Documents 文件共享提供日志。Android 使用系统文档创建器导出诊断。 |
| `assets/`、`test/` | 确定性的模拟素材、相机生命周期及传输测试、GPX 时间边界测试和应用交互测试。 |

设备以能力集描述可用操作。新增型号时，从单一会话接入发现、状态、对象列表和下载，再按实测结果启用快门和 Live View。将 Canon 专用 PTP 操作放在后续的原生驱动层；页面只依赖接口与能力。设备对象标识与用户可见文件名分开处理，以免重名或重连时覆盖文件。

默认取景路径是「机身快门 → 新照片事件 → 自动回看」。Mock 的 Live View 使用有限大小的测试帧，停止操作会结束帧源。后续真机实现应等待机身确认退出取景，并在离开会话、应用切后台和设备拔出时释放资源。连续帧优先采用原生 texture 和单帧缓冲，平台通道仅传递控制和事件，避免为每一帧建立无限消息队列。

## 照片与轨迹时间

EXIF 的 `DateTimeOriginal` 记录相机的墙上时间。先减去用户选择的拍摄地 UTC 偏移，再减去相机快出的秒数。例如相机在 UTC+08:00 显示 09:00:30，快了 30 秒，轨迹匹配时间为 01:00:00Z。跨夏令时切换的素材应按拍摄时的实际 UTC 偏移分批检查。

GPX 的时间需要显式时区。先匹配已有定位点，仅当同一段内的前后定位时间相差至多 5 分钟时才插值。轨迹范围以外没有推算位置；记录间断或重叠的候选段交给人工确认。此阶段只预览匹配结果。进入元数据写入阶段时，使用导出副本，读回 EXIF 的纬度、经度和方向并核查；CR2 采用外部关联或 sidecar。

## iOS 真机验证顺序

Kiss X5（USB `04a9:3218`）在构建 3 上先接线再开机可发现，反向顺序在此次测试中未发现。启动发现时列表为空，两次设备接入通知分别在启动约 9 秒和 14 秒后到达。这个间隔包含用户操作时间。初始设备数量只代表当时的快照。

两次均读到 4 个文件，每次按需请求 1 张预览，均成功返回。手动结束读卡后，ImageCaptureCore 在约 19 毫秒和 22 毫秒后确认关闭会话，随后设备发现停止。机身仍显示 `busy`，实际拔线后恢复快门。这组结果把后续机身快门验证指向 Canon 联机拍摄模式。读卡操作步骤见 [README](../README.md#如果机身显示-busy)。

构建 4 在 X5 上得到拍摄目标 `D11C = 2`，开启 EOS Remote Mode 与 Event Mode 后机身恢复快门，退出这两个模式后再次显示 `busy`。一次前台会话收到了 12 个不同的 EOS 对象句柄，ImageCaptureCore 的文件列表始终为空。构建 5 在用户选中 X5 后自动准备联机模式，保留机身原来的拍摄目标。[Apple PTP 命令接口](https://developer.apple.com/documentation/imagecapturecore/iccameradevice/requestsendptpcommand(_:outdata:completion:)) · [libgphoto2 的 Canon EOS 准备流程](https://github.com/gphoto/libgphoto2/blob/v2.5.34/camlibs/ptp2/config.c)

Canon 对象事件若携带可识别的文件名及格式，可直接进入本次会话的照片目录。只有句柄或文件信息不足时，再通过 PTP GetObjectInfo 查询。应用按事件到达顺序排列本次拍摄的文件。系统稍后提供相同句柄、文件名及相容父目录时，使用同一列表标识接入系统预览和 EXIF。仅由 Canon 识别的文件在点选时请求 PTP GetThumb。相机未报告的文件时间保持空缺。[libgphoto2 的 EOS 对象事件布局](https://github.com/gphoto/libgphoto2/blob/v2.5.34/camlibs/ptp2/ptp-pack.c#L1680-L1693)

1. **本次验证授权与发现。** 使用个人签名安装应用，记录 iPhone、iOS、相机固件、线材、转接器及供电条件。先在未插线时开始检测，再插入相机。另试一次先接相机后开始检测。记录系统用途提示、允许或拒绝后的状态。若系统拒绝，记录可导出的错误，再判断是否与转接器、系统版本或个人签名有关。[Apple ImageCaptureCore](https://developer.apple.com/documentation/imagecapturecore)
2. **本次验证会话、目录与重连。** 选择真实机身，核对系统报告的型号和相机卡上的 JPEG、CR2。记录从选择到显示完整目录的大致时间。分别在读卡中和目录就绪后拔线，再插回相机，检查是否清掉旧会话并重新枚举。用另一台设备或手动停止监听时，确认应用不会误接。USB 枚举与打开会话属于不同步骤，完整目录由 ImageCaptureCore 的目录就绪回调确认。[Apple 目录就绪回调](https://developer.apple.com/documentation/imagecapturecore/iccameradevicedelegate/devicedidbecomeready(withcompletecontentcatalog:))

   后续接入原件下载时，再下载一对 JPEG/CR2，与读卡器取得的原件比较长度和 SHA-256。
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

模拟模式无需相机、照片图库或定位权限。iOS USB 模式在用户开始检测时请求访问外部相机内容，工程通过 `NSCameraUsageDescription` 说明用途。读取相机卡目录与写入手机系统相册是独立操作。资料中的设备标识可与 libgphoto2 的设备识别表交叉核对。[Apple ImageCaptureCore](https://developer.apple.com/documentation/imagecapturecore) · [libgphoto2 设备表](https://github.com/gphoto/libgphoto2/blob/master/camlibs/ptp2/library.c)
