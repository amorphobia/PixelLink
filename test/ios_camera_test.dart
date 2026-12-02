import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pixellink/camera/camera.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('pixellink/ios_camera');
  const events = EventChannel('pixellink/ios_camera/events');
  const body = {
    'id': 'camera-A',
    'model': 'Canon EOS 600D',
    'reconnectable': true,
    'vendorId': 0x04a9,
    'productId': 0x3218,
  };
  const other = {
    'id': 'camera-B',
    'model': 'Another camera',
    'reconnectable': true,
  };
  const file = {
    'id': '4',
    'name': 'IMG_0042.CR2',
    'format': 'cr2',
    'byteLength': 556128,
    'capturedAt': null,
    'cameraFileDate': '2026-01-03T03:04:05Z',
  };
  late IosCameraBackend camera;
  late MockStreamHandlerEventSink sink;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall) native;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final disconnected = throwsA(
    isA<CameraException>().having((e) => e.code, 'code', 'disconnected'),
  );
  int latestSession() =>
      (calls.lastWhere((call) => call.method == 'connect').arguments
              as Map)['session']
          as int;
  int experiment() =>
      calls
              .lastWhere((c) => c.method == 'startCanonTether')
              .arguments['experiment']
          as int;
  int monitor() =>
      calls.lastWhere((call) => call.method == 'discover').arguments['monitor']
          as int;
  const closed = {'outcome': 'closed', 'monitoringStopped': true};
  const stopped = {'outcome': 'stopped', 'monitoringStopped': true};
  Future<void> notify(Map<String, Object?> event) async {
    sink.success({'monitor': monitor(), ...event});
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    calls = [];
    camera = IosCameraBackend();
    native = (call) async => switch (call.method) {
      'discover' => [body],
      'listPhotos' => [file],
      'preview' => Uint8List.fromList([0xff, 0xd8, 0xff, 0xd9]),
      'disconnect' => closed,
      'stopMonitoring' => stopped,
      _ => null,
    };
    messenger.setMockMethodCallHandler(methods, (call) {
      calls.add(call);
      return native(call);
    });
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, events) => sink = events),
    );
  });

  tearDown(() async {
    await camera.dispose();
    messenger.setMockStreamHandler(events, null);
    messenger.setMockMethodCallHandler(methods, null);
  });

  test(
    'read-only device, catalog and optional thumbnail preserve actual metadata',
    () async {
      await camera.startMonitoring();
      expect(camera.phase, IosCameraPhase.waiting);
      expect(camera.connected, isFalse);
      final body = camera.devices.single;
      expect(body.isMock, isFalse);
      expect(body.capabilities, isNot(contains(CameraCapability.capture)));
      expect(body.capabilities, isNot(contains(CameraCapability.download)));
      await camera.connect(body);
      final photo = (await camera.listPhotos()).single;
      expect(photo.capturedAt, isNull);
      expect(photo.cameraFileDate, DateTime.utc(2026, 1, 3, 3, 4, 5));
      expect(photo.format, CameraFormat.cr2);
      expect((await camera.preview(photo, thumbnail: true)).length, 4);
      expect(calls.last.arguments, {
        'session': latestSession(),
        'photoId': '4',
        'thumbnail': true,
      });
      await expectLater(camera.capture(), throwsA(isA<CameraException>()));
      expect(calls.where((c) => c.method == 'capture'), isEmpty);
    },
  );

  test('detach interrupts pending catalog; replug reopens only matching reliable ID', () async {
    await camera.startMonitoring();
    await camera.connect(camera.devices.single);
    final first = latestSession();
    final lateReply = Completer<Object?>();
    native = (call) async =>
        call.method == 'listPhotos' ? lateReply.future : null;
    final dropped = expectLater(camera.listPhotos(), disconnected);
    await notify({'type': 'deviceRemoved', 'device': body});
    await dropped;
    expect(camera.phase, IosCameraPhase.waiting);
    await notify({'type': 'deviceAdded', 'device': other});
    expect(camera.connected, isFalse);
    await notify({'type': 'deviceAdded', 'device': body});
    expect(camera.connected, isTrue);
    expect(latestSession(), isNot(first));
    await notify({
      'type': 'disconnected',
      'session': first,
      'reason': 'removed',
    });
    expect(camera.connected, isTrue);
    lateReply.complete([file]);
    native = (call) async => call.method == 'listPhotos' ? [] : null;
    expect(await camera.listPhotos(), isEmpty);
  });

  test('manual disconnect suppresses reconnect and stale previews', () async {
    await camera.startMonitoring();
    final bodyInfo = camera.devices.single;
    await camera.connect(bodyInfo);
    final oldPhoto = (await camera.listPhotos()).single;
    final lateReply = Completer<Object?>();
    native = (call) async => switch (call.method) {
      'preview' => lateReply.future,
      'disconnect' => closed,
      'discover' => [body],
      _ => null,
    };
    final dropped = expectLater(camera.preview(oldPhoto), disconnected);
    await camera.disconnect();
    await dropped;
    await notify({'type': 'deviceRemoved', 'device': body});
    await notify({'type': 'deviceAdded', 'device': body});
    expect(camera.connected, isFalse);
    expect(camera.devices, isEmpty);
    expect(camera.phase, IosCameraPhase.idle);
    await camera.startMonitoring();
    await camera.connect(bodyInfo);
    await expectLater(camera.preview(oldPhoto), disconnected);
    lateReply.complete(Uint8List.fromList([0xff, 0xd8, 0xff, 0xd9]));
    expect(calls.where((call) => call.method == 'preview'), hasLength(1));
  });

  test('native close error followed by browser removal still restores the same body', () async {
    await camera.startMonitoring();
    await camera.connect(camera.devices.single);
    final lateReply = Completer<Object?>();
    native = (call) async =>
        call.method == 'listPhotos' ? lateReply.future : null;
    final pending = expectLater(
      camera.listPhotos(),
      throwsA(
        isA<CameraException>().having((e) => e.code, 'code', 'connectionLost'),
      ),
    );
    await notify({
      'type': 'disconnected',
      'reason': 'error',
      'code': 'connectionLost',
      'session': latestSession(),
      'message': 'USB session closed',
    });
    await pending;
    expect(camera.phase, IosCameraPhase.error);
    await notify({'type': 'deviceRemoved', 'device': body});
    expect(camera.phase, IosCameraPhase.waiting);
    await notify({'type': 'deviceAdded', 'device': body});
    expect(camera.connected, isTrue);
    expect(calls.where((c) => c.method == 'connect'), hasLength(2));
    lateReply.complete([]);
  });

  test(
    'unreliable device identifier is never an automatic reconnect target',
    () async {
      final ephemeral = Map<String, Object>.of(body)..['reconnectable'] = false;
      native = (call) async => call.method == 'discover' ? [ephemeral] : null;
      await camera.startMonitoring();
      await camera.connect(camera.devices.single);
      await notify({
        'type': 'disconnected',
        'session': latestSession(),
        'reason': 'removed',
      });
      await notify({'type': 'deviceAdded', 'device': ephemeral});
      expect(camera.phase, IosCameraPhase.waiting);
      expect(calls.where((c) => c.method == 'connect'), hasLength(1));
    },
  );

  test(
    'newer catalog change during an older query forces a fresh snapshot',
    () async {
      await camera.startMonitoring();
      await camera.connect(camera.devices.single);
      final first = Completer<Object?>();
      var queries = 0;
      native = (call) async {
        if (call.method != 'listPhotos') return null;
        if (++queries == 1) return first.future;
        return [file];
      };
      final listing = camera.listPhotos();
      await notify({'type': 'catalogChanged', 'session': latestSession()});
      first.complete([]);
      expect((await listing).single.name, 'IMG_0042.CR2');
      expect(queries, 2);
    },
  );

  test('permission denial is retryable, opened session reports reading before ready', () async {
    native = (_) async => throw PlatformException(code: 'permissionDenied');
    await expectLater(
      camera.startMonitoring(),
      throwsA(isA<CameraException>()),
    );
    expect(camera.phase, IosCameraPhase.denied);
    final ready = Completer<Object?>();
    native = (call) async => switch (call.method) {
      'discover' => [body],
      'connect' => ready.future,
      _ => null,
    };
    await camera.startMonitoring();
    final opening = camera.connect(camera.devices.single);
    await notify({'type': 'sessionOpened', 'session': latestSession()});
    expect(camera.phase, IosCameraPhase.reading);
    expect(camera.connected, isFalse);
    ready.complete(null);
    await opening;
    expect(camera.phase, IosCameraPhase.ready);
  });

  test('an open timeout closes only the original generation', () async {
    camera = IosCameraBackend(connectTimeout: const Duration(milliseconds: 20));
    final lateOpen = Completer<Object?>();
    native = (call) async => switch (call.method) {
      'discover' => [body],
      'connect' => lateOpen.future,
      'disconnect' => closed,
      _ => null,
    };
    await camera.startMonitoring();
    await expectLater(
      camera.connect(camera.devices.single),
      throwsA(isA<CameraException>().having((e) => e.code, 'code', 'timeout')),
    );
    final old = latestSession();
    expect(calls.last.arguments, {'session': old, 'monitor': monitor()});
    expect(calls.last.method, 'disconnect');
    native = (call) async => call.method == 'discover' ? [body] : null;
    await camera.startMonitoring();
    await camera.connect(camera.devices.single);
    lateOpen.complete(null);
    await notify({'type': 'sessionOpened', 'session': old});
    expect(camera.connected, isTrue);
    expect(latestSession(), isNot(old));
  });

  test(
    'only an explicit request on the matching USB model can enter tether mode',
    () async {
      native = (call) async => call.method == 'discover' ? [other] : null;
      await camera.startMonitoring();
      await camera.connect(camera.devices.single);
      expect(camera.canStartCanonTether, isFalse);
      await expectLater(
        camera.startCanonTether(),
        throwsA(isA<CameraException>()),
      );
      expect(calls.where((c) => c.method == 'startCanonTether'), isEmpty);
    },
  );

  test(
    'Canon notifications and confirmed photo records are counted independently',
    () async {
      var rows = [file];
      final messages = <String>[];
      final listener = camera.events.listen((e) => messages.add(e.message));
      addTearDown(listener.cancel);
      native = (call) async => switch (call.method) {
        'discover' => [body],
        'listPhotos' => rows,
        'startCanonTether' => {'state': 'active'},
        'stopCanonTether' => {'state': 'stopped'},
        _ => null,
      };
      await camera.startMonitoring();
      await camera.connect(camera.devices.single);
      expect(camera.canStartCanonTether, isTrue);
      expect(camera.canonTetherPhase, CanonTetherPhase.idle);
      expect(calls.where((c) => c.method == 'startCanonTether'), isEmpty);
      await camera.startCanonTether();
      expect(calls.map((c) => c.method), [
        'discover',
        'connect',
        'listPhotos',
        'startCanonTether',
      ]);
      final event = {
        'type': 'canonObjectAdded',
        'session': latestSession(),
        'experiment': experiment(),
        'handle': 34,
      };
      await notify(event);
      await notify({...event, 'source': 'ptp'});
      expect(camera.canonObjectEvents, 1);
      expect(messages.where((m) => m.contains('对象通知')), [
        '收到佳能 EOS 对象通知 #1 · 句柄 0x22',
      ]);
      expect(camera.canonNewPhotos, isEmpty);
      await camera.listPhotos();
      expect(camera.canonNewPhotos, isEmpty);
      rows = [
        file,
        {
          ...file,
          'id': '5',
          'name': 'IMG_0043.CR2',
          'fromCanonObject': true,
          'byteLengthKnown': false,
          'byteLength': 0,
        },
      ];
      await camera.listPhotos();
      await camera.listPhotos();
      expect(camera.canonNewPhotos.single.name, 'IMG_0043.CR2');
      expect(camera.canonNewPhotos.single.fromCanonObject, isTrue);
      expect(camera.canonNewPhotos.single.byteLengthKnown, isFalse);
      await notify({...event, 'handle': 35, 'source': 'ptp'});
      expect(camera.canonObjectEvents, 2);
      expect(messages, contains('收到标准 PTP 对象通知 #2 · 句柄 0x23'));
      expect(camera.canonNewPhotos, hasLength(1));
      rows = [
        file,
        {...file, 'id': '5', 'name': 'IMG_0043.CR2'},
        {...file, 'id': '6', 'name': 'IMG_0044.CR2'},
      ];
      await notify({'type': 'catalogChanged', 'session': latestSession()});
      await camera.listPhotos();
      expect(camera.canonNewPhotos.map((p) => p.name), [
        'IMG_0043.CR2',
        'IMG_0044.CR2',
      ]);
      expect(camera.canonNewPhotos.first.fromCanonObject, isFalse);
      expect(camera.canonNewPhotos.first.byteLengthKnown, isTrue);
      await camera.stopCanonTether();
      expect(camera.canonTetherPhase, CanonTetherPhase.idle);
      expect(camera.canonObjectEvents, 2);
      expect(camera.canonNewPhotos, hasLength(2));
      await camera.startCanonTether();
      await notify(event);
      expect(camera.canonObjectEvents, 0);
      expect(camera.canonNewPhotos, isEmpty);
    },
  );

  test('failed control permission leaves read-only session usable; partial setup needs cleanup', () async {
    var refuse = true;
    var clean = false;
    native = (call) async => switch (call.method) {
      'discover' => [body],
      'listPhotos' => [file],
      'startCanonTether' => throw PlatformException(
        code: refuse ? 'permissionDenied' : 'setupFailed',
        details: {'cleanupRequired': !refuse},
      ),
      'stopCanonTether' =>
        clean
            ? {'state': 'stopped'}
            : throw PlatformException(code: 'cleanupFailed'),
      'disconnect' => closed,
      _ => null,
    };
    await camera.startMonitoring();
    await camera.connect(camera.devices.single);
    await expectLater(
      camera.startCanonTether(),
      throwsA(isA<CameraException>()),
    );
    expect(camera.canonTetherPhase, CanonTetherPhase.idle);
    expect(camera.canonTetherErrorCode, 'permissionDenied');
    expect((await camera.listPhotos()).single.name, file['name']);
    refuse = false;
    await expectLater(
      camera.startCanonTether(),
      throwsA(isA<CameraException>()),
    );
    expect(camera.canonTetherPhase, CanonTetherPhase.cleanupFailed);
    await expectLater(camera.disconnect(), throwsA(isA<CameraException>()));
    expect(camera.connected, isTrue);
    expect(camera.canonTetherErrorCode, 'cleanupFailed');
    expect(calls.where((c) => c.method == 'disconnect'), isEmpty);
    clean = true;
    await camera.disconnect();
    expect(calls.sublist(calls.length - 2).map((c) => c.method), [
      'stopCanonTether',
      'disconnect',
    ]);
    expect(camera.canonTetherPhase, CanonTetherPhase.idle);
  });

  test(
    'a confirmed late recovery clears only its own failed experiment',
    () async {
      native = (call) async => switch (call.method) {
        'discover' => [body],
        'listPhotos' => [],
        'startCanonTether' => {'state': 'active'},
        'stopCanonTether' => throw PlatformException(code: 'cleanupFailed'),
        _ => null,
      };
      await camera.startMonitoring();
      await camera.connect(camera.devices.single);
      await camera.startCanonTether();
      final token = {'session': latestSession(), 'experiment': experiment()};
      await notify({...token, 'type': 'canonObjectAdded', 'handle': 9});
      await expectLater(
        camera.stopCanonTether(),
        throwsA(isA<CameraException>()),
      );
      final recovered = {
        ...token,
        'type': 'canonTetherError',
        'code': 'recovered',
        'cleanupRequired': false,
      };
      await notify({...recovered, 'experiment': -1});
      await notify({...recovered, 'session': -1});
      await notify({...recovered, 'cleanupRequired': true});
      expect(camera.canonTetherPhase, CanonTetherPhase.cleanupFailed);
      expect(camera.canonTetherErrorCode, 'cleanupFailed');
      await notify(recovered);
      await notify(recovered);
      expect(camera.canonTetherPhase, CanonTetherPhase.idle);
      expect(camera.canonTetherErrorCode, isNull);
      expect(camera.canonObjectEvents, 1);
      await camera.startCanonTether();
      await notify(recovered);
      expect(camera.canonTetherPhase, CanonTetherPhase.active);
    },
  );

  test('stop cancels authorization; late start and duplicate events cannot reactivate experiment', () async {
    final started = Completer<void>();
    final delayed = Completer<Object?>();
    final stop = Completer<Object?>();
    native = (call) async {
      switch (call.method) {
        case 'discover':
          return [body];
        case 'listPhotos':
          return [];
        case 'startCanonTether':
          started.complete();
          return delayed.future;
        case 'stopCanonTether':
          return stop.future;
        default:
          return null;
      }
    };
    await camera.startMonitoring();
    await camera.connect(camera.devices.single);
    final opening = expectLater(
      camera.startCanonTether(),
      throwsA(
        isA<CameraException>().having((e) => e.code, 'code', 'cancelled'),
      ),
    );
    await started.future;
    final closing = camera.stopCanonTether();
    final repeated = camera.stopCanonTether();
    expect(camera.canonTetherPhase, CanonTetherPhase.stopping);
    expect(calls.where((c) => c.method == 'stopCanonTether'), hasLength(1));
    delayed.complete({'state': 'active'});
    await opening;
    await notify({
      'type': 'canonObjectAdded',
      'session': latestSession(),
      'experiment': experiment(),
      'handle': 2,
    });
    expect(camera.canonObjectEvents, 0);
    stop.complete({'state': 'stopped'});
    await Future.wait([closing, repeated]);
    expect(camera.canonTetherPhase, CanonTetherPhase.idle);
  });

  test(
    'interruption before baseline completes sends no control request',
    () async {
      final gate = Completer<Object?>();
      native = (call) async => switch (call.method) {
        'discover' => [body],
        'listPhotos' => gate.future,
        _ => null,
      };
      await camera.startMonitoring();
      await camera.connect(camera.devices.single);
      final starting = expectLater(
        camera.startCanonTether(),
        throwsA(isA<CameraException>()),
      );
      await camera.stopCanonTether();
      await starting;
      gate.complete([file]);
      expect(calls.where((c) => c.method.endsWith('CanonTether')), isEmpty);
      expect(camera.canonTetherPhase, CanonTetherPhase.idle);
    },
  );

  test('native polling failure, rollback and physical replug never restart control mode', () async {
    native = (call) async => switch (call.method) {
      'discover' => [body],
      'listPhotos' => [],
      'startCanonTether' => {'state': 'active'},
      'stopCanonTether' => {'state': 'stopped'},
      _ => null,
    };
    await camera.startMonitoring();
    await camera.connect(camera.devices.single);
    await camera.startCanonTether();
    final failure = {
      'type': 'canonTetherError',
      'session': latestSession(),
      'experiment': experiment(),
      'code': 'pollFailed',
      'message': 'GetEvent failed',
      'cleanupRequired': true,
    };
    await notify(failure);
    await notify(failure);
    expect(camera.canonTetherPhase, CanonTetherPhase.cleanupFailed);
    expect(camera.canonTetherErrorCode, 'pollFailed');
    await camera.stopCanonTether();
    await camera.startCanonTether();
    await notify({
      ...failure,
      'experiment': experiment(),
      'cleanupRequired': false,
    });
    expect(camera.canonTetherPhase, CanonTetherPhase.idle);
    await camera.startCanonTether();
    await notify({'type': 'deviceRemoved', 'device': body});
    await notify({'type': 'deviceAdded', 'device': body});
    await notify(failure);
    expect(camera.connected, isTrue);
    expect(camera.canonTetherPhase, CanonTetherPhase.idle);
    expect(calls.where((c) => c.method == 'startCanonTether'), hasLength(3));
  });

  test('manual release waits for confirmed close AND browser stop, retries same session on failure', () async {
    await camera.startMonitoring();
    final firstMonitor = monitor();
    final target = camera.devices.single;
    await camera.connect(target);
    final token = latestSession();
    final gate = Completer<Object?>();
    native = (call) async => call.method == 'disconnect' ? gate.future : null;
    final release = camera.disconnect();
    expect(camera.phase, IosCameraPhase.releasing);
    expect(identical(release, camera.disconnect()), isTrue);
    final failed = expectLater(
      release,
      throwsA(
        isA<CameraException>().having((e) => e.code, 'code', 'closeFailed'),
      ),
    );
    await notify({
      'type': 'disconnected',
      'reason': 'manual',
      'session': token,
    });
    expect(camera.phase, IosCameraPhase.releasing);
    gate.completeError(
      PlatformException(code: 'closeFailed', message: 'USB release failed'),
    );
    await failed;
    expect(camera.phase, IosCameraPhase.releaseFailed);
    expect(camera.pendingDevice?.id, target.id);
    expect(camera.devices, isEmpty);
    await expectLater(camera.connect(target), throwsA(isA<CameraException>()));
    native = (call) async => switch (call.method) {
      'disconnect' => closed,
      'discover' => [body],
      _ => null,
    };
    await camera.disconnect();
    expect(calls.last.arguments, {'monitor': firstMonitor, 'session': token});
    expect(camera.phase, IosCameraPhase.idle);
    expect(camera.devices, isEmpty);
    await notify({'type': 'deviceAdded', 'device': body});
    expect(camera.devices, isEmpty);
    await camera.startMonitoring();
    expect(monitor(), isNot(firstMonitor));
    await notify({
      'type': 'deviceRemoved',
      'device': body,
      'monitor': firstMonitor,
    });
    expect(camera.devices.single.id, target.id);
    expect(camera.connected, isFalse);
    expect(calls.where((c) => c.method == 'connect'), hasLength(1));
  });

  test(
    'stopping an authorization prompt fences its delayed snapshot and events',
    () async {
      final delayed = Completer<Object?>();
      native = (call) async =>
          call.method == 'discover' ? delayed.future : stopped;
      final discovery = expectLater(camera.startMonitoring(), disconnected);
      final oldMonitor = monitor();
      await camera.stopMonitoring();
      await discovery;
      expect(camera.phase, IosCameraPhase.idle);
      native = (call) async => call.method == 'discover' ? [other] : null;
      await camera.startMonitoring();
      delayed.complete([body]);
      await notify({
        'monitor': oldMonitor,
        'type': 'deviceAdded',
        'device': body,
      });
      expect(camera.devices.map((d) => d.id), ['camera-B']);
      expect(camera.phase, IosCameraPhase.waiting);
    },
  );

  test(
    'no unconfirmed method outcome is reported as a successful body release',
    () async {
      await camera.startMonitoring();
      await camera.connect(camera.devices.single);
      for (final result in [
        {'outcome': 'closed', 'monitoringStopped': false},
        {'outcome': 'stale', 'monitoringStopped': true},
        null,
      ]) {
        native = (_) async => result;
        await expectLater(camera.disconnect(), throwsA(isA<CameraException>()));
        expect(camera.phase, IosCameraPhase.releaseFailed);
      }
      native = (_) async => {'outcome': 'notOpen', 'monitoringStopped': true};
      await expectLater(
        camera.disconnect(),
        throwsA(
          isA<CameraException>().having((e) => e.code, 'code', 'notOpen'),
        ),
      );
      expect(camera.phase, IosCameraPhase.idle);
      await expectLater(camera.disconnect(), throwsA(isA<CameraException>()));
    },
  );

  test('explicit replug recovery after unconfirmed release cannot revive the old monitor', () async {
    await camera.startMonitoring();
    final oldMonitor = monitor();
    await camera.connect(camera.devices.single);
    final oldSession = latestSession();
    native = (_) async => throw PlatformException(code: 'closeFailed');
    await expectLater(camera.disconnect(), throwsA(isA<CameraException>()));
    expect(camera.phase, IosCameraPhase.releaseFailed);
    native = (call) async => call.method == 'discover' ? [body] : null;
    await camera.restartMonitoringAfterReplug();
    expect(monitor(), isNot(oldMonitor));
    expect(camera.phase, IosCameraPhase.waiting);
    expect(camera.connected, isFalse);
    await camera.connect(camera.devices.single);
    await notify({
      'type': 'deviceRemoved',
      'device': body,
      'monitor': oldMonitor,
    });
    await notify({
      'type': 'disconnected',
      'session': oldSession,
      'reason': 'manual',
    });
    expect(camera.devices.single.id, 'camera-A');
    expect(camera.phase, IosCameraPhase.ready);
  });

  test(
    'an existing close receipt still requires stopping the original monitor',
    () async {
      await camera.startMonitoring();
      await camera.connect(camera.devices.single);
      final gate = Completer<Object?>();
      native = (call) async => switch (call.method) {
        'disconnect' => {'outcome': 'closed', 'monitoringStopped': false},
        'stopMonitoring' => gate.future,
        _ => null,
      };
      final release = camera.disconnect();
      await Future<void>.delayed(Duration.zero);
      expect(calls.last.method, 'stopMonitoring');
      expect(calls.last.arguments, {'monitor': monitor()});
      expect(camera.phase, IosCameraPhase.releasing);
      gate.complete(stopped);
      await release;
      expect(camera.phase, IosCameraPhase.idle);
      expect(camera.devices, isEmpty);
    },
  );

  test('native close timeout retains original token; unplug during retry suppresses reconnect', () async {
    camera = IosCameraBackend(timeout: const Duration(milliseconds: 25));
    await camera.startMonitoring();
    await camera.connect(camera.devices.single);
    final gate = Completer<Object?>();
    native = (_) async => gate.future;
    await expectLater(
      camera.disconnect(),
      throwsA(isA<CameraException>().having((e) => e.code, 'code', 'timeout')),
    );
    expect(camera.phase, IosCameraPhase.releaseFailed);
    gate.complete(closed);
    await Future<void>.delayed(Duration.zero);
    expect(camera.phase, IosCameraPhase.releaseFailed);
    final retry = Completer<Object?>();
    native = (_) async => retry.future;
    final removal = expectLater(camera.disconnect(), disconnected);
    await notify({'type': 'deviceRemoved', 'device': body});
    retry.complete({'outcome': 'removed', 'monitoringStopped': true});
    await removal;
    expect(camera.phase, IosCameraPhase.idle);
    await notify({'type': 'deviceAdded', 'device': body});
    expect(camera.devices, isEmpty);
  });

  test('cancelling previews wakes current readers, leaves catalog and next preview usable', () async {
    await camera.startMonitoring();
    await camera.connect(camera.devices.single);
    final photo = (await camera.listPhotos()).single;
    final delayed = Completer<Object?>();
    native = (call) async => call.method == 'preview' ? delayed.future : null;
    final preview = expectLater(
      camera.preview(photo),
      throwsA(
        isA<CameraException>().having((e) => e.code, 'code', 'cancelled'),
      ),
    );
    await camera.cancelPreviews();
    await preview;
    expect(calls.last.arguments, {'session': latestSession()});
    final image = Uint8List.fromList([0xff, 0xd8, 0xff, 0xd9]);
    delayed.complete(image);
    native = (call) async => call.method == 'preview' ? image : [file];
    expect(await camera.listPhotos(), hasLength(1));
    expect(await camera.preview(photo), orderedEquals(image));
  });
}
