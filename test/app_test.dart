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
        expect(copied, hasLength(3));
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
        expect(await files(), hasLength(3));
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
