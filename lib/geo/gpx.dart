import 'package:xml/xml.dart';

const maxGpxBytes = 4 * 1024 * 1024;
const maxInterpolationGap = Duration(minutes: 5);

class TrackPoint {
  const TrackPoint(this.time, this.latitude, this.longitude, this.elevation);

  final DateTime time;
  final double latitude;
  final double longitude;
  final double? elevation;
}

class GpxTrack {
  GpxTrack._(List<List<TrackPoint>> parts)
    : segments = List.unmodifiable(parts.map(List<TrackPoint>.unmodifiable)),
      pointCount = parts.fold(0, (sum, part) => sum + part.length),
      start = parts.map((part) => part.first.time).reduce(_earlier),
      end = parts.map((part) => part.last.time).reduce(_later);

  final List<List<TrackPoint>> segments;
  final int pointCount;
  final DateTime start;
  final DateTime end;

  static DateTime _earlier(DateTime a, DateTime b) => a.isBefore(b) ? a : b;
  static DateTime _later(DateTime a, DateTime b) => a.isAfter(b) ? a : b;
}

Iterable<XmlElement> _children(XmlElement element, String name) =>
    element.childElements.where(
      (child) =>
          child.name.local == name &&
          child.name.namespaceUri == element.name.namespaceUri,
    );

double _number(String? raw, String label) {
  final value = double.tryParse(raw?.trim() ?? '');
  if (value == null || !value.isFinite) {
    throw FormatException('无效的轨迹点$label');
  }
  return value;
}

final _isoTime = RegExp(
  r'^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.\d+)?(Z|[+-]\d\d:\d\d)$',
);
final _exifTime = RegExp(r'^(\d{4}):(\d\d):(\d\d) (\d\d):(\d\d):(\d\d)$');

// DateTime normalizes out-of-range values (such as February 30) by default.
DateTime _calendarTime(RegExpMatch match) {
  int field(int i) => int.parse(match.group(i)!);
  final value = DateTime.utc(
    field(1),
    field(2),
    field(3),
    field(4),
    field(5),
    field(6),
  );
  if (value.month != field(2) ||
      value.day != field(3) ||
      value.hour != field(4) ||
      value.minute != field(5) ||
      value.second != field(6)) {
    throw const FormatException('日期或时间超出范围');
  }
  return value;
}

/// A signed UTC offset, independent of the phone's time zone and DST.
Duration parseUtcOffset(String text) {
  final match = RegExp(r'^([+-])(\d\d):(\d\d)$').firstMatch(text.trim());
  if (match == null) {
    throw const FormatException('时区请填写为 +08:00 或 -05:00');
  }
  final hours = int.parse(match.group(2)!);
  final minutes = int.parse(match.group(3)!);
  if (hours > 14 || minutes > 59 || (hours == 14 && minutes != 0)) {
    throw const FormatException('UTC 偏移应在 -14:00 至 +14:00 之间');
  }
  final value = Duration(hours: hours, minutes: minutes);
  return match.group(1) == '-' ? -value : value;
}

DateTime _trackTime(String value) {
  final match = _isoTime.firstMatch(value);
  if (match == null) {
    throw const FormatException('轨迹时间须包含日期、时间和 UTC 偏移');
  }
  _calendarTime(match);
  if (match.group(7) != 'Z') parseUtcOffset(match.group(7)!);
  return DateTime.parse(value).toUtc();
}

