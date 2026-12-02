import 'package:material_ui/material_ui.dart';

import '../camera/ios_camera.dart';
import 'workspace.dart';

class BodyShutterPanel extends StatelessWidget {
  const BodyShutterPanel({super.key, required this.workspace});
  final Workspace workspace;

  @override
  Widget build(BuildContext context) {
    final usb = workspace.usb!;
    final phase = usb.canonTetherPhase;
    final detail = switch (phase) {
      CanonTetherPhase.idle
          when usb.canonTetherErrorCode == 'permissionDenied' =>
        'iOS 未允许控制相机。仍可浏览照片和查看预览。在 iOS 设置中允许控制相机后可重试。',
      CanonTetherPhase.idle when workspace.bodyShutterNeedsRetry =>
        '机身快门尚未就绪。仍可浏览照片和查看预览。',
      CanonTetherPhase.idle => '读完相机目录后将启用机身快门。',
      CanonTetherPhase.starting => '正在检查相机控制权限和存储目标，请稍候。',
      CanonTetherPhase.active => '保持 USB 连接，可用光学取景器连续按机身快门。照片保存在相机卡上，也可在照片页查看。',
      CanonTetherPhase.stopping => '正在等待相机退出联机拍摄模式。',
      CanonTetherPhase.cleanupFailed => '相机尚未确认退出联机拍摄模式。重试可恢复机身快门，也可断开相机。',
    };
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              phase == CanonTetherPhase.active ? '机身快门已就绪' : '机身快门',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(detail),
            if (phase == CanonTetherPhase.active) ...[
              const SizedBox(height: 12),
              Text('相机对象通知 · ${usb.canonObjectEvents}'),
              Text('本次联机新增 · ${usb.canonNewPhotos.length} 个文件'),
            ],
            if (workspace.bodyShutterNeedsRetry &&
                (phase == CanonTetherPhase.idle ||
                    phase == CanonTetherPhase.cleanupFailed)) ...[
              const SizedBox(height: 10),
              FilledButton.tonalIcon(
                onPressed: workspace.canRetryBodyShutter
                    ? workspace.retryBodyShutter
                    : null,
                icon: const Icon(Icons.refresh),
                label: const Text('重试启用机身快门'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
