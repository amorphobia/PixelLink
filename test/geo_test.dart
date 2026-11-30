import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixellink/geo/gpx.dart';

String point(
  String stamp, {
  String lat = '30',
  String lon = '120',
  String? ele,
}) =>
    '<trkpt lat="$lat" lon="$lon">${ele == null ? '' : '<ele>$ele</ele>'}'
    '<time>$stamp</time></trkpt>';

String gpx(List<String> segments) =>
    '<gpx><trk>${segments.map((s) => '<trkseg>$s</trkseg>').join()}</trk></gpx>';

const atStart = '2025-06-15T01:00:00Z';
const atEnd = '2025-06-15T01:02:00Z';
final mid = DateTime.utc(2025, 6, 15, 1, 1);

void main() {
  test('reads bundled sample and matches deterministic camera wall times', () {
    final track = parseGpx(File('assets/tracks/demo.gpx').readAsStringSync());
    expect(track.segments.length, 2);
    expect(track.pointCount, 6);
    final offset = parseUtcOffset('+08:00');
    GeoMatch at(String time) =>
        matchTime(track, exifTimeToUtc('2025:06:15 $time', utcOffset: offset));
    expect(at('09:00:00').kind, MatchKind.exact);
    final result = at('09:01:00');
    expect(result.kind, MatchKind.interpolated);
    expect(result.point!.latitude, closeTo(31.2105, 0.0000001));
    expect(result.point!.longitude, closeTo(121.411, 0.0000001));
    expect(result.point!.elevation, 7);
    expect(at('09:02:00').kind, MatchKind.exact);
    expect(at('09:09:00').kind, MatchKind.gap);
    expect(at('09:15:00').kind, MatchKind.outside);
  });

  test('uses only GPX namespace children and honors fractional zone times', () {
    const source = '''
      <p:gpx xmlns:p="http://www.topografix.com/GPX/1/1" xmlns:x="urn:test">
        <p:trk><p:trkseg><p:trkpt lat="-15" lon="130">
          <x:time>junk</x:time><p:time>2025-06-15T06:45:00.250+05:45</p:time>
        </p:trkpt></p:trkseg></p:trk>
      </p:gpx>''';
    final track = parseGpx(source);
    expect(track.start, DateTime.utc(2025, 6, 15, 1, 0, 0, 250));
    expect(track.segments.single.single.elevation, isNull);
  });

  test('camera offset and fast/slow correction can cross midnight', () {
    expect(
      exifTimeToUtc(
        '2025:06:15 23:59:30',
        utcOffset: parseUtcOffset('-03:30'),
        cameraFastBy: const Duration(seconds: -30),
      ),
      DateTime.utc(2025, 6, 16, 3, 30),
    );
    expect(
      exifTimeToUtc(
        '2025:06:15 00:00:10',
        utcOffset: Duration.zero,
        cameraFastBy: const Duration(seconds: 20),
      ),
      DateTime.utc(2025, 6, 14, 23, 59, 50),
    );
  });

  test('rejects invalid calendar times, absent zone and coordinates', () {
    for (final stamp in [
      '2025-02-30T01:00:00Z',
      '2025-06-15T01:00:00',
      '2025-06-15T25:00:00Z',
      '2025-06-15T01:00:00+01:66',
    ]) {
      expect(() => parseGpx(gpx([point(stamp)])), throwsFormatException);
    }
    for (final lat in ['91', 'NaN', 'Infinity', '']) {
      expect(
        () => parseGpx(gpx([point(atStart, lat: lat)])),
        throwsFormatException,
      );
    }
    expect(
      () => exifTimeToUtc('2025:04:31 12:00:00', utcOffset: Duration.zero),
      throwsFormatException,
    );
    expect(() => parseUtcOffset('+14:30'), throwsFormatException);
  });

  test('rejects malformed or non-track documents', () {
    for (final source in [
      '<gpx><trk>',
      '<xml/>',
      '<gpx/>',
      '<!DOCTYPE gpx><gpx/>',
      '<gpx xmlns="urn:other"><trk/></gpx>',
    ]) {
      expect(() => parseGpx(source), throwsFormatException);
    }
  });

  test(
    'never interpolates across untimed points, segment breaks or long gaps',
    () {
      final a = point(atStart);
      final b = point(atEnd);
      for (final source in [
        gpx([a, b]),
        gpx(['$a<trkpt lat="30" lon="120"/>$b']),
        gpx(['$a${point('2025-06-15T01:05:01Z')}']),
      ]) {
        final result = matchTime(parseGpx(source), mid);
        expect(result.kind, MatchKind.gap);
        expect(result.point, isNull);
      }
      final short = parseGpx(gpx(['$a${point('2025-06-15T01:05:00Z')}']));
      expect(matchTime(short, mid).kind, MatchKind.interpolated);
    },
  );

  test('conflicting segments and a camera clock reset require review', () {
    final segment = '${point(atStart)}${point(atEnd)}';
    for (final source in [
      gpx([segment, segment]),
      gpx(['$segment$segment']),
    ]) {
      final result = matchTime(parseGpx(source), mid);
      expect(result.kind, MatchKind.ambiguous);
      expect(result.point, isNull);
    }
  });

  test('uses short arc near the antimeridian and preserves unknown altitude', () {
    final track = parseGpx(
      gpx([
        '${point(atStart, lon: '179.5', ele: '100')}${point(atEnd, lon: '-179.5')}',
      ]),
    );
    final result = matchTime(track, mid);
    expect(result.point!.longitude.abs(), closeTo(180, 0.00001));
    expect(result.point!.elevation, isNull);
  });
}
