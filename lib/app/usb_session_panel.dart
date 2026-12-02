import 'package:material_ui/material_ui.dart';

import '../camera/ios_camera.dart';
import 'workspace.dart';

String usbStatus(Workspace w) {
  final usb = w.usb!;
  return switch (usb.phase) {
    IosCameraPhase.idle => w.usbStopNotice ?? 'USB 检测尚未启动',
    IosCameraPhase.authorizing => '正在请求相机访问权限',
    IosCameraPhase.waiting =>
      usb.devices.isEmpty ? '正在等待系统识别 USB 相机' : '选择要连接的相机',
    IosCameraPhase.connecting => '正在打开相机会话',
    IosCameraPhase.reading => '正在读取相机存储卡',
    IosCameraPhase.ready => w.catalogLoading ? '正在读取相机目录' : 'USB 相机已连接',
    IosCameraPhase.releasing =>
      usb.pendingDevice == null ? '正在停止 USB 检测' : '正在关闭相机会话并停止 USB 检测',
    IosCameraPhase.releaseFailed =>
      usb.pendingDevice == null ? '停止 USB 检测失败' : '断开相机未完成',
    IosCameraPhase.denied => '相机访问权限被拒绝，请检查 iOS 设置后重试',
    IosCameraPhase.error => 'USB 相机会话出错',
  };
}

class UsbSessionPanel extends StatelessWidget {
  const UsbSessionPanel({super.key, required this.workspace});
  final Workspace workspace;

  @override
  Widget build(BuildContext context) {
    final w = workspace;
    final usb = w.usb!;
    final device = usb.device ?? usb.pendingDevice;
    final inSession = usb.connected || usb.pendingDevice != null;
    final releasing = w.disconnecting || usb.phase == IosCameraPhase.releasing;
    final failedRelease = usb.phase == IosCameraPhase.releaseFailed;
    final waiting =
        usb.phase == IosCameraPhase.authorizing ||
        usb.phase == IosCameraPhase.connecting ||
        usb.phase == IosCameraPhase.reading ||
        releasing ||
        w.catalogLoading;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(usbStatus(w), style: Theme.of(context).textTheme.titleMedium),
            if (device != null) Text(device.model),
            if (usb.phase == IosCameraPhase.waiting && usb.devices.isEmpty)
              const Text('Kiss X5 实测可先接数据线，再打开相机电源。保持检测，等待设备出现在列表中。'),
            if (!inSession && w.tetherNotice != null) Text(w.tetherNotice!),
            if (waiting) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
            ],
            if (usb.phase == IosCameraPhase.ready && w.catalogLoaded)
              Text(
                w.photos.isEmpty
                    ? '目录已读，未找到 JPEG 或 CR2 文件。'
                    : '已读取 ${w.photos.length} 个文件，可在照片页浏览。',
              ),
            const SizedBox(height: 10),
            if (inSession)
              OutlinedButton.icon(
                onPressed: releasing ? null : w.disconnect,
                icon: const Icon(Icons.link_off),
                label: Text(failedRelease ? '重试断开相机' : '断开相机'),
              )
            else if (!failedRelease)
              OutlinedButton.icon(
                onPressed: w.busy || waiting || releasing ? null : w.connect,
                icon: const Icon(Icons.usb),
                label: Text(
                  usb.phase == IosCameraPhase.idle && w.usbStopNotice == null
                      ? '检测 USB 相机'
                      : usb.phase == IosCameraPhase.waiting
                      ? '刷新设备列表'
                      : '重新检测 USB 相机',
                ),
              ),
            if (!inSession && usb.phase != IosCameraPhase.idle)
              TextButton.icon(
                onPressed: releasing ? null : w.stopUsbDetection,
                icon: const Icon(Icons.stop_circle_outlined),
                label: Text(failedRelease ? '重试停止 USB 检测' : '停止 USB 检测'),
              ),
            if (failedRelease)
              TextButton.icon(
                onPressed: w.busy || releasing ? null : w.redetectAfterReplug,
                icon: const Icon(Icons.usb),
                label: const Text('已拔插，重新检测'),
              ),
            if (!inSession && usb.phase == IosCameraPhase.waiting)
              for (final (index, found) in usb.devices.indexed)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.camera_alt_outlined),
                  title: Text(found.model),
                  subtitle: Text(
                    [
                      if (found.supportsCanonBodyShutter)
                        '连接后将请求 iOS 相机控制权限，以启用机身快门。\nUSB 设备 ${index + 1}'
                      else
                        '读取存储卡 · USB 设备 ${index + 1}',
                      if (found.vendorId != null && found.productId != null)
                        '${_hex(found.vendorId!)}:${_hex(found.productId!)}',
                    ].join(' · '),
                  ),
                  trailing: const Icon(Icons.link),
                  enabled: !w.busy && !waiting && !releasing,
                  onTap: () => w.connectDevice(found),
                ),
          ],
        ),
      ),
    );
  }

  String _hex(int id) => id.toRadixString(16).toUpperCase().padLeft(4, '0');
}
