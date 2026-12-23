part of 'tools.dart';

String _fingerprint(Object? data) =>
    sha256.convert(utf8.encode(jsonEncode(data))).toString();

String _duplicateNames(_Libraries libs, bool Function(String) relevant) {
  final names = [
    for (final e in libs.definitions.entries)
      if (e.value.length > 1 && e.value.any(relevant)) e.key,
  ]..sort();
  return _fingerprint(names);
}

/// Invalidation uses the union of both graphs. A removed declaration or
/// export may no longer be reachable in the current graph.
Set<String> _affectedFiles(Set<String> changed, Map<String,Set<String>> reverse) {
  final dirty = {...changed};
  final todo = changed.toList();
  while (todo.isNotEmpty) {
    for (final p in reverse[todo.removeLast()] ?? const <String>{}) {
      if (dirty.add(p)) todo.add(p);
    }
  }
  return dirty;
}

Future<(String,bool,_DeltaStore?,Map<String,T>)> _readSemantic<T extends Object>(
    String path, String environment, Map<String,String> inputs,
    Map<String,Set<String>> reverse, T Function(_RpcMap) decode) =>
    Isolate.run(() {
      final disk = _SemanticCache._reader(path);
      final rows = disk._decodeSnapshot(environment,inputs,reverse,decode);
      return (disk.state,disk.needsPrune,disk._store,rows);
    });

class _SemanticCache {
  _SemanticCache._reader(String path) : activity = _ProjectActivity() {
    file = File(path);
    state = 'cold';
  }
  _SemanticCache(_GraphCache base, String provider) : activity = base.activity {
    final path = base.file?.path;
    if (path != null) {
      file = File('${path.substring(0,path.length-8)}.$provider.json.gz');
      state = 'cold';
    }
  }

  static const version = 1;
  File? file;
  final _ProjectActivity activity;
  _DeltaStore? _store;
  _DeltaStore? get store => file == null || state == 'restoring'
      ? null : (_store ??= _DeltaStore(file!,activity));
  bool needsPrune = false;
  late final reader = _RestoreGate();
  String state = 'memory only';
  int reused = 0;
  String get summary => 'cache ${store?._hasWrites == true ? store!.writeState : state}, '
      'reused at startup: $reused, ${store?.summary ?? ''}';

  Future<Map<String,T>> restore<T extends Object>(String environment,
      Map<String,String> inputs, Map<String,Set<String>> reverse,
      T Function(_RpcMap) decode) async {
    final source = file;
    if (source == null) return {};
    state = 'restoring';
    try {
      final result = await reader.wait(_readSemantic<T>(
          source.path,environment,inputs,reverse,decode));
      if (result == null || reader.cancelled) {
        state = 'cancelled';
        return {};
      }
      final (loadedState,prune,loadedStore,rows) = result;
      state = loadedState;
      needsPrune = prune;
      if (state == 'restored') {
        _store = loadedStore;
        _store?.resumeAfterRestore(activity);
      }
      return rows;
    } catch (_) {
      state = 'invalid';
      return {};
    }
  }

