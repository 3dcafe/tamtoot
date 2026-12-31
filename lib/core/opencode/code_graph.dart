part of 'tools.dart';

const _operations = [
  'query', 'callers', 'callees', 'impact', 'dependencies', 'dependents',
  'status', 'metrics', 'reindex', 'types',
];

Tool codeGraphTool() => Tool(
  name: 'code_graph',
  description: 'Inspect the saved project index. Use Class.method for precise '
      'callers or callees. dependencies and dependents include type relations, '
      'impact follows incoming edges twice. types shows Dart Analyzer and LSP types '
      'and resolved calls for a symbol. status shows index coverage, '
      'metrics shows cache timings and thresholds, reindex schedules a background rebuild. '
      'Partial coverage can persist. Use grep and read for missing links. '
      'During rebuild, reads use the previous generation. Do not wait or poll. '
      'Verify inferred links before edits.',
  parameters: _object({
    'symbol': {'type': 'string', 'description': 'Name or Class.method, except for status/metrics/reindex'},
    'operation': {'type': 'string', 'enum': _operations},
  }, []),
  execute: (input, context) async {
    final op = input['operation'] ?? 'query';
    final symbol = input['symbol'] ?? '';
    if (op is! String || !_operations.contains(op) || symbol is! String ||
        symbol.length > 200 || (op != 'status' && op != 'metrics' && op != 'reindex' &&
        !RegExp(r'^[a-zA-Z_$][\w$]*(\.[a-zA-Z_$][\w$]*)?$').hasMatch(symbol))) {
      throw const ToolFailure('Expected a name or Class.method and valid operation.');
    }
    final root = Directory(context.root).absolute.path;
    final worker = _workers.putIfAbsent(root, () => _GraphWorker(root));
    return ToolResult(await worker.request(op, symbol));
  },
);

final _workers = <String, _GraphWorker>{};
final _graphChanges = StreamController<String>.broadcast();
Stream<String> get codeGraphChanges => _graphChanges.stream;

typedef EditorCall = ({String caller,String target,String path,int line,int column});

bool supportsCallHints(String path) => _ProjectIndex.extensions.hasMatch(path);
bool _editorQuery(String op) => op == 'lenses' || op == 'navigate' || op == 'rename';

// Saves also reach the worker on platforms without recursive file watches.
void notifyGraphSave(Uri uri) {
  if (uri.scheme != 'file' || !supportsCallHints(uri.path)) return;
  final path = uri.toFilePath();
  for (final worker in _workers.values) {
    final root = Uri.directory(worker.root);
    if (!uri.toString().startsWith(root.toString())) continue;
    unawaited(worker._ready.future.then<void>((port) {
      if (!worker._closed) port.send((0,'saved',path));
    },onError:(Object _) {}));
  }
}

Future<Map<int,List<EditorCall>>> editorCallers(String root,String path) async {
  root = Directory(root).absolute.path;
  final worker = _workers.putIfAbsent(root,() => _GraphWorker(root));
  final raw = await worker.request('lenses',path);
  if (!raw.startsWith('[')) return {};
  final result = <int,List<EditorCall>>{};
  for (final row in jsonDecode(raw) as List) {
    (result[row[0] as int] ??= []).add((caller:row[1] as String,target:row[2] as String,
        path:row[3] as String,line:row[4] as int,column:row[5] as int));
  }
  return result;
}

void closeCodeGraph(String projectRoot) {
  _workers.remove(Directory(projectRoot).absolute.path)?.close();
}

/// Keep parsing, file watches and index data outside the UI isolate.
class _GraphWorker {
  _GraphWorker(this.root);
  final String root;
  final _ready = Completer<SendPort>();
  final _pending = <int, Completer<String>>{};
  final _responses = ReceivePort();
  final _serverPids = <int>{};
  Isolate? _isolate;
  Timer? _idle;
  Timer? _shutdown;
  bool _background = false;
  bool _restoring = false;
  bool _rebuilding = false;
  SendPort? _reader;
  final _waitingReads = <(int,String,String)>[];
  int _serial = 0;
  bool _closed = false;

