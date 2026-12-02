import 'dart:typed_data';

enum CameraCapability {
  capture,
  liveView,
  browse,
  preview,
  download,
  photoEvents,
}

enum CameraFormat { jpeg, cr2 }

enum CameraEventKind {
  connected,
  disconnected,
  photoAdded,
  liveViewStarted,
  liveViewStopped,
  catalogChanged,
  diagnostic,
  error,
}

class CameraDevice {
  const CameraDevice({
    required this.id,
    required this.model,
    required this.isMock,
    required this.capabilities,
    this.reconnectable = false,
    this.vendorId,
    this.productId,
  });

  final String id;
  final String model;
  final bool isMock;
  final Set<CameraCapability> capabilities;
  final bool reconnectable;
  final int? vendorId;
  final int? productId;
  bool get supportsCanonBodyShutter =>
      !isMock && vendorId == 0x04a9 && productId == 0x3218;
}

class CameraPhoto {
  const CameraPhoto({
    required this.id,
    required this.name,
    required this.format,
    required this.capturedAt,
    required this.byteLength,
    this.cameraFileDate,
    this.fromCanonObject = false,
    this.byteLengthKnown = true,
  });

  /// Identifies a card object; a hardware backend may scope it to one session.
  final String id;
  final String name;
  final CameraFormat format;

  /// EXIF wall-clock components held in a UTC DateTime to avoid host timezone
  /// conversions. Apply the camera's chosen UTC offset before matching a GPX.
  final DateTime? capturedAt;

  /// The camera framework's file date, when available. This is not EXIF time.
  final DateTime? cameraFileDate;
  final int byteLength;
  final bool byteLengthKnown;

  /// The camera identified this file before ImageCaptureCore listed it.
  final bool fromCanonObject;
}

class CameraEvent {
  const CameraEvent(this.kind, this.message, {this.photo});

  final CameraEventKind kind;
  final String message;
  final CameraPhoto? photo;
}

class CameraException implements Exception {
  const CameraException(this.code, this.message, {this.cleanupRequired});

  final String code;
  final String message;
  final bool? cleanupRequired;

  @override
  String toString() => message;
}

/// File identifiers are opaque to consumers. There is no operation that
/// deletes a card original or overwrites its metadata.
abstract interface class CameraBackend {
  CameraDevice? get device;
  bool get connected;
  bool get liveViewActive;
  Stream<CameraEvent> get events;

  /// Broadcast of independent, bounded JPEG previews for this prototype.
  /// A hardware backend can add a native texture for high-frame-rate output.
  Stream<Uint8List> get frames;

  Future<List<CameraDevice>> discover();
  Future<void> connect(CameraDevice device);
  Future<void> disconnect();
  Future<void> capture();
  Future<void> startLiveView();

  /// Complete after stopping the frame source and releasing Live View.
  Future<void> stopLiveView();

  /// Return card contents, newest first.
  Future<List<CameraPhoto>> listPhotos();
  Future<Uint8List> preview(CameraPhoto photo, {bool thumbnail = false});

  /// Returns original bytes in order. Cancelling the subscription cancels
  /// the transfer. Retry starts a fresh stream at offset zero.
  Stream<Uint8List> download(CameraPhoto photo);
  Future<void> dispose();
}
