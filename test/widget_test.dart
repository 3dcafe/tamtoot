import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/app/app.dart';
import 'package:tamtoot/app/providers.dart';
import 'package:tamtoot/editor/widgets/code_editor.dart';
import 'package:tamtoot/core/completion/project_completion.dart';
import 'package:tamtoot/core/git/git_service.dart';
import 'package:tamtoot/languages/language_registry.dart';
import 'explorer_test.dart' show IndicatorGit, RepositoryMemory;
import 'support.dart';
import 'language_syntax_test.dart' show loadLanguage;
import 'package:tamtoot/core/filesystem/filesystem.dart';
import 'package:tamtoot/platform/ssh_secrets/native_ssh_secrets.dart';

void main() {
  const buildVersion = String.fromEnvironment('TAMTOOT_BUILD_VERSION');
  if (buildVersion.isNotEmpty) {
    testWidgets('toolbar shows the published build version', (tester) async {
      final session = await testSession();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      const testBuild = bool.fromEnvironment('TAMTOOT_TEST_BUILD');
      expect(find.text('TEST  $buildVersion'), testBuild ? findsOneWidget : findsNothing);
      expect(find.text('FOUNDATION  $buildVersion'), testBuild ? findsNothing : findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('Clear Output keeps previously polled agent events cleared', (tester) async {
    final session = await testSession();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWithValue(session)],
        child: const TamtootApp(),
      ),
    );
    await tester.pumpAndSettle();
    session.logAgentEvent('s', 'a', 0, 'old diagnostic');
    session.logAgentEvent('s', 'a', 0, 'old diagnostic');
    expect(session.output.where((e) => e.contains('old diagnostic')), hasLength(1));
    await tester.tap(find.text('Output').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('output-clear')));
    await tester.pumpAndSettle();
    session.logAgentEvent('s', 'a', 0, 'old diagnostic');
    expect(session.output, isEmpty);
    session.logAgentEvent('s', 'b', 0, 'new diagnostic');
    expect(session.output.single, contains('new diagnostic'));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(session.dispose);
  });

  for (final platform in [
    TargetPlatform.windows,
    TargetPlatform.macOS,
    TargetPlatform.linux,
  ]) {
    testWidgets('native file drops open editable tabs on $platform', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final windows = platform == TargetPlatform.windows;
      final path = windows
          ? r'C:\work\hello world.dart'
          : '/work/hello world.dart';
      final other = windows ? r'C:\work\other.dart' : '/work/other.dart';
      final missing = windows ? r'C:\work\missing.dart' : '/work/missing.dart';
      final files = MemoryFileSystem();
      files.files[Uri.file(path, windows: windows)] = 'void main() {}';
      files.files[Uri.file(other, windows: windows)] = 'other';
      final session = await testSession(files: files);
      final draft = session.documents.create('draft.dart', 'unsaved');
      session.observe(draft);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> drop(List<String> paths) async {
        final done = Completer<void>();
        tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'dev.tamtoot/file_drop',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('filesDropped', paths),
          ),
          (_) => done.complete(),
        );
        await done.future;
        await tester.pumpAndSettle();
      }

      await drop([path]);
      expect(session.documents.active!.name, 'hello world.dart');
      expect(session.documents.active!.editor.readOnly, false);
      session.documents.active!.editor.replaceSelection('edited');
      final dropped = session.documents.active!;
      await drop([path]);
      expect(session.documents.documents.length, 2);
      expect(session.documents.active, same(dropped));
      expect(dropped.dirty, true);
      expect(draft.editor.text, 'unsaved');
      await drop([missing, other]);
      expect(session.documents.active!.name, 'other.dart');
      expect(session.documents.documents.length, 3);
      expect(session.errors, isNotEmpty);
      // A modal dialog must not send dropped files to the background editor.
      unawaited(session.run('settings.open'));
      await tester.pumpAndSettle();
      await drop([path]);
      expect(session.documents.active!.name, 'other.dart');
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(session.dispose);
      debugDefaultTargetPlatformOverride = null;
    });
  }
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeSshSecrets.channel, (_) async => false);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeSshSecrets.channel, null);
  });
  for (final platform in [TargetPlatform.macOS, TargetPlatform.windows]) {
    testWidgets('shell menu uses shared commands on $platform', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final session = await testSession();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      if (platform == TargetPlatform.macOS) {
        expect(find.text('File'), findsNothing);
        final bar = tester.widget<PlatformMenuBar>(
          find.byType(PlatformMenuBar),
        );
        final file = bar.menus.whereType<PlatformMenu>().firstWhere(
          (menu) => menu.label == 'File',
        );
        final items = file.menus.expand((item) => item.members);
        final newFile = items.firstWhere(
          (item) => item.label == 'New document',
        );
        newFile.onSelected!();
        await tester.pumpAndSettle();
        expect(session.documents.active, isNotNull);
      } else {
        expect(find.byType(PlatformMenuBar), findsNothing);
        await tester.tap(find.text('File'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('New document'));
        await tester.pumpAndSettle();
        expect(session.documents.active, isNotNull);
        final fileMenu = tester.widget<PopupMenuButton<String>>(
          find.byWidgetPredicate(
            (widget) =>
                widget is PopupMenuButton<String> && widget.tooltip == 'File',
          ),
        );
        expect(fileMenu.popUpAnimationStyle, AnimationStyle.noAnimation);
        await tester.tap(find.text('Run'));
        await tester.pumpAndSettle();
        expect(find.byType(PopupMenuItem<String>), findsOneWidget);
        await tester.tap(find.text('Configure project run…'));
        await tester.pumpAndSettle();
        final flutterSection = tester.widget<ListTile>(
          find.byKey(const ValueKey('settings-section-flutter')),
        );
        expect(flutterSection.selected, true);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Tools'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('SSH connections…'));
        await tester.pumpAndSettle();
        expect(find.text('Add SSH profile'), findsOneWidget);
        await tester.tap(find.text('Add SSH profile'));
        await tester.pumpAndSettle();
        expect(find.byType(TextField), findsWidgets);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(session.dispose);
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets(
    'Explorer expands folders in place and opens files without changing root',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      final root = Uri.parse('memory:///project/'),
          folder = Uri.parse('memory:///project/lib/');
      final files = TreeFiles(root, folder);
      final session = await testSession(files: files);
      session.workspaceRoot = root;
      await session.explorer.open(root);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('OPEN DOCUMENTS'), findsNothing);
      expect(find.text('RECENT FOLDERS'), findsNothing);
      expect(find.byTooltip('Repository: project\n$root'), findsOneWidget);
      expect(find.text('project'), findsNothing);
      final folderFinder = find.byKey(ValueKey('explorer-$folder'));
      await tester.tap(folderFinder);
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('explorer-${folder.resolve('main.dart')}')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey('explorer-${root.resolve('README.md')}')),
        findsOneWidget,
      );
      expect(session.workspaceRoot, root);
      await tester.tap(
        find.byKey(ValueKey('explorer-${folder.resolve('main.dart')}')),
      );
      await tester.pumpAndSettle();
      expect(session.documents.active!.name, 'main.dart');
      expect(session.workspaceRoot, root);
      await tester.tap(folderFinder);
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('explorer-${folder.resolve('main.dart')}')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(session.dispose);
      await tester.binding.setSurfaceSize(null);
    },
  );

  testWidgets('shell renders; theme, editor IME, undo and resize work', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    final session = await testSession();
    seedEditorFixture(session);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWithValue(session)],
        child: const TamtootApp(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Solution'), findsOneWidget);
    expect(find.byType(CodeEditor), findsOneWidget);
    expect(find.text('Terminal'), findsOneWidget);
    await tester.tap(find.byTooltip('Switch theme'));
    await tester.pumpAndSettle();
    expect(session.theme.dark, false);
    await tester.tap(find.byType(CodeEditor));
    await tester.pump(const Duration(milliseconds: 350));
    expect(tester.testTextInput.hasAnyClients, true);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'hello world',
        selection: TextSelection.collapsed(offset: 11),
      ),
    );
    await tester.pump();
    expect(session.documents.active!.editor.text, 'hello world');
    await session.run('editor.undo');
    await tester.pump();
    expect(session.documents.active!.editor.text, contains('Welcome'));
    final oldLayout = session.layout.encode();
    await tester.drag(
      find.byKey(const ValueKey('resize-horizontal')),
      const Offset(60, 0),
    );
    await tester.pump();
    expect(session.layout.encode(), isNot(oldLayout));
    await tester.tap(find.text('Help'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Privacy Policy'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('https://3dcafe.github.io/tamtoot/privacy/'),
      findsOneWidget,
    );
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(session.dispose);
    await tester.binding.setSurfaceSize(null);
  });
  testWidgets(
    'IME pairs delimiters, handles backspace and preserves composition',
    (tester) async {
      final session = await testSession();
      session.languages.register(loadLanguage('dart'));
      final document = session.documents.create('typing.dart', '');
      session.observe(document);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 350));
      void input(
        String text,
        int cursor, {
        TextRange composing = TextRange.empty,
      }) {
        tester.testTextInput.updateEditingValue(
          TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: cursor),
            composing: composing,
          ),
        );
      }

      input('(', 1);
      expect(document.editor.text, '()');
      expect(document.editor.selection.extent, 1);
      input(')', 0);
      expect(document.editor.text, '');
      input('(', 1);
      input('())', 2);
      expect(document.editor.text, '()');
      expect(document.editor.selection.extent, 2);
      document.editor.select(0, 2);
      input('x', 1, composing: const TextRange(start: 0, end: 1));
      input('(', 1, composing: const TextRange(start: 0, end: 1));
      expect(document.editor.text, '(');
      input('(', 1);
      expect(document.editor.text, '(');
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(session.dispose);
    },
  );
  testWidgets(
    'standalone snippets retain indentation, undo and hide in comments',
    (tester) async {
      final session = await testSession();
      session.languages.register(loadLanguage('csharp'));
      final document = session.documents.create('snippet.cs', '  ');
      document.editor.select(2, 2);
      session.observe(document);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 350));
      document.editor.select(2, 2);
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '  forea',
          selection: TextSelection.collapsed(offset: 7),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('foreach · snippet'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        document.editor.text,
        '  foreach (var item in items)\n  {\n      \n  }',
      );
      document.editor.undo();
      expect(document.editor.text, '  forea');
      document.editor.select(0, document.editor.text.length);
      document.editor.replaceSelection('// forea');
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('foreach · snippet'), findsNothing);
      document.editor.select(0, document.editor.text.length);
      document.editor.replaceSelection('"forea');
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('foreach · snippet'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(session.dispose);
    },
  );

  testWidgets(
    'Flutter context menu wraps and removes selected widget with Undo',
    (tester) async {
      final session = await testSession();
      session.languages.register(loadLanguage('dart'));
      const header = "import 'package:flutter/material.dart';\n";
      const source = "${header}Text('hello')";
      final document = session.documents.create('main.dart', source);
      session.observe(document);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      document.editor.select(header.length, source.length);
      await tester.tap(find.byType(CodeEditor), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('Wrap with Padding'), findsOneWidget);
      await tester.tap(find.text('Wrap with Padding'));
      await tester.pumpAndSettle();
      expect(
        document.editor.text,
        contains('padding: const EdgeInsets.all(8)'),
      );
      expect(document.editor.text, contains("child: Text('hello')"));
      await tester.tap(find.byType(CodeEditor), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      final unwrap = find.text('Remove widget wrapper');
      await tester.ensureVisible(unwrap);
      await tester.pumpAndSettle();
      await tester.tap(unwrap);
      await tester.pumpAndSettle();
      expect(document.editor.text, source);
      document.editor.undo();
      expect(document.editor.text, contains('Padding('));
      document.editor.undo();
      expect(document.editor.text, source);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(session.dispose);
    },
  );
  testWidgets(
    'Flutter value completion replaces Colors prefix and supports Undo',
    (tester) async {
      final session = await testSession();
      session.languages.register(loadLanguage('dart'));
      const source =
          "import 'package:flutter/material.dart';\nContainer(color: Colors.blu";
      final document = session.documents.create('main.dart', source);
      session.observe(document);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 350));
      document.editor.select(source.length, source.length);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Colors.blue'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        document.editor.text,
        "import 'package:flutter/material.dart';\nContainer(color: Colors.blue",
      );
      document.editor.undo();
      expect(document.editor.text, source);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(session.dispose);
    },
  );
  testWidgets('Dart completion preserves existing parentheses and Undo', (
    tester,
  ) async {
    final session = await testSession();
    session.languages.register(loadLanguage('dart'));
    final store = RepositoryMemory();
    await store.writeText(
      'api.dart',
      'void render({required String title}) {}',
    );
    session.completionIndex = ProjectCompletionIndex(store);
    await session.completionIndex!.initialize();
    final document = session.documents.create('main.dart', 'ren()');
    session.observe(document);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWithValue(session)],
        child: const TamtootApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CodeEditor));
    await tester.pump(const Duration(milliseconds: 350));
    document.editor.select(3, 3);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('render({required String title})'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(document.editor.text, 'render()');
    expect(document.editor.selection.extent, 7);
    document.editor.undo();
    expect(document.editor.text, 'ren()');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(session.dispose);
  });
  testWidgets('standalone Flutter named argument insertion and undo', (
    tester,
  ) async {
    final session = await testSession();
    session.languages.register(loadLanguage('dart'));
    const source = "import 'package:flutter/material.dart';\nContainer(pa";
    final document = session.documents.create('widget.dart', source);
    document.editor.select(source.length, source.length);
    session.observe(document);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWithValue(session)],
        child: const TamtootApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CodeEditor));
    await tester.pump(const Duration(milliseconds: 350));
    document.editor.select(source.length, source.length);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('EdgeInsetsGeometry? padding'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(
      document.editor.text,
      "import 'package:flutter/material.dart';\nContainer(padding: ",
    );
    document.editor.undo();
    expect(document.editor.text, source);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(session.dispose);
  });
  testWidgets('detected Angular offers and inserts TypeScript templates', (
    tester,
  ) async {
    final session = await testSession();
    session.languages.register(loadLanguage('typescript'));
    final store = RepositoryMemory();
    await store.writeText('angular.json', '{"projects":{"app":{}}}');
    session.completionIndex = ProjectCompletionIndex(store);
    await session.completionIndex!.initialize();
    final document = session.documents.create('app.ts', '');
    session.observe(document);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWithValue(session)],
        child: const TamtootApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CodeEditor));
    await tester.pump(const Duration(milliseconds: 350));
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'ngsignal',
        selection: TextSelection.collapsed(offset: 8),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('ngsignal · snippet'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(document.editor.text, 'readonly count = signal(0);');
    document.editor.undo();
    expect(document.editor.text, 'ngsignal');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(session.dispose);
  });
  testWidgets('detected React offers JSX hooks and inserts them with Undo', (
    tester,
  ) async {
    final session = await testSession();
    session.languages.register(loadLanguage('javascript'));
    final store = RepositoryMemory();
    await store.writeText(
      'package.json',
      '{"dependencies":{"react":"^19.0.0"}}',
    );
    session.completionIndex = ProjectCompletionIndex(store);
    await session.completionIndex!.initialize();
    final document = session.documents.create('Example.jsx', '');
    session.observe(document);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWithValue(session)],
        child: const TamtootApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CodeEditor));
    await tester.pump(const Duration(milliseconds: 350));
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'rcstate',
        selection: TextSelection.collapsed(offset: 7),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('rcstate · snippet'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(document.editor.text, 'const [count, setCount] = useState(0);');
    document.editor.undo();
    expect(document.editor.text, 'rcstate');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(session.dispose);
  });
  testWidgets('text input reconnects after switching editor tabs', (
    tester,
  ) async {
    final session = await testSession();
    session.observe(session.documents.create('first.dart', 'first'));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWithValue(session)],
        child: const TamtootApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CodeEditor));
    await tester.pump(const Duration(milliseconds: 350));
    expect(tester.testTextInput.hasAnyClients, isTrue);
    final second = session.documents.create('second.dart', '');
    session.observe(second);
    session.changed(persist: false);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.hasAnyClients, isTrue);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'Car car = Car();',
        selection: TextSelection.collapsed(offset: 16),
      ),
    );
    await tester.pump();
    expect(second.editor.text, 'Car car = Car();');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(session.dispose);
  });
  testWidgets(
    'Windows physical characters type after a tab switch with completion open',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final session = await testSession();
      session.languages.register(
        const LanguageDefinition(
          id: 'dart',
          name: 'Dart',
          version: 'test',
          extensions: ['.dart'],
          rules: [],
        ),
      );
      session.completionIndex = ProjectCompletionIndex(RepositoryMemory());
      await session.completionIndex!.initialize();
      session.observe(session.documents.create('first.dart', 'first'));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 350));

      const initial = 'Car car;\n';
      final second = session.documents.create('second.dart', initial);
      second.editor.select(initial.length, initial.length);
      session.observe(second);
      session.changed(persist: false);
      await tester.pumpAndSettle();

      expect(
        await tester.sendKeyEvent(
          LogicalKeyboardKey.keyC,
          platform: 'windows',
          character: 'c',
        ),
        isTrue,
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('car: Car'), findsOneWidget);
      expect(
        await tester.sendKeyEvent(LogicalKeyboardKey.tab, platform: 'windows'),
        isTrue,
      );
      await tester.pump();
      expect(second.editor.text, '${initial}car');
      debugDefaultTargetPlatformOverride = null;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(session.dispose);
    },
  );
  testWidgets('Git panel ignores unrelated updates and refreshes silently', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    final git = IndicatorGit();
    final session = await testSession(git: git);
    final root = Uri.parse('memory:///project/');
    session.workspaceRoot = root;
    session.workspaceHasGit = true;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWithValue(session)],
        child: const TamtootApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sidebar-git')));
    await tester.pumpAndSettle();
    final initialCalls = git.statusCalls;

    session.log('Unrelated Output message');
    await tester.pump(const Duration(milliseconds: 700));
    expect(git.statusCalls, initialCalls);

    final document = session.documents.create(
      'a.dart',
      'saved',
      uri: root.resolve('a.dart'),
      savedText: 'saved',
    );
    session.observe(document);
    git.pendingStatus = Completer<List<GitStatusEntry>>();
    document.editor.replaceSelection('changed');
    await tester.pump(const Duration(milliseconds: 700));
    expect(git.statusCalls, initialCalls);
    expect(find.textContaining('Unsaved —'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);

    await session.documents.save(document);
    await tester.pump(const Duration(milliseconds: 700));
    expect(git.statusCalls, initialCalls + 1);
    git.pendingStatus!.complete(git.entries);
    await tester.pumpAndSettle();
    expect(find.textContaining('Unsaved —'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(session.dispose);
    await tester.binding.setSurfaceSize(null);
  });
  testWidgets('small tablet and large desktop layouts remain renderable', (
    tester,
  ) async {
    final session = await testSession();
    seedEditorFixture(session);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWithValue(session)],
        child: const TamtootApp(),
      ),
    );
    for (final size in [
      const Size(768, 1024),
      const Size(1920, 1080),
      const Size(600, 700),
    ]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(session.dispose);
    await tester.binding.setSurfaceSize(null);
  });
  testWidgets(
    'hardware keybinding routes to commands; touch long-press selects',
    (tester) async {
      final session = await testSession();
      seedEditorFixture(session);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sessionProvider.overrideWithValue(session)],
          child: const TamtootApp(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(
        session.documents.active!.editor.selection.end,
        session.documents.active!.editor.buffer.length,
      );
      await session.run('editor.start');
      await tester.pump();
      final origin = tester.getTopLeft(find.byType(CodeEditor));
      final wordPoint = origin + const Offset(105, 11);
      await tester.tapAt(wordPoint);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tapAt(wordPoint);
      await tester.pump();
      expect(session.documents.active!.editor.selection.isCollapsed, false);
      final selection = session.documents.active!.editor.selection;
      final selected = session.documents.active!.editor.text.substring(
        selection.start,
        selection.end,
      );
      expect(selected, matches(RegExp(r'^\w+$')));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(session.dispose);
    },
  );

  test(
    'folding discovers class and method bodies but skips control blocks',
    () {
      final regions = foldingRegionsForLines(const [
        'class Car {',
        '  void drive() {',
        '    if (ready) {',
        '      print("go");',
        '    }',
        '  }',
        '}',
      ]);
      expect(regions.map((region) => (region.startLine, region.endLine)), [
        (0, 6),
        (1, 5),
      ]);
    },
  );
}

class TreeFiles extends MemoryFileSystem {
  TreeFiles(this.root, this.folder) {
    files[folder.resolve('main.dart')] = 'void main() {}';
  }
  final Uri root, folder;
  @override
  Future<List<FileEntry>> list(Uri directory) async => directory == root
      ? [
          FileEntry(folder, 'lib', directory: true),
          FileEntry(root.resolve('README.md'), 'README.md'),
        ]
      : [FileEntry(folder.resolve('main.dart'), 'main.dart')];
}