  Future<void> _start() async {
    _responses.listen((message) {
      if (message is SendPort) {
        _ready.complete(message);
      } else if (message is (String,SendPort) && message.$1 == 'reader') {
        _reader = message.$2;
        _routeReads(message.$2);
      } else if (message == 'graph-changed') {
        _graphChanges.add(root);
      } else if (message == 'rebuilt') {
        _graphChanges.add(root);
        _rebuilding = false;
        if (_waitingReads.isNotEmpty) unawaited(_ready.future.then(_routeReads));
        _reader?.send(null);
        _reader = null;
        _scheduleIdle();
      } else if (message is (int, String)) {
        _pending.remove(message.$1)?.complete(message.$2);
      } else if (message is (String, int)) {
        if (message.$1 == 'lsp-busy' || message.$1 == 'restore-busy') {
          if (message.$1 == 'restore-busy') {
            _restoring = message.$2 != 0;
          } else {
            _background = message.$2 != 0;
            if (!_background) _graphChanges.add(root);
          }
          _scheduleIdle();
        } else if (message.$1 == 'lsp-start') {
          _serverPids.add(message.$2);
        } else {
          _serverPids.remove(message.$2);
        }
      } else if (_closed) {
        _terminate();
      } else {
        close();
        _terminate();
      }
    });
    try {
      final worker = await Isolate.spawn(_serveGraph, (root, _responses.sendPort,_graphHome),
          onExit: _responses.sendPort, onError: _responses.sendPort);
      if (_closed) {
        worker.kill(priority: Isolate.immediate);
      } else {
        _isolate = worker;
      }
    } catch (_) {
      close();
    }
  }

  void _routeReads(SendPort port) {
    for (final request in _waitingReads) {
      if (_pending.containsKey(request.$1)) port.send(request);
    }
    _waitingReads.clear();
  }

  Future<String> request(String op, String symbol) async {
    _idle?.cancel();
    final id = ++_serial;
    if (id == 1) unawaited(_start());
    final port = await _ready.future;
    if (_closed) throw const ToolFailure('Index closed');
    if (op == 'reindex') {
      if (_rebuilding) return 'Reindex already running. Continue working with project files.';
      _rebuilding = true;
      port.send((0,op,symbol));
      return 'Reindex queued. Continue working with project files.';
    }
    final reply = _pending[id] = Completer<String>();
    if (_editorQuery(op)) {
      port.send((id,op,symbol));
    } else if (_rebuilding && _reader == null) {
      _waitingReads.add((id,op,symbol));
    } else {
      (_reader ?? port).send((id,op,symbol));
    }
    try {
      return await reply.future.timeout(const Duration(seconds: 90));
    } on TimeoutException {
      _pending.remove(id);
      if (!_background && !_rebuilding && !_restoring) close();
      throw const ToolFailure('Project indexing timed out');
    } finally {
      _scheduleIdle();
    }
  }

  void _scheduleIdle() {
    _idle?.cancel();
    if (!_closed && !_background && !_rebuilding && !_restoring && _pending.isEmpty) {
      _idle = Timer(const Duration(minutes: 5), close);
    }
  }

  void _terminate() {
    _shutdown?.cancel();
    _reader?.send(null);
    _waitingReads.clear();
    _responses.close();
    _isolate?.kill(priority: Isolate.immediate);
    for (final id in _serverPids) {
      Process.killPid(id);
    }
    _serverPids.clear();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    if (_workers[root] == this) _workers.remove(root);
    _idle?.cancel();
    if (_ready.isCompleted && _isolate != null) {
      _shutdown = Timer(const Duration(seconds: 4), _terminate);
      unawaited(_ready.future.then((port) => port.send((0,'close',''))));
    } else {
      _terminate();
    }
    const error = ToolFailure('Project index stopped');
    if (!_ready.isCompleted) _ready.completeError(error);
    for (final reply in _pending.values) {
      reply.completeError(error);
    }
    _pending.clear();
  }
}

