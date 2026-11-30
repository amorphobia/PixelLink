import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show AssetBundle, rootBundle;

import 'camera_backend.dart';
import 'mock_jpeg.dart';

class MockCameraBackend implements CameraBackend {
  MockCameraBackend({
    this.latency = const Duration(milliseconds: 180),
    this.transferDelay = const Duration(milliseconds: 75),
    this.framePeriod = const Duration(milliseconds: 350),
    AssetBundle? assets,
  }) : _assets = assets ?? rootBundle;

  static const _device = CameraDevice(
    id: 'mock-eos-x5',
    model: 'Canon EOS Kiss X5',
    isMock: true,
    capabilities: {
      CameraCapability.capture,
      CameraCapability.liveView,
      CameraCapability.browse,
      CameraCapability.preview,
      CameraCapability.download,
      CameraCapability.photoEvents,
    },
  );

  static const _samples = ['meadow', 'jetty', 'ridge'];
  static final _firstShot = DateTime.utc(2025, 6, 15, 9);
  final Duration latency;
  final Duration transferDelay;
  final Duration framePeriod;
  final AssetBundle _assets;
  final _events = StreamController<CameraEvent>.broadcast();
  final _frames = StreamController<Uint8List>.broadcast();
  final _card = <({CameraPhoto photo, int sample})>[];
  final _originals = <Uint8List>[];
  final _thumbnails = <int, Uint8List>{};
  final _liveFrames = <Uint8List>[];
  Timer? _frameTimer;
  Future<void>? _liveStart;
  int _epoch = 0;
  int _liveEpoch = 0;
  bool _connecting = false;
  bool _connected = false;
  bool _capturing = false;
  bool _failTransfer = false;
  bool _disposed = false;

  @override
  CameraDevice? get device => _connected ? _device : null;
  @override
  bool get connected => _connected;
  @override
  bool get liveViewActive => _frameTimer != null;
  @override
  Stream<CameraEvent> get events => _events.stream;
  @override
  Stream<Uint8List> get frames => _frames.stream;

  Future<Uint8List> _read(String name) async {
    final data = await _assets.load('assets/camera/$name.jpg');
    return Uint8List.sublistView(data).asUnmodifiableView();
  }

  Never _error(String code, String message) {
    if (!_disposed) {
      _events.add(CameraEvent(CameraEventKind.error, message));
    }
    throw CameraException(code, message);
  }

  void _checkOpen() {
    if (_disposed) {
      throw const CameraException('disposed', '模拟相机会话已结束');
    }
  }

  int _session() {
    _checkOpen();
    if (!connected) {
      _error('disconnected', '模拟相机已断开');
    }
    return _epoch;
  }

  void _checkSession(int epoch) {
    if (_session() != epoch) {
      _error('disconnected', '模拟相机连接已更换');
    }
  }

  @override
  Future<List<CameraDevice>> discover() async {
    _checkOpen();
    return const [_device];
  }

  @override
  Future<void> connect(CameraDevice device) async {
    _checkOpen();
    if (device.id != _device.id) {
      _error('unknownDevice', '未找到此模拟相机');
    }
    if (_connected) {
      return;
    }
    if (_connecting) {
      _error('busy', '模拟相机正在连接');
    }
    _connecting = true;
    final epoch = ++_epoch;
    try {
      await Future<void>.delayed(latency);
      final originals = _originals.isEmpty
          ? await Future.wait(_samples.map(_read))
          : _originals;
      if (epoch != _epoch) {
        _error('disconnected', '模拟相机连接已取消');
      }
      if (_originals.isEmpty) {
        _originals.addAll(originals);
        for (var i = 0; i < _samples.length; i++) {
          _addPhoto();
        }
      }
      _connected = true;
      _events.add(const CameraEvent(CameraEventKind.connected, '模拟相机已连接'));
    } finally {
      if (epoch == _epoch) {
        _connecting = false;
      }
    }
  }

  @override
  Future<void> disconnect() async {
    if (_disposed) {
      return;
    }
    _epoch++;
    _stopFrames();
    final wasConnected = _connected;
    _connected = false;
    _connecting = false;
    _capturing = false;
    _failTransfer = false;
    if (wasConnected) {
      _events.add(const CameraEvent(CameraEventKind.disconnected, '模拟相机已断开'));
    }
  }

  CameraPhoto _addPhoto() {
    final index = _card.length;
    // The Live View frames follow the ridge scene. Optical-viewfinder
    // captures cycle through the three fixtures to exercise card browsing.
    final sample = liveViewActive
        ? _samples.indexOf('ridge')
        : index % _samples.length;
    final number = (index + 1).toString().padLeft(4, '0');
    final photo = CameraPhoto(
      // Distinct fixtures can be captured at the same simulated time after
      // an app restart. Keep their identities distinct for duplicate checks.
      id: '${index + 1}-${_samples[sample]}',
      name: 'IMG_$number.JPG',
      format: CameraFormat.jpeg,
      capturedAt: _firstShot.add(Duration(minutes: index)),
      byteLength: _originals[sample].length + mockExifSegmentLength,
    );
    _card.add((photo: photo, sample: sample));
    return photo;
  }

