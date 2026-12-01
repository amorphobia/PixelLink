part of 'ios_camera.dart';

enum CanonTetherPhase { idle, starting, active, stopping, cleanupFailed }

class _CanonTetherRun {
  _CanonTetherRun(this.camera, this.session, this.number);

  final IosCameraBackend camera;
  final _CameraSession session;
  final int number;
  final handles = <int>{};
  final added = <CameraPhoto>[];
  Set<String>? _seenPhotos;
  final _startCancelled = Completer<void>();
  Future<void>? _stopping;
  bool _startSent = false;
  CameraException? error;
  CameraException? _interruption;
  CanonTetherPhase phase = CanonTetherPhase.starting;

  Map<String, int> get _args => {
    'session': session.number,
    'experiment': number,
  };
  bool get _current =>
      identical(camera._tether, this) &&
      identical(camera._session, session) &&
      camera.connected;

  void _report(String message, {bool failed = false}) => camera._emit(
    failed ? CameraEventKind.error : CameraEventKind.diagnostic,
    message,
  );

  void interrupt(CameraException reason) {
    if (!_startCancelled.isCompleted) {
      _interruption = reason;
      _startCancelled.complete();
    }
  }

  Future<T> _whileStarting<T>(Future<T> work) => Future.any([
    work,
    _startCancelled.future.then<T>((_) => throw _interruption!),
  ]);

  Future<void> start() async {
    _report('准备联机实验 · 记录当前存储卡目录并等待相机控制权限');
    try {
      final catalog = await _whileStarting(camera.listPhotos());
      _checkStarting();
      _seenPhotos = catalog.map((photo) => photo.id).toSet();
      _startSent = true;
      final receipt = await _whileStarting(
        session.guard(
          camera._call(
            'startCanonTether',
            _args,
            camera.authorizationTimeout + camera.timeout,
          ),
        ),
      );
      _checkStarting();
      if (receipt is! Map || receipt['state'] != 'active') {
        throw _invalid('佳能联机启动回执');
      }
      phase = CanonTetherPhase.active;
      _report('佳能联机实验已启动 · 等候机身快门');
    } on CameraException catch (failure) {
      if (!_current || phase != CanonTetherPhase.starting) rethrow;
      error = failure;
      final clean =
          !_startSent ||
          failure.cleanupRequired == false ||
          (failure.cleanupRequired == null &&
              {'permissionDenied', 'unsupported'}.contains(failure.code));
      phase = clean ? CanonTetherPhase.idle : CanonTetherPhase.cleanupFailed;
      _report('启动佳能联机实验失败 · ${failure.message}', failed: true);
      // A transport timeout can leave an authorization callback or a setup
      // command in flight. Ask native to fence and undo this exact generation.
      if (!clean && failure.code == 'timeout') {
        try {
          await stop();
          error = failure;
        } on CameraException {
          // The stop error remains visible and can be retried by the operator.
        }
      }
      rethrow;
    }
  }

  void _checkStarting() {
    if (!_current || phase != CanonTetherPhase.starting) {
      throw _interruption ?? IosCameraBackend._gone;
    }
  }

  Future<void> stop() {
    if (phase == CanonTetherPhase.idle) return Future.value();
    return _stopping ??= _stop().whenComplete(() => _stopping = null);
  }

  Future<void> _stop() async {
    phase = CanonTetherPhase.stopping;
    interrupt(const CameraException('cancelled', '已取消联机实验启动'));
    _report('正在结束佳能联机实验');
    try {
      if (_startSent) {
        final receipt = await session.guard(
          camera._call('stopCanonTether', _args),
        );
        if (!_current) throw IosCameraBackend._gone;
        if (receipt is! Map || receipt['state'] != 'stopped') {
          throw _invalid('佳能联机停止回执');
        }
      }
      error = null;
      phase = CanonTetherPhase.idle;
      _report('佳能联机实验已结束');
    } on CameraException catch (failure) {
      if (_current) {
        phase = CanonTetherPhase.cleanupFailed;
        error = failure;
        _report('未确认结束佳能联机实验 · ${failure.message}', failed: true);
      }
      rethrow;
    }
  }

  void onEvent(Map event) {
    if (!_current || event['experiment'] != number || !_startSent) return;
    if (event['type'] == 'canonTetherError' && event['code'] == 'recovered') {
      if (phase == CanonTetherPhase.cleanupFailed &&
          event['cleanupRequired'] == false) {
        phase = CanonTetherPhase.idle;
        error = null;
        _report('已收到迟到的相机回执，佳能联机模式已复原');
      }
      return;
    }
    if (phase != CanonTetherPhase.active &&
        phase != CanonTetherPhase.starting) {
      return;
    }
    if (event['type'] == 'canonTetherError') {
      final message = event['message'];
      final code = event['code'];
      error = CameraException(
        code is String ? code : 'canonTetherError',
        message is String ? message : '佳能联机实验错误',
      );
      interrupt(error!);
      phase = event['cleanupRequired'] == false
          ? CanonTetherPhase.idle
          : CanonTetherPhase.cleanupFailed;
      _report(error!.message, failed: true);
      return;
    }
    final handle = event['handle'];
    if (handle is! int || handle <= 0 || handle > 0xffffffff) {
      throw _invalid('EOS 对象句柄');
    }
    if (!handles.add(handle)) return;
    final source = event['source'] == 'ptp' ? '标准 PTP' : '佳能 EOS';
    _report(
      '收到$source 对象通知 #${handles.length} · 句柄 0x${handle.toRadixString(16)}',
    );
    // Ask the regular ICC catalog path to refresh. A Canon notification is
    // never converted into a CameraPhoto or assumed to have an ICC file yet.
    camera._revision++;
    camera._emit(CameraEventKind.catalogChanged, '核对 ImageCaptureCore 存储卡目录');
  }

  bool observe(List<CameraPhoto> catalog) {
    final seen = _seenPhotos;
    if (seen == null ||
        !_current ||
        (phase != CanonTetherPhase.active &&
            phase != CanonTetherPhase.starting)) {
      return false;
    }
    final before = added.length;
    for (final photo in catalog) {
      if (seen.add(photo.id)) added.add(photo);
    }
    return added.length != before;
  }
}
