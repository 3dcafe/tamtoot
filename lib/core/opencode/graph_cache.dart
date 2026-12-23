part of 'tools.dart';

String? _graphHome = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];

void configureGraphStorage(String directory) {
  if (Directory(directory).isAbsolute) _graphHome = directory;
}

// Keep isolate entry points outside the providers so only plain inputs
// cross the boundary. Isolate.run transfers ownership of the decoded rows.
Future<(_GraphCache,Map<String,_Unit>)> _readProject(String root) async {
  final home = _graphHome;
  try {
    return await Isolate.run(() {
      final cache = _GraphCache(root,home:home);
      final units = cache.load();
      return (cache,units);
    });
  } catch (_) {
    final empty = _GraphCache(root)..state = 'invalid';
    return (empty, <String,_Unit>{});
  }
}

// Readers never write to disk. A superseded result can safely be dropped
// even if the OS is still completing an outstanding file read.
class _RestoreGate {
  Completer<void>? _stop;
  bool cancelled = false;

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    _stop?.complete();
  }

  Future<T?> wait<T extends Object>(Future<T> task) async {
    final stop = Completer<void>();
    _stop = stop;
    if (cancelled) stop.complete();
    try {
      return await Future.any<T?>([task,stop.future.then<T?>((_) => null)]);
    } finally {
      _stop = null;
    }
  }
}

/// Store the parser output, never the source text or absolute source paths.
/// Bump when changing the parser or the serialized facts.
class _GraphCache {
  _GraphCache(String root,{String? home}) {
    home ??= _graphHome;
    if (home == null || !Directory(home).isAbsolute) return;
    final key = sha256.convert(utf8.encode(root));
    file = File('$home/.tamtoot/code-index/$key.json.gz');
  }

  static const version = 3;
  File? file;
  final activity = _ProjectActivity();
  late final _DeltaStore? store = file == null ? null :
      _DeltaStore(file!,activity,structural:true);
  String state = 'memory only';
  int reused = 0;

  Map<String, _Unit> load() {
    final source = file;
    if (source == null) return {};
    try {
      state = 'cold';
      if (!source.existsSync()) return {};
      final data = store!.read();
      if (data['version'] != version) {
        store?.reset();
        state = 'obsolete';
        return {};
      }
      final units = <String,_Unit>{};
      final rows = data['units'];
      for (final item in rows is Map ? rows.values : rows as List) {
        final u = _decodeUnit(item);
        units[u.path] = u;
      }
      store!.remember('units',units);
      state = 'restored';
      return units;
    } catch (_) {
      store?.reset();
      state = 'invalid';
      return {};
    }
  }

  void save(Map<String,_Unit> units,{required bool compact}) {
    if (store == null) return;
    try {
      store!.commit({'version':version},{'units':units},_encodeUnit,compact:compact);
      state = 'saved';
    } catch (_) {
      state = 'write failed';
    }
  }
}

_Unit _decodeUnit(dynamic item) {
  final u = _Unit.cached(item['path'] as String, item['digest'] as String);
  u.directives.addAll(List<String>.from(item['directives']));
  u.classes.addAll(List<String>.from(item['classes']));
  u.declarations.addAll(Map<String,String>.from(item['declarations']));
  u.variables.addAll(Map<String,String>.from(item['variables']));
  u.functions.addAll(List<String>.from(item['functions']));
  u.parents.addAll(Map<String,String>.from(item['parents']));
  u.returns.addAll(Map<String,String>.from(item['returns']));
  for (final e in (item['methods'] as Map).entries) {
    u.methods[e.key as String] = Map<String,int>.from(e.value);
  }
  for (final e in (item['fields'] as Map).entries) {
    u.fields[e.key as String] = Map<String,String>.from(e.value);
  }
  for (final e in (item['refs'] as Map).entries) {
    u.refs[e.key as String] = List<int>.from(e.value);
  }
  for (final e in ((item['columns'] as Map?) ?? const {}).entries) {
    u.columnsByName[e.key as String] = List<int>.from(e.value);
  }
  for (final r in item['relations'] as List) {
    u.relations.add((from: r[0] as String, to: r[1] as String,
        kind: r[2] as String, location: r[3] as String));
  }
  for (final c in item['calls'] as List) {
    u.calls.add((from: c[0] as String, owner: c[1] as String?,
        name: c[2] as String, receiver: c[3] as String?,
        hint: c[4] as String?, location: c[5] as String, column: c[6] as int));
  }
  return u;
}

Object _encodeUnit(String section, Object value) {
  final u = value as _Unit;
  return {
    'path': u.path, 'digest': u.digest, 'directives': u.directives,
    'declarations': u.declarations,
    'variables': u.variables,
    'classes': u.classes.toList(), 'functions': u.functions.toList(),
    'parents': u.parents, 'returns': u.returns, 'methods': u.methods,
    'fields': u.fields, 'refs': u.refs, 'columns':u.columnsByName,
    'relations': [for (final r in u.relations) [r.from,r.to,r.kind,r.location]],
    'calls': [for (final c in u.calls)
      [c.from,c.owner,c.name,c.receiver,c.hint,c.location,c.column]],
  };
}
