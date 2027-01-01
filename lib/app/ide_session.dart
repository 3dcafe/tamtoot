import 'dart:async';
import 'project_rename.dart';
import '../core/ssh/ssh_profiles.dart';
import '../core/ssh/host_keys/ssh_host_keys.dart';
import '../platform/ssh_secrets/native_ssh_secrets.dart';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import '../core/commands/commands.dart';
import '../editor/buffer/text_buffer.dart' show TextPoint;
import '../core/opencode/file_review.dart';
import '../core/opencode/tools.dart' show notifyGraphSave, closeCodeGraph;
import '../core/flutter/flutter_runner.dart';
import '../core/dotnet/dotnet_runner.dart';
import '../core/projects/project_detection.dart';
import '../core/completion/project_completion.dart';
import '../core/filesystem/filesystem.dart';
import '../core/git/git_service.dart';
import '../core/git/http_git_service.dart';
import '../core/persistence/schema.dart';
import '../core/settings/settings.dart';
import '../core/themes/ide_theme.dart';
import '../core/workspace/tamtoot_meta.dart';
import '../languages/language_registry.dart';
import '../platform/security_scoped_roots.dart';
import '../platform/workspace_ignore.dart';
import '../platform/tamtoot_meta_store.dart';
import '../workspace/documents/document_service.dart';
import '../workspace/layout/dock_layout.dart';
import '../workspace/explorer/explorer_tree.dart';
import '../workspace/explorer/file_indicators.dart';

/// Application orchestration. UI observes events through a Riverpod adapter.
class IdeSession {
  RenamePlan? _lastRename;
  bool _renaming = false;
  bool get canUndoRename => !_renaming && _lastRename != null;
  bool get undoRenameHere {
    final doc = documents.active;
    return canUndoRename && doc != null && !doc.dirty && !doc.editor.canUndo &&
        _lastRename!.includes(doc.uri);
  }

  Future<void> applyRename(RenamePlan plan,{bool undo = false}) async {
    if (_renaming || (undo && plan != _lastRename)) throw StateError('Rename unavailable.');
    _renaming = true;
    try {
      await plan.write(documents,undo:undo,active:() => !_disposed &&
          workspaceRoots.any((root) => root.scheme == 'file' && root.toFilePath() == plan.root));
      _lastRename = undo ? null : plan;
    } finally {
      _renaming = false;
      changed();
    }
  }

  Future<void> undoRename() async {
    final plan = _lastRename;
    if (plan != null) await applyRename(plan,undo:true);
  }

  final _back = <(Uri,int,int)>[];
  final _forward = <(Uri,int,int)>[];
  bool _jumping = false;
  bool get canGoBack => _back.isNotEmpty;
  bool get canGoForward => _forward.isNotEmpty;

  (Uri,int,int)? _position() {
    final doc = documents.active;
    final uri = doc?.uri;
    if (doc == null || uri == null || uri.scheme != 'file' || doc.isMediaPreview) return null;
    final point = doc.editor.buffer.positionAt(doc.editor.selection.extent);
    return (uri,point.line,point.column);
  }

  Future<void> goHistory({required bool forward}) async {
    final stack = forward ? _forward : _back;
    if (stack.isEmpty || _jumping) return;
    final target = stack.last;
    await _navigate(target,forward:forward);
  }

  Future<void> jumpToSource(Uri uri,int line,int column,{String? identifier,int? fromLine}) =>
      _navigate((uri,line,column),identifier:identifier,fromLine:fromLine);

