import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../camera/camera.dart';
import 'workspace.dart';

String cameraTime(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)}  ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

String photoDate(CameraPhoto photo) {
  final shot = photo.capturedAt;
  if (shot != null) return '拍摄 ${cameraTime(shot)}';
  final fileDate = photo.cameraFileDate;
  return fileDate == null ? '时间未知' : '文件 ${cameraTime(fileDate.toUtc())} UTC';
}

String photoSize(CameraPhoto photo) =>
    photo.byteLengthKnown && photo.byteLength > 0
    ? '${photo.byteLength} B'
    : '大小未知';

String usbPhotoSource(CameraPhoto photo) =>
    photo.fromCanonObject ? '相机对象信息（EOS/PTP）' : '相机存储卡目录';

class PhotoImage extends StatefulWidget {
  const PhotoImage({
    super.key,
    required this.camera,
    required this.photo,
    this.thumbnail = false,
    this.fit = BoxFit.contain,
    this.loadPreview,
  });

  final CameraBackend camera;
  final CameraPhoto photo;
  final bool thumbnail;
  final BoxFit fit;
  final Future<Uint8List> Function()? loadPreview;

  @override
  State<PhotoImage> createState() => _PhotoImageState();
}

class _PhotoImageState extends State<PhotoImage> {
  late Future<Uint8List> _bytes;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(PhotoImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.photo.id != oldWidget.photo.id ||
        widget.camera != oldWidget.camera ||
        widget.thumbnail != oldWidget.thumbnail) {
      _load();
    }
  }

  void _load() {
    _bytes =
        widget.loadPreview?.call() ??
        widget.camera.preview(widget.photo, thumbnail: widget.thumbnail);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List>(
      future: _bytes,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          final error = snapshot.error;
          final cancelled =
              error is CameraException && error.code == 'cancelled';
          return Center(
            child: widget.thumbnail
                ? IconButton.filledTonal(
                    tooltip: '暂时无法读取预览，点按重试 · ${snapshot.error}',
                    onPressed: () => setState(_load),
                    icon: const Icon(Icons.refresh),
                  )
                : FilledButton.tonalIcon(
                    icon: const Icon(Icons.refresh),
                    onPressed: () => setState(_load),
                    label: Text(cancelled ? '查看相机预览' : '预览不可用，重试'),
                  ),
          );
        }
        final bytes = snapshot.data;
        if (bytes == null) {
          return const Center(child: CircularProgressIndicator.adaptive());
        }
        return Image.memory(
          bytes,
          fit: widget.fit,
          width: double.infinity,
          height: double.infinity,
          gaplessPlayback: true,
          semanticLabel: widget.photo.name,
          errorBuilder: (context, error, stack) =>
              const Center(child: Icon(Icons.broken_image_outlined)),
        );
      },
    );
  }
}

void openPhoto(BuildContext context, Workspace workspace, CameraPhoto photo) {
  final camera = workspace.camera;
  final generation = workspace.sessionGeneration;
  final owner = Object();
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (context) => PopScope<void>(
        onPopInvokedWithResult: (popped, _) {
          if (popped && workspace.isUsb) {
            unawaited(workspace.cancelUsbPreview(owner));
          }
        },
        child: Scaffold(
          backgroundColor: const Color(0xff111715),
          appBar: AppBar(
            backgroundColor: const Color(0xff17201d),
            foregroundColor: Colors.white,
            title: Text(photo.name),
          ),
          body: SafeArea(
            child: ListenableBuilder(
              listenable: workspace,
              builder: (context, _) {
                final current = workspace.photos
                    .where((p) => p.id == photo.id)
                    .firstOrNull;
                if (!camera.connected ||
                    generation != workspace.sessionGeneration ||
                    current == null) {
                  return const Center(
                    child: Text(
                      '此照片已离开当前相机会话。',
                      style: TextStyle(color: Colors.white),
                    ),
                  );
                }
                return Column(
                  children: [
                    Expanded(
                      child: InteractiveViewer(
                        maxScale: 8,
                        child: PhotoImage(
                          camera: camera,
                          photo: current,
                          loadPreview: workspace.isUsb
                              ? () => workspace.readUsbPreview(current, owner)
                              : null,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        '${workspace.isUsb ? "${usbPhotoSource(current)}  ·  " : ""}${current.format.name.toUpperCase()}  ·  ${photoSize(current)}  ·  ${photoDate(current)}',
                        style: const TextStyle(color: Colors.white70),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    ),
  );
}