void _serveReadView((_ProjectIndex, SendPort, SendPort) init) {
  final (view,ready,output) = init;
  final requests = ReceivePort();
  requests.listen((request) {
    if (request == null) {
      requests.close();
      return;
    }
    final (id,op,symbol) = request as (int,String,String);
    try {
      final text = view.report(op,symbol);
      output.send((id,op == 'metrics' ? text :
          'Reindex running. Snapshot generation ${view.generation}.\n$text'));
    } catch (_) {
      output.send((id,'Snapshot unavailable. Retry after reindex.'));
    }
  });
  ready.send(requests.sendPort);
}

void _serveGraph((String, SendPort,String?) init) {
  final (root, output,home) = init;
  _graphHome = home;
  final index = _ProjectIndex(root,output);
  final requests = ReceivePort();
  Timer? debounce;
  final dirty = <String>{};
  var structural = false;
  var analysisEnabled = false;
  void scheduleRefresh() {
    debounce?.cancel();
    debounce = Timer(const Duration(milliseconds:300),
        () => requests.sendPort.send((0,'refresh','')));
  }
  Future<void> refresh({bool force = false}) async {
    debounce?.cancel();
    final batch = structural ? null : {...dirty};
    dirty.clear();
    structural = false;
    final before = index.generation;
    await index.sync(force: force, dirty: batch,analysis:analysisEnabled);
    if (before != index.generation && before != 0) output.send('graph-changed');
  }
  try {
    Directory(root).watch(recursive: true).listen((event) {
      if (event is FileSystemModifyEvent && !event.isDirectory) {
        if (!_ProjectIndex.extensions.hasMatch(event.path) &&
            !_ProjectIndex.manifest.hasMatch(event.path) &&
            !event.path.endsWith('package_config.json') &&
            !event.path.endsWith('analysis_options.yaml') &&
            !event.path.endsWith('pubspec.yaml')) {
          return;
        }
        dirty.add(event.path);
      } else {
        structural = true;
      }
      scheduleRefresh();
    }, onError: (Object _) => index.watching = false,
       onDone: () => index.watching = false);
    index.watching = true;
  } catch (_) {
    // Filesystems without recursive watches still reconcile before every read.
  }
  // Keep the inbox live even when the serialized update stream is awaiting
  // a reader isolate. Mutations still run one at a time.
  final updates = StreamController<(int,String,String)>();
  requests.listen((message) {
    final request = message as (int,String,String);
    final (id,op,symbol) = request;
    if (op == 'saved') {
      dirty.add(symbol);
      scheduleRefresh();
      return;
    }
    if (op == 'close' || op == 'reindex') index.interruptRestore();
    if (id != 0 && !_editorQuery(op) && index.restoring) {
      output.send((id,index.restoreReport(op,symbol)));
      return;
    }
    updates.add(request);
  });
  updates.stream.asyncMap((request) async {
    final (id, op, symbol) = request;
    // Opening a document alone must never start configured language servers.
    if (!_editorQuery(op) && op != 'refresh' && op != 'close') analysisEnabled = true;
    if (op == 'rename') structural = true;
    if (_editorQuery(op) && index.generation > 0 &&
        !structural && dirty.isEmpty && index.verification.elapsed < const Duration(seconds:30)) {
      output.send((id,index.report(op,symbol)));
      return;
    }
    if (op == 'close') {
      debounce?.cancel();
      await index.lsp.stop();
      await index.cache.store?._stopCompaction();
      await index.semantic.cache?.store?._stopCompaction();
      Isolate.exit();
    }
    if (op == 'reindex') {
      final ready = ReceivePort();
      try {
        index.rebuildState = 'running';
        final snapshot = index.readView(output);
        await Isolate.spawn(_serveReadView,(snapshot,ready.sendPort,output),
            onError:ready.sendPort,onExit:ready.sendPort);
        final reader = await ready.first;
        if (reader is! SendPort) throw StateError('Cannot start snapshot reader');
        Isolate.current.addOnExitListener(reader);
        output.send(('reader',reader));
        try {
          await refresh(force:true);
          index.rebuildState = 'complete';
        } finally {
          Isolate.current.removeOnExitListener(reader);
        }
      } catch (_) {
        index.rebuildState = 'failed';
        structural = true;
      } finally {
        ready.close();
        output.send('rebuilt');
      }
      return;
    }
    var replied = false;
    // Fast warm starts still return the requested result on the first call.
    final progress = id == 0 || _editorQuery(op) ? null : Timer(const Duration(milliseconds:500), () {
      if (!index.restoring) return;
      output.send((id,index.restoreReport(op,symbol)));
      replied = true;
    });
    final startup = index.generation == 0;
    if (startup) output.send(('restore-busy',1));
    try {
      await refresh();
      if (startup && !index.interrupted && (dirty.isNotEmpty || structural)) {
        await refresh();
      }
      if (id != 0 && !replied) {
        final result = index.interrupted && op != 'metrics'
            ? 'Restore superseded. Retry after reindex.'
            : index.report(op,symbol);
        output.send((id,result));
      }
    } finally {
      progress?.cancel();
      if (startup) output.send(('restore-busy',0));
    }
  }).listen((_) {});
  output.send(requests.sendPort);
}

