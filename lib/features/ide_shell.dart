import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../app/ide_session.dart';
import '../workspace/explorer/file_indicators.dart';
import '../workspace/documents/document_service.dart';
import '../app/providers.dart';
import '../app/session_commands.dart';
import '../editor/widgets/code_editor.dart';
import '../editor/input/keyboard_mapping.dart';
import '../platform/reveal_path.dart';
import '../platform/file_drop.dart';
import '../core/filesystem/filesystem.dart';
import 'dialogs.dart';
import 'agent_dialog.dart';
import 'git_changes_dialog.dart';
import 'http_requests_dialog.dart';
import 'publish_project_dialog.dart';
import 'dock_view.dart';
import 'media_document_view.dart';
import 'markdown_document_view.dart';
import 'flutter_debug_panel.dart';
import '../core/flutter/flutter_runner.dart';
import '../core/projects/project_detection.dart';
import 'project_launch_bar.dart';
import 'new_file_dialog.dart';
import 'explorer_context_menu.dart';
import 'angular_preview.dart';

class IdeShell extends ConsumerStatefulWidget {
  const IdeShell({super.key});
  @override
  ConsumerState<IdeShell> createState() => _IdeShellState();
}

class _IdeShellState extends ConsumerState<IdeShell> {
  final _find = TextEditingController(), _replace = TextEditingController();
  late IdeSession session;
  VoidCallback? _stopFileDrops;
  int _sidebar = 0;
  bool get _android => defaultTargetPlatform == TargetPlatform.android;
  bool? _sideOpen;
  bool _toolsOpen = false;
  bool get _narrow => MediaQuery.sizeOf(context).width < 700;
  bool get _sideVisible =>
      !_android ||
      ((_sideOpen ?? !_narrow) &&
          !(_narrow && _toolsOpen) &&
          !session.layout.hidden.contains('explorer'));

  void _switchSide(int tab) {
    final show = !_sideVisible || _sidebar != tab;
    FocusManager.instance.primaryFocus?.unfocus();
    if (show && session.layout.hidden.contains('explorer')) {
      session.run('view.solutionExplorer');
    }
    setState(() {
      _sidebar = tab;
      _sideOpen = show;
      if (_narrow && show) _toolsOpen = false;
    });
  }

  Future<void> _mobileCommand(String id) async {
    if (id == 'view.solutionExplorer') {
      _switchSide(0);
      return;
    }
    final panel = id.split('.').last;
    if (id.startsWith('view.') &&
        const ['output', 'terminal', 'problems', 'debug'].contains(panel)) {
      if (session.layout.hidden.contains(panel)) await session.run(id);
      if (!mounted) return;
      setState(() {
        _toolsOpen = true;
        if (_narrow) _sideOpen = false;
      });
      await session.run('layout.activate', MapEntry('tools', panel));
      return;
    }
    if (id == 'layout.reset') {
      setState(() {
        _sideOpen = null;
        _toolsOpen = false;
      });
    }
    await session.run(id);
  }

