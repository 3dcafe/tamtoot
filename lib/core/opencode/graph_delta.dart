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
  Future<void> Function(bool)? _pendingWrite;
  Completer<void>? _activeWrite;
  bool get _hasWrites => _activeWrite != null || _pendingWrite != null;
  int _coalesced = 0;
  bool _activeFull = false;
  bool _pendingFull = false, _writeFailed = false;
  bool _retryConflict = false;
  String get writeState => _retryConflict ? 'write conflict' :
      _writeFailed ? 'write failed' : 'write pending';
  Timer? _retryTimer;
  int _retryCount = 0, _retryAttempts = 0;
  static const _retryDelaysMs = [250, 500, 1000, 2000, 4000, 8000];
  Set<String> _live = {};
  int _cleanupJobs = 0;
  _DeltaStore(this.head,this.activity,{this.structural = false});
  final File head;
  _ProjectActivity activity;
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
          FileSystemEntityType.directory) {
        return;
      }
      if (FileSystemEntity.typeSync(_profile.path,followLinks:false) ==
          FileSystemEntityType.link) {
        return;
      }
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
      'background':_backgroundState,'discardedThisSession':_discarded,
      'writeActive':_activeWrite != null,
      'fullWritePending':_pendingFull || _activeFull || (_tip == null && _hasWrites),
      'writesCoalesced':_coalesced,
      'writePending':_hasWrites,'deferredWriteFailed':_writeFailed,
      'writeRetryScheduled':_retryTimer != null,
      'writeConflict':_retryConflict,
      'writeRetriesThisSession':_retryAttempts,
      'writeRetriesExhausted':_writeFailed && _retryCount >= _retryDelaysMs.length,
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
      ', background $_backgroundState'
      '${_hasWrites ? ", write pending" : ""}'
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
    _clearPendingWrite();
    _cancelQueued();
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
        FileSystemEntityType.link) {
      throw const FormatException();
    }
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
    return result;
  }

  // The reader isolate never schedules maintenance or publishes files.
  // Resume only after validation and handoff to the owning graph.
  void resumeAfterRestore(_ProjectActivity shared) {
    activity = shared;
    if (_tip == null || _closed) return;
    if (_reason(depth,_deltaBytes) != null) {
      _schedule();
    } else {
      _scheduleCleanup(_live);
    }
    unawaited(_saveProfile());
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

  void _clearPendingWrite() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _pendingWrite = null;
    _retryCount = 0;
    _pendingFull = _writeFailed = false;
    _retryConflict = false;
  }

  Future<void> _flushPendingWrite({bool closing = false}) async {
    final write = _pendingWrite;
    if (_activeWrite != null || write == null || _maintenanceLock != null || _retryConflict) return;
    if (!closing && (_retryTimer != null ||
        (_writeFailed && _retryCount >= _retryDelaysMs.length))) {
      return;
    }
    if (_writeFailed) {
      _retryAttempts++;
      _retryCount++;
    }
    final done = Completer<void>();
    _activeWrite = done;
    _pendingWrite = null;
    final full = _pendingFull || _tip == null;
    _activeFull = full;
    _pendingFull = false;
    var success = false;
    try {
      await write(full);
      success = true;
      _retryCount = 0;
      _retryConflict = _writeFailed = false;
    } on FileSystemException {
      _writeFailed = true;
      if (closing || _closed || _retryCount >= _retryDelaysMs.length) return;
      _retryTimer = Timer(Duration(milliseconds:_retryDelaysMs[_retryCount]), () {
        _retryTimer = null;
        if (!_closed) unawaited(_flushPendingWrite());
      });
    } catch (_) {
      // Repeating a serialization failure with identical input cannot help.
      _writeFailed = true;
      _retryCount = _retryDelaysMs.length;
    } finally {
      if (!success) {
        if (_pendingFull) {
          _retryConflict = _writeFailed = false;
          _retryCount = 0;
          _retryTimer?.cancel();
          _retryTimer = null;
        }
        _pendingWrite ??= write;
        _pendingFull = _pendingFull || full;
      }
      _activeFull = false;
      _activeWrite = null;
      done.complete();
      if (!_closed && (success || !_writeFailed)) unawaited(_flushPendingWrite());
    }
  }

  void commit(_RpcMap metadata, Map<String,Map<String,Object>> sections,
      Object Function(String,Object) encode, {bool compact = false}) {
    // A newer complete snapshot supersedes every outstanding retry.
    if (_closed) return;
    if (_pendingWrite != null) _coalesced++;
    final snapshot = {
      for (final e in sections.entries) e.key:Map<String,Object>.of(e.value),
    };
    final exhausted = _retryCount >= _retryDelaysMs.length;
    if ((exhausted && !_retryConflict) || compact) {
      _retryTimer?.cancel();
      _retryTimer = null;
      _retryCount = 0;
      _writeFailed = false;
      _retryConflict = false;
    }
    _pendingFull = _pendingFull || compact;
    _pendingWrite = (full) => _writeSnapshot(metadata,snapshot,encode,full);
    unawaited(_flushPendingWrite());
  }

  _SegmentJob _fullJob(_RpcMap metadata, _Rows sections, _RowEncoder encode) =>
      (path:head.path,tip:null,metadata:metadata,schema:_schema,
       changes:sections,before:const <String,Map<String,Object>>{},encode:encode,
       total:_compactions,reason:_lastReason,edits:structural ? activity.timestamps : null);

  Future<_SegmentJob> _deltaJob(_RpcMap metadata, _Rows sections,
      _RowEncoder encode) async {
    final changes = <String,Map<String,Object?>>{};
    final before = <String,Map<String,Object>>{};
    var scanned = 0;
    final edits = structural ? activity.timestamps : null;
    for (final section in sections.entries) {
      final old = _previous[section.key] ?? const <String,Object>{};
      final delta = changes[section.key] = <String,Object?>{};
      final prior = before[section.key] = <String,Object>{};
      for (final e in section.value.entries) {
        if (++scanned % 1024 == 0) await Future<void>.delayed(Duration.zero);
        final previous = old[e.key];
        if (previous == e.value) continue;
        if (previous is Set<String> && e.value is Set<String>) {
          final now = e.value as Set<String>;
          if (previous.length == now.length && previous.containsAll(now)) continue;
        }
        if (previous != null) prior[e.key] = previous;
        delta[e.key] = e.value;
      }
      for (final key in old.keys) {
        if (++scanned % 1024 == 0) await Future<void>.delayed(Duration.zero);
        if (!section.value.containsKey(key)) delta[key] = null;
      }
    }
    return (path:head.path,tip:_tip,metadata:metadata,
        schema:_schema,changes:changes,before:before,encode:encode,
        total:_compactions,reason:_lastReason,edits:edits);
  }

  Future<void> _writeSnapshot(_RpcMap metadata, _Rows sections,
      _RowEncoder encode, bool compact) async {
    var job = compact || _tip == null ? _fullJob(metadata,sections,encode)
        : await _deltaJob(metadata,sections,encode);
    var result = await _writeInBackground(job);
    if (result.missing) {
      _activeFull = true;
      job = _fullJob(metadata,sections,encode);
      result = await _writeInBackground(job,missingTip:_tip);
    }
    if (result.conflict) {
      _retryConflict = true;
      throw StateError('Cache advanced during write');
    }
    _adopt(job,result,sections);
    if (_perf.pending >= 8 || job.tip == null) await _saveProfile();
  }

  void _adopt(_SegmentJob job, _SegmentResult result, _Rows sections) {
    written = result.count;
    removed = result.removed;
    bytes = result.bytes;
    final id = result.id;
    if (id != null) {
      _tip = id;
      _schema = jsonEncode(job.metadata);
      final full = job.tip == null;
      _perf.record(full ? 'full' : 'delta',result.micros);
      if (full) {
        _cancelQueued();
        depth = 1;
        _baseBytes = result.length;
        _deltaBytes = 0;
        _deferred = false;
        _live = {id};
        if (!_closed) _scheduleCleanup(_live);
      } else {
        _live.add(id);
        depth++;
        _deltaBytes += result.length;
        if (_reason(depth,_deltaBytes) != null) _schedule();
      }
    }
    for (final section in sections.entries) {
      _previous[section.key] = section.value;
    }
    _writeFailed = false;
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