  Future<void> _navigate((Uri,int,int) target,{bool? forward,String? identifier,int? fromLine}) async {
    if (_jumping) return;
    final (uri,line,column) = target;
    // A hint can be tapped without moving the caret to the declaration.
    final caret = _position();
    final origin = caret != null && fromLine != null && caret.$2 != fromLine
        ? (caret.$1, fromLine, 0)
        : caret;
    final stack = forward == true ? _forward : _back;
    _jumping = true;
    try {
      if (uri.scheme != 'file' || !workspaceRoots.any((root) => root.scheme == 'file' &&
          uri.toString().startsWith(Uri.directory(root.toFilePath()).toString()))) {
        throw StateError('Destination is outside the current workspace');
      }
      final existing = documents.documents.where((d) => d.uri == uri).firstOrNull;
      if (forward == null && existing?.dirty == true) {
        log('Save the destination file before navigating to it.',error:true);
        return;
      }
      final doc = await documents.open(FileEntry(uri,uri.pathSegments.last));
      observe(doc);
      final buffer = doc.editor.buffer;
      final row = line.clamp(0,buffer.lineCount-1);
      final text = buffer.getLine(row);
      var col = column.clamp(0,text.length);
      if (identifier != null && !text.startsWith(identifier,col)) {
        final found = text.indexOf(identifier,col);
        if (found >= 0) col = found;
      }
      final destination = (uri,row,col);
      if (forward != null && stack.isNotEmpty && stack.last == target) stack.removeLast();
      if (origin != null && origin != destination) {
        final history = forward == false ? _forward : _back;
        if (history.isEmpty || history.last != origin) history.add(origin);
        if (history.length > 100) history.removeAt(0);
        if (forward == null) _forward.clear();
      }
      final offset = buffer.offsetAt(TextPoint(row,col));
      doc.editor.select(offset,offset);
      changed(persist:false);
    } catch (error) {
      if (forward != null && stack.isNotEmpty && stack.last == target) stack.removeLast();
      log('Navigation failed: $error',error:true);
    } finally {
      _jumping = false;
    }
  }

  IdeSession({
    required this.store,
    required this.documents,
    required this.git,
  }) {
    documents.onSaved = (uri) {
      AgentFileReview.editorSaved(uri);
      notifyGraphSave(uri);
      markGitFileChanged(uri);
    };
  }
  late final sshProfiles = SshProfiles(store, NativeSshSecrets());
  late final sshHostKeys = SshHostKeys(store);
  final PersistenceStore store;
  final DocumentService documents;
  final GitService git;
  final commands = CommandRegistry();
  late final flutter = FlutterRunner(
    log: (text) => log(text),
    changed: () => changed(persist: false),
  );
  late final dotnet = DotnetRunner(
    log: (text) => log(text),
    changed: () => changed(persist: false),
  );
  List<LaunchTarget> launchTargets = [];
  String? selectedLaunchTarget;
  LaunchTarget? get launchTarget => launchTargets
      .where((target) => target.id == selectedLaunchTarget)
      .firstOrNull;
  int _projectScan = 0;
  Future<void> detectProject() async {
    final root = workspaceRoot;
    final revision = ++_projectScan;
    final targets = root == null
        ? <LaunchTarget>[]
        : await detectProjects(documents.files, root);
    if (_disposed || revision != _projectScan || workspaceRoot != root) return;
    launchTargets = targets;
    if (!targets.any((target) => target.id == selectedLaunchTarget)) {
      selectedLaunchTarget =
          targets.where((target) => target.runnable).firstOrNull?.id ??
          targets.firstOrNull?.id;
    }
    changed(persist: false);
  }

  KeybindingRegistry keys = KeybindingRegistry();
  final settings = SettingsService();
  final languages = LanguageRegistry();
  final Map<String, IdeTheme> themes = {};
  DockLayout layout = DockLayout.defaultLayout;
  final _events = StreamController<int>.broadcast(sync: true);
  Stream<int> get changes => _events.stream;
  int _revision = 0;
  final List<String> output = [];
  final List<String> errors = [];
  final List<String> recentWorkspaces = [];
  final Set<String> hiddenProjects = {};
  static String projectKey(Uri root) =>
      root.toString().replaceAll(RegExp(r'/+$'), '');

  Future<void> forgetProject(Uri root) async {
    final key = projectKey(root);
    recentWorkspaces.removeWhere(
      (value) => projectKey(Uri.parse(value)) == key,
    );
    hiddenProjects.add(key);
    changed(persist: false);
    await persistNow();
  }

  Uri? workspaceRoot;
  final List<Uri> additionalWorkspaceRoots = [];
  List<Uri> get workspaceRoots => [?workspaceRoot, ...additionalWorkspaceRoots];

  Map<Uri, String> get workspaceRootAliases {
    final used = <String>{};
    final result = <Uri, String>{};
    for (final root in workspaceRoots) {
      final raw = root.pathSegments.where((part) => part.isNotEmpty).lastOrNull;
      final base = Uri.decodeComponent(raw ?? 'folder')
          .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-')
          .replaceAll(RegExp(r'^-+|-+$'), '');
      final stem = base.isEmpty ? 'folder' : base;
      var alias = stem;
      var suffix = 2;
      while (!used.add(alias)) {
        alias = '$stem-${suffix++}';
      }
      result[root] = alias;
    }
    return result;
  }