// One reusable byte buffer per scan. No views escape the current read.
class _SourceBuffer {
  static const limit = 1024 * 1024;
  var _bytes = Uint8List(0);
  int _length = 0;
  int get capacity => _bytes.length;
  void release() {
    _bytes = Uint8List(0);
    _length = 0;
  }

  String read(File file, int size) {
    if (size < 0 || size > limit) throw const FormatException();
    if (_bytes.length < size) {
      _bytes = Uint8List(math.max(4096,1 << (size - 1).bitLength));
    }
    final input = file.openSync();
    try {
      var offset = 0;
      while (offset < size) {
        final n = input.readIntoSync(_bytes,offset,size);
        if (n == 0) throw const FormatException('Source truncated');
        offset += n;
      }
      if (input.lengthSync() != size) throw const FormatException('Source changed');
    } finally {
      input.closeSync();
    }
    _length = size;
    // Match the old hash of utf8.encode(file.readAsStringSync()): the
    // UTF-8 decoder consumes exactly one leading byte order mark.
    final bom = size >= 3 && _bytes[0] == 0xef &&
        _bytes[1] == 0xbb && _bytes[2] == 0xbf;
    return sha256.convert(Uint8List.sublistView(_bytes,bom ? 3 : 0,size)).toString();
  }

  String decode() => utf8.decode(Uint8List.sublistView(_bytes,0,_length));
}

class _ProjectIndex {
  _ProjectIndex._view(this.root, SendPort output)
      : cache = _GraphCache(root), lsp = _LspGraph(output);
  String rebuildState = 'idle';
  String? _snapshotStatus, _snapshotMetrics;

  // Only query data crosses the isolate boundary. Never send live analyzer
  // contexts, language servers, the file watcher or pending cache writes.
  _ProjectIndex readView(SendPort output) {
    final status = generation == 0
        ? 'No completed generation yet.' : report('status','');
    final view = _ProjectIndex._view(root,output)
      ..generation = generation
      ..skipped = skipped
      ..limited = limited
      .._snapshotStatus = status
      .._snapshotMetrics = report('metrics','');
    if (generation == 0) return view;
    view.incoming.addAll(incoming);
    view.outgoing.addAll(outgoing);
    view.ambiguous.addAll(ambiguous);
    for (final unit in units.values) {
      view.units[unit.path] = _Unit.cached(unit.path,unit.digest)..refs.addAll(unit.refs);
    }
    for (final e in semantic.resolved.entries) {
      view.semantic.resolved[e.key] = _SemanticFile()..details.addAll(e.value.details);
    }
    for (final e in lsp.results.entries) {
      view.lsp.results[e.key] = _LspResult()..details.addAll(e.value.details);
    }
    return view;
  }
  _ProjectIndex(this.root, SendPort output) : cache = _GraphCache(root), lsp = _LspGraph(output);
  _GraphCache cache;
  _RestoreGate? _reader;
  bool interrupted = false;
  void interruptRestore() {
    if (!restoring) return;
    interrupted = true;
    _reader?.cancel();
    semantic.cache?.reader.cancel();
    for (final session in lsp.sessions.values) {
      session.disk.reader.cancel();
    }
  }
  bool _starting = false;
  bool _partialLinked = false;
  int _scanned = 0;
  int _startupBuffer = 0, _startupRereads = 0, _startupDecoded = 0;
  int _peakPendingDigests = 0;
  bool get restoring => _starting || semantic.cache?.state == 'restoring' ||
      lsp.sessions.values.any((s) => s.disk.state == 'restoring');