  Widget _mobileBar() {
    final ru = Localizations.localeOf(context).languageCode == 'ru';
    Widget toggle(
      String title,
      IconData icon,
      bool selected,
      VoidCallback tap,
    ) => IconButton(
      tooltip: title,
      isSelected: selected,
      color: selected ? color('accent') : color('muted'),
      icon: Icon(icon, size: 20),
      onPressed: tap,
    );
    return Material(
      color: color('panel'),
      child: SizedBox(
        height: 48,
        child: Row(
          children: [
            MenuAnchor(
              builder: (_, controller, _) => IconButton(
                tooltip: ru ? 'Меню' : 'Menu',
                icon: const Icon(Icons.menu),
                onPressed: () =>
                    controller.isOpen ? controller.close() : controller.open(),
              ),
              menuChildren: [
                for (final group in _menuEntries)
                  SubmenuButton(
                    menuChildren: [
                      for (final id in group.value)
                        if (id == '—')
                          const Divider(height: 1)
                        else if (session.commands.isVisible(id))
                          MenuItemButton(
                            onPressed: session.commands.isEnabled(id)
                                ? () => _mobileCommand(id)
                                : null,
                            child: Text(
                              session.commands.commands
                                      .where((c) => c.id == id)
                                      .firstOrNull
                                      ?.title ??
                                  id,
                            ),
                          ),
                    ],
                    child: Text(group.key),
                  ),
                FutureBuilder<String>(
                  future: _appVersion,
                  builder: (_, v) => Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      'Tamtoot  ${v.data ?? "…"}',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ),
                ),
              ],
            ),
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                primary: false,
                child: Row(
                  children: [
                    toggle(
                      ru ? 'Панель проекта' : 'Project panel',
                      Icons.folder_outlined,
                      _sideVisible && _sidebar != 2,
                      () => _switchSide(_sidebar == 2 ? 0 : _sidebar),
                    ),
                    toggle(
                      ru ? 'Агент' : 'Agent',
                      Icons.smart_toy_outlined,
                      _sideVisible && _sidebar == 2,
                      () => _switchSide(2),
                    ),
                    toggle(
                      ru ? 'Нижняя панель' : 'Bottom panel',
                      Icons.web_asset_outlined,
                      _toolsOpen,
                      () {
                        FocusManager.instance.primaryFocus?.unfocus();
                        if (!_toolsOpen &&
                            [
                              'output',
                              'terminal',
                              'problems',
                              'debug',
                            ].every(session.layout.hidden.contains)) {
                          session.run('view.output');
                        }
                        setState(() {
                          _toolsOpen = !_toolsOpen;
                          if (_toolsOpen && _narrow) _sideOpen = false;
                        });
                      },
                    ),
                    action(Icons.save_outlined, 'Save', 'file.save'),
                    action(Icons.undo, 'Undo', 'editor.undo'),
                    action(Icons.redo, 'Redo', 'editor.redo'),
                    action(Icons.search, 'Commands', 'view.commands'),
                    action(Icons.note_add_outlined, 'New document', 'file.new'),
                    action(Icons.folder_open, 'Open file', 'file.open'),
                    if (!kIsWeb)
                      action(
                        Icons.dns_outlined,
                        'SSH connections',
                        'ssh.connections',
                      ),
                    action(
                      session.theme.dark
                          ? Icons.light_mode_outlined
                          : Icons.dark_mode_outlined,
                      'Switch theme',
                      'view.theme',
                    ),
                  ],
                ),
              ),
            ),
            if (!_narrow) Expanded(child: _pathBar()),
          ],
        ),
      ),
    );
  }

  late final Future<String> _appVersion = _loadAppVersion();

  Future<String> _loadAppVersion() async {
    const buildVersion = String.fromEnvironment('TAMTOOT_BUILD_VERSION');
    if (buildVersion.isNotEmpty) return buildVersion;
    try {
      final manifest = await rootBundle.loadString('pubspec.yaml');
      final match = RegExp(
        r'^version:[ \t]*([^\r\n#]+)',
        multiLine: true,
      ).firstMatch(manifest);
      final version = match?.group(1)?.trim().replaceAll(RegExp('["\']'), '');
      return version == null || version.isEmpty
          ? 'Version unavailable'
          : version;
    } catch (_) {
      return 'Version unavailable';
    }
  }

  @override
  void initState() {
    super.initState();
    session = ref.read(sessionProvider);
    // Always ensure commands exist — hot reload can leave an older set.
    registerSessionCommands(session, ShellActions(() => context, session));
    _stopFileDrops = FileDropService.listen((paths) {
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return false;
      unawaited(_openDroppedFiles(paths));
      return true;
    });
  }

  Future<void> _openDroppedFiles(List<String> paths) async {
    for (final path in paths) {
      if (!mounted) return;
      try {
        final uri = Uri.file(
          path,
          windows: defaultTargetPlatform == TargetPlatform.windows,
        );
        if (!uri.hasScheme || uri.pathSegments.isEmpty) continue;
        await session.run(
          'file.openEntry',
          FileEntry(uri, uri.pathSegments.last),
        );
      } catch (error) {
        session.log('Could not open dropped file $path: $error', error: true);
      }
    }
  }

  @override
  void dispose() {
    _stopFileDrops?.call();
    _find.dispose();
    _replace.dispose();
    super.dispose();
  }

  Color color(String token) => Color(session.theme.color(token));
  Widget action(IconData icon, String tooltip, String command) => IconButton(
    tooltip: tooltip,
    onPressed: session.commands.isEnabled(command)
        ? () => session.run(command)
        : null,
    icon: Icon(icon, size: 18),
    visualDensity: VisualDensity.compact,
  );
  @override
  Widget build(BuildContext context) {
    ref.watch(sessionChangesProvider);
    // Safe with registerIfAbsent: picks up newly added commands after hot reload.
    registerSessionCommands(session, ShellActions(() => context, session));
    final systemPadding = MediaQuery.paddingOf(context);
    // Tablet window managers can include an external caption bar in the top
    // inset even though the Flutter surface already starts below that bar.
    final topPadding = systemPadding.top > 32 ? 0.0 : systemPadding.top;
    final shell = Focus(
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        // Native text inputs in dialogs/find retain their own editing shortcuts.
        if (FocusManager.instance.primaryFocus?.context
                ?.findAncestorStateOfType<EditableTextState>() !=
            null) {
          return KeyEventResult.ignored;
        }
        final chord = keyChord(event);
        final command = session.keys.resolve(chord);
        if (command == null || !chord.contains('+')) {
          return KeyEventResult.ignored;
        }
        session.run(command);
        return KeyEventResult.handled;
      },
      child: PopScope(
        canPop:
            session.documents.active == null &&
            !(_android && (_toolsOpen || (_narrow && _sideVisible))),
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (_android && _toolsOpen) {
            setState(() => _toolsOpen = false);
          } else if (_android && _narrow && _sideVisible) {
            _switchSide(_sidebar);
          } else {
            session.run('file.close');
          }
        },
        child: Scaffold(
          // Some tablet window managers report their whole caption area as a
          // safe inset even though Flutter already starts below it.
          body: Padding(
            padding: EdgeInsets.only(
              left: _android ? systemPadding.left : 0,
              right: _android ? systemPadding.right : 0,
              top: topPadding,
              bottom: systemPadding.bottom,
            ),
            child: Column(
              children: [
                if (_android)
                  _mobileBar()
                else ...[
                  if (!_nativeMenu) _menu(),
                  _toolbar(),
                ],
                Expanded(
                  child: DockView(
                    session: session,
                    node: session.layout.root,
                    mobile: _android
                        ? (
                            side: _sideVisible,
                            tools: _toolsOpen,
                            narrow: _narrow,
                          )
                        : null,
                    documents: (_) => _documents(),
                    panel: _panel,
                  ),
                ),
                if (!_android || MediaQuery.viewInsetsOf(context).bottom == 0)
                  _status(),
              ],
            ),
          ),
        ),
      ),
    );
    return _nativeMenu
        ? PlatformMenuBar(menus: _platformMenus(), child: shell)
        : shell;
  }

  // One menu definition feeds both the native macOS and in-window menus.
  static const _menus = <String, List<String>>{
    'File': [
      'file.new',
      'file.open',
      '—',
      'workspace.newProject',
      'workspace.open',
      'workspace.addFolder',
      'workspace.openProject',
      'git.clone',
      '—',
      'file.save',
      'file.saveAs',
      'file.saveAll',
      'file.close',
    ],
    'Edit': [
      'editor.undo',
      'editor.redo',
      'editor.copy',
      'editor.cut',
      'editor.paste',
      'editor.toggleComment',
      'editor.flutter.wrapPadding',
      'editor.flutter.wrapCenter',
      'editor.flutter.wrapExpanded',
      'editor.flutter.wrapColumn',
      'editor.flutter.wrapRow',
      'editor.flutter.unwrap',
      'editor.find',
      'workspace.search',
      'editor.replace',
    ],
    'View': [
      'view.solutionExplorer',
      'view.problems',
      'view.output',
      'view.terminal',
      'view.debug',
      'view.theme',
      'layout.reset',
      'view.commands',
    ],
    'Run': [
      'project.run',
      'project.detect',
      'dotnet.run',
      'dotnet.watch',
      'dotnet.stop',
      '—',
      'flutter.run',
      'flutter.debug',
      'flutter.stop',
      '—',
      'flutter.hotReload',
      'flutter.hotRestart',
      '—',
      'flutter.breakpoint',
      'flutter.pause',
      'flutter.continue',
      'flutter.next',
      'flutter.stepIn',
      'flutter.stepOut',
    ],
    'Git': ['git.changes', 'git.clone'],
    'Tools': [
      'ssh.connections',
      'requests.open',
      'agent.open',
      'agent.kanban',
      'settings.open',
      'extensions.manage',
    ],
    'Help': ['help.privacy'],
  };

  Iterable<MapEntry<String, List<String>>> get _menuEntries => _menus.entries
      .map(
        (menu) =>
            menu.key == 'Run' &&
                !session.flutter.active &&
                !session.dotnet.active &&
                (session.launchTarget?.runnable != true ||
                    session.launchTarget?.kind == ProjectKind.flutter &&
                        (session.settings.get('flutterSdkPath') as String)
                            .trim()
                            .isEmpty)
            ? const MapEntry('Run', ['project.configure'])
            : menu,
      )
      .where((menu) => menu.value.any(session.commands.isVisible));

  bool get _nativeMenu =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  List<PlatformMenuItem> _platformMenus() => [
    const PlatformMenu(
      label: 'TamToot',
      menus: [
        PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.about),
        PlatformMenuItemGroup(
          members: [
            PlatformProvidedMenuItem(
              type: PlatformProvidedMenuItemType.servicesSubmenu,
            ),
          ],
        ),
        PlatformMenuItemGroup(
          members: [
            PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hide),
            PlatformProvidedMenuItem(
              type: PlatformProvidedMenuItemType.hideOtherApplications,
            ),
            PlatformProvidedMenuItem(
              type: PlatformProvidedMenuItemType.showAllApplications,
            ),
          ],
        ),
        PlatformMenuItemGroup(
          members: [
            PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.quit),
          ],
        ),
      ],
    ),
    for (final menu in _menuEntries)
      PlatformMenu(label: menu.key, menus: _platformItems(menu.value)),
    const PlatformMenu(
      label: 'Window',
      menus: [
        PlatformProvidedMenuItem(
          type: PlatformProvidedMenuItemType.minimizeWindow,
        ),
        PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.zoomWindow),
        PlatformProvidedMenuItem(
          type: PlatformProvidedMenuItemType.toggleFullScreen,
        ),
      ],
    ),
  ];

  List<PlatformMenuItem> _platformItems(List<String> ids) {
    final groups = <PlatformMenuItem>[];
    var members = <PlatformMenuItem>[];
    void flush() {
      if (members.isEmpty) return;
      groups.add(PlatformMenuItemGroup(members: members));
      members = <PlatformMenuItem>[];
    }

    for (final id in ids) {
      if (id == '—') {
        flush();
        continue;
      }
      if (!session.commands.isVisible(id)) continue;
      final command = session.commands.commands.firstWhere((c) => c.id == id);
      members.add(
        PlatformMenuItem(
          label: command.title,
          onSelected: session.commands.isEnabled(id)
              ? () => session.run(id)
              : null,
        ),
      );
    }
    flush();
    return groups;
  }

  Widget _menu() {
    return SizedBox(
      height: 42,
      child: Row(
        children: [
          const SizedBox(width: 8),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final menu in _menuEntries)
                    _menuItem(menu.key, menu.value),
                ],
              ),
            ),
          ),
          action(Icons.search, 'Commands (Ctrl/⌘ Shift P)', 'view.commands'),
          action(
            session.theme.dark
                ? Icons.light_mode_outlined
                : Icons.dark_mode_outlined,
            'Switch theme',
            'view.theme',
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  Widget _menuItem(String title, List<String> ids) => PopupMenuButton<String>(
    popUpAnimationStyle: AnimationStyle.noAnimation,
    tooltip: title,
    onSelected: (id) {
      if (id == '—') return;
      session.run(id);
    },
    itemBuilder: (_) {
      final items = <PopupMenuEntry<String>>[];
      for (final id in ids) {
        if (id == '—') {
          if (items.isNotEmpty && items.last is! PopupMenuDivider) {
            items.add(const PopupMenuDivider());
          }
          continue;
        }
        if (!session.commands.isVisible(id)) continue;
        final command = session.commands.commands
            .where((c) => c.id == id)
            .firstOrNull;
        items.add(
          PopupMenuItem(
            value: id,
            enabled: session.commands.isEnabled(id),
            child: Text(command?.title ?? id),
          ),
        );
      }
      return items;
    },
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      child: Text(title, style: const TextStyle(fontSize: 12)),
    ),
  );
  String _joinPath(String root, String name) {
    if (root.endsWith('/') || root.endsWith(r'\')) return '$root$name';
    final sep = root.contains(r'\') ? r'\' : '/';
    return '$root$sep$name';
  }

  /// Absolute/local path for clipboard and reveal, or a display fallback.
  String _documentLocation(OpenDocument doc) {
    final uri = doc.uri;
    if (uri != null && uri.scheme == 'file') return uri.toFilePath();
    if (uri != null) return uri.toString();
    final root = session.workspaceRoot?.path;
    if (root == null || root.isEmpty) return doc.name;
    return _joinPath(root, doc.name);
  }

  String _pathBarText() {
    final active = session.documents.active;
    if (active == null) {
      return session.workspaceRoot?.path ?? 'Welcome workspace';
    }
    final location = _documentLocation(active);
    if (location == active.name || location.endsWith(active.name)) {
      return location;
    }
    return '$location  ›  ${active.name}';
  }

  bool _canRevealPath(OpenDocument? doc) =>
      doc?.uri != null && doc!.uri!.scheme == 'file';

  Future<void> _copyPath(String path) async {
    await Clipboard.setData(ClipboardData(text: path));
  }

  Future<void> _showPathMenu(
    Offset globalPosition,
    String path, {
    required bool canReveal,
  }) async {
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        globalPosition.dx,
        globalPosition.dy,
      ),
      items: [
        const PopupMenuItem(value: 'copy', child: Text('Copy path')),
        if (canReveal)
          const PopupMenuItem(
            value: 'reveal',
            child: Text('Reveal in Finder / Explorer'),
          ),
      ],
    );
    if (!mounted || action == null) return;
    if (action == 'copy') await _copyPath(path);
    if (action == 'reveal') await revealInFileManager(path);
  }

  Widget _pathBar() {
    final active = session.documents.active;
    final text = _pathBarText();
    final copyTarget = active == null
        ? (session.workspaceRoot?.path ?? text)
        : _documentLocation(active);
    final canReveal = _canRevealPath(active);
    return GestureDetector(
      onSecondaryTapUp: (details) => _showPathMenu(
        details.globalPosition,
        copyTarget,
        canReveal: canReveal,
      ),
      child: SelectableText(
        text,
        maxLines: 1,
        style: TextStyle(fontSize: 12, color: color('muted')),
      ),
    );
  }

  Widget _toolbar() => Container(
    height: 44,
    margin: const EdgeInsets.only(bottom: 8),
    decoration: BoxDecoration(
      color: color('panel'),
      border: Border.symmetric(horizontal: BorderSide(color: color('border'))),
    ),
    child: Row(
      children: [
        const SizedBox(width: 4),
        action(Icons.note_add_outlined, 'New document', 'file.new'),
        action(Icons.folder_open, 'Open file', 'file.open'),
        action(Icons.save_outlined, 'Save (Ctrl/⌘ S)', 'file.save'),
        const VerticalDivider(indent: 10, endIndent: 10),
        action(Icons.undo, 'Undo', 'editor.undo'),
        action(Icons.redo, 'Redo', 'editor.redo'),
        const VerticalDivider(indent: 10, endIndent: 10),
        if (supportsFlutterTools)
          Flexible(child: ProjectLaunchBar(session: session)),
        Expanded(child: _pathBar()),
        if (!kIsWeb)
          action(Icons.dns_outlined, 'SSH connections', 'ssh.connections'),
        action(
          session.theme.dark
              ? Icons.light_mode_outlined
              : Icons.dark_mode_outlined,
          session.theme.dark ? 'Switch to light theme' : 'Switch to dark theme',
          'view.theme',
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: FutureBuilder<String>(
            future: _appVersion,
            builder: (context, snapshot) => Text(
              'FOUNDATION  ${snapshot.data ?? '…'}',
              style: TextStyle(
                fontSize: 10,
                letterSpacing: 1,
                color: color('accent'),
              ),
            ),
          ),
        ),
      ],
    ),
  );
  Widget _documents() {
    final active = session.documents.active;
    return ColoredBox(
      color: color('editor'),
      child: Column(
        children: [
          if (!_android ||
              active != null ||
              session.documents.documents.isNotEmpty)
            Container(
              height: 38,
              color: color('shell'),
              child: Row(
                children: [
                  if (active != null) ...[
                    if (!_android) ...[
                      IconButton(
                        key: const ValueKey('editor-back'),
                        tooltip: 'Close editor',
                        onPressed: () => session.run('file.close', active.id),
                        icon: const Icon(Icons.close, size: 17),
                        visualDensity: VisualDensity.compact,
                      ),
                      const VerticalDivider(width: 1),
                    ],
                    if (session.canGoBack || session.canGoForward)
                      for (final forward in [false, true])
                        IconButton(
                          tooltip: forward ? 'Go forward' : 'Go back',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            forward ? Icons.arrow_forward : Icons.arrow_back,
                            size: 18,
                          ),
                          onPressed:
                              (forward
                                  ? session.canGoForward
                                  : session.canGoBack)
                              ? () => session.goHistory(forward: forward)
                              : null,
                        ),
                  ],
                  Expanded(
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: [
                        for (final doc in session.documents.documents)
                          Container(
                            decoration: BoxDecoration(
                              color: doc == active
                                  ? color('editor')
                                  : color('panel'),
                              border: Border(
                                top: BorderSide(
                                  width: 2,
                                  color: doc == active
                                      ? color('accent')
                                      : Colors.transparent,
                                ),
                                right: BorderSide(color: color('border')),
                              ),
                            ),
                            child: Row(
                              children: [
                                InkWell(
                                  onTap: () =>
                                      session.run('document.activate', doc.id),
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      12,
                                      8,
                                      8,
                                      8,
                                    ),
                                    child: Row(
                                      children: [
                                        if (!_android) ...[
                                          Icon(
                                            Icons.code,
                                            size: 15,
                                            color: color(
                                              doc.name.endsWith('.cs')
                                                  ? 'keyword'
                                                  : 'type',
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                        ],
                                        Text(
                                          doc.name,
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                        if (doc.dirty)
                                          Padding(
                                            padding: const EdgeInsets.only(
                                              left: 8,
                                            ),
                                            child: Icon(
                                              Icons.circle,
                                              size: 6,
                                              color: color('accent'),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                                if (!_android || active == doc)
                                  IconButton(
                                    tooltip: 'Close ${doc.name}',
                                    onPressed: () =>
                                        session.run('file.close', doc.id),
                                    icon: const Icon(Icons.close, size: 14),
                                    constraints: const BoxConstraints(
                                      minWidth: 32,
                                      minHeight: 32,
                                    ),
                                    padding: EdgeInsets.zero,
                                  ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          if (session.findVisible)
            _android
                ? SingleChildScrollView(
                    primary: false,
                    scrollDirection: Axis.horizontal,
                    child: _findBar(),
                  )
                : _findBar(),
          Expanded(
            child: AngularPreview(
              target: session.launchTarget,
              editor: active == null
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.code, size: 48, color: color('muted')),
                          const SizedBox(height: 12),
                          const Text('A place for your next idea'),
                          TextButton(
                            onPressed: () => session.run('file.open'),
                            child: const Text('Open a file'),
                          ),
                        ],
                      ),
                    )
                  : active.isMediaPreview
                  ? MediaDocumentView(
                      key: ValueKey('media-${active.id}'),
                      document: active,
                      session: session,
                    )
                  : session.languages.forPath(active.name)?.id == 'markdown'
                  ? MarkdownDocumentView(
                      key: ValueKey('markdown-${active.id}'),
                      document: active,
                      session: session,
                    )
                  : CodeEditor(
                      key: const ValueKey('editor'),
                      controller: active.editor,
                      session: session,
                      language: session.languages.forPath(active.name),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _findBar() => Padding(
    padding: EdgeInsets.all(_android ? 3 : 8),
    child: Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SizedBox(
          width: _android ? 145 : 190,
          child: TextField(
            controller: _find,
            decoration: const InputDecoration(
              hintText: 'Find',
              contentPadding: EdgeInsets.all(10),
            ),
            onSubmitted: (v) => session.run('editor.findNext', v),
          ),
        ),
        TextButton(
          onPressed: () => session.run('editor.findNext', _find.text),
          child: const Text('Next'),
        ),
        if (session.replaceVisible) ...[
          SizedBox(
            width: 160,
            child: TextField(
              controller: _replace,
              decoration: const InputDecoration(
                hintText: 'Replace',
                contentPadding: EdgeInsets.all(10),
              ),
            ),
          ),
          TextButton(
            onPressed: () =>
                session.run('editor.replaceAll', [_find.text, _replace.text]),
            child: const Text('Replace all'),
          ),
        ],
        action(Icons.close, 'Close find', 'editor.find'),
      ],
    ),
  );
  Widget _panel(String id) {
    if (id == 'explorer') return _explorer();
    if (id == 'debug' && supportsFlutterTools) {
      return FlutterDebugPanel(session: session);
    }
    if (id == 'output') {
      return ColoredBox(
        color: color('panel'),
        child: Column(
          children: [
            if (!_android) ...[
              SizedBox(
                height: 34,
                child: Row(
                  children: [
                    const SizedBox(width: 12),
                    const Text('Output', style: TextStyle(fontSize: 12)),
                    const Spacer(),
                    TextButton.icon(
                      key: const ValueKey('output-clear'),
                      label: const Text('Clear'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: session.output.isEmpty
                          ? null
                          : session.clearOutput,
                      icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
            ],
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(12),
                child: SizedBox(
                  width: double.infinity,
                  child: SelectableText(
                    session.output.join('\n'),
                    key: const ValueKey('output-text'),
                    style: TextStyle(
                      fontSize: 12,
                      fontFamily: 'monospace',
                      color: color('muted'),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }
    final lines = switch (id) {
      'problems' =>
        session.errors.isEmpty
            ? [
                'No application errors.',
                'Language diagnostics: provider not connected.',
              ]
            : session.errors,
      'terminal' => [
        'Terminal sessions',
        '',
        'PTY / process adapter is not connected in v0.1.',
        'This panel is ready for a platform terminal provider.',
      ],
      'debug' => ['Debug adapter is not connected in v0.1.'],
      _ => ['Panel unavailable: $id'],
    };
    return ColoredBox(
      color: color('panel'),
      child: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          for (final line in lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: SelectableText(
                line,
                style: TextStyle(
                  fontSize: 12,
                  fontFamily: 'monospace',
                  color: color(
                    id == 'problems' && session.errors.isNotEmpty
                        ? 'error'
                        : 'muted',
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _sidebarTab(int index, String label, String id) {
    final selected = _sidebar == index;
    final accent = color('accent');
    return Semantics(
      selected: selected,
      child: Container(
        height: _android ? 42 : 36,
        decoration: BoxDecoration(
          color: selected && !_android
              ? accent.withValues(alpha: 0.14)
              : Colors.transparent,
          border: Border(
            bottom: BorderSide(
              color: selected ? accent : Colors.transparent,
              width: _android ? 2 : 3,
            ),
          ),
        ),
        child: TextButton(
          key: ValueKey('sidebar-$id'),
          style: TextButton.styleFrom(
            shape: const RoundedRectangleBorder(),
            foregroundColor: selected ? accent : color('muted'),
            minimumSize: _android ? const Size(44, 40) : null,
            padding: EdgeInsets.symmetric(horizontal: _android ? 6 : 14),
          ),
          onPressed: () => setState(() => _sidebar = index),
          child: _android
              ? Tooltip(
                  message: label,
                  child: Icon(
                    const [
                      Icons.folder_outlined,
                      Icons.account_tree_outlined,
                      Icons.smart_toy_outlined,
                      Icons.http,
                    ][index],
                    size: 20,
                  ),
                )
              : Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
                  ),
                ),
        ),
      ),
    );
  }

  Widget _explorer() => ColoredBox(
    color: color('panel'),
    child: Column(
      children: [
        Container(
          height: _android ? 42 : 36,
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: color('border'))),
          ),
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _sidebarTab(0, 'Solution', 'solution'),
                      _sidebarTab(1, 'Git', 'git'),
                      _sidebarTab(2, 'Agent', 'agent'),
                      _sidebarTab(3, 'Requests', 'requests'),
                    ],
                  ),
                ),
              ),
              if (_sidebar == 0)
                PopupMenuButton<String>(
                  tooltip: 'New file or folder',
                  icon: const Icon(Icons.add, size: 20),
                  itemBuilder: (context) => [
                    PopupMenuItem(
                      value: 'file',
                      enabled: session.workspaceRoot != null,
                      child: const Text('New file…'),
                    ),
                    PopupMenuItem(
                      value: 'folder',
                      enabled: session.workspaceRoot != null,
                      child: const Text('New folder…'),
                    ),
                    if (session.commands.isVisible('workspace.addFolder'))
                      PopupMenuItem(
                        value: 'workspace',
                        enabled: session.commands.isEnabled(
                          'workspace.addFolder',
                        ),
                        child: const Text('Add folder to workspace…'),
                      ),
                  ],
                  onSelected: (value) async {
                    if (value == 'workspace') {
                      await session.run('workspace.addFolder');
                    } else if (session.workspaceRoot != null) {
                      await showDialog<void>(
                        context: context,
                        builder: (_) => NewFileDialog(
                          session: session,
                          folder: value == 'folder',
                        ),
                      );
                    }
                  },
                ),
              if (_sidebar == 0)
                action(
                  Icons.refresh,
                  'Refresh project tree and Git status',
                  'workspace.refresh',
                ),
            ],
          ),
        ),
        Expanded(
          child: IndexedStack(
            index: _sidebar,
            children: [
              _solutionTree(),
              if (session.workspaceRoot != null && session.workspaceHasGit)
                GitChangesDialog(
                  key: ValueKey('git-panel-${session.workspaceRoot}'),
                  session: session,
                  embedded: true,
                  visible: _sidebar == 1 && _sideVisible,
                )
              else if (session.workspaceRoot != null)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'This project is not a Git repository yet.\n'
                          'Attach an empty GitHub repo and push the first commit.',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                        FilledButton.icon(
                          key: const ValueKey('git-publish-empty'),
                          onPressed: () async {
                            final published = await showPublishProjectDialog(
                              context,
                              session,
                            );
                            if (published && mounted) setState(() {});
                          },
                          icon: const Icon(Icons.upload_outlined),
                          label: const Text('Push first commit'),
                        ),
                      ],
                    ),
                  ),
                )
              else
                const Center(
                  child: Padding(
                    padding: EdgeInsets.all(12),
                    child: Text(
                      'Open a project to review changes, publish to GitHub, and create commits.',
                    ),
                  ),
                ),
              AgentPanel(
                key: ValueKey('agent-panel-${session.workspaceRoot}'),
                session: session,
                visible: _sidebar == 2 && _sideVisible,
              ),
              RequestsPanel(
                key: ValueKey('requests-panel-${session.workspaceRoot}'),
                session: session,
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _solutionTree() => ColoredBox(
    color: color('panel'),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8),
            children: [
              Tooltip(
                message: _workspaceDescription,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Icon(
                      Icons.folder_outlined,
                      size: 16,
                      color: color('muted'),
                    ),
                  ),
                ),
              ),
              if (session.workspaceRoot == null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    session.git.available
                        ? 'No folder open.\n\nFile → Clone repository… or File → Open project…'
                        : 'No folder open.\n\nUse File → Open file… to edit a document.',
                    style: TextStyle(
                      color: color('muted'),
                      fontSize: 12,
                      height: 1.6,
                    ),
                  ),
                ),
              if (session.workspaceRoot != null) ...[
                if (session.gitStatusNote != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 4,
                    ),
                    child: Text(
                      session.gitStatusNote!,
                      style: TextStyle(fontSize: 10, color: color('muted')),
                    ),
                  ),
                if (session.explorer.loading.contains(session.workspaceRoot))
                  const LinearProgressIndicator(),
                if (session.explorer.errors[session.workspaceRoot] != null)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      session.explorer.errors[session.workspaceRoot]!,
                      style: TextStyle(color: color('error')),
                    ),
                  ),
                if (session.workspaceRoots.length == 1)
                  ..._explorerRows(session.workspaceRoot!)
                else
                  for (final root in session.workspaceRoots) ...[
                    _entry(
                      _workspaceFolderName(root),
                      session.explorer.expanded.contains(root)
                          ? Icons.folder_open_outlined
                          : Icons.folder_outlined,
                      () => session.run('workspace.toggleFolder', root),
                      entryKey: ValueKey('explorer-root-$root'),
                      fileUri: root,
                      directory: true,
                      expanded: session.explorer.expanded.contains(root),
                      loading: session.explorer.loading.contains(root),
                      onRemove: root == session.workspaceRoot
                          ? null
                          : () => session.removeWorkspaceFolder(root),
                    ),
                    if (session.explorer.errors[root] != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(28, 2, 8, 6),
                        child: Text(
                          session.explorer.errors[root]!,
                          style: TextStyle(fontSize: 11, color: color('error')),
                        ),
                      ),
                    if (session.explorer.expanded.contains(root))
                      ..._explorerRows(root, depthOffset: 1),
                  ],
              ],
            ],
          ),
        ),
      ],
    ),
  );

  List<Widget> _explorerRows(Uri root, {int depthOffset = 0}) => [
    for (final row in session.explorer.rowsFor(root)) ...[
      _entry(
        row.entry.name,
        row.entry.directory
            ? (session.explorer.expanded.contains(row.entry.uri)
                  ? Icons.folder_open_outlined
                  : Icons.folder_outlined)
            : Icons.description_outlined,
        () => session.run(
          row.entry.directory ? 'workspace.toggleFolder' : 'file.openEntry',
          row.entry.directory ? row.entry.uri : row.entry,
        ),
        entryKey: ValueKey('explorer-${row.entry.uri}'),
        fileUri: row.entry.uri,
        depth: row.depth + depthOffset,
        directory: row.entry.directory,
        expanded: session.explorer.expanded.contains(row.entry.uri),
        loading: session.explorer.loading.contains(row.entry.uri),
        selected:
            !row.entry.directory &&
            session.documents.active?.uri == row.entry.uri,
        indicators: session.indicators(
          row.entry.uri,
          directory: row.entry.directory,
        ),
      ),
      if (session.explorer.errors[row.entry.uri] != null)
        Padding(
          padding: EdgeInsets.only(
            left: 28 + (row.depth + depthOffset) * 14.0,
            right: 8,
          ),
          child: Text(
            session.explorer.errors[row.entry.uri]!,
            style: TextStyle(fontSize: 11, color: color('error')),
          ),
        ),
    ],
  ];

  String _workspaceFolderName(Uri root) {
    final segment = root.pathSegments
        .where((part) => part.isNotEmpty)
        .lastOrNull;
    return Uri.decodeComponent(segment ?? root.toString());
  }

  String get _workspaceDescription {
    final root = session.workspaceRoot;
    if (root == null) return 'No workspace open';
    String? name;
    final remote = session.projectMeta?.remoteUrl;
    if (remote != null) {
      final uri = Uri.tryParse(remote);
      name = uri?.pathSegments.where((part) => part.isNotEmpty).lastOrNull;
    }
    name ??= root.pathSegments.where((part) => part.isNotEmpty).lastOrNull;
    name = (name ?? root.toString()).replaceFirst(RegExp(r'\.git$'), '');
    final branch = session.projectMeta?.branch;
    final folders = session.additionalWorkspaceRoots.length;
    return 'Repository: $name${branch == null ? '' : '\nBranch: $branch'}\n$root'
        '${folders == 0 ? '' : '\n+$folders additional workspace folder${folders == 1 ? '' : 's'}'}';
  }

  void _dismissKeyboard() {
    FocusManager.instance.primaryFocus?.unfocus();
    SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
  }

  Widget _entry(
    String name,
    IconData icon,
    VoidCallback onTap, {
    bool selected = false,
    Key? entryKey,
    Uri? fileUri,
    int depth = 0,
    bool directory = false,
    bool expanded = false,
    bool loading = false,
    Future<void> Function()? onRemove,
    FileIndicators indicators = const FileIndicators(),
  }) => GestureDetector(
    onSecondaryTapDown: fileUri == null
        ? null
        : (event) => showExplorerContextMenu(
            context,
            session,
            fileUri,
            directory,
            event.globalPosition,
          ),
    onLongPressStart: fileUri == null
        ? null
        : (event) => showExplorerContextMenu(
            context,
            session,
            fileUri,
            directory,
            event.globalPosition,
          ),
    child: Tooltip(
      message: indicators.any ? '$name · ${indicators.description}' : name,
      child: Semantics(
        expanded: directory ? expanded : null,
        child: Material(
          key: entryKey,
          color: selected ? color('selection') : Colors.transparent,
          child: InkWell(
            onTap: () {
              _dismissKeyboard();
              if (_android && _narrow && !directory) {
                setState(() => _sideOpen = false);
              }
              onTap();
            },
            child: Padding(
              padding: EdgeInsets.fromLTRB(8 + depth * 14.0, 9, 8, 9),
              child: Row(
                children: [
                  if (directory)
                    Icon(
                      expanded ? Icons.expand_more : Icons.chevron_right,
                      size: 14,
                      color: color('muted'),
                    )
                  else
                    const SizedBox(width: 14),
                  Icon(
                    icon,
                    size: 16,
                    color: color(
                      indicators.any ? indicators.colorToken : 'muted',
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: indicators.any
                            ? color(indicators.colorToken)
                            : null,
                      ),
                    ),
                  ),
                  if (loading)
                    const SizedBox(
                      width: 10,
                      height: 10,
                      child: CircularProgressIndicator(strokeWidth: 1),
                    ),
                  if (indicators.any)
                    Padding(
                      padding: const EdgeInsets.only(left: 4),
                      child: Text(
                        indicators.badge,
                        style: TextStyle(
                          fontSize: 10,
                          color: color(indicators.colorToken),
                        ),
                      ),
                    ),
                  if (onRemove != null)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: 'Remove folder from workspace',
                      onPressed: onRemove,
                      icon: const Icon(Icons.close, size: 14),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  Widget _status() {
    final editor = session.documents.active?.editor;
    final point = editor?.buffer.positionAt(editor.selection.extent);
    return Container(
      height: _android ? 22 : 28,
      margin: EdgeInsets.only(top: _android ? 0 : 6),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      color: color('selection'),
      child: Row(
        children: [
          Icon(
            session.errors.isEmpty
                ? Icons.check_circle_outline
                : Icons.error_outline,
            size: 13,
            color: color(session.errors.isEmpty ? 'accent' : 'error'),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              session.message,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11),
            ),
          ),
          if (point != null)
            Text(
              _android && _narrow
                  ? '${point.line + 1}:${point.column + 1}${editor!.readOnly ? " · RO" : ""}'
                  : 'Ln ${point.line + 1}, Col ${point.column + 1}   |   ${editor!.readOnly ? 'READ ONLY' : 'UTF-8'}   |   ${session.languages.forPath(session.documents.active!.name)?.name ?? 'Plain text'}',
              style: const TextStyle(fontSize: 11),
            ),
        ],
      ),
    );
  }
}
