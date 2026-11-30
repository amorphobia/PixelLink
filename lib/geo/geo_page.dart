import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'gpx.dart';

class GeoPhoto {
  const GeoPhoto({required this.name, required this.dateTimeOriginal});

  factory GeoPhoto.fromWallTime({
    required String name,
    required DateTime wallTime,
  }) {
    String two(int n) => n.toString().padLeft(2, '0');
    return GeoPhoto(
      name: name,
      dateTimeOriginal:
          '${wallTime.year.toString().padLeft(4, '0')}:'
          '${two(wallTime.month)}:${two(wallTime.day)} '
          '${two(wallTime.hour)}:${two(wallTime.minute)}:${two(wallTime.second)}',
    );
  }

  final String name;
  final String dateTimeOriginal;
}

class GeoPage extends StatefulWidget {
  const GeoPage({super.key, required this.photos});
  final List<GeoPhoto> photos;

  @override
  State<GeoPage> createState() => _GeoPageState();
}

class _GeoPageState extends State<GeoPage> {
  GpxTrack? _track;
  String _name = '';
  String _offset = '+08:00';
  String _fastSeconds = '0';
  String? _loadError;
  bool _loading = false;

  Future<void> _load({required bool sample}) async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      late final String text;
      late final String name;
      if (sample) {
        text = await rootBundle.loadString('assets/tracks/demo.gpx');
        name = '示例轨迹 · demo.gpx';
      } else {
        // GPX document providers use different MIME types / UTIs. Read the
        // selected document and validate its GPX contents on every platform.
        final file = await openFile();
        if (file == null) return;
        if (await file.length() > maxGpxBytes) {
          throw const FormatException('轨迹文件超过 4 MiB');
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in file.openRead()) {
          if (bytes.length + chunk.length > maxGpxBytes) {
            throw const FormatException('轨迹文件超过 4 MiB');
          }
          bytes.add(chunk);
        }
        text = utf8.decode(bytes.takeBytes());
        name = file.name;
      }
      final track = await compute(parseGpx, text);
      if (mounted) {
        setState(() {
          _track = track;
          _name = name;
        });
      }
    } on FormatException catch (error) {
      if (mounted) setState(() => _loadError = error.message);
    } catch (error) {
      if (mounted) setState(() => _loadError = '无法读取轨迹文件（$error）');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final track = _track;
    Duration? offset;
    String? offsetError;
    try {
      offset = parseUtcOffset(_offset);
    } on FormatException catch (error) {
      offsetError = error.message;
    }
    final seconds = int.tryParse(_fastSeconds.trim());
    final fastBy = seconds != null && seconds.abs() <= 86400
        ? Duration(seconds: seconds)
        : null;
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              icon: const Icon(Icons.folder_open),
              label: const Text('导入 GPX'),
              onPressed: _loading ? null : () => _load(sample: false),
            ),
            OutlinedButton.icon(
              icon: const Icon(Icons.route_outlined),
              label: const Text('使用示例轨迹'),
              onPressed: _loading ? null : () => _load(sample: true),
            ),
          ],
        ),
        if (_loading) const LinearProgressIndicator(),
        if (_loadError != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(
              _loadError!,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
        const SizedBox(height: 20),
        if (track == null)
          const Text('选择带时间的 GPX 轨迹，或使用与模拟相机拍摄时间对应的示例。')
        else ...[
          Text(_name, style: theme.textTheme.titleMedium),
          Text('${track.pointCount} 个定位点 · ${track.segments.length} 段'),
          Text('${_utcLabel(track.start)} — ${_utcLabel(track.end)}'),
          const SizedBox(height: 24),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              SizedBox(
                width: 220,
                child: TextFormField(
                  initialValue: _offset,
                  decoration: InputDecoration(
                    labelText: '相机拍摄时区（UTC 偏移）',
                    hintText: '+08:00',
                    errorText: offsetError,
                    errorMaxLines: 2,
                  ),
                  onChanged: (value) => setState(() => _offset = value),
                ),
              ),
              SizedBox(
                width: 220,
                child: TextFormField(
                  initialValue: _fastSeconds,
                  keyboardType: const TextInputType.numberWithOptions(
                    signed: true,
                  ),
                  decoration: InputDecoration(
                    labelText: '相机快了几秒',
                    helperText: '慢 30 秒填 -30',
                    errorText: fastBy != null ? null : '请输入 ±86400 以内的整数',
                  ),
                  onChanged: (value) => setState(() => _fastSeconds = value),
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          Text('照片位置预览', style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          const Text('本次会话内预览。仅在同段相邻定位点相距 5 分钟以内时插值。'),
          if (widget.photos.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 12),
              child: Text('连接模拟相机后，可在此查看每张照片的匹配结果。'),
            ),
          if (offset != null && fastBy != null)
            for (final photo in widget.photos)
              _MatchTile(
                photo: photo,
                track: track,
                offset: offset,
                fastBy: fastBy,
              ),
        ],
      ],
    );
  }
}

String _utcLabel(DateTime value) =>
    '${value.toUtc().toIso8601String().substring(0, 19).replaceFirst('T', ' ')} UTC';

class _MatchTile extends StatelessWidget {
  const _MatchTile({
    required this.photo,
    required this.track,
    required this.offset,
    required this.fastBy,
  });
  final GeoPhoto photo;
  final GpxTrack track;
  final Duration offset;
  final Duration fastBy;

  @override
  Widget build(BuildContext context) {
    late final GeoMatch result;
    try {
      final utc = exifTimeToUtc(
        photo.dateTimeOriginal,
        utcOffset: offset,
        cameraFastBy: fastBy,
      );
      result = matchTime(track, utc);
    } on FormatException {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.schedule),
        title: Text(photo.name),
        subtitle: const Text('未匹配 · 拍摄时间无效'),
      );
    }
    final label = switch (result.kind) {
      MatchKind.exact => '定位点匹配',
      MatchKind.interpolated => '插值匹配',
      MatchKind.gap => '需确认 · 轨迹记录中断',
      MatchKind.ambiguous => '需确认 · 多段轨迹覆盖此时刻',
      MatchKind.outside => '未匹配 · 超出轨迹时间范围',
    };
    final point = result.point;
    final coords = point == null
        ? ''
        : '\n纬度 ${point.latitude.toStringAsFixed(5)}  '
              '经度 ${point.longitude.toStringAsFixed(5)}'
              '${point.elevation == null ? '' : '  海拔 ${point.elevation!.toStringAsFixed(1)} m'}';
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        point == null ? Icons.location_searching : Icons.place_outlined,
      ),
      title: Text(photo.name),
      subtitle: Text('$label · ${photo.dateTimeOriginal}$coords'),
    );
  }
}