  String restoreReport(String op,String symbol) {
    if (op == 'metrics') return report(op,symbol);
    if (generation == 0) {
      return 'Restoring structural index. $_scanned files scanned. '
          'No verified generation yet. Retry after startup.';
    }
    if (!_partialLinked) {
      _link();
      _partialLinked = true;
    }
    return 'Restoring semantic index. Partial results. Retry when ready.\n'
        '${report(op,symbol)}';
  }
  final semantic = _DartSemantics();
  final _LspGraph lsp;
  static final manifest = RegExp(r'(?:tsconfig[^/\\]*\.json|jsconfig\.json|package\.json|package-lock\.json|pnpm-lock\.yaml|yarn\.lock|packages\.lock\.json|\.csproj|\.slnx?|Directory\.Build\.(?:props|targets))$');
  String? package;
  final missingPackages = <String>{};
  Map<String,String> packageAliases = {};
  final externalPaths = <String,String>{};
  bool mappingChanged = false;
  int externalCount = 0;
  final String root;
  Map<String,_Unit> units = {};
  final stamps = <String, (int, DateTime, DateTime)>{};
  final verification = Stopwatch()..start();
  final edges = <_Edge>[];
  _NavigationIndex? navigation;
  final callTargets = <(String,int),String>{};
  final outgoing = <String, List<_Edge>>{};
  final incoming = <String, List<_Edge>>{};
  final ambiguous = <String>{};
  int generation = 0, parsed = 0, removed = 0, skipped = 0, unresolved = 0;
  bool limited = false, watching = false;

  static final extensions = RegExp(r'\.(dart|js|jsx|ts|tsx|cs|java|kt|go|rs|c|cpp|h|swift|php)$');
  static const excluded = {'build','node_modules','target','vendor','dist','Pods'};

