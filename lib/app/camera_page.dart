import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../camera/camera.dart';
import 'body_shutter_panel.dart';
import 'photo_view.dart';
import 'usb_session_panel.dart';
import 'workspace.dart';

class CameraPage extends StatelessWidget {
  const CameraPage({
    super.key,
    required this.workspace,
    this.showSourcePicker = false,
    this.onSwitchSource,
  });

  final Workspace workspace;
  final bool showSourcePicker;
  final ValueChanged<bool>? onSwitchSource;

  @override
  Widget build(BuildContext context) {
    final camera = workspace.camera;
    final connected = camera.connected;
    final device = camera.device;
    final controls = _CameraControls(workspace: workspace);
    final preview = workspace.isUsb
        ? _UsbRecentFile(workspace: workspace)
        : _Review(workspace: workspace);
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        if (showSourcePicker) ...[
          Wrap(
            spacing: 8,
            children: [
              for (final usb in [true, false])
                ChoiceChip(
                  label: Text(usb ? 'USB 相机' : '模拟相机'),
                  selected: workspace.isUsb == usb,
                  onSelected: onSwitchSource == null
                      ? null
                      : (_) => onSwitchSource!(usb),
                ),
            ],
          ),
          const SizedBox(height: 12),
        ],
        if (workspace.isUsb)
          UsbSessionPanel(workspace: workspace)
        else
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: 8,
            spacing: 16,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.circle,
                    size: 9,
                    color: connected ? const Color(0xff327253) : Colors.grey,
                  ),
                  const SizedBox(width: 9),
                  Flexible(
                    child: Text(
                      connected ? '${device?.model} · 已连接' : '模拟相机未连接',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                ],
              ),
              OutlinedButton.icon(
                onPressed: workspace.busy || (workspace.importing && !connected)
                    ? null
                    : connected
                    ? workspace.disconnect
                    : workspace.connect,
                icon: Icon(
                  connected ? Icons.link_off : Icons.add_link,
                  size: 18,
                ),
                label: Text(connected ? '断开连接' : '连接模拟相机'),
              ),
            ],
          ),
        const SizedBox(height: 18),
        if (workspace.usb?.canStartCanonTether == true ||
            workspace.hasTetherOperation) ...[
          BodyShutterPanel(workspace: workspace),
          const SizedBox(height: 16),
        ],
        if (workspace.usb?.canStartCanonTether == true)
          preview
        else if (workspace.isUsb && workspace.latest == null)
          controls
        else
          LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth >= 900) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 2, child: preview),
                    const SizedBox(width: 20),
                    Expanded(child: controls),
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [preview, const SizedBox(height: 16), controls],
              );
            },
          ),
        if (workspace.error != null)
          Padding(
            padding: const EdgeInsets.only(top: 14),
            child: Text(
              workspace.error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
      ],
    );
  }
}

class _UsbRecentFile extends StatelessWidget {
  const _UsbRecentFile({required this.workspace});
  final Workspace workspace;

  @override
  Widget build(BuildContext context) {
    final file = workspace.latest;
    if (file == null) return const SizedBox.shrink();
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('最近的相机文件', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(file.name),
            Text(usbPhotoSource(file)),
            Text(
              '${file.format.name.toUpperCase()} · ${photoSize(file)} · ${photoDate(file)}',
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: workspace.canPreview
                  ? () => openPhoto(context, workspace, file)
                  : null,
              icon: const Icon(Icons.image_outlined),
              label: const Text('查看这张照片的预览'),
            ),
          ],
        ),
      ),
    );
  }
}

class _CameraControls extends StatelessWidget {
  const _CameraControls({required this.workspace});
  final Workspace workspace;

  @override
  Widget build(BuildContext context) {
    final camera = workspace.camera;
    final caps = camera.device?.capabilities ?? <CameraCapability>{};
    final ready = camera.connected && !workspace.busy && !workspace.importing;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('拍摄控制', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: ready && caps.contains(CameraCapability.capture)
                  ? workspace.capture
                  : null,
              icon: const Icon(Icons.camera),
              label: const Text('遥控快门'),
            ),
            if (workspace.simulator != null) ...[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: ready ? workspace.bodyCapture : null,
                icon: const Icon(Icons.photo_camera_outlined),
                label: const Text('模拟机身快门'),
              ),
            ],
            const Divider(height: 32),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('实时取景'),
              subtitle: Text(
                workspace.isUsb && !caps.contains(CameraCapability.liveView)
                    ? 'USB 后端暂未提供实时取景'
                    : camera.liveViewActive
                    ? 'Live View 已开启'
                    : '光学取景器模式',
              ),
              value: camera.liveViewActive,
              onChanged: ready && caps.contains(CameraCapability.liveView)
                  ? (_) => workspace.toggleLive()
                  : null,
            ),
          ],
        ),
      ),
    );
  }
}

class _Review extends StatelessWidget {
  const _Review({required this.workspace});
  final Workspace workspace;

  @override
  Widget build(BuildContext context) {
    final camera = workspace.camera;
    final latest = workspace.latest;
    final live = camera.liveViewActive;
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: ColoredBox(
        color: const Color(0xff1e2723),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Icon(
                    live ? Icons.sensors : Icons.filter_frames_outlined,
                    size: 18,
                    color: const Color(0xffbfd6a8),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    live ? '实时取景' : '拍后回看',
                    style: const TextStyle(color: Colors.white),
                  ),
                  const Spacer(),
                  if (!live && latest != null && camera.connected)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '放大检查',
                      color: Colors.white,
                      icon: const Icon(Icons.fullscreen),
                      onPressed: () => openPhoto(context, workspace, latest),
                    ),
                ],
              ),
            ),
            AspectRatio(
              aspectRatio: 1.65,
              child: ColoredBox(
                color: const Color(0xff101613),
                child: live
                    ? StreamBuilder<Uint8List>(
                        stream: camera.frames,
                        builder: (context, snapshot) {
                          if (snapshot.hasError) {
                            return const Center(
                              child: Text(
                                '帧传输失败',
                                style: TextStyle(color: Colors.white),
                              ),
                            );
                          }
                          final frame = snapshot.data;
                          if (frame == null) {
                            return const Center(
                              child: CircularProgressIndicator(),
                            );
                          }
                          return Image.memory(
                            frame,
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                          );
                        },
                      )
                    : latest != null && camera.connected
                    ? InkWell(
                        onTap: () => openPhoto(context, workspace, latest),
                        child: PhotoImage(camera: camera, photo: latest),
                      )
                    : const Center(
                        child: Icon(
                          Icons.filter_center_focus,
                          size: 64,
                          color: Color(0xff64776b),
                        ),
                      ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(14),
              child: Text(
                live
                    ? '模拟实时帧'
                    : latest == null
                    ? '拍摄后自动显示最新照片'
                    : '${latest.name}  ·  ${photoDate(latest)}',
                style: const TextStyle(color: Color(0xffd7dfd9), fontSize: 13),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
