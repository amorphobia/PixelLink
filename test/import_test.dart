import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixellink/app/import_store.dart';
import 'package:pixellink/camera/camera.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temporary;
  late MockCameraBackend camera;
  late ImportStore store;
  late CameraDevice device;
  late CameraPhoto original;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('pixellink-integrity-');
    addTearDown(() => temporary.delete(recursive: true));
    camera = MockCameraBackend(
      latency: Duration.zero,
      transferDelay: Duration.zero,
    );
    addTearDown(() => camera.dispose());
    device = (await camera.discover()).single;
    await camera.connect(device);
    original = (await camera.listPhotos()).first;
    store = ImportStore(() async => temporary);
    store.startBatch();
  });

  Future<bool> save(CameraPhoto photo) => store.save(
    camera: camera,
    device: device,
    photo: photo,
    progress: (_) {},
  );

  for (final difference in [-1, 1]) {
    test(
      'rejects a reported length off by $difference and can retry',
      () async {
        final badLength = CameraPhoto(
          id: original.id,
          name: original.name,
          format: original.format,
          capturedAt: original.capturedAt,
          byteLength: original.byteLength + difference,
        );
        await expectLater(save(badLength), throwsFormatException);
        final entries = await temporary.list(recursive: true).toList();
        expect(entries.whereType<File>(), isEmpty);
        expect(
          entries.where(
            (e) => e.uri.pathSegments.any((s) => s.startsWith('.part-')),
          ),
          isEmpty,
        );
        expect(await save(original), isTrue);
      },
    );
  }

  test(
    'preserves a changed local file rather than replacing it on retry',
    () async {
      expect(await save(original), isTrue);
      final entries = await temporary.list(recursive: true).toList();
      final file = entries.whereType<File>().single;
      await file.writeAsBytes([1, 2, 3]);
      await expectLater(save(original), throwsA(isA<FileSystemException>()));
      expect(await file.readAsBytes(), [1, 2, 3]);
    },
  );
}
