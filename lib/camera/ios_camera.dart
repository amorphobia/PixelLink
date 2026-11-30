import 'dart:async';

import 'package:flutter/services.dart';

import 'camera_backend.dart';

enum IosCameraPhase {
  idle,
  authorizing,
  waiting,
  connecting,
  reading,
  ready,
  denied,
  error,
}

/// Read-only ImageCaptureCore client. Session numbers fence both asynchronous
/// replies and native notifications, including when the same body is replugged.
class IosCameraBackend implements CameraBackend {
  IosCameraBackend({
    this.timeout = const Duration(seconds: 30),
    this.connectTimeout = const Duration(seconds: 75),
    this.authorizationTimeout = const Duration(minutes: 2),
  });

  static const _methods = MethodChannel('pixellink/ios_camera');
  static const _changes = EventChannel('pixellink/ios_camera/events');
  static int _nextSession = 0;
  final Duration timeout;
  final Duration connectTimeout;
  final Duration authorizationTimeout;
  final _events = StreamController<CameraEvent>.broadcast();
  final _known = <String, CameraDevice>{};
  StreamSubscription<dynamic>? _listener;
  Future<List<CameraDevice>>? _discovering;
  Map<String, CameraDevice?>? _discoveryChanges;
  _CameraSession? _session;
  Future<void>? _opening;
  Future<List<CameraPhoto>>? _catalog;
  int _revision = 0;
  String? _lastSelection;
  String? _reconnectId;
  bool _disposed = false;
  IosCameraPhase _phase = IosCameraPhase.idle;

  IosCameraPhase get phase => _phase;
  List<CameraDevice> get devices => List.unmodifiable(_known.values);
  CameraDevice? get pendingDevice => connected ? null : _session?.device;
  @override
  CameraDevice? get device => connected ? _session?.device : null;
  @override
  bool get connected => _session != null && _phase == IosCameraPhase.ready;
  @override
  bool get liveViewActive => false;
  @override
  Stream<CameraEvent> get events => _events.stream;
  @override
  Stream<Uint8List> get frames => const Stream.empty();

  static const _gone = CameraException('disconnected', 'USB 相机连接已结束');
  static const _unavailable = CameraException(
    'unsupported',
    '当前 USB 会话仅支持读取目录及预览',
  );

  void _emit(CameraEventKind kind, String text, {CameraPhoto? photo}) {
    if (!_disposed) _events.add(CameraEvent(kind, text, photo: photo));
  }

  Future<Object?> _call(
    String method, [
    Map<String, Object?>? args,
    Duration? limit,
  ]) async {
    try {
      return await _methods
          .invokeMethod<Object?>(method, args)
          .timeout(limit ?? timeout);
    } on TimeoutException {
      throw CameraException('timeout', 'USB $method 超时，可重试');
    } on PlatformException catch (e) {
      throw CameraException(e.code, e.message ?? 'USB $method 失败（${e.code}）');
    } on MissingPluginException {
      throw const CameraException('unsupported', '此平台未注册 iOS USB 相机通道');
    }
  }

  Future<void> startMonitoring() async {
    await discover();
  }

  @override
  Future<List<CameraDevice>> discover() {
    if (_disposed) return Future.error(_gone);
    return _discovering ??= _discover().whenComplete(() => _discovering = null);
  }