  ProjectCompletionIndex? completionIndex;
  late final explorer = ExplorerTree(
    documents.files.list,
    () => changed(persist: false),
  );
  List<FileEntry> get entries => explorer.children[workspaceRoot] ?? [];
  Map<String, GitStatusEntry> _gitEntries = {};
  Set<String> _unpublished = {};
  String? gitStatusNote;
  int _gitStatusRevision = 0;
  int get gitStatusRevision => _gitStatusRevision;
  Future<void>? _gitRefresh;
  Uri? _gitCacheRoot;
  List<GitStatusEntry> _cachedGitStatus = const [];
  int _gitMutationRevision = 0;
  final Set<Uri> _pendingGitPaths = {};
  Set<Uri> get pendingGitPaths => Set.unmodifiable(_pendingGitPaths);
  List<GitStatusEntry> get cachedGitStatus =>
      List.unmodifiable(_cachedGitStatus);

  void markGitFileChanged(Uri uri) {
    final root = workspaceRoot;
    if (root == null || !uri.toString().startsWith(root.toString())) return;
    _pendingGitPaths.add(uri);
    _gitMutationRevision++;
    changed(persist: false);
    _gitTimer?.cancel();
    _gitTimer = Timer(const Duration(milliseconds: 600), () {
      if (!_disposed) unawaited(ensureGitIndicators());
    });
  }

  Future<void> ensureGitIndicators() {
    if (_gitCacheRoot == workspaceRoot && _pendingGitPaths.isEmpty) {
      return _gitRefresh ?? Future.value();
    }
    return refreshGitIndicators();
  }

  Timer? _gitTimer;

  bool _sameGitEntry(GitStatusEntry a, GitStatusEntry b) =>
      a.index == b.index &&
      a.workTree == b.workTree &&
      a.path == b.path &&
      a.renameFrom == b.renameFrom;

  bool _sameGitState(
    Map<String, GitStatusEntry> status,
    Set<String> unpublished,
    String? note,
  ) {
    if (gitStatusNote != note ||
        _gitEntries.length != status.length ||
        _unpublished.length != unpublished.length ||
        !_unpublished.every(unpublished.contains)) {
      return false;
    }
    for (final entry in status.entries) {
      final current = _gitEntries[entry.key];
      if (current == null || !_sameGitEntry(current, entry.value)) return false;
    }
    return true;
  }

  void _setGitState(
    Map<String, GitStatusEntry> status,
    Set<String> unpublished,
    String? note,
  ) {
    if (_sameGitState(status, unpublished, note)) return;
    _gitEntries = status;
    _unpublished = unpublished;
    gitStatusNote = note;
    _gitStatusRevision++;
    changed(persist: false);
  }

  FileIndicators indicators(
    Uri? uri, {
    bool directory = false,
    bool unsaved = false,
  }) {
    if (uri == null) return FileIndicators(unsaved: unsaved);
    bool matches(Uri candidate) =>
        candidate == uri ||
        (directory &&
            candidate.toString().startsWith(
              '${uri.toString().replaceAll(RegExp(r'/+$'), '')}/',
            ));
    final root = workspaceRoot;
    Uri pathUri(String path) =>
        root!.resolve(path.split('/').map(Uri.encodeComponent).join('/'));
    final states = root == null
        ? <GitStatusEntry>[]
        : _gitEntries.entries
              .where((e) => matches(pathUri(e.key)))
              .map((e) => e.value);
    return FileIndicators(
      unsaved:
          unsaved ||
          documents.documents.any(
            (d) => d.uri != null && matches(d.uri!) && d.dirty,
          ),
      modified: states.any((e) => !e.isUntracked && e.isChanged),
      untracked: states.any((e) => e.isUntracked),
      unpublished:
          root != null && _unpublished.any((path) => matches(pathUri(path))),
    );
  }

  Future<void> refreshGitIndicators() {
    if (_disposed || workspaceRoot == null || !git.available) {
      return Future.value();
    }
    final running = _gitRefresh;
    if (running != null) return running;
    _gitTimer?.cancel();
    final operation = _refreshGitCache();
    _gitRefresh = operation;
    return operation;
  }

  Future<void> _refreshGitCache() async {
    try {
      while (!_disposed && workspaceRoot != null) {
        final root = workspaceRoot;
        final revision = _gitMutationRevision;
        await _scanGitIndicators();
        if (workspaceRoot == root && revision == _gitMutationRevision) {
          _pendingGitPaths.clear();
          break;
        }
      }
    } finally {
      _gitRefresh = null;
    }
  }

