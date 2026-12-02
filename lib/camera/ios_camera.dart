import 'dart:async';

import 'package:flutter/services.dart';

import 'camera_backend.dart';

part 'ios_canon_tether.dart';

enum IosCameraPhase {
  idle,
  authorizing,
  waiting,
  connecting,
  reading,
  ready,
  releasing,
  releaseFailed,
  denied,
  error,
}

/// ImageCaptureCore client. Session numbers fence both asynchronous
/// replies and native notifications, including when the same body is replugged.
class IosCameraBackend implements CameraBackend {
  IosCameraBackend({
    this.timeout = const Duration(seconds: 30),
    this.connectTimeout = const Duration(seconds: 75),
    this.authorizationTimeout = const Duration(minutes: 2),
  });

  static const _methods = MethodChannel('pixellink/ios_camera');
  static const _changes = EventChannel('pixellink/ios_camera/events');
  // Monotonic within the isolate; a hot restart must not reuse receipts that
  // the still-attached native plugin has already issued for earlier runs.
  static int _nextId = DateTime.now().microsecondsSinceEpoch;
  final int _subscriber = ++_nextId;
  final Duration timeout;
  final Duration connectTimeout;
  final Duration authorizationTimeout;
  final _events = StreamController<CameraEvent>.broadcast();
  final _known = <String, CameraDevice>{};
  StreamSubscription<dynamic>? _listener;
  Future<List<CameraDevice>>? _discovering;
  Completer<Never>? _discoveryCancelled;
  Map<String, CameraDevice?>? _discoveryChanges;
  _CameraSession? _session;
  _CanonTetherRun? _tether;
  Future<void>? _opening;
  Future<void>? _releaseFuture;
  int? _monitor;
  int _previewRevision = 0;
  Future<List<CameraPhoto>>? _catalog;
  int _revision = 0;
  String? _lastSelection;
  String? _reconnectId;
  bool _disposed = false;
  IosCameraPhase _phase = IosCameraPhase.idle;

  IosCameraPhase get phase => _phase;
  bool get canStartCanonTether => device?.supportsCanonBodyShutter == true;
  CanonTetherPhase get canonTetherPhase =>
      _tether?.phase ?? CanonTetherPhase.idle;
  int get canonObjectEvents => _tether?.handles.length ?? 0;
  List<CameraPhoto> get canonNewPhotos =>
      List.unmodifiable(_tether?.added.values ?? const <CameraPhoto>[]);
  String? get canonTetherError => _tether?.error?.message;
  String? get canonTetherErrorCode => _tether?.error?.code;

  /// Called after the user selects a supported body, or retries its setup.
  Future<void> startCanonTether() {
    final session = _session;
    if (!canStartCanonTether || session == null || _disposed) {
      return Future.error(
        const CameraException(
          'unsupported',
          '仅支持已连接的 EOS Kiss X5 / 600D / Rebel T3i',
        ),
      );
    }
    if (_releaseFuture != null || canonTetherPhase != CanonTetherPhase.idle) {
      return Future.error(const CameraException('busy', '请先结束当前 USB 操作'));
    }
    final run = _tether = _CanonTetherRun(this, session, ++_nextId);
    return run.start();
  }

