import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'workspace.dart';
import 'usb_session_panel.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.workspace});
  final Workspace workspace;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _exporting = false;
  String? _result;

  Future<void> _export() async {
    setState(() {
      _exporting = true;
      _result = null;
    });
    final workspace = widget.workspace;
    final content = workspace.logText;
    final name =
        'PixelLink-${DateTime.now().toUtc().millisecondsSinceEpoch}.txt';
    String? message;
    try {
      if (Platform.isAndroid) {
        final saved = await const MethodChannel('org.pixellink/files')
            .invokeMethod<bool>('exportLog', {'name': name, 'text': content});
        if (saved == true) message = '日志已保存到所选位置';
      } else if (Platform.isIOS) {
        final docs = await workspace.store.documents();
        final logs = await Directory('${docs.path}/PixelLink/Logs')
            .create(recursive: true);
        await File('${logs.path}/$name').writeAsString(content, flush: true);
        message =
            '已保存到「文件」→ 我的 iPhone/iPad → PixelLink → PixelLink → Logs → $name';
      } else {
        final target = await getSaveLocation(
          suggestedName: name,
          acceptedTypeGroups: const [
            XTypeGroup(label: '文本日志', extensions: ['txt']),
          ],
        );
        if (target != null) {
          await XFile.fromData(
            utf8.encode(content),
            mimeType: 'text/plain',
          ).saveTo(target.path);
          message = '已导出到 ${target.path}';
        }
      }
    } catch (e) {
      message = '日志导出失败 · $e';
    } finally {
      if (message != null) workspace.log(message);
      if (mounted) {
        setState(() {
          _exporting = false;
          _result = message;
        });
      }
    }
  }

  Future<void> _copy() async {
    try {
      await Clipboard.setData(ClipboardData(text: widget.workspace.logText));
      if (mounted) setState(() => _result = '完整日志已复制');
    } catch (e) {
      if (mounted) setState(() => _result = '复制失败 · $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.workspace;
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        Text('设备与存储', style: Theme.of(context).textTheme.titleMedium),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.usb),
          title: const Text('USB 相机接入'),
          subtitle: Text(
            w.isUsb
                ? 'iOS ImageCaptureCore · ${usbStatus(w)}'
                : '当前使用模拟设备和测试照片。iOS 可在拍摄工作台选择 USB 相机；Android 的 USB 接入尚未实现。',
          ),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.folder_outlined),
          title: const Text('照片导入目录'),
          subtitle: SelectableText(
            w.store.location ?? '应用文档目录 / PixelLink / Imports',
          ),
        ),
        if (!w.isUsb) ...[
          const Divider(height: 28),
          Text('传输诊断', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          const Text('让下一次实际下载中断一次，再到照片页重试所选项目。'),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed:
                  w.simulator != null &&
                      w.camera.connected &&
                      !w.importing &&
                      !w.busy
                  ? w.simulateFailure
                  : null,
              icon: const Icon(Icons.sync_problem_outlined),
              label: const Text('模拟一次传输失败'),
            ),
          ),
        ],
        const Divider(height: 28),
        Text('诊断日志', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: _exporting ? null : _export,
              icon: const Icon(Icons.file_upload_outlined),
              label: const Text('导出日志'),
            ),
            TextButton(onPressed: _copy, child: const Text('复制全文')),
          ],
        ),
        if (_result != null) SelectableText(_result!),
        const SizedBox(height: 10),
        DecoratedBox(
          decoration: BoxDecoration(
            color: const Color(0xffe9ede6),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: SelectableText(
              w.logs.reversed.join('\n'),
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(height: 1.65),
            ),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: () => showLicensePage(
              context: context,
              applicationName: 'PixelLink',
              applicationLegalese:
                  'Copyright © 2026 PixelLink contributors.\nGPL-3.0-only',
            ),
            child: const Text('开源许可'),
          ),
        ),
      ],
    );
  }
}