  Future<void> _scanGitIndicators() async {
    final root = workspaceRoot!;
    final status = <String, GitStatusEntry>{};
    var unpublished = <String>{};
    String? note;
    try {
      if (await git.isRepository(root)) {
        try {
          final entries = await git.statusEntries(root);
          if (workspaceRoot != root || _disposed) return;
          _cachedGitStatus = List.of(entries);
          for (final entry in entries) {
            final sharedRequestFile =
                entry.path == '.tamtoot/environment.json' ||
                entry.path.startsWith('.tamtoot/requests/');
            if (entry.isChanged &&
                (sharedRequestFile ||
                    (entry.path != '.tamtoot' &&
                        !entry.path.startsWith('.tamtoot/')))) {
              status[entry.path] = entry;
            }
          }
        } catch (error) {
          note = 'Git working-tree status unavailable: $error';
        }
        final provider = git;
        if (provider is GitPublicationProvider) {
          try {
            final state = await (provider as GitPublicationProvider)
                .publicationState(root);
            unpublished = state.paths;
            note ??= state.note;
          } catch (error) {
            note ??= 'Unpublished status unavailable: $error';
          }
        }
      }
      if (workspaceRoot != root || _disposed) return;
      _gitCacheRoot = root;
      _setGitState(status, unpublished, note);
    } catch (error) {
      if (workspaceRoot == root && !_disposed) {
        _setGitState({}, {}, 'Git status unavailable: $error');
      }
    }
  }

  Future<void> refreshExplorer({bool refreshGit = true}) async {
    await explorer.refresh();
    await detectProject();
    if (refreshGit) {
      await refreshGitIndicators();
    }
  }

  Future<void> selectTheme(String id) async {
    if (!themes.containsKey(id)) throw ArgumentError('Unknown theme: $id');
    settings.set('theme', id);
    changed(persist: false);
    // Store immediately; do not wait for the general session debounce.
    await persistNow();
  }

  TamtootProjectMeta? projectMeta;
  bool workspaceHasGit = false;
  bool gitBusy = false;

  /// Bumped when project model profiles change so Agent UI can reload.
  int agentCatalogRevision = 0;
  final Map<String, String> _modelApiKeys = {};
  final Map<String, ({String username, String token})> _gitCredentials = {};
  String message = 'Ready';
  bool findVisible = false;
  bool replaceVisible = false;
  String findQuery = '', replacement = '';
  final Map<String, StreamSubscription<void>> _subscriptions = {};
  Timer? _saveTimer;
  Future<void> _pendingSave = Future.value();
  final Map<String, String> _persistedPreferences = {};
  bool _disposed = false;
  IdeTheme get theme => themes[settings.theme] ?? themes.values.first;

