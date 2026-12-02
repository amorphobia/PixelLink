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
    log('已启动 $sourceLabel 工作区');
  }

  final CameraBackend camera;
  final ImportStore store;
  late final StreamSubscription<CameraEvent> _events;
  List<CameraPhoto> photos = [];
  final selected = <String>{};
  final logs = <String>[];
  bool _closed = false;
  Future<void>? _closing;
  int _commandId = 0;
  int _catalogEpoch = 0;
  bool catalogLoading = false;
  bool _catalogChangedDuringRead = false;
  bool catalogLoaded = false;
  bool disconnecting = false;
  String? usbStopNotice;
  String? tetherNotice;
  String? _selectedBodyId;
  bool _setupPending = false;
  bool _readOnlyAfterError = false;
  int _tetherAction = 0;
  Object? _usbPreviewOwner;
  bool _foreground = true;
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
  int get sessionGeneration => _catalogEpoch;
  IosCameraBackend? get usb =>
      camera is IosCameraBackend ? camera as IosCameraBackend : null;
  bool get isUsb => usb != null;
  CanonTetherPhase get _tetherPhase =>
      usb?.canonTetherPhase ?? CanonTetherPhase.idle;
  bool get hasTetherOperation => _tetherPhase != CanonTetherPhase.idle;
  bool get _readyForSetup =>
      usb?.canStartCanonTether == true &&
      camera.device?.id == _selectedBodyId &&
      _foreground &&
      catalogLoaded &&
      !catalogLoading &&
      !busy &&
      !disconnecting &&
      !_closed;
  bool get bodyShutterNeedsRetry =>
      _readOnlyAfterError || usb?.canonTetherError != null;
  bool get canRetryBodyShutter =>
      _readyForSetup &&
      bodyShutterNeedsRetry &&
      (_tetherPhase == CanonTetherPhase.idle ||
          _tetherPhase == CanonTetherPhase.cleanupFailed);
  String get sourceLabel => isUsb ? 'iOS USB' : '模拟相机';
  bool get canDownload =>
      camera.device?.capabilities.contains(CameraCapability.download) ?? false;
  bool get canPreview =>
      !disconnecting &&
      (_tetherPhase == CanonTetherPhase.idle ||
          _tetherPhase == CanonTetherPhase.active) &&
      camera.device?.capabilities.contains(CameraCapability.preview) == true;
  MockCameraBackend? get simulator =>
      camera is MockCameraBackend ? camera as MockCameraBackend : null;

  void _refresh() {
    if (!_closed) notifyListeners();
  }

  void log(String message) {
    logs.add(
      '${DateTime.now().toUtc().toIso8601String()}  [$sourceLabel] $message',
    );
    if (logs.length > 300) logs.removeAt(0);
  }

  String get logText => [
    'PixelLink • $sourceLabel 诊断',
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
      case CameraEventKind.connected:
        if (isUsb) {
          tetherNotice = null;
          _setupPending =
              _selectedBodyId != null &&
              camera.device?.id == _selectedBodyId &&
              !_readOnlyAfterError;
          _clearCatalog();
          error = null;
        }
      case CameraEventKind.catalogChanged:
        if (isUsb && camera.connected) unawaited(_readUsbCatalog());
      case CameraEventKind.photoAdded:
        final photo = event.photo;
        if (isUsb) {
          if (camera.connected) unawaited(_readUsbCatalog());
        } else if (photo != null) {
          photos = [photo, ...photos.where((p) => p.id != photo.id)];
        }
      case CameraEventKind.disconnected:
        if (_selectedBodyId != null && !disconnecting) {
          tetherNotice = '相机已离线，等待系统重新识别设备。';
          log(tetherNotice!);
        }
        _setupPending = false;
        ++_tetherAction;
        if (!disconnecting) {
          _commandId++;
          busy = false;
        }
        cancelImport();
        _clearCatalog();
      case CameraEventKind.error:
        error = event.message;
        if (usb?.canonTetherError != null) _readOnlyAfterError = true;
      default:
        break;
    }
    _refresh();
  }

  void _clearCatalog() {
    ++_catalogEpoch;
    _usbPreviewOwner = null;
    catalogLoading = false;
    catalogLoaded = false;
    _catalogChangedDuringRead = false;
    photos = [];
    selected.clear();
  }

  Future<void> _readUsbCatalog() async {
    if (catalogLoading) {
      _catalogChangedDuringRead = true;
      return;
    }
    final epoch = _catalogEpoch;
    catalogLoading = true;
    _refresh();
    try {
      do {
        _catalogChangedDuringRead = false;
        final next = await camera.listPhotos();
        if (_closed || epoch != _catalogEpoch || !camera.connected) return;
        photos = next;
        catalogLoaded = true;
        error = null;
        final objects = next.where((photo) => photo.fromCanonObject).length;
        log('相机文件 · 存储卡目录 ${next.length - objects} 个，EOS/PTP 对象信息 $objects 个');
      } while (_catalogChangedDuringRead);
    } catch (e) {
      if (!_closed && epoch == _catalogEpoch) _report('读取相机目录失败 · $e');
    } finally {
      if (epoch == _catalogEpoch) {
        catalogLoading = false;
        unawaited(_enableBodyShutterIfPending());
        _refresh();
      }
    }
  }

  Future<void> reloadCatalog() async {
    if (isUsb && camera.connected && !_closed) await _readUsbCatalog();
  }

  Future<Uint8List> readUsbPreview(CameraPhoto photo, Object owner) async {
    if (!_foreground || !canPreview || _closed) {
      throw const CameraException('unavailable', '当前无法读取相机预览');
    }
    _usbPreviewOwner = owner;
    try {
      final bytes = await camera.preview(photo);
      if (!identical(owner, _usbPreviewOwner) || !_foreground) {
        throw const CameraException('cancelled', '已取消预览');
      }
      return bytes;
    } finally {
      if (identical(owner, _usbPreviewOwner)) _usbPreviewOwner = null;
    }
  }

  Future<void> cancelUsbPreview([Object? owner]) async {
    if (_usbPreviewOwner == null ||
        (owner != null && !identical(owner, _usbPreviewOwner))) {
      return;
    }
    _usbPreviewOwner = null;
    try {
      await usb?.cancelPreviews();
    } catch (e) {
      if (!_closed) _report('取消相机预览失败 · $e');
    }
  }

  void setForeground(bool value) {
    if (_foreground == value) return;
    _foreground = value;
    if (value) {
      unawaited(_enableBodyShutterIfPending());
    } else {
      unawaited(cancelUsbPreview());
    }
    _refresh();
  }

  Future<void> _enableBodyShutterIfPending() async {
    final backend = usb;
    if (!_setupPending ||
        !_readyForSetup ||
        hasTetherOperation ||
        backend == null) {
      return;
    }
    final action = ++_tetherAction;
    _setupPending = false;
    error = null;
    try {
      await backend.startCanonTether();
      if (action == _tetherAction) _readOnlyAfterError = false;
    } catch (e) {
      if (!_closed && action == _tetherAction) {
        _readOnlyAfterError = true;
        log('启用机身快门失败 · $e');
      }
    } finally {
      _refresh();
    }
  }

  Future<void> retryBodyShutter() async {
    if (!canRetryBodyShutter) return;
    _readOnlyAfterError = false;
    _setupPending = true;
    if (_tetherPhase == CanonTetherPhase.cleanupFailed) {
      await _stopBeforeRestart();
    } else {
      await _enableBodyShutterIfPending();
    }
  }

  Future<void> suspendBodyShutter() async {
    if (_tetherPhase == CanonTetherPhase.active ||
        _tetherPhase == CanonTetherPhase.starting) {
      _setupPending = true;
      await _stopBeforeRestart();
    }
  }

  Future<void> _stopBeforeRestart() async {
    final backend = usb;
    if (backend == null || _closed || disconnecting) return;
    final action = ++_tetherAction;
    error = null;
    try {
      await backend.stopCanonTether();
      if (action == _tetherAction) await _enableBodyShutterIfPending();
    } catch (e) {
      if (!_closed && action == _tetherAction) {
        _setupPending = false;
        _readOnlyAfterError = true;
        log('退出联机拍摄失败 · $e');
      }
    } finally {
      _refresh();
    }
  }

  Future<void> _command(Future<void> Function() action) async {
    if (busy || _closed) return;
    final command = ++_commandId;
    busy = true;
    error = null;
    _refresh();
    try {
      await action();
    } catch (e) {
      if (command == _commandId && !_closed) _report(e.toString());
    } finally {
      if (command == _commandId) {
        busy = false;
        unawaited(_enableBodyShutterIfPending());
        _refresh();
      }
    }
  }

  Future<void> connect() => _command(() async {
    if (usb case final backend?) {
      usbStopNotice = null;
      tetherNotice = null;
      await backend.startMonitoring();
      return;
    }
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

  Future<void> connectDevice(CameraDevice device) => _command(() async {
    if (!isUsb || device.isMock) return;
    _selectedBodyId = device.supportsCanonBodyShutter ? device.id : null;
    _readOnlyAfterError = false;
    await camera.connect(device);
  });

  Future<void> disconnect() => _endSession(stopDetectionOnly: false);

  Future<void> stopUsbDetection() => _endSession(stopDetectionOnly: true);

  Future<void> redetectAfterReplug() => _command(() async {
    final backend = usb;
    if (backend == null || backend.phase != IosCameraPhase.releaseFailed) {
      return;
    }
    usbStopNotice = null;
    _clearCatalog();
    await backend.restartMonitoringAfterReplug();
  });

  Future<void> _endSession({required bool stopDetectionOnly}) async {
    if (_closed || disconnecting) return;
    final backend = usb;
    if (stopDetectionOnly && backend == null) return;
    disconnecting = true;
    _selectedBodyId = null;
    _readOnlyAfterError = false;
    _setupPending = false;
    ++_tetherAction;
    tetherNotice = null;
    usbStopNotice = null;
    if (backend != null) _clearCatalog();
    _commandId++;
    busy = false;
    try {
      await _command(() async {
        cancelImport();
        if (stopDetectionOnly) {
          await backend!.stopMonitoring();
          usbStopNotice = 'USB 设备检测已停止。';
        } else {
          try {
            await camera.disconnect();
            if (backend != null) {
              usbStopNotice = '系统已确认关闭相机会话，USB 设备检测已停止。';
            }
          } on CameraException catch (e) {
            if (backend == null || e.code != 'notOpen') rethrow;
            log(e.message);
          }
        }
        _clearCatalog();
      });
    } finally {
      disconnecting = false;
      _refresh();
    }
  }

  Future<void> capture() => _command(() async {
    if (camera.device?.capabilities.contains(CameraCapability.capture) ==
        true) {
      await camera.capture();
    }
  });

  Future<void> bodyCapture() => _command(() async {
    await simulator?.simulateBodyCapture();
  });

  Future<void> toggleLive() => _command(() async {
    if (camera.device?.capabilities.contains(CameraCapability.liveView) !=
        true) {
      return;
    }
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
    if (importing || !canDownload) return;
    if (!selected.remove(p.id)) selected.add(p.id);
    _refresh();
  }

  void selectAll() {
    if (importing || !canDownload) return;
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
    final mock = simulator;
    if (mock == null || !mock.connected) return;
    mock.failNextDownload();
    log('已设置下一次下载中断');
    _refresh();
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _commandId++;
    _clearCatalog();
    cancelImport();
    await Future.wait([_events.cancel(), camera.dispose()]);
  }

  @override
  void dispose() {
    unawaited(close());
    super.dispose();
  }
}
