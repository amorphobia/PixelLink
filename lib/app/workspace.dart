import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../camera/camera.dart';
import 'import_store.dart';

class Workspace extends ChangeNotifier {
  Workspace(this.camera, {Future<Directory> Function()? documents})
    : store = ImportStore(documents ?? getApplicationDocumentsDirectory) {
    _events = camera.events.listen(
      _onEvent,
      onError: (Object e) {
        _report('相机事件错误 · $e');
      },
    );
    log('已启动模拟工作区');
  }

  final CameraBackend camera;
  final ImportStore store;
  late final StreamSubscription<CameraEvent> _events;
  List<CameraPhoto> photos = [];
  final selected = <String>{};
  final logs = <String>[];
  bool _closed = false;
  bool busy = false;
  bool _liveAllowed = true;
  bool _startingLive = false;
  int _liveRequest = 0;
  bool importing = false;
  bool cancelling = false;
  String? error;
  String transferStatus = '';
  double transferFraction = 0;

  CameraPhoto? get latest => photos.firstOrNull;
  bool get canDownload =>
      camera.device?.capabilities.contains(CameraCapability.download) ?? false;
  MockCameraBackend? get simulator =>
      camera is MockCameraBackend ? camera as MockCameraBackend : null;

  void _refresh() {
    if (!_closed) notifyListeners();
  }

  void log(String message) {
    logs.add('${DateTime.now().toUtc().toIso8601String()}  $message');
    if (logs.length > 300) logs.removeAt(0);
  }

  String get logText => [
    'PixelLink • 模拟相机诊断',
    '平台 ${Platform.operatingSystem}',
    '设备 ${camera.device?.model ?? "未连接"}',
    ...logs,
  ].join('\n');

  void _report(String message) {
    error = message;
    log(message);
    _refresh();
  }

  void _onEvent(CameraEvent event) {
    if (_closed) return;
    log('${event.kind.name} · ${event.message}');
    switch (event.kind) {
      case CameraEventKind.photoAdded:
        final photo = event.photo;
        if (photo != null) {
          photos = [photo, ...photos.where((p) => p.id != photo.id)];
        }
      case CameraEventKind.disconnected:
        cancelImport();
        photos = [];
        selected.clear();
      case CameraEventKind.error:
        error = event.message;
      default:
        break;
    }
    _refresh();
  }

  Future<void> _command(Future<void> Function() action) async {
    if (busy || _closed) return;
    busy = true;
    error = null;
    _refresh();
    try {
      await action();
    } catch (e) {
      _report(e.toString());
    } finally {
      busy = false;
      _refresh();
    }
  }

  Future<void> connect() => _command(() async {
    final devices = await camera.discover();
    if (devices.isEmpty) throw StateError('未发现可用设备');
    await camera.connect(devices.first);
    if (!(camera.device?.capabilities.contains(CameraCapability.browse) ??
        false)) {
      return;
    }
    final catalog = await camera.listPhotos();
    if (!camera.connected || _closed) return;
    final ids = catalog.map((p) => p.id).toSet();
    photos = [...photos.where((p) => !ids.contains(p.id)), ...catalog];
    log('读取存储卡 · ${photos.length} 张');
  });

  Future<void> disconnect() => _command(() async {
    cancelImport();
    await camera.disconnect();
  });

  Future<void> capture() => _command(camera.capture);

  Future<void> bodyCapture() =>
      _command(() => simulator!.simulateBodyCapture());

  Future<void> toggleLive() => _command(() async {
    if (camera.liveViewActive) {
      await camera.stopLiveView();
    } else if (_liveAllowed) {
      final request = ++_liveRequest;
      _startingLive = true;
      try {
        await camera.startLiveView();
        if (request != _liveRequest && camera.liveViewActive) {
          await camera.stopLiveView();
        }
      } finally {
        _startingLive = false;
      }
    }
  });

  Future<void> allowLiveView(bool allowed) async {
    if (allowed == _liveAllowed) return;
    _liveAllowed = allowed;
    if (!allowed && (camera.liveViewActive || _startingLive)) {
      _liveRequest++;
      try {
        await camera.stopLiveView();
      } catch (e) {
        _report('停止实时取景失败 · $e');
      }
    }
  }

  void toggleSelection(CameraPhoto p) {
    if (importing) return;
    if (!selected.remove(p.id)) selected.add(p.id);
    _refresh();
  }

  void selectAll() {
    if (importing) return;
    if (selected.length == photos.length) {
      selected.clear();
    } else {
      selected.addAll(photos.map((photo) => photo.id));
    }
    _refresh();
  }

  Future<void> importSelected() async {
    final device = camera.device;
    if (device == null ||
        !canDownload ||
        importing ||
        selected.isEmpty ||
        busy) {
      return;
    }
    final batch = photos.where((p) => selected.contains(p.id)).toList();
    if (batch.isEmpty) return;
    importing = true;
    cancelling = false;
    error = null;
    store.startBatch();
    final total = batch.fold(0, (bytes, photo) => bytes + photo.byteLength);
    var completed = 0;
    var saved = 0;
    var skipped = 0;
    var failed = 0;
    transferFraction = 0;
    transferStatus = '准备导入 ${batch.length} 张照片';
    log(transferStatus);
    _refresh();
    try {
      for (final photo in batch) {
        if (cancelling || _closed) break;
        transferStatus = '导入 ${photo.name}';
        _refresh();
        try {
          final written = await store.save(
            camera: camera,
            device: device,
            photo: photo,
            progress: (bytes) {
              transferFraction = (completed + bytes) / total;
              _refresh();
            },
          );
          if (written) {
            saved++;
          } else {
            skipped++;
          }
          selected.remove(photo.id);
          log('${written ? "已保存" : "跳过重复"} · ${photo.name}');
        } on ImportCancelled {
          break;
        } catch (e) {
          failed++;
          _report('${photo.name} · $e');
        }
        completed += photo.byteLength;
        transferFraction = total > 0 ? completed / total : 0;
      }
    } finally {
      final status = cancelling ? '已取消' : '导入结束';
      transferStatus = '$status · 已保存 $saved · 重复 $skipped · 失败 $failed';
      log(transferStatus);
      importing = false;
      cancelling = false;
      _refresh();
    }
  }

  void cancelImport() {
    if (!importing || cancelling) return;
    cancelling = true;
    store.cancel();
    _refresh();
  }

  void simulateFailure() {
    simulator?.failNextDownload();
    log('已设置下一次下载中断');
    _refresh();
  }

  @override
  void dispose() {
    _closed = true;
    cancelImport();
    unawaited(_events.cancel());
    unawaited(camera.dispose());
    super.dispose();
  }
}
