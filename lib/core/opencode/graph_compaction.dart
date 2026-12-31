part of 'tools.dart';

// Each project has its own graph isolate. Limit peak memory to one extra
// decoded snapshot per project, even when several providers reach a limit.
Future<void> _compactionQueue = Future<void>.value();

typedef _PreparedBase = ({
  String id, String sourceHash, int length,
});

// Keep the closure outside the store so Isolate.run never copies the graph.
Future<_PreparedBase?> _prepareBase(String path, String tip, String stage,
    String reason) => Isolate.run(() {
  final store = _DeltaStore(File(path),_ProjectActivity());
  if (FileSystemEntity.typeSync(store.directory.path,followLinks:false) !=
      FileSystemEntityType.directory) {
    return null;
  }
  final raw = store.head.readAsBytesSync();
  final pointer = store._decode(raw);
  if (pointer['layout'] != 'segments-1' || pointer['tip'] != tip) return null;
  final rows = store._readChain(snapshot:pointer);
  final packed = gzip.encode(utf8.encode(jsonEncode({
    'parent':null,'changes':rows,
  })));
  final id = sha256.convert(packed).toString();
  pointer['tip'] = id;
  pointer['compactions'] = (pointer['compactions'] as int? ?? 0) + 1;
  pointer['lastReason'] = reason;
  File('$stage.base')
    ..createSync(exclusive:true)
    ..writeAsBytesSync(packed,flush:true);
  File('$stage.head')
    ..createSync(exclusive:true)
    ..writeAsBytesSync(gzip.encode(utf8.encode(jsonEncode(pointer))),flush:true);
  return (id:id,sourceHash:sha256.convert(raw).toString(),
      length:packed.length);
});

extension _BackgroundCompaction on _DeltaStore {
  String get _backgroundState => _running ? 'running' :
      _queued || _delay != null ? 'queued' : 'idle';

  void _cancelQueued() {
    _epoch++;
    _delay?.cancel();
    _delay = null;
  }

  Future<void> _stopCompaction() async {
    _closed = true;
    _cancelQueued();
    _retryTimer?.cancel();
    _retryTimer = null;
    await _maintenanceLock?.future;
    await _activeWrite?.future;
    await _flushPendingWrite(closing:true);
    _checkpoint();
  }

  void _schedule() {
    if (_closed || _running || _queued || _delay != null) return;
    _delay = Timer(const Duration(milliseconds:350), () {
      _delay = null;
      _queued = true;
      _compactionQueue = _compactionQueue.then((_) => _runCompaction());
    });
  }

  Future<void> _runCompaction() async {
    _queued = false;
    final tip = _tip;
    final epoch = _epoch;
    final reason = _reason(depth,_deltaBytes);
    if (_closed || tip == null || reason == null) return;
    _running = true;
    final timer = Stopwatch()..start();
    final stage = '${directory.path}/compact-$pid-${DateTime.now().microsecondsSinceEpoch}${math.Random.secure().nextInt(1<<30)}.tmp';
    var published = false;
    try {
      final base = await _prepareBase(head.path,tip,stage,reason);
      if (_closed || epoch != _epoch || tip != _tip || base == null ||
          !await _installBase(base,stage,reason,tip,epoch)) {
        _discarded++;
        return;
      }
      published = true;
      if (epoch == _epoch) await _cleanup(_live);
      if (!_closed && epoch == _epoch) {
        _perf.record('compact',timer.elapsedMicroseconds);
        await _saveProfile();
      }
    } catch (_) {
      if (!_closed && epoch == _epoch && tip == _tip) {
        _perf.compactFailures++;
        _deferred = true;
      }
    } finally {
      if (!published) {
        for (final suffix in ['base','head']) {
          try {
            await File('$stage.$suffix').delete();
          } on FileSystemException {
            // The worker may have failed before writing either file.
          }
        }
      }
      _running = false;
      if (!_closed && (published || tip != _tip || epoch != _epoch) &&
          _reason(depth,_deltaBytes) != null) {
        _schedule();
      }
    }
  }

  // File locks alone cannot serialize local writes on every platform.
  // Reserve this store before yielding and drain the latest snapshot on exit.
  Future<bool> _withWriter(Future<bool> Function() action) async {
    final done = Completer<void>();
    _maintenanceLock = done;
    RandomAccessFile? lock;
    try {
      await _activeWrite?.future;
      lock = await _lockFile.open(mode:FileMode.append);
      await lock.lock(FileLock.exclusive);
      return await action();
    } finally {
      try {
        await lock?.close();
      } finally {
        _maintenanceLock = null;
        try {
          if (!_closed) unawaited(_flushPendingWrite());
        } finally {
          done.complete();
        }
      }
    }
  }

  Future<bool> _installBase(_PreparedBase base, String stage, String reason,
      String tip, int epoch) => _withWriter(() async {
    final raw = await head.readAsBytes();
    if (_closed || epoch != _epoch || _tip != tip ||
        sha256.convert(raw).toString() != base.sourceHash) {
      return false;
    }
    await File('$stage.base').rename(_part(base.id).path);
    await File('$stage.head').rename(head.path);
    _tip = base.id;
    _live = {base.id};
    _baseBytes = base.length;
    _deltaBytes = 0;
    depth = 1;
    _compactions++;
    _lastReason = reason;
    _deferred = false;
    return true;
  });

  void _scheduleCleanup(Set<String> live) {
    _cleanupJobs++;
    _compactionQueue = _compactionQueue.then((_) async {
      try {
        await _cleanup(live);
      } finally {
        _cleanupJobs--;
      }
    });
  }

  // Deltas extend the same live set. A new base replaces it, invalidating
  // any outstanding scan. Recheck candidates under the writer lock.
  Future<void> _cleanup(Set<String> live) async {
    bool current() => !_closed && identical(_live,live);
    if (!current()) return;
    try {
      final batch = <FileSystemEntity>[];
      Future<bool> removeBatch() => _withWriter(() async {
        if (!current() || _decode(await head.readAsBytes())['tip'] != _tip) {
          _cleanupPending = true;
          return false;
        }
        for (final entry in batch) {
          if (await _obsolete(entry,live)) await entry.delete();
        }
        batch.clear();
        return true;
      });

      await for (final entry in directory.list(followLinks:false)) {
        if (!current()) return;
        if (!await _obsolete(entry,live)) continue;
        batch.add(entry);
        if (batch.length == 4 && !await removeBatch()) return;
      }
      if (batch.isNotEmpty && !await removeBatch()) return;
      if (current()) _cleanupPending = false;
    } catch (_) {
      // Retry unreachable files on a subsequent load or full publication.
      _cleanupPending = true;
    }
  }

  Future<void> _saveProfile() async {
    final profile = _profile;
    final tmp = File('${profile.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp');
    final pending = _perf.pending;
    try {
      if (await FileSystemEntity.type(profile.path,followLinks:false) ==
          FileSystemEntityType.link) {
        return;
      }
      await tmp.writeAsBytes(_perf.encode(),flush:true);
      if (_closed || _perf.pending != pending) return;
      await tmp.rename(profile.path);
      if (_perf.pending == pending) _perf.pending = 0;
    } on FileSystemException {
      _perf.saveErrors++;
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } on FileSystemException {
        _perf.saveErrors++;
      }
    }
  }
}