  Future<void> stopCanonTether() => _tether?.stop() ?? Future.value();
  bool get _manualRelease =>
      _phase == IosCameraPhase.releasing ||
      _phase == IosCameraPhase.releaseFailed;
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
      final details = e.details;
      final cleanup = details is Map ? details['cleanupRequired'] : null;
      throw CameraException(
        e.code,
        e.message ?? 'USB $method 失败（${e.code}）',
        cleanupRequired: cleanup is bool ? cleanup : null,
      );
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
    if (_manualRelease || _releaseFuture != null) {
      return Future.error(_busyReleasing);
    }
    final monitor = _monitor ??= ++_nextId;
    return _discovering ??= _discover(monitor).whenComplete(() {
      if (_monitor == monitor) _discovering = null;
    });
  }

  Future<List<CameraDevice>> _discover(int monitor) async {
    _listener ??= _changes
        .receiveBroadcastStream({'subscriber': _subscriber})
        .listen(
          _onNativeEvent,
          onError: (Object error) {
            _emit(CameraEventKind.error, 'USB 事件通道错误 · $error');
          },
        );
    final changes = _discoveryChanges = {};
    final cancelled = _discoveryCancelled = Completer<Never>();
    if (_session == null) _phase = IosCameraPhase.authorizing;
    _emit(CameraEventKind.diagnostic, '检查相机内容访问权限并搜索 USB 设备');
    try {
      final result = await Future.any([
        _call('discover', {'monitor': monitor}, authorizationTimeout),
        cancelled.future,
      ]);
      if (_disposed || _monitor != monitor || _manualRelease) throw _gone;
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
      _emit(
        CameraEventKind.diagnostic,
        _known.isEmpty
            ? '当前设备快照为空，仍在监听 USB 相机'
            : '当前设备快照 · ${_known.length} 台 USB 相机',
      );
      _tryReconnect();
      return devices;
    } catch (error) {
      if (_disposed || _monitor != monitor || _manualRelease) throw _gone;
      if (!_disposed && _session == null) {
        _phase = error is CameraException && error.code == 'permissionDenied'
            ? IosCameraPhase.denied
            : IosCameraPhase.error;
      }
      _emit(CameraEventKind.error, 'USB 发现失败 · $error');
      rethrow;
    } finally {
      if (identical(_discoveryChanges, changes)) _discoveryChanges = null;
      if (identical(_discoveryCancelled, cancelled)) _discoveryCancelled = null;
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
    if (_manualRelease || _releaseFuture != null) {
      return Future.error(_busyReleasing);
    }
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
    final session = _session = _CameraSession(++_nextId, target);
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
      if (!identical(_session, session) || _manualRelease) throw _gone;
      _phase = IosCameraPhase.ready;
      _emit(CameraEventKind.connected, '已连接 ${session.device.model}');
      _emit(CameraEventKind.catalogChanged, '存储卡目录已就绪');
    } catch (error) {
      if (identical(_session, session) && !_manualRelease) {
        _emit(CameraEventKind.error, '打开 USB 会话失败 · $error');
        if (error is CameraException && error.code == 'timeout') {
          // An open may still complete on iOS after the Dart timeout.
          try {
            await disconnect();
          } on CameraException {
            // disconnect reports its own error and retains the token for retry.
          }
        } else {
          _dropSession(
            error is CameraException && error.code == 'permissionDenied'
                ? IosCameraPhase.denied
                : IosCameraPhase.error,
            '相机会话打开失败',
          );
        }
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
    if (_tether != null && canonTetherPhase != CanonTetherPhase.idle) {
      _emit(CameraEventKind.diagnostic, 'USB 会话结束，已停止联机监听，机身模式的恢复情况未确认');
    }
    _tether?.interrupt(error);
    _tether = null;
    _session = null;
    _opening = null;
    _catalog = null;
    _phase = next;
    old?.invalidate(error);
    if (old != null) _emit(CameraEventKind.disconnected, reason);
  }

  static const _busyReleasing = CameraException('busy', '请先完成释放或停止 USB 检测');
  static const _notOpen = CameraException('notOpen', '读卡会话未打开');

  @override
  Future<void> disconnect() {
    final session = _session;
    if (session == null || _disposed) return Future.error(_notOpen);
    return _releaseFuture ??= _release(session)
        .whenComplete(() => _releaseFuture = null);
  }

  /// Stops an idle browser or cancels a pending authorization/discovery.
  /// A stopped discovery session provides no evidence about a shutter lock.
  Future<void> stopMonitoring() {
    if (_session != null) return Future.error(_busyReleasing);
    if (_monitor == null) return Future.value();
    return _releaseFuture ??= _release(null)
        .whenComplete(() => _releaseFuture = null);
  }

  /// Explicit recovery after the user physically unplugs and reconnects.
  /// Preserve the failed release in diagnostics, then start a new monitor.
  Future<void> restartMonitoringAfterReplug() async {
    if (_disposed ||
        _phase != IosCameraPhase.releaseFailed ||
        _releaseFuture != null) {
      throw _busyReleasing;
    }
    _finishMonitoring();
    const reason = '用户选择拔插后重新检测，上次 USB 释放仍未确认';
    if (_session != null) {
      _dropSession(IosCameraPhase.idle, reason);
    } else {
      _emit(CameraEventKind.diagnostic, reason);
    }
    await startMonitoring();
  }

  Future<void> _release(_CameraSession? session) async {
    final monitor = _monitor;
    _reconnectId = null;
    _lastSelection = null;
    if (session != null && canonTetherPhase != CanonTetherPhase.idle) {
      await stopCanonTether();
      if (!identical(_session, session)) throw _gone;
    }
    _phase = IosCameraPhase.releasing;
    _cancelDiscovery();
    _known.clear();
    session?.invalidate(_gone);
    _emit(
      CameraEventKind.diagnostic,
      session == null ? '正在停止 USB 检测' : '等待 iOS 确认关闭读卡会话并停止 USB 检测',
    );
    try {
      final result = session == null
          ? await _call('stopMonitoring', {'monitor': monitor})
          : await session.guard(
              _call('disconnect', {
                'session': session.number,
                'monitor': monitor,
              }),
            );
      if (_disposed || _monitor != monitor || !identical(_session, session)) {
        throw _gone;
      }
      if (result is! Map) throw _invalid('USB 释放回执');
      final outcome = result['outcome'];
      if (outcome == 'stale') {
        throw const CameraException('stale', 'iOS 未确认原 USB 会话或检测已释放');
      }
      if (result['monitoringStopped'] != true) {
        // A session may close just before the user presses release. Its
        // cached receipt can confirm the session but leave its browser active.
        if (session == null ||
            !const {'closed', 'notOpen', 'removed'}.contains(outcome)) {
          throw const CameraException('unconfirmed', 'iOS 未确认停止本轮 USB 检测');
        }
        final stopped = await _call('stopMonitoring', {'monitor': monitor});
        if (stopped is! Map ||
            stopped['outcome'] != 'stopped' ||
            stopped['monitoringStopped'] != true) {
          throw const CameraException('unconfirmed', 'iOS 未确认停止本轮 USB 检测');
        }
        if (_disposed || _monitor != monitor || !identical(_session, session)) {
          throw _gone;
        }
      }
      if (session == null && outcome == 'stopped') {
        _finishMonitoring();
        _emit(CameraEventKind.diagnostic, '已停止 USB 检测');
      } else if (session != null && outcome == 'closed') {
        _finishMonitoring();
        _dropSession(IosCameraPhase.idle, 'iOS 已确认关闭读卡会话，已停止 USB 检测');
      } else if (session != null &&
          (outcome == 'notOpen' || outcome == 'removed')) {
        _finishMonitoring();
        final error = outcome == 'notOpen' ? _notOpen : _gone;
        _dropSession(IosCameraPhase.idle, error.message, error: error);
        throw error;
      } else {
        throw const CameraException('unconfirmed', 'iOS 未确认本次 USB 释放结果');
      }
    } catch (error) {
      if (!_disposed && identical(_session, session) && _monitor == monitor) {
        _phase = IosCameraPhase.releaseFailed;
        _emit(CameraEventKind.error, 'USB 释放未确认 · $error');
      }
      rethrow;
    }
  }

  void _finishMonitoring() {
    _monitor = null;
    _known.clear();
    _discovering = null;
    _discoveryChanges = null;
    _phase = IosCameraPhase.idle;
  }

  void _cancelDiscovery() {
    final cancelled = _discoveryCancelled;
    if (cancelled != null && !cancelled.isCompleted) {
      cancelled.completeError(_gone);
    }
  }

  Future<void> cancelPreviews() async {
    final session = _session;
    if (session == null || !connected) return;
    _previewRevision++;
    session.cancelPreviews();
    await _call('cancelPreviews', {'session': session.number});
  }

  void _onNativeEvent(dynamic raw) {
    if (_disposed) return;
    try {
      if (raw is! Map) throw _invalid('事件');
      final type = raw['type'];
      if (_monitor == null ||
          (raw['monitor'] != null && raw['monitor'] != _monitor)) {
        return;
      }
      if (raw['session'] == null && raw['monitor'] != _monitor) return;
      if (type == 'deviceAdded' || type == 'deviceRemoved') {
        final item = _parseDevice(raw['device']);
        if (type == 'deviceAdded') {
          if (_manualRelease) return;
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
        case 'canonObjectAdded':
        case 'canonTetherError':
          _tether?.onEvent(raw);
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
            // The method response couples close confirmation with stopping
            // the browser. A session event alone cannot establish both.
            if (_manualRelease) return;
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
    if (_manualRelease) {
      // The release method will also report whether this monitor was stopped.
      // Do not arm automatic reconnect or finish the operation from this event.
      _emit(CameraEventKind.diagnostic, '释放过程中 USB 相机已拔出 · ${lost.model}');
      return;
    }
    _reconnectId = _lastSelection == lost.id ? lost.id : null;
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
      if (!identical(_session, session) || !connected) throw _gone;
      if (before != _revision) continue;
      if (raw is! List || raw.length > 100000) throw _invalid('照片目录');
      final photos = <CameraPhoto>[];
      final ids = <String>{};
      for (final item in raw) {
        final photo = _parsePhoto(item, session.number);
        if (!ids.add(photo.id)) throw _invalid('重复照片标识');
        photos.add(photo);
      }
      final tether = _tether;
      if (tether != null && tether.observe(photos)) {
        _emit(
          CameraEventKind.diagnostic,
          '联机拍摄已识别 ${tether.added.length} 个新增文件',
        );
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
    final revision = _previewRevision;
    final raw = await session.guard(
      _call('preview', {
        'session': session.number,
        'photoId': photo.id.substring(prefix.length),
        'thumbnail': thumbnail,
      }),
      preview: true,
    );
    if (!identical(_session, session) || !connected) throw _gone;
    if (_previewRevision != revision) {
      throw const CameraException('cancelled', '照片预览已取消');
    }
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
    _cancelDiscovery();
    _reconnectId = null;
    _dropSession(IosCameraPhase.idle, 'USB 后端已关闭');
    try {
      if (_monitor != null) await _call('dispose', {'monitor': _monitor});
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
  final _previews = <Completer<Never>>{};

  Future<T> guard<T>(Future<T> work, {bool preview = false}) async {
    final cancel = Completer<Never>();
    _waiters.add(cancel);
    if (preview) _previews.add(cancel);
    try {
      return await Future.any([work, cancel.future]);
    } finally {
      _waiters.remove(cancel);
      _previews.remove(cancel);
    }
  }

  void cancelPreviews() {
    for (final waiter in _previews) {
      if (!waiter.isCompleted) {
        waiter.completeError(const CameraException('cancelled', '照片预览已取消'));
      }
    }
  }

  void invalidate(CameraException error) {
    for (final waiter in _waiters) {
      if (!waiter.isCompleted) waiter.completeError(error);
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
    byteLengthKnown: raw['byteLengthKnown'] != false,
    fromCanonObject: raw['fromCanonObject'] == true,
  );
}
