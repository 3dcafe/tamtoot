import 'package:flutter/foundation.dart';
import '../core/commands/commands.dart';
import '../core/flutter/flutter_runner.dart';
import '../core/projects/project_detection.dart';
import '../core/filesystem/filesystem.dart';
import '../workspace/layout/dock_layout.dart';
import 'ide_session.dart';
import '../languages/package_service.dart';
import '../editor/document/editing_actions.dart';
import '../editor/document/flutter_widget_actions.dart';

abstract interface class PresentationActions {
  Future<String?> readClipboard();
  Future<void> writeClipboard(String value);
  Future<bool> confirmDiscard(String name);
  Future<void> showCommands();
  Future<void> showSettings({String initialSection = 'appearance'});
  Future<void> showLanguagePackageInstaller();
  Future<void> showCloneRepository();
  Future<void> showGitChanges();
  Future<void> showHttpRequests();
  Future<void> showProjectSearch();
  Future<void> showOpenProject();
  Future<void> showNewProject();
  Future<void> showAgent();
  Future<void> showKanban();
  Future<void> showPrivacyPolicy();
}

void registerSessionCommands(IdeSession s, PresentationActions ui) {
  final editing = EditingActions();
  void add(
    String id,
    String title,
    dynamic Function(Object?) action, {
    bool Function()? enabled,
    bool Function()? visible,
  }) => s.commands.registerOrReplace(
    CommandDescriptor(
      id: id,
      title: title,
      category: id.split('.').first,
      enabled: enabled,
      visible: visible,
      handler: (arg) async {
        final result = await action(arg);
        s.changed();
        return result;
      },
    ),
  );
  bool flutterReady() =>
      supportsFlutterTools &&
      !s.flutter.active &&
      !s.dotnet.active &&
      !s.dotnet.checking &&
      !s.flutter.checking &&
      (s.settings.get('flutterSdkPath') as String).trim().isNotEmpty &&
      s.workspaceRoot?.scheme == 'file';
  Future<void> launchFlutter(bool debug) async {
    for (final doc in s.documents.documents.where((doc) => doc.dirty)) {
      if (!await s.documents.save(doc)) return;
    }
    final panel = debug ? 'debug' : 'output';
    if (s.layout.hidden.contains(panel)) s.layout = s.layout.toggle(panel);
    s.layout = s.layout.map(
      (node) => node is TabNode && node.panels.contains(panel)
          ? TabNode(node.id, node.panels, panel)
          : node,
    );
    s.changed();
    await s.flutter.start(
      sdk: s.settings.get('flutterSdkPath') as String,
      root: s.launchTarget?.kind == ProjectKind.flutter
          ? s.launchTarget!.root
          : s.workspaceRoot!,
      entryPoint: s.settings.get('flutterEntryPoint') as String,
      device: s.settings.get('flutterDeviceId') as String,
      debug: debug,
    );
  }

  bool dotnetReady() =>
      supportsFlutterTools &&
      !s.dotnet.active &&
      !s.dotnet.checking &&
      !s.flutter.active &&
      !s.flutter.checking &&
      s.launchTarget?.kind == ProjectKind.dotnet;
  Future<void> launchDotnet(bool watch) async {
    final target = s.launchTarget;
    if (target == null || target.kind != ProjectKind.dotnet) return;
    for (final doc in s.documents.documents.where((doc) => doc.dirty)) {
      if (!await s.documents.save(doc)) return;
    }
    if (s.layout.hidden.contains('output')) {
      s.layout = s.layout.toggle('output');
    }
    s.layout = s.layout.map(
      (node) => node is TabNode && node.panels.contains('output')
          ? TabNode(node.id, node.panels, 'output')
          : node,
    );
    s.changed();
    await s.dotnet.start(
      s.settings.get('dotnetPath') as String,
      target,
      watch: watch,
    );
  }

  add(
    'dotnet.run',
    'Run .NET',
    (_) => launchDotnet(false),
    enabled: dotnetReady,
    visible: () => supportsFlutterTools,
  );
  add(
    'dotnet.watch',
    'Watch .NET (hot reload)',
    (_) => launchDotnet(true),
    enabled: dotnetReady,
    visible: () => supportsFlutterTools,
  );
  add(
    'dotnet.stop',
    'Stop .NET',
    (_) => s.dotnet.stop(),
    enabled: () => s.dotnet.active,
    visible: () => supportsFlutterTools,
  );
  add(
    'project.detect',
    'Detect project type',
    (_) => s.detectProject(),
    visible: () => supportsFlutterTools,
  );
  add(
    'project.configure',
    'Configure project run…',
    (_) => ui.showSettings(
      initialSection: s.launchTarget?.kind == ProjectKind.dotnet
          ? 'dotnet'
          : 'flutter',
    ),
    visible: () => supportsFlutterTools,
  );
  add(
    'project.run',
    'Run selected project',
    (_) => s.launchTarget?.kind == ProjectKind.flutter
        ? launchFlutter(false)
        : launchDotnet(false),
    enabled: () =>
        s.launchTarget != null &&
        s.launchTarget!.runnable &&
        (s.launchTarget!.kind == ProjectKind.flutter
            ? flutterReady()
            : dotnetReady()),
    visible: () => supportsFlutterTools,
  );

  add(
    'flutter.run',
    'Run Flutter',
    (_) => launchFlutter(false),
    enabled: flutterReady,
    visible: () => supportsFlutterTools,
  );
  add(
    'flutter.debug',
    'Debug Flutter',
    (_) => launchFlutter(true),
    enabled: flutterReady,
    visible: () => supportsFlutterTools,
  );
  add(
    'flutter.stop',
    'Stop Flutter',
    (_) => s.flutter.stop(),
    enabled: () => s.flutter.active,
    visible: () => supportsFlutterTools,
  );
  for (final entry in const {
    'hotReload': 'Hot reload',
    'hotRestart': 'Hot restart',
    'continue': 'Continue',
    'pause': 'Pause',
    'next': 'Step over',
    'stepIn': 'Step into',
    'stepOut': 'Step out',
  }.entries) {
    add(
      'flutter.${entry.key}',
      entry.value,
      (_) async {
        if (entry.key == 'hotReload' || entry.key == 'hotRestart') {
          for (final doc in s.documents.documents.where((doc) => doc.dirty)) {
            if (!await s.documents.save(doc)) return;
          }
        }
        await s.flutter.control(entry.key);
      },
      visible: () => supportsFlutterTools,
      enabled: () => entry.key == 'hotReload' || entry.key == 'hotRestart'
          ? s.flutter.state == FlutterRunState.running
          : entry.key == 'pause'
          ? s.flutter.debugging && s.flutter.state == FlutterRunState.running
          : s.flutter.paused,
    );
  }
  add(
    'flutter.breakpoint',
    'Toggle breakpoint at cursor',
    (_) async {
      final doc = s.documents.active!;
      final line =
          doc.editor.buffer.positionAt(doc.editor.selection.extent).line + 1;
      await s.flutter.toggleBreakpoint(doc.uri!.toFilePath(), line);
    },
    visible: () => supportsFlutterTools,
    enabled: () =>
        s.documents.active?.uri?.scheme == 'file' &&
        (s.documents.active?.name.endsWith('.dart') ?? false),
  );
  bool editor() => s.documents.active != null;
  add(
    'workspace.search',
    'Find in project (Ctrl/⌘ Shift F)',
    (_) => ui.showProjectSearch(),
    enabled: () => s.workspaceRoot != null,
  );
  add('file.new', 'New document', (_) {
    s.observe(s.documents.create('untitled.dart', ''));
  });
  add('file.open', 'Open file…', (_) async {
    final entry = await s.documents.dialogs.open();
    if (entry != null) s.observe(await s.documents.open(entry));
  });
  add('file.openEntry', 'Open workspace file', (arg) async {
    s.observe(await s.documents.open(arg as FileEntry));
  });
  add('file.save', 'Save', (_) async {
    if (await s.documents.save(s.documents.active!)) {
      s.log('Saved ${s.documents.active!.name}');
      await s.ensureGitIndicators();
    }
  }, enabled: editor);
  add('file.saveAs', 'Save as…', (_) async {
    await s.documents.save(s.documents.active!, saveAs: true);
    await s.refreshExplorer();
  }, enabled: editor);
  add('file.saveAll', 'Save all', (_) async {
    for (final d in s.documents.documents.where((d) => d.dirty).toList()) {
      if (!await s.documents.save(d)) break;
    }
    await s.refreshExplorer();
  });
  add(
    'workspace.refresh',
    'Refresh project tree and Git status',
    (_) => s.refreshExplorer(),
  );
  add(
    'workspace.toggleFolder',
    'Expand or collapse folder',
    (arg) => s.explorer.toggle(arg as Uri),
  );
  add('file.close', 'Close document', (arg) async {
    final doc = arg is String
        ? s.documents.documents.where((d) => d.id == arg).firstOrNull
        : s.documents.active;
    if (doc == null) return;
    if (doc.dirty && !await ui.confirmDiscard(doc.name)) return;
    await s.documents.close(doc);
  });
  add('document.activate', 'Activate document', (arg) {
    s.documents.activeId = arg as String;
  });
  add(
    'workspace.open',
    'Open folders…',
    (_) async {
      final roots = await s.documents.dialogs.selectWorkspaceFolders();
      await s.openWorkspaceFolders(roots);
    },
    enabled: () => s.documents.dialogs.supportsDirectories,
    visible: () => s.documents.dialogs.supportsDirectories,
  );
  add(
    'workspace.addFolder',
    'Add folder to workspace…',
    (_) async {
      final root = await s.documents.dialogs.openWorkspace();
      if (root == null) return;
      await s.addWorkspaceFolder(root);
    },
    enabled: () =>
        s.workspaceRoot != null && s.documents.dialogs.supportsDirectories,
    visible: () => s.documents.dialogs.supportsDirectories,
  );
  add('workspace.newProject', 'New project…', (_) => ui.showNewProject());
  add('workspace.openProject', 'Open project…', (_) => ui.showOpenProject());
  add('agent.open', 'Agent…', (_) => ui.showAgent());
  add('agent.kanban', 'Agent Kanban…', (_) => ui.showKanban());
  add(
    'git.clone',
    'Clone repository…',
    (_) => ui.showCloneRepository(),
    enabled: () => s.git.available,
    visible: () => s.git.available,
  );
  add(
    'git.changes',
    'Commit and push…',
    (_) => ui.showGitChanges(),
    enabled: () => s.git.available && s.workspaceHasGit,
    visible: () => s.git.available,
  );
  add('requests.open', 'HTTP Requests…', (_) => ui.showHttpRequests());
  add('editor.undoRename', 'Undo Project Rename', (_) => s.undoRename(),
      enabled: () => s.canUndoRename);
  add('editor.undo', 'Undo', (_) async {
    if (s.undoRenameHere) {
      await s.undoRename();
      return;
    }
    s.documents.active!.editor.undo();
  }, enabled: () => s.undoRenameHere || (s.documents.active?.editor.canUndo ?? false));
  add('editor.redo', 'Redo', (_) {
    s.documents.active!.editor.redo();
  }, enabled: () => s.documents.active?.editor.canRedo ?? false);
  add('editor.insert', 'Insert text', (arg) {
    s.documents.active!.editor.replaceSelection(arg as String);
  }, enabled: editor);
  add('editor.select', 'Select text', (arg) {
    final range = arg as List<int>;
    s.documents.active!.editor.select(range[0], range[1]);
  }, enabled: editor);
  add('editor.selectAll', 'Select all', (_) {
    s.documents.active!.editor.select(
      0,
      s.documents.active!.editor.buffer.length,
    );
  }, enabled: editor);
  for (final direction in [
    'left',
    'right',
    'up',
    'down',
    'home',
    'end',
    'start',
    'finish',
  ]) {
    add('editor.$direction', 'Move $direction', (_) {
      s.documents.active!.editor.move(direction);
    }, enabled: editor);
    add(
      'editor.select${direction[0].toUpperCase()}${direction.substring(1)}',
      'Select $direction',
      (_) {
        s.documents.active!.editor.move(direction, extend: true);
      },
      enabled: editor,
    );
  }
  add('editor.backspace', 'Backspace', (_) {
    editing.backspace(
      s.documents.active!.editor,
      s.languages.forPath(s.documents.active!.name),
    );
  }, enabled: editor);
  add('editor.delete', 'Delete', (_) {
    s.documents.active!.editor.delete(backwards: false);
  }, enabled: editor);
  add('editor.newline', 'New line', (_) {
    editing.newline(
      s.documents.active!.editor,
      s.languages.forPath(s.documents.active!.name),
    );
  }, enabled: editor);
  add(
    'editor.toggleComment',
    'Toggle comment',
    (_) {
      editing.toggleComment(
        s.documents.active!.editor,
        s.languages.forPath(s.documents.active!.name),
      );
    },
    enabled: () =>
        editor() &&
        editing.canComment(s.languages.forPath(s.documents.active!.name)),
  );
  final widgets = FlutterWidgetActions();
  bool flutterWidgetsVisible() =>
      editor() &&
      s.languages.forPath(s.documents.active!.name)?.id == 'dart' &&
      widgets.available(s.documents.active!.editor);
  for (final wrapper in FlutterWidgetActions.wrappers) {
    add(
      'editor.flutter.wrap$wrapper',
      'Wrap with $wrapper',
      (_) => widgets.wrap(s.documents.active!.editor, wrapper),
      visible: flutterWidgetsVisible,
      enabled: () =>
          flutterWidgetsVisible() &&
          widgets.canWrap(s.documents.active!.editor),
    );
  }
  add(
    'editor.flutter.unwrap',
    'Remove widget wrapper',
    (_) => widgets.unwrap(s.documents.active!.editor),
    visible: flutterWidgetsVisible,
    enabled: () =>
        flutterWidgetsVisible() &&
        widgets.canUnwrap(s.documents.active!.editor),
  );
  add('editor.tab', 'Indent', (_) {
    final e = s.documents.active!.editor;
    e.replaceSelection(e.insertSpaces ? ' ' * e.tabSize : '\t');
  }, enabled: editor);
  add('editor.copy', 'Copy', (_) async {
    final e = s.documents.active!.editor;
    await ui.writeClipboard(
      e.buffer.getText(e.selection.start, e.selection.end),
    );
  }, enabled: editor);
  add('editor.cut', 'Cut', (_) async {
    final e = s.documents.active!.editor;
    if (e.readOnly) return;
    await ui.writeClipboard(
      e.buffer.getText(e.selection.start, e.selection.end),
    );
    e.replaceSelection('');
  }, enabled: editor);
  add('editor.paste', 'Paste', (_) async {
    final e = s.documents.active!.editor;
    final text = await ui.readClipboard();
    if (text != null) e.replaceSelection(text);
  }, enabled: editor);
  add('editor.find', 'Find', (_) {
    s.findVisible = !s.findVisible;
    s.replaceVisible = false;
  });
  add('editor.replace', 'Find and replace', (_) {
    s.findVisible = true;
    s.replaceVisible = true;
  });
  add('editor.findNext', 'Find next', (arg) {
    s.findQuery = arg as String;
    if (!s.documents.active!.editor.find(s.findQuery)) s.log('No matches');
  }, enabled: editor);
  add('editor.replaceAll', 'Replace all', (arg) {
    final values = arg as List<String>;
    s.documents.active!.editor.replaceAll(values[0], values[1]);
  }, enabled: editor);
  add(
    'view.theme',
    'Switch light / dark theme',
    (_) => s.selectTheme(s.theme.dark ? 'day' : 'night'),
  );
  add('view.commands', 'Command palette', (_) => ui.showCommands());
  add('settings.open', 'Settings', (_) => ui.showSettings());
  add(
    'ssh.connections',
    'SSH connections…',
    (_) => ui.showSettings(initialSection: 'ssh'),
    visible: () => !kIsWeb,
  );
  add('help.privacy', 'Privacy Policy', (_) => ui.showPrivacyPolicy());
  add(
    'extensions.manage',
    'Install language package',
    (_) => ui.showLanguagePackageInstaller(),
  );
  add('extensions.install', 'Install language package', (arg) async {
    final values = arg as List<String>;
    final language = await PackageService(
      s.store,
      s.languages,
    ).install(values[0], values[1], values[2].isEmpty ? null : values[2]);
    s.log('Installed ${language.name}');
  });
  add('settings.set', 'Change setting', (arg) async {
    final values = arg as MapEntry<String, Object>;
    if (values.key == 'theme') {
      await s.selectTheme(values.value as String);
      return;
    }
    s.settings.set(values.key, values.value);
    for (final d in s.documents.documents) {
      s.configure(d);
    }
  });
  add('keybindings.set', 'Apply keybindings JSON', (arg) {
    s.keys = KeybindingRegistry.parse(arg as String);
  });
  add('layout.resize', 'Resize panel', (arg) {
    final values = arg as MapEntry<String, double>;
    s.layout = s.layout.resize(values.key, values.value);
  });
  add('layout.activate', 'Select tool window', (arg) {
    final values = arg as MapEntry<String, String>;
    s.layout = s.layout.activate(values.key, values.value);
  });
  add('layout.reset', 'Restore default layout', (_) {
    s.layout = DockLayout.defaultLayout;
  });
  for (final panel in DockLayout.panelIds) {
    add(
      'view.${panel == 'explorer' ? 'solutionExplorer' : panel}',
      'Toggle $panel',
      (_) {
        s.layout = s.layout.toggle(panel);
      },
    );
  }
}
