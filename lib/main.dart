import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'app/camera_page.dart';
import 'app/library_page.dart';
import 'app/settings_page.dart';
import 'app/workspace.dart';
import 'camera/camera.dart';
import 'geo/geo_page.dart';

void main() => runApp(const PixelLinkApp());

class PixelLinkApp extends StatefulWidget {
  const PixelLinkApp({super.key, this.workspace, this.createUsb});
  final Workspace? workspace;
  final IosCameraBackend Function()? createUsb;

  @override
  State<PixelLinkApp> createState() => _PixelLinkAppState();
}

class _PixelLinkAppState extends State<PixelLinkApp>
    with WidgetsBindingObserver {
  late Workspace _workspace;
  bool _changingSource = false;
  bool get _hasUsb => Platform.isIOS || widget.createUsb != null;
  int _page = 0;
  bool _foreground = true;

  static const _tabs = ['相机', '照片', '地理标记', '设置'];
  static const _titles = ['拍摄工作台', '照片浏览', '地理标记', '设置与诊断'];
  static const _icons = [
    Icons.camera_alt_outlined,
    Icons.photo_library_outlined,
    Icons.route_outlined,
    Icons.tune,
  ];

  @override
  void initState() {
    super.initState();
    _workspace = widget.workspace ?? _newWorkspace(usb: _hasUsb);
    WidgetsBinding.instance.addObserver(this);
  }

  Workspace _newWorkspace({required bool usb}) => Workspace(
    usb ? (widget.createUsb ?? IosCameraBackend.new)() : MockCameraBackend(),
  );

  Future<void> _switchSource(bool usb) async {
    if (!_hasUsb ||
        _changingSource ||
        _workspace.importing ||
        _workspace.disconnecting ||
        _workspace.hasTetherOperation ||
        usb == _workspace.isUsb) {
      return;
    }
    final previous = _workspace;
    final owned = previous != widget.workspace;
    final releasing = previous.close();
    setState(() {
      _changingSource = true;
      _workspace = _newWorkspace(usb: usb);
      _workspace.logs.insertAll(0, previous.logs);
      if (_workspace.logs.length > 300) _workspace.logs.removeAt(0);
    });
    _updateLivePermission();
    try {
      await releasing;
    } catch (e) {
      _workspace.log('结束 ${previous.sourceLabel} 会话失败 · $e');
    } finally {
      if (owned) previous.dispose();
      if (mounted) setState(() => _changingSource = false);
    }
  }

  void _updateLivePermission() {
    unawaited(_workspace.allowLiveView(_foreground && _page == 0));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _workspace.setForeground(_foreground);
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_workspace.stopBodyShutterExperiment(background: true));
    }
    _updateLivePermission();
  }

  void _selectPage(int index) {
    if (_page == index) return;
    setState(() => _page = index);
    _updateLivePermission();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (widget.workspace != _workspace) _workspace.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const paper = Color(0xfff6f7f2);
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xff315c45),
      surface: paper,
      primary: const Color(0xff28583f),
    );
    return MaterialApp(
      title: 'PixelLink',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: scheme,
        scaffoldBackgroundColor: paper,
        dividerColor: const Color(0xffd5dbd2),
        cardTheme: CardThemeData(
          color: const Color(0xfffcfdf9),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: Color(0xffd5dbd2)),
          ),
        ),
      ),
      home: LayoutBuilder(
        builder: (context, constraints) {
          final desktop =
              constraints.maxWidth >= 760 && constraints.maxHeight >= 490;
          final expandedNav = constraints.maxWidth >= 1100;
          return Scaffold(
            bottomNavigationBar: desktop
                ? null
                : NavigationBar(
                    selectedIndex: _page,
                    onDestinationSelected: _selectPage,
                    destinations: [
                      for (var i = 0; i < _tabs.length; i++)
                        NavigationDestination(
                          icon: Icon(_icons[i]),
                          label: _tabs[i],
                        ),
                    ],
                  ),
            body: SafeArea(
              child: Row(
                children: [
                  if (desktop) ...[
                    NavigationRail(
                      extended: expandedNav,
                      labelType: expandedNav
                          ? null
                          : NavigationRailLabelType.all,
                      minExtendedWidth: 172,
                      backgroundColor: const Color(0xffe9eee6),
                      selectedIndex: _page,
                      onDestinationSelected: _selectPage,
                      leading: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 20, 10, 24),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.center_focus_strong,
                              color: scheme.primary,
                            ),
                            if (expandedNav) ...[
                              const SizedBox(width: 8),
                              const Text(
                                'PixelLink',
                                style: TextStyle(
                                  fontSize: 21,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      destinations: [
                        for (var i = 0; i < _tabs.length; i++)
                          NavigationRailDestination(
                            icon: Icon(_icons[i]),
                            label: Text(_tabs[i]),
                          ),
                      ],
                    ),
                    const VerticalDivider(width: 1),
                  ],
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: desktop ? 28 : 16,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(height: desktop ? 28 : 14),
                          Wrap(
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 10,
                            runSpacing: 6,
                            children: [
                              Text(
                                _titles[_page],
                                style: Theme.of(context).textTheme.headlineSmall
                                    ?.copyWith(fontWeight: FontWeight.bold),
                              ),
                              Chip(
                                avatar: Icon(
                                  _workspace.isUsb
                                      ? Icons.usb
                                      : Icons.science_outlined,
                                  size: 16,
                                ),
                                visualDensity: VisualDensity.compact,
                                label: Text(
                                  _workspace.isUsb ? 'iOS USB' : '模拟模式',
                                ),
                              ),
                            ],
                          ),
                          const Divider(height: 26),
                          Expanded(
                            child: ListenableBuilder(
                              listenable: _workspace,
                              builder: (context, _) => IndexedStack(
                                key: ObjectKey(_workspace),
                                sizing: StackFit.expand,
                                index: _page,
                                children: [
                                  CameraPage(
                                    workspace: _workspace,
                                    showSourcePicker: _hasUsb,
                                    onSwitchSource:
                                        _changingSource ||
                                            _workspace.importing ||
                                            _workspace.disconnecting ||
                                            _workspace.hasTetherOperation
                                        ? null
                                        : _switchSource,
                                  ),
                                  LibraryPage(workspace: _workspace),
                                  GeoPage(
                                    photos: [
                                      for (final photo in _workspace.photos)
                                        if (photo.capturedAt
                                            case final capturedAt?)
                                          GeoPhoto.fromWallTime(
                                            name: photo.name,
                                            wallTime: capturedAt,
                                          ),
                                    ],
                                  ),
                                  SettingsPage(workspace: _workspace),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
