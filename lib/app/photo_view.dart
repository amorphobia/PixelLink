import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../camera/camera.dart';

String cameraTime(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)}  ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

class PhotoImage extends StatefulWidget {
  const PhotoImage({
    super.key,
    required this.camera,
    required this.photo,
    this.thumbnail = false,
    this.fit = BoxFit.contain,
  });

  final CameraBackend camera;
  final CameraPhoto photo;
  final bool thumbnail;
  final BoxFit fit;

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
    _bytes = widget.camera.preview(widget.photo, thumbnail: widget.thumbnail);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List>(
      future: _bytes,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: IconButton.filledTonal(
              tooltip: '重试读取预览',
              onPressed: () => setState(_load),
              icon: const Icon(Icons.refresh),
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

void openPhoto(BuildContext context, CameraBackend camera, CameraPhoto photo) {
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (context) => Scaffold(
        backgroundColor: const Color(0xff111715),
        appBar: AppBar(
          backgroundColor: const Color(0xff17201d),
          foregroundColor: Colors.white,
          title: Text(photo.name),
        ),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: InteractiveViewer(
                  maxScale: 8,
                  child: PhotoImage(camera: camera, photo: photo),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  '${photo.format.name.toUpperCase()}  ·  ${cameraTime(photo.capturedAt)}',
                  style: const TextStyle(color: Colors.white70),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
