part of 'tools.dart';

String? _languageId(String path) => switch (path.split('.').last) {
  'ts' => 'typescript',
  'tsx' => 'typescriptreact',
  'js' => 'javascript',
  'jsx' => 'javascriptreact',
  'cs' => 'csharp',
  _ => null,
};

String _lspPath(String path) {
  final normalized = File(path).absolute.uri.normalizePath().toFilePath();
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

String _serverIdentity(_RpcMap options) {
  final args = options['args'];
  final programs = <String>[];
  for (final item in [options['command'], if (args is List) ...args]) {
    if (item is! String || !File(item).isAbsolute) continue;
    final stat = File(item).statSync();
    if (stat.type != FileSystemEntityType.directory) {
      programs.add('$item:${stat.size}:${stat.modified}:${stat.changed}');
    }
  }
  return _fingerprint([options,programs]);
}

bool _isScriptManifest(String path) =>
    path.endsWith('.json') && !path.endsWith('packages.lock.json') ||
    path.endsWith('yarn.lock') || path.endsWith('pnpm-lock.yaml');

class _LspGraph {
  _LspGraph(this.lifecycle);
  final SendPort lifecycle;
  final sessions = <String,_LspSession>{};
  final results = <String,_LspResult>{};
  String? _signature;
  String _fallback = 'LSP disabled.';
  _RpcMap config = {};
  Map<String,String> manifests = {};
  bool needsLink = false;
  bool _busy = false;

  String get status => sessions.isEmpty ? _fallback :
      'LSP: ${sessions.values.map((s) => s.status).join("; ")}.';

  Iterable<String> hover(String name) sync* {
    for (final file in results.values) {
      yield* file.details[name] ?? const <String>{};
    }
  }

  void activity() {
    final busy = sessions.values.any((s) => s.running);
    if (_busy == busy) return;
    _busy = busy;
    lifecycle.send(('lsp-busy',busy ? 1 : 0));
  }

  Future<void> stop() async {
    await Future.wait(sessions.values.map((s) => s.stop()));
    sessions.clear();
    activity();
  }

  bool configChanged(String root, List<String> manifests) {
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    final signature = StringBuffer();
    config = {};
    _fallback = 'LSP disabled.';
    try {
      if (home != null && Directory(home).isAbsolute) {
        final file = File('$home/.tamtoot/lsp.json');
        if (file.existsSync()) {
          if (file.lengthSync() > 256*1024) throw const FormatException();
          final text = file.readAsStringSync();
          signature.write(text);
          final data = jsonDecode(text) as _RpcMap;
          final projects = data['projects'] as _RpcMap;
          for (final entry in projects.entries) {
            if (Directory(entry.key).isAbsolute &&
                _lspPath(entry.key) == _lspPath(root)) {
              config = entry.value as _RpcMap;
              break;
            }
          }
        }
      }
    } catch (_) {
      config = {};
      _fallback = 'LSP: invalid user configuration.';
    }
    this.manifests = {};
    if (config.isNotEmpty) {
      for (final settings in config.values.whereType<_RpcMap>()) {
        signature.write(_serverIdentity(settings));
      }
      manifests.sort();
      for (final path in manifests) {
        final file = File(path);
        final stat = file.statSync();
        try {
          this.manifests[path] = stat.size <= 2 * 1024 * 1024
              ? sha256.convert(file.readAsBytesSync()).toString()
              : '${stat.size}:${stat.modified}:${stat.changed}';
        } on FileSystemException {
          this.manifests[path] = 'unavailable';
        }
        signature.write('$path:${this.manifests[path]}');
      }
    }
    final next = sha256.convert(utf8.encode('$signature$_fallback')).toString();
    final failed = sessions.values.any((s) => s.dead);
    if (next == _signature && !failed) return false;
    _signature = next;
    return true;
  }

  Future<void> refresh(_ProjectIndex index, bool force) async {
    final libs = _Libraries(index.units,index.package,index.packageAliases);
    final updates = <Future<void>>[];
    for (final server in ['typescript','csharp']) {
      final options = config[server];
      final files = <String,_Unit>{
        for (final u in index.units.values)
          if (_languageId(u.path) != null && (server == 'csharp') == u.path.endsWith('.cs'))
            u.path:u,
      };
      final enabled = options is _RpcMap && options['disabled'] != true && files.isNotEmpty;
      final old = sessions[server];
      if (old != null && (!enabled || old.dead || old.failure != null ||
          _serverIdentity(options as _RpcMap) != old.identity)) {
        sessions.remove(server);
        await old.stop();
      }
      if (!enabled) continue;
      final session = sessions.putIfAbsent(server,
          () => _LspSession(this,server,index.root,options as _RpcMap,index.cache));
      updates.add(session.update(files,libs,{
        for (final e in manifests.entries)
          if ((server == 'typescript') == _isScriptManifest(e.key)) e.key:e.value,
      },force));
    }
    await Future.wait(updates);
    if (config.isNotEmpty) _fallback = 'LSP: no enabled matching server.';
    activity();
  }
}

class _LspSession {
  _LspSession(this.graph,this.name,this.root,this.options,_GraphCache base)
      : disk = _SemanticCache(base,name),
        identity = _serverIdentity(options),
        client = _LspClient(root,graph.lifecycle,options['settings'] is _RpcMap
            ? options['settings'] as _RpcMap : {});
  final _LspGraph graph;
  final String name,root,identity;
  final _RpcMap options;
  final _LspClient client;
  final _SemanticCache disk;
  String environment = '';
  int _completedSinceSave = 0, _checkpoint = 64;
  bool _unsaved = false;
  bool _compact = false;
  _RpcMap? capabilities;
  Map<String,_Unit> files = {}, byPath = {};
  Map<String,String> manifests = {};
  final queue = <String>{};
  final sync = <String>{};
  final events = <String,int>{};
  late _Libraries libs;
  bool running = false, disposed = false;
  int revision = 0, affected = 0;
  String? failure;
  bool get dead => !running && client._closed && failure == null;
  String get status {
    final completed = files.keys.map((p) => graph.results[p]).whereType<_LspResult>();
    final state = failure ?? (dead ? 'disconnected' : running ? 'indexing' : 'ready');
    return '$name $state pid=${client.processId ?? "-"} '
        '${completed.length}/${files.length} files, pending ${queue.length}, affected $affected, '
        '${completed.fold<int>(0,(n,f)=>n+f.links)} links, '
        '${completed.fold<int>(0,(n,f)=>n+f.hovers)} hovers, '
        '${completed.fold<int>(0,(n,f)=>n+f.missed)} unmatched, '
        '${completed.fold<int>(0,(n,f)=>n+f.errors)} errors, ${disk.summary}';
  }

  String _environment(_Libraries libraries,Map<String,String> configs) {
    final duplicates = _duplicateNames(libraries,
        (p) => name == 'csharp' ? p.endsWith('.cs') : _scriptFile.hasMatch(p));
    return _fingerprint([name,identity,configs,duplicates]);
  }

  void _save() {
    if (!_unsaved) return;
    final complete = <String,_LspResult>{
      for (final p in files.keys)
        if (graph.results[p]?.errors == 0) p:graph.results[p]!,
    };
    disk.save(environment,{for (final u in files.values) u.path:u.digest},
        _reverse(files),complete,_encodeLsp,compact:_compact && queue.isEmpty);
    _unsaved = disk.state == 'write failed';
    if (!_unsaved && queue.isEmpty) _compact = false;
    _completedSinceSave = 0;
  }

  Future<void> update(Map<String,_Unit> next,_Libraries libraries,
      Map<String,String> configs,bool force) async {
    final changed = <String>{
      for (final p in {...files.keys,...next.keys})
        if (files[p]?.digest != next[p]?.digest) p,
    };
    final initial = files.isEmpty;
    var rebuild = force || initial;
    for (final p in {...manifests.keys,...configs.keys}) {
      if (manifests[p] == configs[p]) continue;
      rebuild = true;
      if (files.isNotEmpty) events[p] = !configs.containsKey(p) ? 3 : manifests.containsKey(p) ? 2 : 1;
    }
    manifests = configs;
    // A changed collision set changes the qualified keys in graph_linker.
    if (!rebuild) {
      for (final n in {...libs.definitions.keys,...libraries.definitions.keys}) {
        if (((libs.definitions[n]?.length ?? 0) > 1) !=
            ((libraries.definitions[n]?.length ?? 0) > 1)) {
          changed.addAll(libs.definitions[n] ?? const <String>{});
          changed.addAll(libraries.definitions[n] ?? const <String>{});
        }
      }
      changed.removeWhere((p) => !files.containsKey(p) && !next.containsKey(p));
    }
    libs = libraries;
    if (!rebuild && changed.isEmpty) return;
    environment = _environment(libraries,configs);
    revision++;
    client.cancelAnalysis();
    final dirty = rebuild ? {...files.keys,...next.keys} : _dependents(next,changed);
    if (initial && !force) {
      final restored = await disk.restore(environment,
          {for (final u in next.values) u.path:u.digest},_reverse(next),_decodeLsp);
      if (disk.reader.cancelled) return;
      graph.results.addAll(restored);
      if (restored.isNotEmpty) graph.needsLink = true;
      disk.reused = restored.length;
      dirty.removeAll(restored.keys);
      changed.removeAll(restored.keys);
    }
    _compact = _compact || force;
    _unsaved = _unsaved || force || !initial || dirty.isNotEmpty || disk.needsPrune;
    for (final p in changed) {
      if (initial) break;
      final path = File('$root/$p').absolute.path;
      events[path] = !next.containsKey(p) ? 3 : files.containsKey(p) ? 2 : 1;
    }
    sync.addAll(changed);
    if (force) sync.addAll(next.keys);
    for (final p in dirty) {
      graph.results.remove(p);
    }
    files = next;
    byPath = {for (final u in files.values) _lspPath('$root/${u.path}'):u};
    queue.removeWhere((p) => !next.containsKey(p));
    final rest = queue.toList();
    queue..clear()..addAll(changed.where(next.containsKey))
        ..addAll(dirty.where(next.containsKey))..addAll(rest);
    affected = dirty.where(next.containsKey).length;
    if (capabilities == null) {
      if (queue.isEmpty) {
        _save();
        return;
      }
      sync.addAll(queue);
    }
    if (!running && failure == null) unawaited(_pump());
  }

  Set<String> _dependents(Map<String,_Unit> next,Set<String> changed) =>
      _affectedFiles(changed,_reverse(next));

  Map<String,Set<String>> _reverse(Map<String,_Unit> next) {
    final reverse = <String,Set<String>>{};
    final symbols = <String,Set<String>>{};
    for (final u in [...files.values,...next.values]) {
      for (final symbol in [...u.classes,...u.functions.where((n)=>!n.contains('.'))]) {
        (symbols[symbol] ??= {}).add(u.path);
      }
    }
    for (final u in next.values) {
      void depends(String? p) {
        if (p != null && p != u.path) (reverse[p] ??= {}).add(u.path);
      }
      for (final p in graph.results[u.path]?.references ?? const <String>{}) {
        depends(p);
      }
      for (final n in u.refs.keys) {
        for (final p in symbols[n] ?? const <String>{}) {
          depends(p);
        }
      }
      if (name == 'typescript') {
        for (final d in u.directives) {
          if (d.startsWith('named:') || d.startsWith('namespace:') ||
              d.startsWith('forward:') || d.startsWith('star:')) {
            final uri = d.startsWith('star:') ? d.substring(5) : d.split(' ').last;
            if (uri.isNotEmpty) depends(libs._scriptTarget(u.path,uri));
          }
        }
      }
    }
    return reverse;
  }

  Future<void> stop() async {
    disposed = true;
    revision++;
    _save();
    await disk.store?._stopCompaction();
    for (final p in files.keys) {
      graph.results.remove(p);
    }
    await client.stop();
  }

  Future<void> _pump() async {
    running = true;
    graph.activity();
    try {
      capabilities ??= await client.start(options);
      while (!disposed && (queue.isNotEmpty || sync.isNotEmpty || events.isNotEmpty)) {
        final epoch = revision;
        if (events.isNotEmpty) {
          client.notify('workspace/didChangeWatchedFiles',{'changes':[
            for (final e in events.entries) {'uri':File(e.key).uri.toString(),'type':e.value},
          ]});
          events.clear();
        }
        // Synchronize all edits before resolving callers in other documents.
        while (sync.isNotEmpty && revision == epoch) {
          final p = sync.first;
          final file = File('$root/$p');
          final uri = file.absolute.uri.toString();
          final unit = files[p];
          if (unit == null) {
            client.closeDocument(uri);
          } else {
            try {
              final text = await file.readAsString();
              if (epoch != revision) break;
              if (sha256.convert(utf8.encode(text)).toString() != unit.digest) {
                queue.remove(p);
                client.closeDocument(uri);
              } else {
                client.syncDocument(uri,_languageId(p)!,text);
                await client.flush();
              }
            } on FileSystemException {
              if (epoch != revision) break;
              queue.remove(p);
              client.closeDocument(uri);
            }
          }
          sync.remove(p);
        }
        if (disposed || epoch != revision || queue.isEmpty) continue;
        final path = queue.first;
        final result = _LspResult();
        try {
          await result.analyze(client,capabilities!,files[path]!,byPath,libs,
              () => !disposed && epoch == revision);
        } on _ObsoleteLspWork {
          continue;
        }
        if (disposed || epoch != revision) continue;
        queue.remove(path);
        graph.results[path] = result;
        graph.needsLink = true;
        _unsaved = true;
        if (++_completedSinceSave >= _checkpoint && queue.isNotEmpty) {
          _save();
          _checkpoint *= 2;
        }
      }
    } catch (e) {
      if (!disposed) {
        failure = 'partial/failed (${e.runtimeType})';
        client.close();
      }
    } finally {
      if (!disposed) _save();
      running = false;
      graph.activity();
    }
  }
}

class _ObsoleteLspWork implements Exception {}

class _LspResult {
  final targets = <(String,int),String?>{};
  final details = <String,Set<String>>{};
  final references = <String>{};
  int links = 0, hovers = 0, missed = 0, errors = 0;
  void _detail(String name,String text) {
    for (final k in {_bare(name),..._bare(name).split('.')}) {
      final lines = details[k] ??= {};
      if (lines.length < 60) lines.add(text);
    }
  }

  Future<void> analyze(_LspClient client,_RpcMap capabilities,_Unit unit,
      Map<String,_Unit> byPath,_Libraries libs,bool Function() current) async {
    final definitions = capabilities['definitionProvider'];
    final hover = capabilities['hoverProvider'];
    final canDefine = definitions != null && definitions != false;
    final canHover = hover != null && hover != false;
    if (!canDefine && !canHover) throw const ToolFailure('No LSP providers');
    final document = {'uri':File('${client.root}/${unit.path}').absolute.uri.toString()};
    Future<dynamic> ask(String method,int line,int column) async {
      if (!current()) throw _ObsoleteLspWork();
      try {
        return await client.request('textDocument/$method',{
          'textDocument':document,'position':{'line':line,'character':column},
        });
      } on TimeoutException {
        errors++;
        return null;
      } on ToolFailure {
        if (client._closed) rethrow;
        errors++;
        return null;
      }
    }
    Future<void> describe(String name,int line,int column,[String? target]) async {
      if (!canHover) return;
      final result = await ask('hover',line,column);
      if (result is! Map) return;
      final contents = result['contents'];
      final values = contents is List ? contents : [contents];
      final text = values.map((v) => v is Map ? v['value'] : v)
          .whereType<String>().join(' ').replaceAll(RegExp(r'\s+'),' ').trim();
      if (text.isEmpty) return;
      hovers++;
      final row = '${unit.path}:${line+1}:${column+1} [LSP] $name '
          '${target == null ? "" : "-> $target "}${text.length > 600 ? text.substring(0,600) : text}';
      _detail(name,row);
      if (target != null) _detail(target,row);
    }
    {
      for (final call in unit.calls) {
        final line = int.parse(call.location.split(':').last)-1;
        String? resolved;
        if (canDefine) {
          final response = await ask('definition',line,call.column);
          final locations = response is List ? response : [response];
          final destinations = <String>{};
          var incomplete = false;
          for (final loc in locations) {
            final match = _destination(loc,byPath,libs);
            if (match == null) {
              incomplete = true;
            } else {
              destinations.add(match);
            }
          }
          if (!incomplete && destinations.length == 1) {
            resolved = destinations.single;
            targets[(call.location,call.column)] = resolved;
            links++;
          } else {
            missed++;
            if (response is Map || (response is List && response.isNotEmpty)) {
              // A server-reported external or ambiguous target must not
              // become a guessed project-local dependency.
              targets[(call.location,call.column)] = null;
            }
          }
        }
        await describe(call.from,line,call.column,resolved);
      }
      if (canHover) {
        final symbols = {...unit.variables,...unit.declarations};
        for (final item in symbols.entries) {
          final pos = item.key.split(':');
          await describe(item.value,int.parse(pos.first),int.parse(pos.last));
        }
      }
    }
  }

  String? _destination(dynamic loc,Map<String,_Unit> files,_Libraries libs) {
    if (loc is! Map) return null;
    final raw = loc['targetUri'] ?? loc['uri'];
    if (raw is! String) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.scheme != 'file') return null;
    final unit = files[_lspPath(uri.toFilePath())];
    if (unit == null) return null;
    references.add(unit.path);
    final range = loc['targetSelectionRange'] ?? loc['range'] ?? loc['targetRange'];
    if (range is! Map) return null;
    final start = range['start'];
    if (start is! Map) return null;
    final line = start['line'];
    final column = start['character'];
    final exact = unit.declarations['$line:$column'];
    if (exact != null) return libs.key(unit.path,exact);
    final end = range['end'];
    if (end is! Map || line is! int || column is! int || end['character'] is! int ||
        end['line'] != line) return null;
    final candidates = unit.declarations.entries.where((e) {
      if (!e.key.startsWith('$line:')) return false;
      final col = int.parse(e.key.split(':').last);
      return col >= column && col < (end['character'] as int);
    });
    return candidates.length == 1 ? libs.key(unit.path,candidates.single.value) : null;
  }
}