  bool _analysisStarted = false;
  Future<void> sync({bool force = false, Set<String>? dirty,bool analysis = true}) async {
    _partialLinked = false;
    interrupted = false;
    _starting = generation == 0 && !force;
    _reader = _starting ? _RestoreGate() : null;
    var awaitingCache = _starting;
    final loading = _starting ? _reader!.wait(_readProject(root)).then((result) {
      if (result == null || interrupted) return;
      final (loaded,previous) = result;
      cache = loaded;
      units = previous;
      awaitingCache = false;
      if (loaded.state == 'restored') {
        loaded.store?.resumeAfterRestore(loaded.activity);
      }
    }) : null;
    final pendingDigests = <String,String>{};
    final buffer = _SourceBuffer();
    final slice = Stopwatch()..start();
    var entriesScanned = 0;
    if (_starting) {
      _scanned = _startupBuffer = _startupRereads = _startupDecoded = 0;
      _peakPendingDigests = 0;
    }
    final currentPackage = _projectPackage(root);
    final verify = force || generation == 0 || !watching || dirty == null ||
        verification.elapsed >= const Duration(seconds: 30);
    if (verify) verification.reset();
    final dirs = [Directory(root)];
    final manifests = <String>[];
    final seen = <String>{};
    var changed = 0;
    var bytes = 0;
    skipped = 0;
    limited = false;
    // Drain in scan order as soon as the reader finishes. New declarations
    // must not change order depending on cache latency.
    Future<void> reconcile() async {
      var checked = 0;
      for (final e in pendingDigests.entries) {
        if (++checked % 64 == 0 || slice.elapsedMilliseconds >= 8) {
          await Future<void>.delayed(Duration.zero);
          slice.reset();
        }
        if (interrupted) return;
        if (units[e.key]?.digest == e.value) {
          cache.reused++;
          continue;
        }
        // The source may have been replaced while the cache was loading.
        // Recompute both the stamp and digest from the version being parsed.
        final file = File('$root/${e.key}');
        try {
          if (FileSystemEntity.typeSync(file.path,followLinks:false) !=
              FileSystemEntityType.file) {
            throw const FormatException();
          }
          final stat = file.statSync();
          final revised = bytes - stamps[e.key]!.$1 + stat.size;
          if (revised > 32 * 1024 * 1024) {
            limited = true;
            throw const FormatException();
          }
          _startupRereads++;
          final digest = buffer.read(file,stat.size);
          _startupBuffer = buffer.capacity;
          if (units[e.key]?.digest == digest) {
            cache.reused++;
          } else {
            units[e.key] = _Unit(e.key,digest,buffer.decode());
            _startupDecoded++;
            changed++;
          }
          stamps[e.key] = (stat.size,stat.modified,stat.changed);
          bytes = revised;
        } on Exception {
          seen.remove(e.key);
          bytes -= stamps.remove(e.key)!.$1;
          skipped++;
        }
      }
      pendingDigests.clear();
    }

    scan:
    while (dirs.isNotEmpty) {
      final List<FileSystemEntity> entries;
      try {
        entries = dirs.removeLast().listSync(followLinks: false);
      } on FileSystemException {
        skipped++;
        continue;
      }
      entries.sort((a,b) => a.path.compareTo(b.path));
      for (final entity in entries) {
        if (_starting && (++entriesScanned % 64 == 0 || slice.elapsedMilliseconds >= 8)) {
          await Future<void>.delayed(Duration.zero);
          slice.reset();
          if (!awaitingCache && pendingDigests.isNotEmpty) await reconcile();
          if (interrupted) {
            _starting = false;
            return;
          }
        }
        final name = entity.path.split(Platform.pathSeparator).last;
        if (name.startsWith('.') || entity is Link) continue;
        if (entity is Directory) {
          if (!excluded.contains(name)) dirs.add(entity);
          continue;
        }
        if (entity is! File) continue;
        if (manifest.hasMatch(name)) manifests.add(entity.path);
        if (!extensions.hasMatch(name)) continue;
        final path = entity.path.substring(root.length).replaceAll('\\','/').replaceFirst(RegExp('^/'), '');
        try {
          final stat = entity.statSync();
          final size = stat.size;
          if (stat.type != FileSystemEntityType.file) continue;
          if (size > _SourceBuffer.limit) {
            skipped++;
            continue;
          }
          if (bytes + size > 32 * 1024 * 1024 || seen.length >= 6000) {
            limited = true;
            break scan;
          }
          bytes += size;
          final stamp = (size, stat.modified, stat.changed);
          if (!verify && !dirty.contains(entity.path) && stamps[path] == stamp &&
              units.containsKey(path)) {
            seen.add(path);
            continue;
          }
          final digest = buffer.read(entity,size);
          if (_starting) {
            _scanned++;
            _startupBuffer = buffer.capacity;
          }
          if (awaitingCache) {
            pendingDigests[path] = digest;
            _peakPendingDigests = pendingDigests.length;
          } else if (force || units[path]?.digest != digest) {
            units[path] = _Unit(path,digest,buffer.decode());
            if (_starting) _startupDecoded++;
            changed++;
          } else if (_starting) {
            cache.reused++;
          }
          stamps[path] = stamp;
          seen.add(path);
        } on Exception {
          skipped++;
        }
      }
    }
    if (loading != null) {
      await loading;
      _reader = null;
      if (awaitingCache || interrupted) {
        _starting = false;
        return;
      }
      await reconcile();
      if (interrupted) {
        _starting = false;
        return;
      }
    }
    final localCount = seen.length;
    final localChanged = changed > 0;
    changed += _loadPackages(currentPackage, seen, bytes, force, verify,buffer);
    if (_starting) _startupBuffer = buffer.capacity;
    buffer.release();
    final stale = units.keys.where((path) => !seen.contains(path)).toList();
    cache.activity.observe(localCount,edited: generation > 0 && !force &&
        (localChanged || stale.any((p) => !p.startsWith('package:'))));
    for (final path in stale) {
      units.remove(path);
      stamps.remove(path);
      externalPaths.remove(path);
    }
    final configChanged = analysis && semantic.configChanged(root);
    final lspChanged = analysis && lsp.configChanged(root,manifests);
    if (generation == 0 || force || (analysis && !_analysisStarted) ||
        configChanged || lspChanged || changed > 0 || stale.isNotEmpty ||
        mappingChanged || package != currentPackage) {
      package = currentPackage;
      parsed = changed;
      removed = stale.length;
      generation++;
      if (force || changed > 0 || stale.isNotEmpty ||
          !const {'saved','restored'}.contains(cache.state)) {
        cache.save(units,compact:force);
      }
      try {
        if (analysis) {
          await Future.wait([
            semantic.refresh(this, force),
            lsp.refresh(this,force),
          ]);
          _analysisStarted = true;
        }
        _link();
      } finally {
        _starting = false;
      }
    }
  }

