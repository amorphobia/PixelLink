import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pixellink/app/workspace.dart';
import 'package:pixellink/camera/camera.dart';
import 'package:pixellink/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'USB mode lists only camera files and fences late reads across replug',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const calls = MethodChannel('pixellink/ios_camera');
      const events = MethodChannel('pixellink/ios_camera/events');
      const device = {
        'id': 'test-body',
        'model': 'USB test camera',
        'reconnectable': true,
        'vendorId': 0x04a9,
        'productId': 0x3218,
      };
      Map<String, Object> image(String name) => {
        'id': 'object-1',
        'name': name,
        'format': 'cr2',
        'byteLength': 2048,
      };
      final messenger = tester.binding.defaultBinaryMessenger;
      final methods = <String>[];
      final old = Completer<List<Object>>();
      var preview = Completer<Object?>();
      final previewIds = <String>[];
      var holdNext = false;
      int? monitor;
      var filename = 'FIRST.CR2';
      messenger.setMockMethodCallHandler(events, (call) async => null);
      messenger.setMockMethodCallHandler(calls, (call) async {
        methods.add(call.method);
        switch (call.method) {
          case 'discover':
            monitor = (call.arguments as Map)['monitor'] as int;
            return [];
          case 'connect':
          case 'disconnect':
          case 'dispose':
            return null;
          case 'listPhotos':
            if (holdNext) {
              holdNext = false;
              return old.future;
            }
            return [
              image(filename),
              {
                ...image('LANDSCAPE.JPG'),
                'id': 'object-2',
                'format': 'jpeg',
                'capturedAt': '2025-06-15T09:00:00',
              },
            ];
          case 'preview':
            previewIds.add((call.arguments as Map)['photoId'] as String);
            return preview.future;
          case 'cancelPreviews':
            return null;
          default:
            fail('Unexpected USB operation ${call.method}');
        }
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(calls, null);
        messenger.setMockMethodCallHandler(events, null);
      });
      Future<void> plugEvent(String type) async {
        tester.binding.channelBuffers.push(
          events.name,
          events.codec.encodeSuccessEnvelope({
            'type': type,
            'device': device,
            'monitor': monitor,
          }),
          (_) {},
        );
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(PixelLinkApp(createUsb: IosCameraBackend.new));
      expect(methods, isEmpty);
      expect(find.text('模拟机身快门'), findsNothing);
      await tester.tap(find.text('检测 USB 相机'));
      await tester.pumpAndSettle();
      expect(find.text('等待插入 USB 相机'), findsOneWidget);
      await plugEvent('deviceAdded');
      expect(find.textContaining('04A9:3218'), findsOneWidget);
      await tester.tap(find.text('USB test camera'));
      await tester.pumpAndSettle();
      expect(find.text('最近的存储卡文件'), findsOneWidget);
      expect(previewIds, isEmpty);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '遥控快门'))
            .onPressed,
        isNull,
      );
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
        isNull,
      );
      await tester.tap(find.text('照片'));
      await tester.pumpAndSettle();
      expect(find.text('FIRST.CR2'), findsOneWidget);
      expect(find.textContaining('时间未知'), findsOneWidget);
      expect(find.text('导入所选'), findsNothing);
      expect(find.textContaining('拍摄 2025-06-15'), findsOneWidget);
      expect(previewIds, isEmpty);
      await tester.tap(find.text('LANDSCAPE.JPG'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(previewIds, ['object-2']);
      await tester.pageBack();
      await tester.pump(const Duration(milliseconds: 400));
      expect(methods.where((m) => m == 'cancelPreviews'), hasLength(1));
      preview.complete(null);
      await tester.pumpAndSettle();

      holdNext = true;
      await tester.tap(find.text('重新读取目录'));
      await tester.pump();
      await plugEvent('deviceRemoved');
      expect(find.text('FIRST.CR2'), findsNothing);
      filename = 'SECOND.CR2';
      await plugEvent('deviceAdded');
      expect(find.text('SECOND.CR2'), findsOneWidget);
      old.complete([image('STALE.CR2')]);
      await tester.pumpAndSettle();
      expect(find.text('STALE.CR2'), findsNothing);
      expect(find.text('SECOND.CR2'), findsOneWidget);
      await tester.tap(find.text('相机'));
      await tester.pumpAndSettle();
      expect(previewIds, ['object-2']);
      preview = Completer<Object?>();
      await tester.tap(find.text('查看这张照片的预览'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(previewIds, ['object-2', 'object-1']);
      sendLifecycle(tester, AppLifecycleState.inactive);
      await tester.pump();
      sendLifecycle(tester, AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(methods.where((m) => m == 'cancelPreviews'), hasLength(2));
      expect(find.text('查看相机预览'), findsOneWidget);
      expect(previewIds, ['object-2', 'object-1']);
      preview.complete(null);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('模拟相机'));
      await tester.pumpAndSettle();
      expect(
        find.text('连接模拟相机'),
        findsOneWidget,
        reason:
            'USB calls: $methods. Screen: ${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).join(" / ")}',
      );
      expect(find.text('模拟机身快门'), findsOneWidget);
      expect(methods, contains('dispose'));
    },
  );

  testWidgets(
    'USB release requires native confirmation and a fresh device selection',
    (tester) async {
      const calls = MethodChannel('pixellink/ios_camera');
      const events = MethodChannel('pixellink/ios_camera/events');
      const device = {'id': 'test-camera', 'model': 'Catalog camera'};
      final messenger = tester.binding.defaultBinaryMessenger;
      final methods = <String>[];
      final closing = Completer<Object?>();
      var firstClose = true;
      messenger.setMockMethodCallHandler(events, (call) async => null);
      messenger.setMockMethodCallHandler(calls, (call) async {
        methods.add(call.method);
        switch (call.method) {
          case 'discover':
            return [device];
          case 'connect':
          case 'dispose':
            return null;
          case 'listPhotos':
            return [];
          case 'disconnect':
            if (firstClose) {
              firstClose = false;
              return closing.future;
            }
            return {'outcome': 'closed', 'monitoringStopped': true};
          case 'stopMonitoring':
            return {'outcome': 'stopped', 'monitoringStopped': true};
          default:
            fail('Unexpected USB operation ${call.method}');
        }
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(calls, null);
        messenger.setMockMethodCallHandler(events, null);
      });
      await tester.pumpWidget(PixelLinkApp(createUsb: IosCameraBackend.new));
      await tester.tap(find.text('检测 USB 相机'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Catalog camera'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('释放机身以拍摄'));
      await tester.pump();
      expect(find.text('正在关闭读卡会话并停止 USB 检测'), findsOneWidget);
      expect(find.textContaining('系统已确认关闭'), findsNothing);
      closing.completeError(
        PlatformException(code: 'closeTimeout', message: '读卡会话仍待确认'),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('系统已确认关闭'), findsNothing);
      await tester.tap(find.text('重试释放机身'));
      await tester.pumpAndSettle();
      expect(find.textContaining('系统已确认关闭'), findsOneWidget);
      expect(find.text('Catalog camera'), findsNothing);
      await tester.tap(find.text('重新检测 USB 相机'));
      await tester.pumpAndSettle();
      expect(find.text('Catalog camera'), findsOneWidget);
      expect(methods.where((m) => m == 'connect'), hasLength(1));
      await tester.tap(find.text('停止 USB 检测'));
      await tester.pumpAndSettle();
      expect(find.text('USB 设备检测已停止。'), findsOneWidget);
      expect(find.textContaining('系统已确认关闭'), findsNothing);
      expect(methods.where((m) => m == 'stopMonitoring'), hasLength(1));
      await tester.tap(find.text('重新检测 USB 相机'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Catalog camera'));
      await tester.pumpAndSettle();
      firstClose = true;
      await tester.tap(find.text('释放机身以拍摄'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('已拔插，重新检测'));
      await tester.pumpAndSettle();
      expect(find.text('Catalog camera'), findsOneWidget);
      expect(find.textContaining('系统已确认关闭'), findsNothing);
      expect(methods.where((m) => m == 'connect'), hasLength(2));
    },
  );

  testWidgets('desktop controls show body capture with Live View off', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final camera = MockCameraBackend(
      latency: Duration.zero,
      assets: _TestAssets(),
    );
    final workspace = Workspace(camera);
    addTearDown(workspace.dispose);
    await tester.pumpWidget(PixelLinkApp(workspace: workspace));
    expect(find.text('模拟模式'), findsOneWidget);
    expect(find.text('连接模拟相机'), findsOneWidget);
    await tester.tap(find.text('连接模拟相机'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Canon EOS Kiss X5'), findsOneWidget);
    await tester.tap(find.text('模拟机身快门'));
    await tester.pumpAndSettle();
    expect(find.textContaining('IMG_0004.JPG'), findsOneWidget);
    expect(camera.liveViewActive, isFalse);
    await tester.tap(find.byTooltip('放大检查'));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pump(const Duration(milliseconds: 400));
    expect(camera.liveViewActive, isTrue);
    sendLifecycle(tester, AppLifecycleState.inactive);
    await tester.pump();
    expect(camera.liveViewActive, isFalse);
    sendLifecycle(tester, AppLifecycleState.resumed);
    await tester.pump();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pump(const Duration(milliseconds: 400));
    expect(camera.liveViewActive, isTrue);
    await tester.tap(find.text('照片'));
    await tester.pumpAndSettle();
    expect(camera.liveViewActive, isFalse);
    expect(find.text('模拟存储卡 · 4 张照片'), findsOneWidget);
    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(find.text('导入所选 (4)'), findsOneWidget);
  });

  testWidgets('phone navigation exposes GPX and diagnostics', (tester) async {
    tester.view.physicalSize = const Size(375, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const PixelLinkApp());
    expect(find.byType(NavigationBar), findsOneWidget);
    await tester.tap(find.text('地理标记'));
    await tester.pumpAndSettle();
    expect(find.text('导入 GPX'), findsOneWidget);
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('USB 相机接入'), findsOneWidget);
    expect(find.text('导出日志'), findsOneWidget);
  });

  testWidgets('small phone can reach the shutter with enlarged text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(const PixelLinkApp());
    await tester.ensureVisible(find.text('遥控快门'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  test('leaving and returning during a slow Live View start releases a late frame source', () async {
    final camera = _GatedCamera();
    final workspace = Workspace(camera);
    addTearDown(workspace.dispose);
    await workspace.connect();
    final start = workspace.toggleLive();
    await camera.startRequested.future;
    await workspace.allowLiveView(false);
    expect(camera.stopRequests, 1);
    await workspace.allowLiveView(true);
    camera.release.complete();
    await start;
    expect(camera.liveViewActive, isFalse);
  });

  group('original import', () {
    late Directory temporary;
    late MockCameraBackend camera;
    late Workspace workspace;
    setUp(() async {
      temporary = await Directory.systemTemp.createTemp('pixellink-test-');
      camera = MockCameraBackend(
        latency: Duration.zero,
        transferDelay: Duration.zero,
      );
      workspace = Workspace(camera, documents: () async => temporary);
      await workspace.connect();
    });
    tearDown(() async {
      workspace.dispose();
      await temporary.delete(recursive: true);
    });
    Future<List<File>> files() => temporary
        .list(recursive: true)
        .where((entity) => entity is File)
        .cast<File>()
        .toList();

    test(
      'one failed download can retry, retains originals and skips duplicates',
      () async {
        final latest = workspace.latest!;
        workspace.selectAll();
        workspace.simulateFailure();
        await workspace.importSelected();
        expect(workspace.selected, {latest.id});
        expect(workspace.transferStatus, contains('失败 1'));
        expect(await files(), hasLength(2));
        await workspace.importSelected();
        final copied = await files();
        expect(copied, hasLength(3), reason: workspace.logText);
        final newestFile = copied.singleWhere(
          (f) => f.uri.pathSegments.last == latest.name,
        );
        expect(
          await newestFile.readAsBytes(),
          orderedEquals(await camera.preview(latest)),
        );
        workspace.selectAll();
        await workspace.importSelected();
        expect(workspace.transferStatus, contains('重复 3'));
        expect(workspace.selected, isEmpty);
        expect(await camera.listPhotos(), hasLength(3));
        await workspace.disconnect();
        final local = await workspace.store.listOriginals();
        expect(local, hasLength(3));
        expect(
          await local
              .singleWhere((f) => f.uri.pathSegments.last == latest.name)
              .readAsBytes(),
          orderedEquals(await newestFile.readAsBytes()),
        );
      },
    );

    test(
      'cancelling after a partial write removes the unfinished file',
      () async {
        workspace.selectAll();
        final gotChunk = Completer<void>();
        workspace.addListener(() {
          if (workspace.importing &&
              workspace.transferFraction > 0 &&
              !gotChunk.isCompleted) {
            gotChunk.complete();
            workspace.cancelImport();
          }
        });
        await workspace.importSelected();
        expect(gotChunk.isCompleted, isTrue);
        expect(workspace.transferStatus, startsWith('已取消'));
        expect(await files(), isEmpty);
        expect(workspace.selected, hasLength(3));
        expect(await workspace.store.listOriginals(), isEmpty);
        await workspace.importSelected();
        expect(await files(), hasLength(3), reason: workspace.logText);
      },
    );
  });
}

void sendLifecycle(WidgetTester tester, AppLifecycleState state) {
  tester.binding.channelBuffers.push(
    SystemChannels.lifecycle.name,
    SystemChannels.lifecycle.codec.encodeMessage(state.toString()),
    (_) {},
  );
}

class _TestAssets extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) =>
      SynchronousFuture(ByteData.sublistView(File(key).readAsBytesSync()));
}

class _GatedCamera extends MockCameraBackend {
  _GatedCamera() : super(latency: Duration.zero, assets: _TestAssets());

  final startRequested = Completer<void>();
  final release = Completer<void>();
  int stopRequests = 0;

  @override
  Future<void> startLiveView() async {
    startRequested.complete();
    await release.future;
    await super.startLiveView();
  }

  @override
  Future<void> stopLiveView() {
    stopRequests++;
    return super.stopLiveView();
  }
}