/// Each returned segment is strictly time-ordered. A clock reset or a point
/// without time breaks continuity, just as an explicit GPX segment break does.
GpxTrack parseGpx(String source) {
  if (source.length > maxGpxBytes) {
    throw const FormatException('轨迹文件超过 4 MiB');
  }
  if (source.contains('<!DOCTYPE')) {
    throw const FormatException('GPX 文件包含不支持的文档类型声明');
  }
  late final XmlElement root;
  try {
    root = XmlDocument.parse(source).rootElement;
  } on XmlException {
    throw const FormatException('GPX XML 格式无效');
  }
  const supportedNamespaces = {
    null,
    'http://www.topografix.com/GPX/1/0',
    'http://www.topografix.com/GPX/1/1',
  };
  if (root.name.local != 'gpx' ||
      !supportedNamespaces.contains(root.name.namespaceUri)) {
    throw const FormatException('请选择 GPX 轨迹文件');
  }
  final parts = <List<TrackPoint>>[];
  for (final track in _children(root, 'trk')) {
    for (final segment in _children(track, 'trkseg')) {
      var part = <TrackPoint>[];
      for (final element in _children(segment, 'trkpt')) {
        final stamp = _children(element, 'time').firstOrNull?.innerText.trim();
        if (stamp == null || stamp.isEmpty) {
          if (part.isNotEmpty) parts.add(part);
          part = [];
          continue;
        }
        final time = _trackTime(stamp);
        final lat = _number(element.getAttribute('lat'), '纬度');
        final lon = _number(element.getAttribute('lon'), '经度');
        if (lat.abs() > 90 || lon.abs() > 180) {
          throw const FormatException('轨迹点经纬度超出范围');
        }
        final ele = _children(element, 'ele').firstOrNull;
        if (part.isNotEmpty && !time.isAfter(part.last.time)) {
          parts.add(part);
          part = [];
        }
        part.add(
          TrackPoint(
            time,
            lat,
            lon,
            ele == null ? null : _number(ele.innerText, '海拔'),
          ),
        );
      }
      if (part.isNotEmpty) parts.add(part);
    }
  }
  if (parts.isEmpty) throw const FormatException('轨迹没有带时间的 trkpt 点');
  return GpxTrack._(parts);
}

/// Positive [cameraFastBy] means the camera clock was ahead of actual time.
DateTime exifTimeToUtc(
  String dateTimeOriginal, {
  required Duration utcOffset,
  Duration cameraFastBy = Duration.zero,
}) {
  final match = _exifTime.firstMatch(dateTimeOriginal.trim());
  if (match == null) throw const FormatException('无效的 EXIF DateTimeOriginal');
  return _calendarTime(match).subtract(utcOffset).subtract(cameraFastBy);
}

enum MatchKind { exact, interpolated, gap, ambiguous, outside }

class GeoMatch {
  const GeoMatch(this.kind, [this.point]);
  final MatchKind kind;
  final TrackPoint? point;
}

GeoMatch matchTime(
  GpxTrack track,
  DateTime time, {
  Duration maxGap = maxInterpolationGap,
}) {
  if (time.isBefore(track.start) || time.isAfter(track.end)) {
    return const GeoMatch(MatchKind.outside);
  }
  GeoMatch? found;
  for (final segment in track.segments) {
    if (time.isBefore(segment.first.time) || time.isAfter(segment.last.time)) {
      continue;
    }
    if (found != null) return const GeoMatch(MatchKind.ambiguous);
    // First point at or after time in this segment.
    var lo = 0;
    var hi = segment.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (segment[mid].time.isBefore(time)) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final right = segment[lo];
    if (right.time.isAtSameMomentAs(time)) {
      found = GeoMatch(MatchKind.exact, right);
      continue;
    }
    final left = segment[lo - 1];
    final span = right.time.difference(left.time);
    if (span > maxGap) {
      found = const GeoMatch(MatchKind.gap);
      continue;
    }
    final fraction =
        time.difference(left.time).inMicroseconds / span.inMicroseconds;
    double lerp(double a, double b) => a + (b - a) * fraction;
    // Follow the short arc when crossing the antimeridian.
    final lonDelta = (right.longitude - left.longitude + 180) % 360 - 180;
    final lon = (left.longitude + lonDelta * fraction + 180) % 360 - 180;
    final height = left.elevation == null || right.elevation == null
        ? null
        : lerp(left.elevation!, right.elevation!);
    found = GeoMatch(
      MatchKind.interpolated,
      TrackPoint(
        time.toUtc(),
        lerp(left.latitude, right.latitude),
        lon,
        height,
      ),
    );
  }
  return found ?? const GeoMatch(MatchKind.gap);
}
