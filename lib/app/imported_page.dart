import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'import_store.dart';

class ImportedPage extends StatefulWidget {
  const ImportedPage({super.key, required this.store});
  final ImportStore store;

  @override
  State<ImportedPage> createState() => _ImportedPageState();
}

class _ImportedPageState extends State<ImportedPage> {
  late Future<List<File>> _originals;

  @override
  void initState() {
    super.initState();
    _originals = widget.store.listOriginals();
  }

  void _reload() => setState(() => _originals = widget.store.listOriginals());

  void _open(File file) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => Scaffold(
          appBar: AppBar(title: Text(file.uri.pathSegments.last)),
          body: SizedBox.expand(
            child: ColoredBox(
              color: const Color(0xff111715),
              child: InteractiveViewer(
                maxScale: 8,
                child: Image.file(
                  file,
                  fit: BoxFit.contain,
                  errorBuilder: (context, error, stack) => const Center(
                    child: Text(
                      '无法解码本地图片',
                      style: TextStyle(color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('已导入照片'),
        actions: [
          IconButton(
            onPressed: _reload,
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: FutureBuilder<List<File>>(
          future: _originals,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(child: Text('无法读取导入目录 · ${snapshot.error}'));
            }
            final photos = snapshot.data;
            if (photos == null) {
              return const Center(child: CircularProgressIndicator());
            }
            if (photos.isEmpty) return const Center(child: Text('尚未导入照片'));
            return ListView.builder(
              itemCount: photos.length,
              itemBuilder: (context, index) {
                final file = photos[index];
                final name = file.uri.pathSegments.last;
                final jpeg = RegExp(
                  r'\.jpe?g$',
                  caseSensitive: false,
                ).hasMatch(name);
                return ListTile(
                  leading: SizedBox(
                    width: 70,
                    height: 48,
                    child: jpeg
                        ? Image.file(
                            file,
                            cacheWidth: 180,
                            fit: BoxFit.cover,
                            errorBuilder: (context, error, stack) =>
                                const Icon(Icons.broken_image_outlined),
                          )
                        : const Icon(Icons.insert_drive_file_outlined),
                  ),
                  title: Text(name),
                  subtitle: Text(jpeg ? '本地原件' : '本地原件 · 暂无预览'),
                  trailing: jpeg ? const Icon(Icons.chevron_right) : null,
                  onTap: jpeg ? () => _open(file) : null,
                );
              },
            );
          },
        ),
      ),
    );
  }
}
