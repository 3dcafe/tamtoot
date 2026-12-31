part of 'file_review.dart';

/// The project itself is untrusted. Only restore records from app storage,
/// scoped to the canonical project root and an existing conversation.
class _ReviewJournal {
  _ReviewJournal(this.root, this.storage);
  final String root;
  final String? storage;
  File? _target;
  bool available = false;
  Future<void> writes = Future.value();

  Future<void> restore(AgentFileReview review, Set<String> ids) async {
    if (storage == null) return;
    try {
      final project = await Directory(root).resolveSymbolicLinks();
      final directory = Directory.fromUri(
        Directory(storage!).uri.resolve('agent-review-v1/'),
      );
      await directory.create(recursive: true);
      final location = await directory.resolveSymbolicLinks();
      if (Directory(
        location,
      ).uri.toString().startsWith(Directory(project).uri.toString())) {
        return;
      }
      final key = sha256.convert(utf8.encode(project));
      final file = File.fromUri(directory.uri.resolve('$key.json'));
      _target = file;
      if (await file.exists()) {
        final data = await _readJournal(file.path);
        for (final entry in data.rejected.entries) {
          if (ids.contains(entry.key)) {
            review._rejected[entry.key] = entry.value;
          }
        }
        for (final item in data.pending.entries) {
          if (item.key.startsWith('_step:')) {
            final id = item.key.split(':').skip(2).join(':');
            if (ids.contains(id)) {
              review._saveStep(AgentCheckpoint(id, item.value));
            }
            continue;
          }
          if (!ids.contains(item.key)) continue;
          for (final change in item.value) {
            review.record(
              item.key,
              File.fromUri(
                Directory(root).absolute.uri.resolveUri(
                  Uri(pathSegments: change.path.split('/')),
                ),
              ),
              change.before,
              change.after,
              shell: change.shell,
              track: false,
            );
          }
        }
      }
      available = true;
    } catch (_) {
      available = false;
    }
  }

  Future<void> save(AgentFileReview review) {
    final target = _target;
    if (target == null) return writes;
    // Snapshot synchronously, then encode off the UI isolate in write order.
    final snapshot = <String, List<AgentFileChange>>{
      for (final (index, step) in review._steps.indexed)
        '_step:$index:${step.session}': [...step.changes],
      for (final entry in review._pending.entries)
        if (entry.value.isNotEmpty) entry.key: entry.value.values.toList(),
    };
    final rejected = <String, List<String>>{
      for (final entry in review._rejected.entries)
        if (entry.value.isNotEmpty) entry.key: entry.value.toList(),
    };
    return writes = writes.then((_) async {
      try {
        await _writeJournal(target.path, snapshot, rejected);
        available = true;
      } catch (_) {
        available = false;
      }
    });
  }
}

typedef _SavedReview = ({
  Map<String, List<AgentFileChange>> pending,
  Map<String, Set<String>> rejected,
});

Future<_SavedReview> _readJournal(String path) => Isolate.run(() {
  final file = File(path);
  if (file.lengthSync() > 32 * 1024 * 1024) {
    throw const FormatException('Oversized journal');
  }
  final data = jsonDecode(file.readAsStringSync()) as Map;
  final rejected = <String, Set<String>>{};
  final removed = data.remove('_rejected');
  if (removed is Map) {
    for (final entry in removed.entries) {
      rejected[entry.key as String] = (entry.value as List)
          .whereType<String>()
          .where(_validPath)
          .toSet();
    }
  }
  final result = <String, List<AgentFileChange>>{};
  for (final entry in data.entries) {
    final changes = <AgentFileChange>[];
    for (final row in entry.value as List) {
      final name = row['path'] as String;
      if (!_validPath(name)) continue;
      final before = row['before'] as String?;
      final after = row['after'] as String?;
      if (before == null && after == null) continue;
      changes.add(
        AgentFileChange(
          name,
          before == null ? null : base64Decode(before),
          after == null ? null : base64Decode(after),
          shell: row['shell'] == true,
        ),
      );
    }
    result[entry.key as String] = changes;
  }
  return (pending: result, rejected: rejected);
});

Future<void> _writeJournal(
  String path,
  Map<String, List<AgentFileChange>> data,
  Map<String, List<String>> rejected,
) => Isolate.run(() {
  final file = File(path);
  if (data.isEmpty && rejected.isEmpty) {
    if (file.existsSync()) file.deleteSync();
    return;
  }
  final tmp = File('$path.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp');
  tmp.createSync(exclusive: true);
  try {
    tmp.writeAsStringSync(
      jsonEncode({
        if (rejected.isNotEmpty) '_rejected': rejected,
        for (final entry in data.entries)
          entry.key: [
            for (final change in entry.value)
              {
                'path': change.path,
                if (change.before != null)
                  'before': base64Encode(change.before!),
                if (change.after != null) 'after': base64Encode(change.after!),
                if (change.shell) 'shell': true,
              },
          ],
      }),
      flush: true,
    );
    tmp.renameSync(path);
  } finally {
    if (tmp.existsSync()) tmp.deleteSync();
  }
});