  void _schedulePersist() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 450), () {
      unawaited(persistNow());
    });
  }

  void changed({bool persist = true}) {
    if (_disposed) return;
    _events.add(++_revision);
    if (persist) _schedulePersist();
  }

  void log(String value, {bool error = false}) {
    message = value;
    final now = DateTime.now().toLocal();
    final time = [
      now.hour,
      now.minute,
      now.second,
    ].map((part) => part.toString().padLeft(2, '0')).join(':');
    output.add('[$time] $value');
    if (output.length > 500) output.removeAt(0);
    if (error) errors.add(value);
    changed(persist: false);
  }

  void notifyAgentCatalogChanged() {
    agentCatalogRevision++;
    changed(persist: false);
  }

  String modelApiKey(String profileId) => _modelApiKeys[profileId] ?? '';

  void rememberModelApiKey(String profileId, String value) {
    if (profileId.isEmpty) return;
    final key = value.trim();
    if (_modelApiKeys[profileId] == key ||
        (key.isEmpty && !_modelApiKeys.containsKey(profileId))) {
      return;
    }
    if (key.isEmpty) {
      _modelApiKeys.remove(profileId);
    } else {
      _modelApiKeys[profileId] = key;
    }
    _schedulePersist();
  }

  ({String username, String token}) gitCredentials(String remote) =>
      _gitCredentials[remote] ?? (username: '', token: '');

  void rememberGitCredentials(
    String remote, {
    required String username,
    required String token,
  }) {
    if (remote.isEmpty) return;
    final value = (username: username.trim(), token: token.trim());
    if (value.token.isEmpty) {
      _gitCredentials.remove(remote);
    } else {
      _gitCredentials[remote] = value;
    }
    _schedulePersist();
  }

  // Keep the cursor when Output is cleared or the agent panel is reopened.
  final _reportedAgentEvents = <(String, String, int)>{};

  bool logAgentEvent(
    String session,
    String messageId,
    int block,
    String value, {
    bool error = true,
    bool historical = false,
  }) {
    if (!_reportedAgentEvents.add((session, messageId, block)) || historical) {
      return false;
    }
    log(value, error: error);
    return true;
  }

  void clearOutput() {
    if (output.isEmpty) return;
    output.clear();
    changed(persist: false);
  }

  /// Open [root] in Solution and remember it in recent workspaces.
  Future<void> openWorkspaceFolder(
    Uri root, {
    bool restoreDocuments = false,
  }) async {
    if (gitBusy) {
      throw StateError(
        'Wait for the current Git operation before switching projects',
      );
    }
    root = Uri.parse('${root.toString().replaceAll(RegExp(r'/+$'), '')}/');
    final switchingProject = !restoreDocuments && workspaceRoot != root;
    final previousDocuments = switchingProject
        ? documents.documents.toList()
        : <OpenDocument>[];
    // Save before releasing the old workspace's filesystem access.
    for (final document in previousDocuments.where(
      (document) => document.dirty,
    )) {
      if (!await documents.save(document)) {
        throw StateError(
          'Project switch cancelled: unsaved document ${document.name}',
        );
      }
    }
    final previousRoots = workspaceRoots;
    await SecurityScopedRoots.ensureAccess(root);
    for (final previous in previousRoots.where((item) => item != root)) {
      if (previous.scheme == 'file') closeCodeGraph(previous.toFilePath());
      await SecurityScopedRoots.release(previous);
    }
    workspaceRoot = root;
    _back.clear();
    _forward.clear();
    _lastRename = null;
    launchTargets = [];
    selectedLaunchTarget = null;
    additionalWorkspaceRoots.clear();
    completionIndex = null;
    _gitEntries = {};
    _unpublished = {};
    _gitCacheRoot = null;
    _cachedGitStatus = const [];
    _pendingGitPaths.clear();
    _gitTimer?.cancel();
    gitStatusNote = null;
    await explorer.open(root);
    if (workspaceRoot != root) return;
    if (explorer.errors.containsKey(root)) {
      final detail = explorer.errors[root]!;
      if (SecurityScopedRoots.looksLikeSandboxDenial(detail)) {
        workspaceRoot = null;
        explorer.clear();
        throw StateError(SecurityScopedRoots.reopenHint(root));
      }
      throw StateError(detail);
    }
    for (final document in previousDocuments) {
      await _subscriptions.remove(document.id)?.cancel();
      await documents.close(document);
    }
    await _ensureWorkspaceIgnore(root);
    await detectProject();
    recentWorkspaces
      ..remove(root.toString())
      ..insert(0, root.toString());
    hiddenProjects.remove(projectKey(root));
    if (recentWorkspaces.length > 10) recentWorkspaces.removeLast();

    workspaceHasGit = git.available && await git.isRepository(root);
    if (git is HttpGitService) {
      completionIndex = ProjectCompletionIndex(
        (git as HttpGitService).openStore(root),
      );
      unawaited(completionIndex!.initialize());
    }
    var meta = await readTamtootProjectMeta(root);
    if (meta != null) {
      meta = meta.copyWith(lastOpenedAt: DateTime.now().toUtc());
      final headRef = await readGitHeadRef(root);
      if (headRef != null && headRef.startsWith('refs/heads/')) {
        meta = meta.copyWith(branch: headRef.replaceFirst('refs/heads/', ''));
      }
      try {
        await writeTamtootProjectMeta(root, meta);
      } catch (_) {
        // Read-only locations still expose meta in-memory for this session.
      }
      projectMeta = meta;
      log(
        'Opened ${meta.remoteUrl} · ${meta.branch}'
        '${workspaceHasGit ? ' · git' : ''}',
      );
    } else {
      projectMeta = null;
      if (workspaceHasGit) {
        // Legacy / external clone — create .tamtoot so Tamtoot can track it.
        final headRef = await readGitHeadRef(root);
        final branch = headRef != null && headRef.startsWith('refs/heads/')
            ? headRef.replaceFirst('refs/heads/', '')
            : 'unknown';
        final remote = await git.remoteUrl(root);
        final created = TamtootProjectMeta(
          remoteUrl: remote.ok ? remote.stdout.trim() : root.toString(),
          branch: branch,
          head: headRef ?? '',
          clonedAt: DateTime.now().toUtc(),
          lastOpenedAt: DateTime.now().toUtc(),
        );
        try {
          await writeTamtootProjectMeta(root, created);
          projectMeta = created;
          log('Linked .tamtoot for ${created.remoteUrl} · ${created.branch}');
        } catch (_) {
          log('Opened ${root.path}${workspaceHasGit ? ' · git' : ''}');
        }
      } else {
        log('Opened ${root.path}');
      }
    }
    await refreshGitIndicators();
    _gitTimer?.cancel();
    changed();
  }

  Future<void> openWorkspaceFolders(Iterable<Uri> folders) async {
    final roots = folders
        .map(
          (root) =>
              Uri.parse('${root.toString().replaceAll(RegExp(r'/+$'), '')}/'),
        )
        .toSet()
        .toList();
    if (roots.isEmpty) return;
    await openWorkspaceFolder(roots.first);
    for (final root in roots.skip(1)) {
      await addWorkspaceFolder(root);
    }
  }

  Future<void> addWorkspaceFolder(Uri root) async {
    if (workspaceRoot == null) {
      await openWorkspaceFolder(root);
      return;
    }
    root = Uri.parse('${root.toString().replaceAll(RegExp(r'/+$'), '')}/');
    if (workspaceRoots.contains(root)) return;
    await SecurityScopedRoots.ensureAccess(root);
    await explorer.addRoot(root);
    final error = explorer.errors[root];
    if (error != null) {
      explorer.removeRoot(root);
      await SecurityScopedRoots.release(root);
      throw StateError(error);
    }
    await _ensureWorkspaceIgnore(root);
    additionalWorkspaceRoots.add(root);
    log('Added workspace folder ${root.path}');
    changed();
  }

  Future<void> _ensureWorkspaceIgnore(Uri root) async {
    try {
      if (await ensureWorkspaceIgnore(root)) {
        log('Updated .gitignore for Tamtoot local data in ${root.path}');
      }
    } catch (error) {
      // Read-only workspaces remain usable even when ignore rules cannot be saved.
      log('Could not update .gitignore in ${root.path}: $error');
    }
  }

  Future<void> removeWorkspaceFolder(Uri root) async {
    if (!additionalWorkspaceRoots.remove(root)) return;
    if (root.scheme == 'file' && _lastRename?.root == root.toFilePath()) _lastRename = null;
    if (root.scheme == 'file') {
      final prefix = Uri.directory(root.toFilePath()).toString();
      _back.removeWhere((p) => p.$1.toString().startsWith(prefix));
      _forward.removeWhere((p) => p.$1.toString().startsWith(prefix));
    }
    explorer.removeRoot(root);
    if (root.scheme == 'file') closeCodeGraph(root.toFilePath());
    await SecurityScopedRoots.release(root);
    log('Removed workspace folder ${root.path}');
    changed();
  }

  void observe(OpenDocument doc) {
    if (_subscriptions.containsKey(doc.id)) return;
    configure(doc);
    // Cursor/selection and unsaved edits update the UI, never scan the disk.
    var revision = doc.editor.revision;
    _subscriptions[doc.id] = doc.editor.changes.listen((_) {
      final textChanged = revision != doc.editor.revision;
      revision = doc.editor.revision;
      changed(persist: textChanged);
    });
  }

  void configure(OpenDocument doc) {
    doc.editor.tabSize = settings.get('tabSize') as int;
    doc.editor.insertSpaces = settings.get('insertSpaces') as bool;
    // Raster previews are view-only; SVG source stays editable.
    doc.editor.readOnly = doc.kind == DocumentKind.image;
  }

  Future<void> run(String id, [Object? argument]) async {
    try {
      await commands.execute(id, argument);
    } catch (e) {
      log('$id: $e', error: true);
    }
  }

  // Drop only unchanged, never-saved examples from older installations.
  // Real files and edited drafts must survive migration.
  bool _isLegacyExample(Map<String, dynamic> document) {
    if (document['uri'] != null || document['savedText'] != null) return false;
    final expected = switch (document['name']) {
      'welcome.dart' =>
        '8a210fdf1c5eabca7f974cc93bc2af2171876b62f708dfccc1d059b31dc6fc15',
      'Program.cs' =>
        '14490452029d804d7fbc6632ab879a30e651fa9eda525ac53a19af12dc68c6a0',
      _ => null,
    };
    return expected != null &&
        sha256.convert(utf8.encode(document['text'] as String)).toString() ==
            expected;
  }

  Future<void> restore() async {
    final restoredWorkspaceFolders = <Uri>[];
    Future<void> load(String key, void Function(String) apply) async {
      try {
        final data = await store.read(key);
        if (data != null) apply(data);
      } catch (e) {
        log('Could not restore $key: $e', error: true);
      }
    }

    await load('settings', settings.restore);
    await load('layout', (data) => layout = DockLayout.parse(data));
    await load('keybindings', (data) => keys = KeybindingRegistry.parse(data));
    await load('modelCredentials', (source) {
      final data = decodeVersioned(source, 'Model credentials');
      final tokens = data['tokens'];
      if (tokens is! Map<String, dynamic> ||
          tokens.entries.any(
            (entry) => entry.key.isEmpty || entry.value is! String,
          )) {
        throw const SchemaException('Invalid model credentials');
      }
      _modelApiKeys
        ..clear()
        ..addAll(tokens.cast<String, String>());
    });
    await load('gitCredentials', (source) {
      final data = decodeVersioned(source, 'Git credentials');
      final remotes = data['remotes'];
      if (remotes is! Map<String, dynamic>) {
        throw const SchemaException('Invalid Git credentials');
      }
      _gitCredentials.clear();
      for (final entry in remotes.entries) {
        final value = entry.value;
        if (value is! Map<String, dynamic> ||
            value['username'] is! String ||
            value['token'] is! String) {
          throw const SchemaException('Invalid Git credential entry');
        }
        _gitCredentials[entry.key] = (
          username: value['username'] as String,
          token: value['token'] as String,
        );
      }
    });
    await load('session', (source) {
      final data = decodeVersioned(source, 'Session');
      final raw = data['documents'];
      if (raw is! List) {
        throw const SchemaException('Invalid session documents');
      }
      // Validate completely before mutating the current workspace.
      final normalized = <Map<String, dynamic>>[];
      for (final d in raw) {
        if (d is! Map<String, dynamic>) {
          throw const SchemaException('Invalid document');
        }
        requiredString(d, 'name');
        if (d['text'] is! String ||
            (d['savedText'] != null && d['savedText'] is! String) ||
            (d['uri'] != null && d['uri'] is! String) ||
            (d['kind'] != null && d['kind'] is! String)) {
          throw const SchemaException('Invalid document fields');
        }
        normalized.add(d);
      }
      final recent = stringList(
        data['recentWorkspaces'] ?? [],
        'recentWorkspaces',
      );
      hiddenProjects.addAll(
        stringList(data['hiddenProjects'] ?? [], 'hiddenProjects'),
      );
      final folders = stringList(
        data['workspaceFolders'] ?? [],
        'workspaceFolders',
      );
      for (final value in folders) {
        final uri = Uri.tryParse(value);
        if (uri == null || !uri.hasScheme) {
          throw const SchemaException('Invalid workspace folder URI');
        }
        restoredWorkspaceFolders.add(uri);
      }
      final active = data['activeIndex'];
      String? restoredActive;
      for (var i = 0; i < normalized.length; i++) {
        final d = normalized[i];
        if (_isLegacyExample(d)) continue;
        final kindName = d['kind'] as String?;
        final kind =
            DocumentKind.values.where((k) => k.name == kindName).firstOrNull ??
            DocumentService.kindForName(d['name'] as String);
        final doc = documents.create(
          d['name'] as String,
          kind == DocumentKind.image ? '' : d['text'] as String,
          uri: d['uri'] == null ? null : Uri.parse(d['uri'] as String),
          savedText: kind == DocumentKind.image
              ? ''
              : d['savedText'] as String?,
          kind: kind,
        );
        observe(doc);
        if (i == active) restoredActive = doc.id;
      }
      if (restoredActive != null) documents.activeId = restoredActive;
      recentWorkspaces.addAll(recent.take(10));
    });
    log('Foundation ready · API v1');
    if (recentWorkspaces.isNotEmpty) {
      final recentRoot = Uri.tryParse(recentWorkspaces.first);
      try {
        final root = recentRoot;
        if (root == null || !root.hasScheme) {
          throw const FormatException('Invalid project URI');
        }
        await openWorkspaceFolder(root, restoreDocuments: true);
        for (final folder in restoredWorkspaceFolders) {
          if (folder == root) continue;
          try {
            await addWorkspaceFolder(folder);
          } catch (error) {
            log(
              'Additional workspace folder is unavailable: $error',
              error: true,
            );
          }
        }
      } catch (error) {
        workspaceRoot = null;
        workspaceHasGit = false;
        projectMeta = null;
        _gitEntries = {};
        _unpublished = {};
        gitStatusNote = null;
        _gitTimer?.cancel();
        explorer.clear();
        log(
          recentRoot != null &&
                  SecurityScopedRoots.looksLikeSandboxDenial(error)
              ? SecurityScopedRoots.reopenHint(recentRoot)
              : 'Last project is unavailable. Open a project to continue: $error',
          error: true,
        );
      }
    }
    // Restore filesystem access before checking saved tabs (including images).
    var repaired = false;
    for (final doc in documents.documents.toList()) {
      final uri = doc.uri;
      if (uri == null) continue;
      try {
        if (doc.kind == DocumentKind.image) {
          doc.bytes = await documents.files.readBytes(uri);
        } else {
          await documents.files.read(uri);
        }
      } catch (error) {
        repaired = true;
        if (doc.dirty) {
          // Keep recovered edits, but require Save As instead of recreating a
          // deleted file or its former project directory on the next save.
          doc.uri = null;
          doc.savedText = null;
          log('Recovered unsaved changes from unavailable file $uri: $error');
        } else {
          await _subscriptions.remove(doc.id)?.cancel();
          await documents.close(doc);
          log('Closed unavailable file $uri: $error');
        }
      }
    }
    if (repaired) await persistNow();
    changed(persist: false);
  }

  Future<void> persistNow() {
    _saveTimer?.cancel();
    final snapshot = {
      'settings': settings.encode(),
      'layout': layout.encode(),
      'keybindings': jsonEncode(keys.toJson()),
      'modelCredentials': jsonEncode({
        'schemaVersion': 1,
        'tokens': _modelApiKeys,
      }),
      'gitCredentials': jsonEncode({
        'schemaVersion': 1,
        'remotes': {
          for (final entry in _gitCredentials.entries)
            entry.key: {
              'username': entry.value.username,
              'token': entry.value.token,
            },
        },
      }),
      'session': jsonEncode({
        'schemaVersion': 1,
        'activeIndex': documents.documents.indexWhere(
          (d) => d.id == documents.activeId,
        ),
        'recentWorkspaces': recentWorkspaces,
        'hiddenProjects': hiddenProjects.toList(),
        'workspaceFolders': [
          for (final root in additionalWorkspaceRoots) root.toString(),
        ],
        'documents': [
          for (final d in documents.documents)
            {
              'name': d.name,
              'uri': d.uri?.toString(),
              'kind': d.kind.name,
              // Do not persist raw image bytes in the session snapshot.
              'text': d.kind == DocumentKind.image ? '' : d.editor.text,
              'savedText': d.kind == DocumentKind.image ? '' : d.savedText,
            },
        ],
      }),
    };
    _pendingSave = _pendingSave.then((_) async {
      try {
        for (final e in snapshot.entries) {
          // Preferences rarely change while typing. Compare in the save queue
          // and cache only successful writes, so failures are retried correctly.
          // Keep the large document recovery snapshot out of this cache.
          if (e.key != 'session' && _persistedPreferences[e.key] == e.value) {
            continue;
          }
          await store.write(e.key, e.value);
          if (e.key != 'session') _persistedPreferences[e.key] = e.value;
        }
      } catch (e) {
        log('Persistence failed: $e', error: true);
      }
    });
    return _pendingSave;
  }

  Future<void> dispose() async {
    sshProfiles.sessionSecrets.clear();
    documents.onSaved = null;
    _gitTimer?.cancel();
    _saveTimer?.cancel();
    await persistNow();
    await flutter.dispose();
    await dotnet.dispose();
    for (final root in workspaceRoots) {
      if (root.scheme == 'file') closeCodeGraph(root.toFilePath());
      await SecurityScopedRoots.release(root);
    }
    _disposed = true;
    _modelApiKeys.clear();
    _gitCredentials.clear();
    _persistedPreferences.clear();
    for (final s in _subscriptions.values) {
      await s.cancel();
    }
    for (final d in documents.documents) {
      await d.editor.dispose();
    }
    await _events.close();
  }
}
