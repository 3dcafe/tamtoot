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
      'metrics shows cache timings and thresholds, reindex forces a full rebuild. '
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
  int _serial = 0;
  bool _closed = false;

  Future<void> _start() async {
    _responses.listen((message) {
      if (message is SendPort) {
        _ready.complete(message);
      } else if (message is (int, String)) {
        _pending.remove(message.$1)?.complete(message.$2);
      } else if (message is (String, int)) {
        if (message.$1 == 'lsp-busy') {
          _background = message.$2 != 0;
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
      final worker = await Isolate.spawn(_serveGraph, (root, _responses.sendPort),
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

  Future<String> request(String op, String symbol) async {
    _idle?.cancel();
    final id = ++_serial;
    if (id == 1) unawaited(_start());
    final port = await _ready.future;
    if (_closed) throw const ToolFailure('Index closed');
    final reply = _pending[id] = Completer<String>();
    port.send((id, op, symbol));
    try {
      return await reply.future.timeout(const Duration(seconds: 90));
    } on TimeoutException {
      _pending.remove(id);
      if (!_background) close();
      throw const ToolFailure('Project indexing timed out');
    } finally {
      _scheduleIdle();
    }
  }

  void _scheduleIdle() {
    _idle?.cancel();
    if (!_closed && !_background && _pending.isEmpty) {
      _idle = Timer(const Duration(minutes: 5), close);
    }
  }

  void _terminate() {
    _shutdown?.cancel();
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

void _serveGraph((String, SendPort) init) {
  final (root, output) = init;
  final index = _ProjectIndex(root,output);
  final requests = ReceivePort();
  Timer? debounce;
  final dirty = <String>{};
  var structural = false;
  Future<void> refresh({bool force = false}) async {
    debounce?.cancel();
    final batch = structural ? null : {...dirty};
    dirty.clear();
    structural = false;
    await index.sync(force: force, dirty: batch);
  }
  try {
    Directory(root).watch(recursive: true).listen((event) {
      if (event is FileSystemModifyEvent && !event.isDirectory) {
        if (!_ProjectIndex.extensions.hasMatch(event.path) &&
            !_ProjectIndex.manifest.hasMatch(event.path) &&
            !event.path.endsWith('package_config.json') &&
            !event.path.endsWith('analysis_options.yaml') &&
            !event.path.endsWith('pubspec.yaml')) return;
        dirty.add(event.path);
      } else {
        structural = true;
      }
      debounce?.cancel();
      debounce = Timer(const Duration(milliseconds: 300),
          () => requests.sendPort.send((0, 'refresh', '')));
    }, onError: (Object _) => index.watching = false,
       onDone: () => index.watching = false);
    index.watching = true;
  } catch (_) {
    // Filesystems without recursive watches still reconcile before every read.
  }
  requests.asyncMap((request) async {
    final (id, op, symbol) = request as (int, String, String);
    if (op == 'close') {
      debounce?.cancel();
      await index.lsp.stop();
      await index.cache.store?._stopCompaction();
      await index.semantic.cache?.store?._stopCompaction();
      Isolate.exit();
    }
    await refresh(force: op == 'reindex');
    if (id != 0) output.send((id, index.report(op, symbol)));
  }).listen((_) {});
  output.send(requests.sendPort);
}

class _ProjectIndex {
  _ProjectIndex(this.root, SendPort output) : cache = _GraphCache(root), lsp = _LspGraph(output) {
    units.addAll(cache.load());
  }
  final _GraphCache cache;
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
  final units = <String, _Unit>{};
  final stamps = <String, (int, DateTime, DateTime)>{};
  final verification = Stopwatch()..start();
  final edges = <_Edge>[];
  final outgoing = <String, List<_Edge>>{};
  final incoming = <String, List<_Edge>>{};
  final ambiguous = <String>{};
  int generation = 0, parsed = 0, removed = 0, skipped = 0, unresolved = 0;
  bool limited = false, watching = false;

  static final extensions = RegExp(r'\.(dart|js|jsx|ts|tsx|cs|java|kt|go|rs|c|cpp|h|swift|php)$');
  static const excluded = {'build','node_modules','target','vendor','dist','Pods'};

  Future<void> sync({bool force = false, Set<String>? dirty}) async {
    final currentPackage = _projectPackage(root);
    final verify = force || !watching || dirty == null ||
        verification.elapsed >= const Duration(seconds: 30);
    if (verify) verification.reset();
    final dirs = [Directory(root)];
    final manifests = <String>[];
    final seen = <String>{};
    var changed = 0;
    var bytes = 0;
    skipped = 0;
    limited = false;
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
        final String code;
        try {
          final stat = entity.statSync();
          final size = stat.size;
          if (stat.type != FileSystemEntityType.file) continue;
          if (size > 1024 * 1024) {
            skipped++;
            continue;
          }
          bytes += size;
          if (bytes > 32 * 1024 * 1024 || seen.length >= 6000) {
            limited = true;
            break scan;
          }
          final stamp = (size, stat.modified, stat.changed);
          if (!verify && !dirty!.contains(entity.path) && stamps[path] == stamp &&
              units.containsKey(path)) {
            seen.add(path);
            continue;
          }
          code = entity.readAsStringSync();
          stamps[path] = stamp;
        } catch (_) {
          skipped++;
          continue;
        }
        seen.add(path);
        final digest = sha256.convert(utf8.encode(code)).toString();
        if (!force && units[path]?.digest == digest) {
          if (generation == 0) cache.reused++;
          continue;
        }
        units[path] = _Unit(path, digest, code);
        changed++;
      }
    }
    final localCount = seen.length;
    final localChanged = changed > 0;
    changed += this._loadPackages(currentPackage, seen, bytes, force, verify);
    final stale = units.keys.where((path) => !seen.contains(path)).toList();
    cache.activity.observe(localCount,edited: generation > 0 && !force &&
        (localChanged || stale.any((p) => !p.startsWith('package:'))));
    for (final path in stale) {
      units.remove(path);
      stamps.remove(path);
      externalPaths.remove(path);
    }
    final configChanged = semantic.configChanged(root);
    final lspChanged = lsp.configChanged(root,manifests);
    if (generation == 0 || force || configChanged || lspChanged || changed > 0 || stale.isNotEmpty ||
        mappingChanged || package != currentPackage) {
      package = currentPackage;
      parsed = changed;
      removed = stale.length;
      generation++;
      await Future.wait([
        semantic.refresh(this, force),
        lsp.refresh(this,force),
      ]);
      this._link();
      if (force || changed > 0 || stale.isNotEmpty ||
          !const {'saved','restored'}.contains(cache.state)) {
        cache.save(units,compact:force);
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

  String report(String op, String symbol) {
    if (op == 'metrics') {
      return jsonEncode({
        'structural': cache.store?.metrics,
        'dart': semantic.cache?.store?.metrics,
        for (final entry in lsp.sessions.entries)
          entry.key: entry.value.disk.store?.metrics,
      });
    }
    if (lsp.needsLink) this._link();
    final result = StringBuffer('Local $op $symbol · generation $generation, '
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
      result.writeln('Last update: parsed $parsed, removed $removed. '
          'Cache: ${cache.state}, reused at startup: ${cache.reused}. '
          '${cache.store?.summary ?? ""}. '
          'External Dart files: $externalCount. Missing package roots: ${missingPackages.take(20).join(", ")}. '
          'Watch: $watching. Unresolved calls: $unresolved. '
          'Duplicate types: ${ambiguous.take(20).join(", ")}');
      return result.toString();
    }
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
