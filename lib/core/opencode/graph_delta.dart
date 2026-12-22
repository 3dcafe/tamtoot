part of 'tools.dart';

typedef _BaseLimits = ({
  int depth, int minDepth, int bytes, String size, String rate, int batches,
});

/// One observation per reconciled batch of source changes, shared across
/// stores. Background LSP checkpoints must not increase the edit rate.
class _ProjectActivity {
  int files = 0;
  final _recent = <int>[];
  static const _windowMs = 60000;
  static const _busyAt = 12;

  void _expire(int now) {
    _recent.removeWhere((t) => t > now || now - t >= _windowMs);
  }

  void restore(Iterable<String> paths, Object? timestamps) {
    files = paths.where((p) => !p.startsWith('package:')).length;
    _recent.clear();
    if (timestamps is List) {
      _recent.addAll(timestamps.whereType<int>().take(_busyAt));
      _recent.sort();
    }
    _expire(DateTime.now().millisecondsSinceEpoch);
  }

  void observe(int localFiles, {required bool edited}) {
    files = localFiles;
    final now = DateTime.now().millisecondsSinceEpoch;
    _expire(now);
    if (!edited) return;
    if (_recent.length == _busyAt) _recent.removeAt(0);
    _recent.add(now);
  }

  List<int> get timestamps {
    _expire(DateTime.now().millisecondsSinceEpoch);
    return List.of(_recent);
  }

  _BaseLimits limits(int baseBytes) {
    _expire(DateTime.now().millisecondsSinceEpoch);
    final (size,depth,floor) = files < 200
        ? ('small',16,256 * 1024)
        : files < 1500 ? ('medium',32,1024 * 1024)
        : ('large',48,4 * 1024 * 1024);
    final (rate,weight) = _recent.length >= _busyAt
        ? ('busy',4) : _recent.length >= 4 ? ('active',3) : ('quiet',2);
    return (
      depth:depth * weight ~/ 2,
      minDepth:depth * weight ~/ 8,
      bytes:(math.max(floor,baseBytes) * weight + 1) ~/ 2,
      size:size,rate:rate,batches:_recent.length,
    );
  }
}

/// The old .json.gz pathname now holds a small commit pointer. Each immutable
/// gzip segment stores updates and tombstones keyed by section and source path.
class _DeltaStore {
  Timer? _delay;
  bool _queued = false, _running = false, _closed = false;
  int _epoch = 0, _discarded = 0;
  Completer<void>? _maintenanceLock;
  void Function()? _pendingWrite;
  bool _pendingFull = false, _writeFailed = false;
  Set<String> _live = {};
  int _cleanupJobs = 0;
  _DeltaStore(this.head,this.activity,{this.structural = false});
  final File head;
  final _ProjectActivity activity;
  final bool structural;
  late final Directory directory = Directory('${head.path}.parts');
  String? _tip;
  String? _schema;
  final _previous = <String,Map<String,Object>>{};
  int _baseBytes = 0, _deltaBytes = 0, _compactions = 0;
  String _lastReason = 'none';
  bool _cleanupPending = false, _deferred = false;
  int written = 0, removed = 0, bytes = 0, depth = 0;
  File get _profile => File('${directory.path}/performance.json');
  _CacheMetrics? _loaded;
  _CacheMetrics get _perf => _loaded ??= _CacheMetrics.load(directory,_profile);

  void _checkpoint() {
    if ((_loaded?.pending ?? 0) == 0) return;
    try {
      if (FileSystemEntity.typeSync(directory.path,followLinks:false) !=
          FileSystemEntityType.directory) return;
      if (FileSystemEntity.typeSync(_profile.path,followLinks:false) ==
          FileSystemEntityType.link) return;
      _replace(_profile,_perf.encode());
    } on FileSystemException {
      _perf.saveErrors++;
    }
    _perf.pending = 0;
  }

  ({_BaseLimits base, int depth, int minDepth, int bytes}) get _limits {
    final base = activity.limits(_baseBytes);
    return (base:base,depth:_perf.scale(base.depth),
        minDepth:_perf.scale(base.minDepth),bytes:_perf.scale(base.bytes));
  }

  _RpcMap get metrics {
    final p = _limits;
    return {
      ..._perf.report,
      'background':this._backgroundState,'discardedThisSession':_discarded,
      'writePending':_pendingWrite != null,'deferredWriteFailed':_writeFailed,
      'cleanupJobs':_cleanupJobs,'cleanupPending':_cleanupPending,
      'segments':depth,'baseBytes':_baseBytes,'deltaBytes':_deltaBytes,
      'compactions':_compactions,'lastReason':_lastReason,
      'size':p.base.size,'rate':p.base.rate,
      'baseline':{'depth':p.base.depth,'minDepth':p.base.minDepth,'bytes':p.base.bytes},
      'effective':{'depth':p.depth,'minDepth':p.minDepth,'bytes':p.bytes},
    };
  }

