import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../camera/camera.dart';

/// Each completed directory contains one original. A failed or cancelled
/// stream never publishes a file in the completed directory.
class ImportStore {
  ImportStore(this.documents);

  final Future<Directory> Function() documents;
  StreamIterator<Uint8List>? _active;
  bool _cancelled = false;
  String? location;

  Future<Directory> _root() async {
    final documentsDir = await documents();
    final root = Directory('${documentsDir.path}/PixelLink/Imports');
    location = root.path;
    return root;
  }

  Future<List<File>> listOriginals() async {
    final root = await _root();
    final files = <File>[];
    if (!await root.exists()) return files;
    await for (final device in root.list(followLinks: false)) {
      if (device is! Directory) continue;
      await for (final item in device.list(followLinks: false)) {
        if (item is! Directory ||
            item.uri.pathSegments
                .where((s) => s.isNotEmpty)
                .last
                .startsWith('.part-')) {
          continue;
        }
        await for (final original in item.list(followLinks: false)) {
          if (original is File) files.add(original);
        }
      }
    }
    files.sort(
      (a, b) => b.uri.pathSegments.last.compareTo(a.uri.pathSegments.last),
    );
    return files;
  }

  void startBatch() => _cancelled = false;

  void cancel() {
    _cancelled = true;
    unawaited(_active?.cancel());
  }

  Future<bool> save({
    required CameraBackend camera,
    required CameraDevice device,
    required CameraPhoto photo,
    required void Function(int bytes) progress,
  }) async {
    final root = await _root();
    final deviceDir = Directory('${root.path}/${_key(device.id)}');
    final photoKey =
        '${_key(photo.id)}-${photo.capturedAt?.millisecondsSinceEpoch ?? "undated"}';
    final finalDir = Directory('${deviceDir.path}/$photoKey');
    final name = photo.name;
    if (name.length > 180 ||
        !RegExp(r'^[^<>:"/\\|?*\x00-\x1f]+$').hasMatch(name) ||
        name.endsWith('.') ||
        name.endsWith(' ')) {
      throw const FormatException('相机返回的文件名无效');
    }
    if (photo.byteLength <= 0) {
      throw const FormatException('相机返回的文件大小无效');
    }
    final existing = File('${finalDir.path}/$name');
    if (await existing.exists()) {
      if (await existing.length() != photo.byteLength) {
        throw const FileSystemException('已有同名文件大小不同，请检查导入目录');
      }
      return false;
    }

    await deviceDir.create(recursive: true);
    final staging = await deviceDir.createTemp('.part-');
    try {
      _checkCancelled();
      final writer = await File('${staging.path}/$name')
          .open(mode: FileMode.write);
      try {
        final stream = StreamIterator(camera.download(photo));
        _active = stream;
        try {
          var received = 0;
          while (await stream.moveNext()) {
            _checkCancelled();
            final chunk = stream.current;
            received += chunk.length;
            if (received > photo.byteLength) {
              throw const FormatException('传输数据超过相机报告的文件大小');
            }
            await writer.writeFrom(chunk);
            progress(received);
          }
          _checkCancelled();
          if (received != photo.byteLength) {
            throw const FormatException('文件传输不完整');
          }
        } finally {
          _active = null;
          await stream.cancel();
        }
      } finally {
        await writer.close();
      }
      await _publish(staging, finalDir);
      return true;
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
    }
  }

  Future<void> _publish(Directory staging, Directory destination) async {
    for (var attempt = 0; ; attempt++) {
      _checkCancelled();
      try {
        await staging.rename(destination.path);
        return;
      } on FileSystemException catch (error) {
        // Windows can briefly deny a directory move after closing a JPEG.
        final code = error.osError?.errorCode;
        if (!Platform.isWindows ||
            (code != 5 && code != 32) ||
            attempt >= 4 ||
            await destination.exists()) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: 25 << attempt));
      }
    }
  }

  void _checkCancelled() {
    if (_cancelled) throw const ImportCancelled();
  }

  String _key(String value) {
    final bytes = utf8.encode(value);
    if (bytes.isEmpty || bytes.length > 100) {
      throw const FormatException('相机返回的标识符无效');
    }
    return base64Url.encode(bytes).replaceAll('=', '');
  }
}

class ImportCancelled implements Exception {
  const ImportCancelled();
}