  Map<String,T> _decodeSnapshot<T extends Object>(String environment, Map<String,String> inputs,
      Map<String,Set<String>> reverse, T Function(_RpcMap) decode) {
    final source = file;
    if (source == null) return {};
    try {
      if (!source.existsSync()) return {};
      final data = store!.read();
      if (data['version'] != version || data['parser'] != _GraphCache.version ||
          data['environment'] != environment) {
        store?.reset();
        state = 'obsolete';
        return {};
      }
      final previous = Map<String,String>.from(data['inputs']);
      final changed = <String>{
        for (final p in {...previous.keys,...inputs.keys})
          if (previous[p] != inputs[p]) p,
      };
      needsPrune = previous.keys.any((p) => !inputs.containsKey(p));
      final oldReverse = <String,Set<String>>{};
      final both = <String,Set<String>>{
        for (final e in reverse.entries) e.key: {...e.value},
      };
      for (final e in (data['reverse'] as _RpcMap).entries) {
        final names = oldReverse[e.key] = Set<String>.from(e.value);
        (both[e.key] ??= {}).addAll(names);
      }
      final dirty = _affectedFiles(changed,both);
      final result = <String,T>{};
      final oldFiles = <String,T>{};
      for (final e in (data['files'] as _RpcMap).entries) {
        final item = oldFiles[e.key] = decode(e.value as _RpcMap);
        if (inputs.containsKey(e.key) && !dirty.contains(e.key)) {
          result[e.key] = item;
        }
      }
      final loaded = store!;
      loaded..remember('files',oldFiles)
        ..remember('inputs',previous)
        ..remember('reverse',oldReverse);
      state = 'restored';
      return result;
    } catch (_) {
      store?.reset();
      state = 'invalid';
      return {};
    }
  }

  void save<T extends Object>(String environment, Map<String,String> inputs,
      Map<String,Set<String>> reverse, Map<String,T> results,
      _RpcMap Function(T) encode, {required bool compact}) {
    if (store == null) return;
    try {
      store!.commit({
        'version':version, 'parser':_GraphCache.version, 'environment':environment,
      }, {
        'inputs':inputs, 'reverse':reverse, 'files':results,
      }, _semanticEncoder<T>(encode), compact:compact);
      state = 'saved';
      needsPrune = false;
    } catch (_) {
      state = 'write failed';
    }
  }
}

// Capture only the top-level encoder, never the provider or its result map.
_RowEncoder _semanticEncoder<T extends Object>(_RpcMap Function(T) encode) =>
    (section,value) => switch (section) {
      'files' => encode(value as T),
      'reverse' => (value as Set<String>).toList(),
      _ => value,
    };

_RpcMap _encodeDart(_SemanticFile f) => {
  'targets':[for (final e in f.targets.entries) [e.key.$1,e.key.$2,e.value]],
  'unknown':f.unknown, 'diagnostics':f.diagnostics,
  'references':f.references.toList(),
  'edges':[for (final e in f.edges) [e.from,e.to,e.kind,e.location]],
  'details':[for (final d in f.details) [d.names.toList(),d.text]],
};

_SemanticFile _decodeDart(_RpcMap data) {
  final f = _SemanticFile();
  for (final entry in (data['targets'] as List?) ?? const []) {
    f.targets[(entry[0] as String,entry[1] as int)] = entry[2] as String;
  }
  f.unknown = data['unknown'] as int;
  f.diagnostics = data['diagnostics'] as int;
  f.references.addAll(List<String>.from(data['references']));
  for (final e in data['edges'] as List) {
    f.edges.add((from:e[0] as String,to:e[1] as String,
        kind:e[2] as String,location:e[3] as String));
  }
  for (final d in data['details'] as List) {
    f.details.add((names:Set<String>.from(d[0]),text:d[1] as String));
  }
  return f;
}

_RpcMap _encodeLsp(_LspResult f) => {
  'links':f.links, 'hovers':f.hovers, 'missed':f.missed,
  'references':f.references.toList(),
  'targets':[for (final e in f.targets.entries) [e.key.$1,e.key.$2,e.value]],
  'details':{for (final e in f.details.entries) e.key:e.value.toList()},
};

_LspResult _decodeLsp(_RpcMap data) {
  final f = _LspResult();
  f.links = data['links'] as int;
  f.hovers = data['hovers'] as int;
  f.missed = data['missed'] as int;
  f.references.addAll(List<String>.from(data['references']));
  for (final t in data['targets'] as List) {
    f.targets[(t[0] as String,t[1] as int)] = t[2] as String?;
  }
  for (final e in (data['details'] as _RpcMap).entries) {
    f.details[e.key] = Set<String>.from(e.value);
  }
  return f;
}
