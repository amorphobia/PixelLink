import 'package:material_ui/material_ui.dart';

import '../camera/ios_camera.dart';
import 'workspace.dart';

String usbStatus(Workspace w) {
  final usb = w.usb!;
  return switch (usb.phase) {
    IosCameraPhase.idle => 'USB 检测尚未启动',
    IosCameraPhase.authorizing => '正在请求相机访问权限',
    IosCameraPhase.waiting => usb.devices.isEmpty ? '等待插入 USB 相机' : '请选择要连接的相机',
    IosCameraPhase.connecting => '正在打开相机会话',
    IosCameraPhase.reading => '正在读取相机存储卡',
    IosCameraPhase.ready => w.catalogLoading ? '正在读取相机目录' : 'USB 相机已连接',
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
    final inSession =
        usb.connected ||
        usb.phase == IosCameraPhase.connecting ||
        usb.phase == IosCameraPhase.reading;
    final waiting =
        usb.phase == IosCameraPhase.authorizing ||
        usb.phase == IosCameraPhase.connecting ||
        usb.phase == IosCameraPhase.reading ||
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
                onPressed: w.disconnecting ? null : w.disconnect,
                icon: const Icon(Icons.link_off),
                label: const Text('断开 USB 相机'),
              )
            else
              OutlinedButton.icon(
                onPressed: w.busy || waiting ? null : w.connect,
                icon: const Icon(Icons.usb),
                label: Text(
                  usb.phase == IosCameraPhase.idle ? '检测 USB 相机' : '重新检测',
                ),
              ),
            if (!inSession)
              for (final (index, found) in usb.devices.indexed)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.camera_alt_outlined),
                  title: Text(found.model),
                  subtitle: Text(
                    [
                      'USB 设备 ${index + 1}',
                      if (found.vendorId != null && found.productId != null)
                        '${_hex(found.vendorId!)}:${_hex(found.productId!)}',
                    ].join(' · '),
                  ),
                  trailing: const Icon(Icons.link),
                  enabled: !w.busy && !waiting,
                  onTap: () => w.connectDevice(found),
                ),
          ],
        ),
      ),
    );
  }

  String _hex(int id) => id.toRadixString(16).toUpperCase().padLeft(4, '0');
}
