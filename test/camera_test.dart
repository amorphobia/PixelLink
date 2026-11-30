import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:pixellink/camera/camera.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MockCameraBackend camera;

  Future<void> connect() async =>
      camera.connect((await camera.discover()).single);

  setUp(() {
    camera = MockCameraBackend(
      latency: Duration.zero,
      transferDelay: Duration.zero,
      framePeriod: const Duration(milliseconds: 10),
    );
    addTearDown(() => camera.dispose());
  });

  test(
    'body and remote shutter both report new card objects without Live View',
    () async {
      expect(camera.connected, isFalse);
      final device = (await camera.discover()).single;
      expect(device.isMock, isTrue);
      expect(device.model, 'Canon EOS Kiss X5');
      await connect();
      expect(camera.liveViewActive, isFalse);
      final initial = await camera.listPhotos();
      expect(initial.map((p) => p.name), [
        'IMG_0003.JPG',
        'IMG_0002.JPG',
        'IMG_0001.JPG',
      ]);

      for (final shoot in [camera.simulateBodyCapture, camera.capture]) {
        final added = camera.events.firstWhere(
          (e) => e.kind == CameraEventKind.photoAdded,
        );
        await shoot();
        expect((await added).photo!.id, (await camera.listPhotos()).first.id);
        expect(camera.liveViewActive, isFalse);
      }
      await camera.disconnect();
      await expectLater(camera.listPhotos(), throwsA(isA<CameraException>()));
      await connect();
      final afterReconnect = await camera.listPhotos();
      expect(afterReconnect.length, 5);
      expect(afterReconnect.first.capturedAt, DateTime.utc(2025, 6, 15, 9, 4));
    },
  );

  test(
    'stopping Live View stops frame production and allows a fresh start',
    () async {
      await connect();
      final received = <Uint8List>[];
      final subscription = camera.frames.listen(received.add);
      addTearDown(subscription.cancel);
      final first = camera.frames.take(2).toList();
      await camera.startLiveView();
      final pair = await first;
      expect(pair[0].length, greaterThan(100));
      expect(pair[0], isNot(orderedEquals(pair[1])));
      expect(camera.liveViewActive, isTrue);
      final ridge = (await camera.listPhotos()).first;
      await camera.capture();
      final liveShot = (await camera.listPhotos()).first;
      expect(
        await camera.preview(liveShot, thumbnail: true),
        orderedEquals(await camera.preview(ridge, thumbnail: true)),
      );
      await camera.stopLiveView();
      final stoppedCount = received.length;
      await Future<void>.delayed(camera.framePeriod * 3);
      expect(received.length, stoppedCount);
      expect(camera.liveViewActive, isFalse);

      final next = camera.frames.first;
      await camera.startLiveView();
      await next;
      await camera.disconnect();
      expect(camera.liveViewActive, isFalse);
    },
  );

  test('disconnection invalidates a capture already in progress', () async {
    await connect();
    final pending = camera.capture();
    final busy = expectLater(
      camera.capture(),
      throwsA(isA<CameraException>().having((e) => e.code, 'code', 'busy')),
    );
    final interrupted = expectLater(
      pending,
      throwsA(
        isA<CameraException>().having((e) => e.code, 'code', 'disconnected'),
      ),
    );
    await camera.disconnect();
    await Future.wait([busy, interrupted]);
    await connect();
    expect(await camera.listPhotos(), hasLength(3));
  });

  test(
    'failed and cancelled transfers can restart without changing the card',
    () async {
      await connect();
      final photo = (await camera.listPhotos()).first;
      camera.failNextDownload();
      final failed = StreamIterator(camera.download(photo));
      expect(await failed.moveNext(), isTrue);
      expect(failed.current.length, lessThan(photo.byteLength));
      await expectLater(
        failed.moveNext(),
        throwsA(
          isA<CameraException>().having((e) => e.code, 'code', 'transfer'),
        ),
      );
      await failed.cancel();

      final cancelled = StreamIterator(camera.download(photo));
      expect(await cancelled.moveNext(), isTrue);
      await cancelled.cancel();

      final downloaded = BytesBuilder();
      await camera.download(photo).forEach(downloaded.add);
      expect(downloaded.length, photo.byteLength);
      expect(
        downloaded.takeBytes(),
        orderedEquals(await camera.preview(photo)),
      );
      expect(await camera.listPhotos(), hasLength(3));
    },
  );

  test('a reconnect cannot resume a stream from the old session', () async {
    await connect();
    final original = (await camera.listPhotos()).first;
    final transfer = StreamIterator(camera.download(original));
    expect(await transfer.moveNext(), isTrue);
    await camera.disconnect();
    await connect();
    await expectLater(
      transfer.moveNext(),
      throwsA(
        isA<CameraException>().having((e) => e.code, 'code', 'disconnected'),
      ),
    );
    await transfer.cancel();
  });

  test(
    'all samples and thumbnails decode, and new originals carry the shoot time',
    () async {
      await connect();
      await camera.capture();
      final photos = await camera.listPhotos();
      for (final photo in photos) {
        final original = await camera.preview(photo);
        final thumb = await camera.preview(photo, thumbnail: true);
        expect(original.length, photo.byteLength);
        expect(thumb.length, lessThan(original.length));
        for (final sample in [(original, 1536), (thumb, 360)]) {
          final codec = await ui.instantiateImageCodec(sample.$1);
          final frame = await codec.getNextFrame();
          expect(frame.image.width, sample.$2);
          frame.image.dispose();
          codec.dispose();
        }
      }
      final bytes = await camera.preview(photos.first);
      expect(_originalDate(bytes), '2025:06:15 09:03:00');
    },
  );
}

/// Read the standard EXIF IFD pointer and DateTimeOriginal ASCII value.
String _originalDate(Uint8List jpeg) {
  expect(jpeg.take(4), [0xff, 0xd8, 0xff, 0xe1]);
  expect(ascii.decode(jpeg.sublist(6, 12)), 'Exif\x00\x00');
  final tiff = ByteData.sublistView(jpeg, 12);
  final ifdEntry = tiff.getUint32(4) + 2;
  expect(tiff.getUint16(ifdEntry), 0x8769);
  final dateEntry = tiff.getUint32(ifdEntry + 8) + 2;
  expect(tiff.getUint16(dateEntry), 0x9003);
  final offset = 12 + tiff.getUint32(dateEntry + 8);
  final count = tiff.getUint32(dateEntry + 4);
  expect(jpeg[offset + count - 1], 0);
  return ascii.decode(jpeg.sublist(offset, offset + count - 1));
}