  void _add(_Edge edge) {
    if (edges.length >= 100000) return;
    edges.add(edge);
    for (final (table, key) in [(incoming, edge.to), (outgoing, edge.from)]) {
      (table[key] ??= []).add(edge);
      if (_bare(key).contains('.')) {
        (table[key.substring(0, key.lastIndexOf('.'))] ??= []).add(edge);
      }
    }
  }

  String _callHints(String path) {
    final unit = units[path];
    if (unit == null) return '[]';
    final rows = <List<Object>>[];
    final location = RegExp(r'^(.+?):(\d+)(?::(\d+) \[LSP\])?$');
    final seen = <(int,String,String,String)>{};
    for (final d in unit.declarations.entries) {
      final name = d.value;
      if (!unit.functions.contains(name)) continue;
      final line = int.parse(d.key.split(':').first);
      final key = ambiguous.contains(name.split('.').first) ? '$path::$name' : name;
      final links = incoming[key];
      if (links == null) continue;
      for (final edge in links) {
        if (edge.kind != 'calls' || edge.to != key) continue;
        final match = location.firstMatch(edge.location);
        if (match == null) continue;
        final caller = match[1]!;
        if (!units.containsKey(caller) || caller.startsWith('package:') ||
            !seen.add((line,name,edge.from,edge.location))) {
          continue;
        }
        rows.add([line,_bare(edge.from),name,caller,int.parse(match[2]!)-1,
          (int.tryParse(match[3] ?? '') ?? 1)-1]);
      }
    }
    return jsonEncode(rows);
  }