  Future<List<CameraDevice>> _discover() async {
    _listener ??= _changes.receiveBroadcastStream().listen(
      _onNativeEvent,
      onError: (Object error) {
        _emit(CameraEventKind.error, 'USB 事件通道错误 · $error');
      },
    );
    final changes = _discoveryChanges = {};
    if (_session == null) _phase = IosCameraPhase.authorizing;
    _emit(CameraEventKind.diagnostic, '检查相机内容访问权限并搜索 USB 设备');
    try {
      final result = await _call('discover', null, authorizationTimeout);
      if (_disposed) throw _gone;
      if (result is! List) throw _invalid('设备列表');
      final snapshot = <String, CameraDevice>{};
      for (final raw in result) {
        final item = _parseDevice(raw);
        snapshot[item.id] = item;
      }
      // Native plug events can arrive while the initial snapshot is in flight.
      for (final change in changes.entries) {
        final item = change.value;
        if (item == null) {
          snapshot.remove(change.key);
        } else {
          snapshot[change.key] = item;
        }
      }
      _known
        ..clear()
        ..addAll(snapshot);
      if (_session == null) _phase = IosCameraPhase.waiting;
      _emit(CameraEventKind.diagnostic, '发现 ${_known.length} 台 USB 相机');
      _tryReconnect();
      return devices;
    } catch (error) {
      if (!_disposed && _session == null) {
        _phase = error is CameraException && error.code == 'permissionDenied'
            ? IosCameraPhase.denied
            : IosCameraPhase.error;
      }
      _emit(CameraEventKind.error, 'USB 发现失败 · $error');
      rethrow;
    } finally {
      _discoveryChanges = null;
    }
  }

  void _tryReconnect() {
    final candidate = _known[_reconnectId];
    if (_disposed ||
        _session != null ||
        candidate == null ||
        !candidate.reconnectable) {
      return;
    }
    // Consume the intent once. A failed open needs an explicit retry.
    _reconnectId = null;
    _emit(CameraEventKind.diagnostic, '重新发现 ${candidate.model}，正在恢复会话');
    unawaited(connect(candidate).catchError((Object _) {}));
  }

  @override
  Future<void> connect(CameraDevice device) {
    if (_disposed) return Future.error(_gone);
    final target = _known[device.id];
    if (target == null) {
      return Future.error(const CameraException('disconnected', '设备已移除，请重新发现'));
    }
    final current = _session;
    if (current != null) {
      if (current.device.id == target.id) return _opening ?? Future.value();
      return Future.error(const CameraException('busy', '请先断开当前 USB 相机'));
    }
    _reconnectId = null;
    _lastSelection = target.reconnectable ? target.id : null;
    final session = _session = _CameraSession(++_nextSession, target);
    _phase = IosCameraPhase.connecting;
    _emit(CameraEventKind.diagnostic, '正在打开 ${target.model} 的 USB 会话');
    return _opening = _open(session);
  }

  Future<void> _open(_CameraSession session) async {
    try {
      await session.guard(
        _call('connect', {
          'session': session.number,
          'deviceId': session.device.id,
        }, connectTimeout),
      );
      if (!identical(_session, session)) throw _gone;
      _phase = IosCameraPhase.ready;
      _emit(CameraEventKind.connected, '已连接 ${session.device.model}');
      _emit(CameraEventKind.catalogChanged, '存储卡目录已就绪');
    } catch (error) {
      if (identical(_session, session)) {
        _dropSession(IosCameraPhase.error, '相机会话打开失败');
        if (error is CameraException && error.code == 'permissionDenied') {
          _phase = IosCameraPhase.denied;
        }
        _emit(CameraEventKind.error, '打开 USB 会话失败 · $error');
        // The OS might complete an open after our timeout. Close that exact
        // generation without touching a newer session.
        unawaited(_closeNative(session.number));
      }
      rethrow;
    } finally {
      if (identical(_session, session)) _opening = null;
    }
  }

  void _dropSession(
    IosCameraPhase next,
    String reason, {
    CameraException error = _gone,
  }) {
    final old = _session;
    _session = null;
    _opening = null;
    _catalog = null;
    _phase = next;
    old?.invalidate(error);
    if (old != null) _emit(CameraEventKind.disconnected, reason);
  }

  Future<void> _closeNative(int number) async {
    try {
      await _call('disconnect', {'session': number});
    } catch (error) {
      _emit(CameraEventKind.error, '关闭 USB 会话失败 · $error');
    }
  }

  @override
  Future<void> disconnect() async {
    _reconnectId = null;
    _lastSelection = null;
    final old = _session;
    if (old == null) return;
    _dropSession(IosCameraPhase.waiting, '已手动断开 USB 相机');
    await _closeNative(old.number);
  }

