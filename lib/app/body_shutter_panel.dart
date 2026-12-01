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
    final files = usb.canonNewPhotos;
    final detail = switch (phase) {
      CanonTetherPhase.idle =>
        workspace.tetherNotice ?? '开始后将检查 iOS 相机控制权限，并向这台 Kiss X5 请求联机拍摄模式。',
      CanonTetherPhase.starting => '正在检查控制权限、申请联机模式并核对存储目标。准备期间请先不要按机身快门。',
      CanonTetherPhase.active =>
        '相机已接受联机模式，当前存储目标为相机卡。请保持 USB 连接，用光学取景器拍两张照片，再核对下方记录。',
      CanonTetherPhase.stopping => '正在结束实验，等待退出结果。请先不要按机身快门。',
      CanonTetherPhase.cleanupFailed =>
        '机身尚未确认完成退出。请重试结束实验；如 USB 会话无法恢复，可拔插后重新检测。',
    };
    final showResults =
        phase == CanonTetherPhase.active ||
        phase == CanonTetherPhase.stopping ||
        phase == CanonTetherPhase.cleanupFailed ||
        workspace.tetherNotice != null;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('机身快门实验', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(detail),
            if (usb.canonTetherError case final message?)
              Text(
                usb.canonTetherErrorCode == 'permissionDenied'
                    ? 'iOS 未允许控制相机。仍可使用存储卡浏览。\n$message'
                    : message,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (showResults) ...[
              const SizedBox(height: 12),
              Text('Canon 对象通知 · ${usb.canonObjectEvents}'),
              Text('存储卡目录新增 · ${files.length} 个文件'),
              for (final file in files.take(3)) Text(file.name),
              if (files.length > 3) const Text('完整文件列表见照片页。'),
            ],
            const SizedBox(height: 10),
            if (phase == CanonTetherPhase.idle)
              FilledButton.tonalIcon(
                onPressed: workspace.canBeginTether
                    ? workspace.startBodyShutterExperiment
                    : null,
                icon: const Icon(Icons.science_outlined),
                label: const Text('开始机身快门实验'),
              )
            else
              OutlinedButton.icon(
                onPressed:
                    phase == CanonTetherPhase.stopping ||
                        workspace.disconnecting
                    ? null
                    : workspace.stopBodyShutterExperiment,
                icon: const Icon(Icons.stop_circle_outlined),
                label: Text(switch (phase) {
                  CanonTetherPhase.starting => '取消实验准备',
                  CanonTetherPhase.cleanupFailed => '重试结束实验',
                  _ => '结束机身快门实验',
                }),
              ),
          ],
        ),
      ),
    );
  }
}
