part of 'file_review.dart';

/// A bounded snapshot of the workspace around a single local agent command.
/// Null means "known but unreadable/too large", never "new file".
class _ShellTree {
  final files = <String, Uint8List?>{};
  bool complete = true;
}

const _ignored = {
  '.git',
  '.tamtoot',
  '.dart_tool',
  '.gradle',
  'node_modules',
  '.venv',
  '__pycache__',
  'build',
  'Pods',
  '.pub-cache',
};

Future<_ShellTree> _scanShellTree(String root) => Isolate.run(() {
  final tree = _ShellTree();
  var remaining = AgentFileReview.maxBytes;
  final queue = [Directory(root).absolute];
  var visited = 0;
  while (queue.isNotEmpty) {
    final dir = queue.removeLast();
    try {
      if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        tree.complete = false;
        continue;
      }
      for (final entity in dir.listSync(followLinks: false)) {
        if (++visited > 12000) {
          tree.complete = false;
          return tree;
        }
        final name = entity.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
        if (_ignored.contains(name) || name.startsWith('.tamtoot-')) continue;
        if (entity is Directory) {
          queue.add(entity);
          continue;
        }
        tree.files[entity.path] = null;
        if (entity is! File) continue;
        final size = entity.lengthSync();
        if (size > remaining || size > 2 * 1024 * 1024) continue;
        final bytes = entity.readAsBytesSync();
        if (bytes.length != size) continue;
        tree.files[entity.path] = bytes;
        remaining -= size;
      }
    } on FileSystemException {
      tree.complete = false;
    }
  }
  return tree;
});

// Compare off the main isolate. Only transfer changed files back to the UI.
Future<_ShellTree> _commandChanges(String root, _ShellTree before) async {
  final after = await _scanShellTree(root);
  return Isolate.run(() {
    final changes = _ShellTree()..complete = before.complete && after.complete;
    for (final path in {...before.files.keys, ...after.files.keys}) {
      final old = before.files[path];
      final next = after.files[path];
      if ((old == null &&
              (!before.complete || before.files.containsKey(path))) ||
          (next == null &&
              (!after.complete || after.files.containsKey(path)))) {
        changes.complete = false;
        continue;
      }
      if (!sameBytes(old, next)) changes.files[path] = next;
    }
    return changes;
  });
}

extension ShellReview on AgentFileReview {
  Future<Future<void> Function()> startCommand(String id) async {
    final saved = <String>{};
    AgentFileReview._activeCommands.add(saved);
    try {
      final before = await _scanShellTree(root);
      return () async {
        try {
          final changes = await _commandChanges(root, before);
          if (!changes.complete) _partial.add(id);
          final group = <AgentFileChange>[];
          for (final entry in changes.files.entries) {
            if (saved.contains(entry.key)) {
              _partial.add(id);
              continue;
            }
            record(
              id,
              File(entry.key),
              before.files[entry.key],
              entry.value,
              shell: true,
              group: group,
            );
          }
          _saveStep(AgentCheckpoint(id,group));
          await flush();
        } catch (_) {
          _partial.add(id);
        } finally {
          AgentFileReview._activeCommands.remove(saved);
        }
      };
    } catch (_) {
      AgentFileReview._activeCommands.remove(saved);
      _partial.add(id);
      return () async {};
    }
  }
}