  void _onNativeEvent(dynamic raw) {
    if (_disposed) return;
    try {
      if (raw is! Map) throw _invalid('事件');
      final type = raw['type'];
      if (type == 'deviceAdded' || type == 'deviceRemoved') {
        final item = _parseDevice(raw['device']);
        if (type == 'deviceAdded') {
          _known[item.id] = item;
          _discoveryChanges?[item.id] = item;
          _emit(CameraEventKind.diagnostic, '检测到 USB 相机 · ${item.model}');
          _tryReconnect();
        } else {
          _known.remove(item.id);
          _discoveryChanges?[item.id] = null;
          if (_session?.device.id == item.id) {
            _removed();
          } else if (_lastSelection == item.id && _session == null) {
            // Some devices close the session before the browser reports the
            // physical removal. Only this second notification arms reconnect.
            _reconnectId = item.id;
            _phase = IosCameraPhase.waiting;
          }
          _emit(CameraEventKind.diagnostic, 'USB 设备已移除 · ${item.model}');
        }
        return;
      }
      final session = _session;
      final epoch = raw['session'];
      if (epoch != null && (session == null || epoch != session.number)) return;
      if (type == 'log' || type == 'error') {
        final message = raw['message'];
        if (message is String) {
          _emit(
            type == 'log' ? CameraEventKind.diagnostic : CameraEventKind.error,
            message,
          );
        }
        return;
      }
      if (session == null || epoch != session.number) return;
      switch (type) {
        case 'sessionOpened':
          if (_phase == IosCameraPhase.connecting) {
            _phase = IosCameraPhase.reading;
            _emit(CameraEventKind.diagnostic, '会话已打开，正在读取存储卡目录');
          }
        case 'catalogChanged':
          _revision++;
          if (connected) _emit(CameraEventKind.catalogChanged, '存储卡目录更新');
        case 'photoAdded':
          if (connected) {
            final photo = _parsePhoto(raw['photo'], session.number);
            _emit(
              CameraEventKind.photoAdded,
              '发现新照片 · ${photo.name}',
              photo: photo,
            );
          }
        case 'disconnected':
          if (raw['reason'] == 'removed') {
            _known.remove(session.device.id);
            _discoveryChanges?[session.device.id] = null;
            _removed();
          } else {
            final failed = raw['reason'] == 'error';
            final message = raw['message'] is String
                ? raw['message'] as String
                : 'USB 会话已关闭';
            final code = raw['code'] is String
                ? raw['code'] as String
                : 'disconnected';
            _dropSession(
              code == 'permissionDenied'
                  ? IosCameraPhase.denied
                  : failed
                  ? IosCameraPhase.error
                  : IosCameraPhase.waiting,
              message,
              error: CameraException(code, message),
            );
            if (failed) _emit(CameraEventKind.error, message);
          }
      }
    } on CameraException catch (error) {
      _emit(CameraEventKind.error, error.message);
    }
  }

  void _removed() {
    final lost = _session!.device;
    _reconnectId = lost.reconnectable ? lost.id : null;
    _dropSession(IosCameraPhase.waiting, 'USB 相机已拔出 · ${lost.model}');
  }

  @override
  Future<List<CameraPhoto>> listPhotos() {
    final session = _session;
    if (session == null || !connected) return Future.error(_gone);
    return _catalog ??= _readCatalog(session).whenComplete(() {
      if (identical(_session, session)) _catalog = null;
    });
  }

  Future<List<CameraPhoto>> _readCatalog(_CameraSession session) async {
    while (identical(_session, session)) {
      final before = _revision;
      final raw = await session.guard(
        _call('listPhotos', {'session': session.number}),
      );
      if (!identical(_session, session)) throw _gone;
      if (before != _revision) continue;
      if (raw is! List || raw.length > 100000) throw _invalid('照片目录');
      final photos = <CameraPhoto>[];
      final ids = <String>{};
      for (final item in raw) {
        final photo = _parsePhoto(item, session.number);
        if (!ids.add(photo.id)) throw _invalid('重复照片标识');
        photos.add(photo);
      }
      return List.unmodifiable(photos);
    }
    throw _gone;
  }

