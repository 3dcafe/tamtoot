part of 'tools.dart';

typedef _Rows = Map<String,Map<String,Object>>;
typedef _RowEncoder = Object Function(String,Object);
typedef _SegmentJob = ({
  String path, String? tip, _RpcMap metadata, String? schema,
  Map<String,Map<String,Object?>> changes, _Rows before, _RowEncoder encode,
  int total, String reason, List<int>? edits,
});
typedef _SegmentResult = ({
  String? id, int count, int removed, int bytes, int length, int micros,
  bool conflict, bool missing,
});

// Keep the isolate closure independent of the graph and its live providers.
Future<_SegmentResult> _writeInBackground(_SegmentJob job,
    {String? missingTip}) => Isolate.run(() =>
        _writeSegment(job,missingTip:missingTip));

_SegmentResult _writeSegment(_SegmentJob job, {String? missingTip}) {
  _SegmentResult skipped({bool conflict = false, bool missing = false}) =>
      (id:null,count:0,removed:0,bytes:0,length:0,micros:0,
       conflict:conflict,missing:missing);
  final timer = Stopwatch()..start();
  final changes = <String,_RpcMap>{};
  var count = 0, removed = 0;
  for (final section in job.changes.entries) {
    final delta = changes[section.key] = <String,dynamic>{};
    for (final e in section.value.entries) {
      final item = e.value;
      if (item == null) {
        delta[e.key] = null;
        removed++;
        continue;
      }
      final value = job.encode(section.key,item);
      final old = job.before[section.key]?[e.key];
      if (old != null &&
          jsonEncode(job.encode(section.key,old)) == jsonEncode(value)) {
        continue;
      }
      delta[e.key] = value;
      count++;
    }
  }
  final tip = job.tip;
  if (tip != null && count + removed == 0 &&
      jsonEncode(job.metadata) == job.schema) {
    return skipped();
  }
  final packed = gzip.encode(utf8.encode(jsonEncode({
    'parent':tip,'changes':changes,
  })));
  final id = sha256.convert(packed).toString();
  final pointer = gzip.encode(utf8.encode(jsonEncode({
    'layout':'segments-1','meta':job.metadata,'tip':id,
    'compactions':job.total,'lastReason':job.reason,
    if (job.edits != null) 'recentEdits':job.edits,
  })));
  final store = _DeltaStore(File(job.path),_ProjectActivity());
  store.directory.createSync(recursive:true);
  if (FileSystemEntity.typeSync(store.directory.path,followLinks:false) !=
      FileSystemEntityType.directory) {
    throw const FormatException();
  }
  final lock = store._lockFile.openSync(mode:FileMode.append);
  try {
    lock.lockSync(FileLock.exclusive);
    final expected = tip ?? missingTip;
    if (expected != null && store.head.existsSync() &&
        store._decode(store.head.readAsBytesSync())['tip'] != expected) {
      return skipped(conflict:true);
    }
    if (tip != null && (!store.head.existsSync() || !store._part(tip).existsSync())) {
      return skipped(missing:true);
    }
    store._replace(store._part(id),packed);
    store._replace(store.head,pointer);
    return (id:id,count:count,removed:removed,bytes:packed.length+pointer.length,
        length:packed.length,micros:timer.elapsedMicroseconds,
        conflict:false,missing:false);
  } finally {
    lock.closeSync();
  }
}