  @override
  Future<void> capture() => _shoot('遥控快门');

  Future<void> simulateBodyCapture() => _shoot('机身快门');

  Future<void> _shoot(String source) async {
    final epoch = _session();
    if (_capturing) {
      _error('busy', '模拟相机快门正忙');
    }
    _capturing = true;
    try {
      await Future<void>.delayed(latency);
      _checkSession(epoch);
      final photo = _addPhoto();
      _events.add(
        CameraEvent(
          CameraEventKind.photoAdded,
          '模拟$source · ${photo.name}',
          photo: photo,
        ),
      );
    } finally {
      if (epoch == _epoch) {
        _capturing = false;
      }
    }
  }

  @override
  Future<void> startLiveView() async {
    final epoch = _session();
    if (liveViewActive) {
      return;
    }
    await (_liveStart ??= _startFrames(epoch, _liveEpoch));
  }

  Future<void> _startFrames(int epoch, int liveEpoch) async {
    try {
      final frames = _liveFrames.isEmpty
          ? await Future.wait(['live_a', 'live_b', 'live_c'].map(_read))
          : _liveFrames;
      _checkSession(epoch);
      if (liveEpoch != _liveEpoch) {
        return;
      }
      if (_liveFrames.isEmpty) {
        _liveFrames.addAll(frames);
      }
      var index = 0;
      void emitFrame() {
        if (_frames.hasListener) {
          _frames.add(_liveFrames[index]);
        }
        index = (index + 1) % _liveFrames.length;
      }

      _frameTimer = Timer.periodic(framePeriod, (_) => emitFrame());
      _events.add(
        const CameraEvent(
          CameraEventKind.liveViewStarted,
          '模拟 Live View 帧源已启动',
        ),
      );
      emitFrame();
    } finally {
      if (liveEpoch == _liveEpoch) {
        _liveStart = null;
      }
    }
  }

  void _stopFrames() {
    _liveEpoch++;
    _liveStart = null;
    if (_frameTimer != null) {
      _frameTimer!.cancel();
      _frameTimer = null;
      _events.add(
        const CameraEvent(
          CameraEventKind.liveViewStopped,
          '模拟 Live View 帧源已停止，可使用光学取景',
        ),
      );
    }
  }

  @override
  Future<void> stopLiveView() async => _stopFrames();

  @override
  Future<List<CameraPhoto>> listPhotos() async {
    _session();
    return List.unmodifiable(_card.reversed.map((entry) => entry.photo));
  }

  int _index(CameraPhoto photo) {
    final sequence = photo.id.split('-').first;
    final index = (int.tryParse(sequence) ?? 0) - 1;
    if (index < 0 ||
        index >= _card.length ||
        _card[index].photo.id != photo.id) {
      _error('unknownPhoto', '模拟存储卡中没有此照片');
    }
    return index;
  }

  Uint8List _original(int index) => makeMockOriginal(
    _originals[_card[index].sample],
    _card[index].photo.capturedAt!,
  );

  @override
  Future<Uint8List> preview(CameraPhoto photo, {bool thumbnail = false}) async {
    final epoch = _session();
    final index = _index(photo);
    if (!thumbnail) {
      return _original(index);
    }
    final sample = _card[index].sample;
    final bytes = _thumbnails[sample] ??= await _read(
      '${_samples[sample]}_thumb',
    );
    _checkSession(epoch);
    return bytes;
  }

  /// The next subscribed transfer yields one chunk, fails, then allows retry.
  void failNextDownload() {
    _session();
    _failTransfer = true;
  }

  @override
  Stream<Uint8List> download(CameraPhoto photo) async* {
    final epoch = _session();
    final bytes = _original(_index(photo));
    final failThis = _failTransfer;
    _failTransfer = false;
    final chunkSize = math.min(32768, (bytes.length + 1) ~/ 2);
    for (var offset = 0; offset < bytes.length; offset += chunkSize) {
      await Future<void>.delayed(transferDelay);
      _checkSession(epoch);
      if (failThis && offset != 0) {
        _error('transfer', '模拟传输中断，可重试');
      }
      yield Uint8List.sublistView(
        bytes,
        offset,
        math.min(offset + chunkSize, bytes.length),
      );
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    final disconnected = disconnect();
    _disposed = true;
    await disconnected;
    await Future.wait([_events.close(), _frames.close()]);
  }
}
