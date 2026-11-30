import 'dart:typed_data';

/// Inserts DateTimeOriginal into our own metadata-free JPEG fixtures. Called
/// only by the simulator. No camera file is ever passed to this function.
Uint8List makeMockOriginal(Uint8List fixture, DateTime wallTime) {
  if (fixture.length < 4 || fixture[0] != 0xff || fixture[1] != 0xd8) {
    throw const FormatException('Invalid JPEG fixture');
  }
  String two(int n) => n.toString().padLeft(2, '0');
  final date =
      '${wallTime.year.toString().padLeft(4, '0')}:${two(wallTime.month)}:'
      '${two(wallTime.day)} ${two(wallTime.hour)}:${two(wallTime.minute)}:'
      '${two(wallTime.second)}';
  final original = Uint8List(fixture.length + mockExifSegmentLength);
  original.setRange(0, 2, fixture);
  final segment = Uint8List.sublistView(original, 2, 2 + mockExifSegmentLength);
  // APP1 length includes its length field and excludes its marker.
  final view = ByteData.sublistView(segment);
  view.setUint16(0, 0xffe1);
  view.setUint16(2, mockExifSegmentLength - 2);
  segment.setAll(4, 'Exif\x00\x00'.codeUnits);
  final tiff = ByteData.sublistView(segment, 10);
  tiff.setUint16(0, 0x4d4d); // big endian
  tiff.setUint16(2, 42);
  tiff.setUint32(4, 8); // IFD0
  tiff.setUint16(8, 1);
  tiff.setUint16(10, 0x8769); // ExifIFDPointer
  tiff.setUint16(12, 4); // LONG
  tiff.setUint32(14, 1);
  tiff.setUint32(18, 26); // offset of EXIF IFD
  tiff.setUint16(26, 1);
  tiff.setUint16(28, 0x9003); // DateTimeOriginal
  tiff.setUint16(30, 2); // ASCII
  tiff.setUint32(32, 20);
  tiff.setUint32(36, 44); // offset of null-terminated date
  segment.setAll(10 + 44, date.codeUnits);
  original.setRange(2 + mockExifSegmentLength, original.length, fixture, 2);
  return original;
}

const int mockExifSegmentLength = 74;