  @override
  Future<Uint8List> preview(CameraPhoto photo, {bool thumbnail = false}) async {
    final session = _session;
    if (session == null || !connected) throw _gone;
    final prefix = '${session.number}:';
    if (!photo.id.startsWith(prefix)) throw _gone;
    final raw = await session.guard(
      _call('preview', {
        'session': session.number,
        'photoId': photo.id.substring(prefix.length),
        'thumbnail': thumbnail,
      }),
    );
    if (!identical(_session, session)) throw _gone;
    if (raw is! Uint8List ||
        raw.length < 4 ||
        raw.length > 8 * 1024 * 1024 ||
        raw[0] != 0xff ||
        raw[1] != 0xd8) {
      throw const CameraException('previewUnavailable', '此照片没有可用的相机预览');
    }
    return raw;
  }

  @override
  Future<void> capture() => Future.error(_unavailable);
  @override
  Future<void> startLiveView() => Future.error(_unavailable);
  @override
  Future<void> stopLiveView() => Future.value();
  @override
  Stream<Uint8List> download(CameraPhoto photo) => Stream.error(_unavailable);

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _reconnectId = null;
    _dropSession(IosCameraPhase.idle, 'USB 后端已关闭');
    try {
      if (_listener != null) await _call('dispose');
    } on CameraException {
      // The engine may already have detached its platform channel.
    } finally {
      await _listener?.cancel();
      await _events.close();
    }
  }
}

/// Complete pending work immediately on detach, even if ImageCaptureCore
/// never replies. Successful requests release their cancellation listeners.
class _CameraSession {
  _CameraSession(this.number, this.device);
  final int number;
  final CameraDevice device;
  final _waiters = <Completer<Never>>{};

  Future<T> guard<T>(Future<T> work) async {
    final cancel = Completer<Never>();
    _waiters.add(cancel);
    try {
      return await Future.any([work, cancel.future]);
    } finally {
      _waiters.remove(cancel);
    }
  }

  void invalidate(CameraException error) {
    for (final waiter in _waiters) {
      waiter.completeError(error);
    }
    _waiters.clear();
  }
}

CameraException _invalid(String field) =>
    CameraException('invalidResponse', 'USB 相机返回了无效的$field');

String _text(Object? value, int limit, String field) {
  if (value is! String ||
      value.isEmpty ||
      value.length > limit ||
      value.contains('\x00')) {
    throw _invalid(field);
  }
  return value;
}

CameraDevice _parseDevice(Object? raw) {
  if (raw is! Map) throw _invalid('设备');
  int? usbId(Object? value) =>
      value is int && value >= 0 && value <= 0xffff ? value : null;
  return CameraDevice(
    id: _text(raw['id'], 256, '设备标识'),
    model: _text(raw['model'], 256, '机型'),
    isMock: false,
    reconnectable: raw['reconnectable'] == true,
    vendorId: usbId(raw['vendorId']),
    productId: usbId(raw['productId']),
    capabilities: const {
      CameraCapability.browse,
      CameraCapability.preview,
      CameraCapability.photoEvents,
    },
  );
}

CameraPhoto _parsePhoto(Object? raw, int session) {
  if (raw is! Map) throw _invalid('照片');
  final size = raw['byteLength'];
  if (size is! int || size < 0) throw _invalid('照片大小');
  final exif = raw['capturedAt'];
  DateTime? wallTime;
  if (exif is String &&
      RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d$').hasMatch(exif)) {
    final parsed = DateTime.tryParse('${exif}Z');
    if (parsed != null && parsed.toIso8601String().startsWith(exif)) {
      wallTime = parsed;
    }
  }
  final date = raw['cameraFileDate'];
  final fileDate =
      date is String && RegExp(r'(?:Z|[+-]\d\d:\d\d)$').hasMatch(date)
      ? DateTime.tryParse(date)?.toUtc()
      : null;
  return CameraPhoto(
    id: '$session:${_text(raw['id'], 256, '照片标识')}',
    name: _text(raw['name'], 512, '照片文件名'),
    format: switch (raw['format']) {
      'jpeg' => CameraFormat.jpeg,
      'cr2' => CameraFormat.cr2,
      _ => throw _invalid('照片格式'),
    },
    capturedAt: wallTime,
    cameraFileDate: fileDate,
    byteLength: size,
  );
}
