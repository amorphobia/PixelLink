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
  Future<void> notify(Map<String, Object?> event) async {
    sink.success(event);
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    calls = [];
    camera = IosCameraBackend();
    native = (call) async => switch (call.method) {
      'discover' => [body],
      'listPhotos' => [file],
      'preview' => Uint8List.fromList([0xff, 0xd8, 0xff, 0xd9]),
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
    native = (call) async => call.method == 'preview' ? lateReply.future : null;
    final dropped = expectLater(camera.preview(oldPhoto), disconnected);
    await camera.disconnect();
    await dropped;
    await notify({'type': 'deviceRemoved', 'device': body});
    await notify({'type': 'deviceAdded', 'device': body});
    expect(camera.connected, isFalse);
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
      _ => null,
    };
    await camera.startMonitoring();
    await expectLater(
      camera.connect(camera.devices.single),
      throwsA(isA<CameraException>().having((e) => e.code, 'code', 'timeout')),
    );
    final old = latestSession();
    expect(calls.last.arguments, {'session': old});
    expect(calls.last.method, 'disconnect');
    native = (_) async => null;
    await camera.connect(camera.devices.single);
    lateOpen.complete(null);
    await notify({'type': 'sessionOpened', 'session': old});
    expect(camera.connected, isTrue);
    expect(latestSession(), isNot(old));
  });
}