  String report(String op, String symbol) {
    final snapshot = _snapshotStatus;
    if (snapshot != null) {
      if (op == 'metrics') return _snapshotMetrics!;
      if (op == 'status') return snapshot;
      if (generation == 0) return 'No completed generation yet.';
    }
    if (op == 'metrics') {
      return jsonEncode({
        'reindex':rebuildState,'generation':generation,
        'snapshot':rebuildState == 'running',
        'restore':restoring ? (generation == 0 ? 'structural' : 'semantic') : 'idle',
        'restoringProviders':[
          if (semantic.cache?.state == 'restoring') 'dart',
          for (final e in lsp.sessions.entries)
            if (e.value.disk.state == 'restoring') e.key,
        ],
        'scannedAtStartup':_scanned,
        'startupBufferBytes':_startupBuffer,
        'startupPeakPendingDigests':_peakPendingDigests,
        'startupRereads':_startupRereads,
        'startupDecoded':_startupDecoded,
        'structural': generation == 0 ? null : cache.store?.metrics,
        'dart': semantic.cache?.store?.metrics,
        for (final entry in lsp.sessions.entries)
          entry.key: entry.value.disk.store?.metrics,
      });
    }
    if (lsp.needsLink) _link();
    if (op == 'lenses') return _callHints(symbol);
    if (op == 'navigate') return (navigation ??= _NavigationIndex(this)).lookup(symbol);
    if (op == 'rename') {
      try {
        return (navigation ??= _NavigationIndex(this)).rename(symbol);
      } catch (error) {
        return error.toString();
      }
    }
    final result = StringBuffer(snapshot != null
        ? 'Local $op $symbol · generation $generation\n'
        : 'Local $op $symbol · generation $generation, '
        '${units.length} files, ${edges.length} edges, $skipped skipped. '
        '${semantic.status} ${lsp.status}${limited || edges.length >= 100000 ? " Partial scan." : ""}\n');
    if (op == 'types') {
      final dart = semantic.describe(symbol);
      final hover = lsp.hover(symbol).take(60).toList();
      if (hover.isNotEmpty) result.writeln(hover.join('\n'));
      if (hover.isEmpty || !dart.startsWith('No resolved')) result.writeln(dart);
      final text = result.toString();
      return text.length > 12000 ? '${text.substring(0,12000)}\n[truncated]' : text;
    }
    if (op == 'status' || op == 'reindex') {
      result.writeln('Reindex: $rebuildState. Last update: parsed $parsed, removed $removed. '
          'Cache: ${cache.store?._hasWrites == true ? cache.store!.writeState : cache.state}, reused at startup: ${cache.reused}. '
          '${cache.store?.summary ?? ""}. '
          'External Dart files: $externalCount. Missing package roots: ${missingPackages.take(20).join(", ")}. '
          'Watch: $watching. Unresolved calls: $unresolved. '
          'Duplicate types: ${ambiguous.take(20).join(", ")}');
      return result.toString();
    }
    return _relationsReport(op,symbol,result);
  }

  String _relationsReport(String op,String symbol,StringBuffer result) {
    final refs = <String>{};
    final tests = <String>{};
    void addRef(String location) {
      if (refs.length < 60) refs.add(location);
      final path = location.substring(0, location.lastIndexOf(':'));
      if (RegExp(r'(^|/)(test|tests)/|_test\.|\.spec\.|\.test\.').hasMatch(path)) {
        tests.add(path);
      }
    }
    for (final unit in units.values) {
      for (final line in unit.refs[symbol] ?? const <int>[]) {
        addRef('${unit.path}:$line');
      }
    }
    final exact = symbol.contains('.');
    final inbound = op != 'callees' && op != 'dependencies';
    final table = inbound ? incoming : outgoing;
    final start = {
      symbol,
      for (final k in table.keys)
        if (_bare(k) == symbol || (!exact && _bare(k).endsWith('.$symbol'))) k,
    };
    if (exact) {
      for (final key in start) {
        for (final edge in incoming[key] ?? const <_Edge>[]) {
          addRef(edge.location);
        }
      }
    }
    if (ambiguous.contains(symbol.split('.').first)) {
      result.writeln('Duplicate type name. Resolved links include declaration paths.');
    }
    if (op == 'query') {
      result.writeln(refs.isEmpty ? 'No matches' : refs.join('\n'));
    } else {
      var frontier = start;
      final visited = {...start};
      var count = 0;
      for (var hop = 1; hop <= (op == 'impact' ? 2 : 1); hop++) {
        final next = <String>{};
        final matches = <_Edge>{};
        for (final key in frontier) {
          matches.addAll(table[key] ?? const <_Edge>[]);
        }
        for (final edge in matches) {
          if ((op == 'callers' || op == 'callees') && edge.kind != 'calls') continue;
          if (++count > 60) break;
          addRef(edge.location);
          result.writeln('$hop: ${edge.from} -> ${edge.to} (${edge.kind}, ${edge.location})');
          final other = inbound ? edge.from : edge.to;
          if (visited.add(other)) next.add(other);
        }
        if (next.isEmpty || count > 60) break;
        frontier = next;
      }
      if (count == 0) result.writeln('No indexed edges. Check references with query.');
      if (count > 60) result.writeln('[truncated]');
    }
    if (tests.isNotEmpty) result.writeln('Test candidates: ${tests.take(10).join(", ")}');
    final text = result.toString();
    return text.length > 12000 ? '${text.substring(0,12000)}\n[truncated]' : text;
  }
}