  String get summary {
    final policy = _limits;
    return 'last write: $written rows, $removed removed, $bytes bytes, $depth segments, '
      'base $_baseBytes bytes, deltas $_deltaBytes bytes, '
      'policy ${policy.base.size}/${policy.base.rate} (${activity.files} local files, '
      '${policy.base.batches == 12 ? "12+" : policy.base.batches} batches/60s), '
      'feedback ${_perf.percent}%, '
      'depth limit ${policy.depth}, size limit ${policy.bytes} bytes from ${policy.minDepth} segments, '
      'auto compactions $_compactions (last: $_lastReason)'
      ', background ${this._backgroundState}'
      '${_pendingWrite != null ? ", write pending" : ""}'
      '${_writeFailed ? ", deferred write failed" : ""}'
      '${_deferred ? ", compaction pending" : ""}'
      '${_cleanupPending ? ", cleanup pending" : ""}';
  }

  String? _reason(int segments, int deltaBytes) {
    final policy = _limits;
    if (segments >= policy.depth) return 'depth';
    if (segments >= policy.minDepth && deltaBytes >= policy.bytes) return 'size';
    return null;
  }

  File get _lockFile => File('${directory.path}/writer.lock');

  File _part(String id) {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id)) throw const FormatException();
    return File('${directory.path}/$id.gz');
  }

  _RpcMap _decode(List<int> data) =>
      jsonDecode(utf8.decode(gzip.decode(data))) as _RpcMap;

  void reset() {
    this._cancelQueued();
    _live = {};
    _tip = null;
    _schema = null;
    _previous.clear();
    depth = _baseBytes = _deltaBytes = _compactions = 0;
    _lastReason = 'none';
    _cleanupPending = _deferred = false;
  }

  // Read newest first. Even a tombstone masks every earlier value of its key.
  _RpcMap read() {
    if (FileSystemEntity.typeSync(directory.path,followLinks:false) ==
        FileSystemEntityType.link) throw const FormatException();
    // A concurrent compaction can retire the chain between reading the
    // pointer and opening a segment. Retry against the published pointer.
    try {
      return _readChain();
    } on FileSystemException {
      return _readChain();
    }
  }

  _RpcMap _readChain({_RpcMap? snapshot}) {
    reset();
    final timer = Stopwatch()..start();
    var replayUs = 0;
    final pointer = snapshot ?? _decode(head.readAsBytesSync());
    if (pointer['layout'] != 'segments-1') return pointer; // legacy snapshot
    final metadata = pointer['meta'] as _RpcMap;
    final result = <String,dynamic>{...metadata};
    final visited = <String>{};
    final keys = <String,Set<String>>{};
    String? id = pointer['tip'] as String;
    while (id != null) {
      if (!visited.add(id)) throw const FormatException();
      final start = timer.elapsedMicroseconds;
      final packed = _part(id).readAsBytesSync();
      if (sha256.convert(packed).toString() != id) throw const FormatException();
      final part = _decode(packed);
      if (part['parent'] == null) {
        _baseBytes = packed.length;
      } else {
        _deltaBytes += packed.length;
      }
      for (final section in (part['changes'] as _RpcMap).entries) {
        final rows = (result[section.key] ??= <String,dynamic>{}) as _RpcMap;
        final seen = keys[section.key] ??= {};
        for (final e in (section.value as _RpcMap).entries) {
          if (seen.add(e.key) && e.value != null) rows[e.key] = e.value;
        }
      }
      id = part['parent'] as String?;
      if (id != null) replayUs += timer.elapsedMicroseconds - start;
    }
    if (snapshot != null) return {for (final k in keys.keys) k:result[k]};
    _tip = pointer['tip'] as String;
    _live = visited;
    _schema = jsonEncode(metadata);
    depth = visited.length;
    _compactions = pointer['compactions'] as int? ?? 0;
    _lastReason = pointer['lastReason'] as String? ?? 'none';
    if (structural && result['units'] is _RpcMap) {
      activity.restore((result['units'] as _RpcMap).keys,pointer['recentEdits']);
    }
    timer.stop();
    _perf.record('restore',timer.elapsedMicroseconds);
    if (depth > 1) _perf.record('replay',replayUs);
    if (_reason(depth,_deltaBytes) != null) {
      this._schedule();
    } else {
      this._scheduleCleanup(visited);
    }
    _checkpoint();
    return result;
  }

  // Values are immutable once published by a parser or provider.
  void remember(String section, Map<String,Object> rows) {
    _previous[section] = Map<String,Object>.of(rows);
  }

  void _replace(File target, List<int> data) {
    final tmp = File('${target.path}.$pid.${math.Random.secure().nextInt(1<<30)}.tmp');
    try {
      tmp.writeAsBytesSync(data,flush:true);
      tmp.renameSync(target.path);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  }

  void commit(_RpcMap metadata, Map<String,Map<String,Object>> sections,
      Object Function(String,Object) encode, {bool compact = false}) {
    // Each caller provides the entire current snapshot. Coalesce only while
    // maintenance owns the writer slot, retaining a requested full rewrite.
    if (_maintenanceLock != null) {
      final snapshot = {
        for (final e in sections.entries) e.key:Map<String,Object>.of(e.value),
      };
      _pendingFull = _pendingFull || compact;
      _pendingWrite = () => commit(metadata,snapshot,encode,compact:_pendingFull);
      return;
    }
    final schema = jsonEncode(metadata);
    directory.createSync(recursive:true);
    if (FileSystemEntity.typeSync(directory.path,followLinks:false) !=
        FileSystemEntityType.directory) throw const FormatException();
    final lock = _lockFile.openSync(mode:FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
      final timer = Stopwatch()..start();
      final full = compact || _tip == null ||
          !_part(_tip!).existsSync() || !head.existsSync();
      final changes = <String,_RpcMap>{};
      var count = 0, deletions = 0;
      for (final section in sections.entries) {
        final old = full ? const <String,Object>{} :
            _previous[section.key] ?? const <String,Object>{};
        final delta = changes[section.key] = <String,dynamic>{};
        for (final e in section.value.entries) {
          final before = old[e.key];
          if (before == e.value) continue;
          if (before is Set<String> && e.value is Set<String>) {
            final now = e.value as Set<String>;
            if (before.length == now.length && before.containsAll(now)) continue;
          }
          final value = encode(section.key,e.value);
          if (before != null && jsonEncode(encode(section.key,before)) == jsonEncode(value)) continue;
          delta[e.key] = value;
          count++;
        }
        for (final path in old.keys) {
          if (section.value.containsKey(path)) continue;
          delta[path] = null;
          deletions++;
        }
      }
      written = removed = bytes = 0;
      if (full || schema != _schema || count + deletions > 0) {
        final packed = gzip.encode(utf8.encode(jsonEncode({
          'parent':full ? null : _tip,'changes':changes,
        })));
        _publish(metadata,packed,full:full);
        timer.stop();
        _perf.record(full ? 'full' : 'delta',timer.elapsedMicroseconds);
        written = count;
        removed = deletions;
        if (full) {
          this._cancelQueued();
        } else if (_reason(depth,_deltaBytes) != null) {
          this._schedule();
        }
        if (full || _perf.pending >= 8) _checkpoint();
      }
      for (final section in sections.entries) {
        remember(section.key,section.value);
      }
      _writeFailed = false;
    } finally {
      lock.closeSync();
    }
  }

  void _publish(_RpcMap metadata, List<int> packed,
      {required bool full}) {
    final id = sha256.convert(packed).toString();
    final pointer = gzip.encode(utf8.encode(jsonEncode({
      'layout':'segments-1','meta':metadata,'tip':id,
      'compactions':_compactions,'lastReason':_lastReason,
      if (structural) 'recentEdits':activity.timestamps,
    })));
    _replace(_part(id),packed);
    _replace(head,pointer);
    _tip = id;
    _schema = jsonEncode(metadata);
    bytes = packed.length + pointer.length;
    if (full) {
      depth = 1;
      _baseBytes = packed.length;
      _deltaBytes = 0;
      _deferred = false;
      _live = {id};
      this._scheduleCleanup(_live);
    } else {
      _live.add(id);
      depth++;
      _deltaBytes += packed.length;
    }
  }

  Future<bool> _obsolete(FileSystemEntity entry, Set<String> live) async {
    if (entry is! File) return false;
    final name = entry.path.split(Platform.pathSeparator).last;
    // A killed graph isolate cannot remove its worker's staging files.
    if (RegExp(r'^compact-\d+-\d+\.tmp\.(base|head)$').hasMatch(name)) {
      return DateTime.now().difference(await entry.lastModified()).inDays >= 1;
    }
    return RegExp(r'^[a-f0-9]{64}\.gz$').hasMatch(name) &&
        !live.contains(name.substring(0,64));
  }

}
