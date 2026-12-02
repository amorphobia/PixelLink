import 'package:material_ui/material_ui.dart';

import 'imported_page.dart';
import 'photo_view.dart';
import 'usb_session_panel.dart';
import 'workspace.dart';

class LibraryPage extends StatelessWidget {
  const LibraryPage({super.key, required this.workspace});
  final Workspace workspace;

  @override
  Widget build(BuildContext context) {
    final photos = workspace.photos;
    final selected = workspace.selected.length;
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                children: [
                  Text(
                    workspace.isUsb
                        ? workspace.catalogLoaded
                              ? '相机文件 · ${photos.length} 个'
                              : usbStatus(workspace)
                        : workspace.camera.connected
                        ? '模拟存储卡 · ${photos.length} 张照片'
                        : '连接模拟相机后，可以浏览和导入存储卡中的照片。',
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.folder_outlined),
                    label: Text(workspace.isUsb ? '本地已导入照片' : '已导入照片'),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (context) =>
                            ImportedPage(store: workspace.store),
                      ),
                    ),
                  ),
                ],
              ),
              if (workspace.isUsb && workspace.camera.connected) ...[
                if (workspace.catalogLoading) const LinearProgressIndicator(),
                if (workspace.catalogLoaded && photos.isEmpty)
                  const Text('未找到 JPEG 或 CR2 文件。'),
                if (workspace.error != null)
                  Text(
                    workspace.error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                TextButton.icon(
                  onPressed: workspace.catalogLoading || workspace.busy
                      ? null
                      : workspace.reloadCatalog,
                  icon: const Icon(Icons.refresh),
                  label: const Text('重新读取目录'),
                ),
              ],
              if (photos.isNotEmpty && workspace.canDownload) ...[
                const SizedBox(height: 12),
                Wrap(
                  spacing: 10,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.icon(
                      onPressed:
                          selected == 0 ||
                              !workspace.canDownload ||
                              workspace.importing ||
                              workspace.busy
                          ? null
                          : workspace.importSelected,
                      icon: const Icon(Icons.file_download_outlined),
                      label: Text(selected == 0 ? '导入所选' : '导入所选 ($selected)'),
                    ),
                    TextButton(
                      onPressed: workspace.importing
                          ? null
                          : workspace.selectAll,
                      child: Text(selected == photos.length ? '清除选择' : '全选'),
                    ),
                    if (workspace.importing)
                      TextButton(
                        onPressed: workspace.cancelling
                            ? null
                            : workspace.cancelImport,
                        child: Text(workspace.cancelling ? '取消中…' : '取消导入'),
                      ),
                  ],
                ),
              ],
              if (workspace.transferStatus.isNotEmpty) ...[
                const SizedBox(height: 12),
                if (workspace.importing)
                  LinearProgressIndicator(value: workspace.transferFraction),
                const SizedBox(height: 4),
                Text(
                  workspace.transferStatus,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (workspace.error != null)
                  Text(
                    workspace.error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
              const SizedBox(height: 16),
            ],
          ),
        ),
        if (workspace.isUsb)
          SliverList.builder(
            itemCount: photos.length,
            itemBuilder: (context, index) {
              final photo = photos[index];
              return ListTile(
                key: ValueKey(photo.id),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.insert_drive_file_outlined),
                title: Text(photo.name),
                subtitle: Text(
                  '${usbPhotoSource(photo)} · ${photo.format.name.toUpperCase()} · ${photoSize(photo)}\n${photoDate(photo)}',
                ),
                trailing: workspace.canPreview
                    ? const Icon(Icons.chevron_right)
                    : null,
                onTap: workspace.canPreview
                    ? () => openPhoto(context, workspace, photo)
                    : null,
              );
            },
          )
        else
          SliverGrid.builder(
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 275,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              mainAxisExtent: 190,
            ),
            itemCount: photos.length,
            itemBuilder: (context, index) {
              final photo = photos[index];
              final checked = workspace.selected.contains(photo.id);
              return Card.outlined(
                margin: EdgeInsets.zero,
                clipBehavior: Clip.antiAlias,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          GestureDetector(
                            onTap: () => openPhoto(context, workspace, photo),
                            child: PhotoImage(
                              key: ValueKey(photo.id),
                              camera: workspace.camera,
                              photo: photo,
                              thumbnail: true,
                              fit: BoxFit.cover,
                            ),
                          ),
                          if (workspace.canDownload)
                            Positioned(
                              top: 6,
                              left: 6,
                              child: Material(
                                color: Theme.of(context).colorScheme.surface,
                                borderRadius: BorderRadius.circular(8),
                                child: Checkbox(
                                  value: checked,
                                  semanticLabel: '选择 ${photo.name}',
                                  onChanged: workspace.importing
                                      ? null
                                      : (_) => workspace.toggleSelection(photo),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
                      child: Text(
                        photo.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 2, 10, 8),
                      child: Text(
                        '${photo.format.name.toUpperCase()} · ${photoSize(photo)}\n${photoDate(photo)}',
                        maxLines: 3,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 24)),
      ],
    );
  }
}
