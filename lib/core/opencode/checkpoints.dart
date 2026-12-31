part of 'file_review.dart';

class AgentCheckpoint {
  AgentCheckpoint(this.session, this.changes);
  final String session;
  final List<AgentFileChange> changes;
  int get size => changes.fold(0, (n, c) => n + c.size);
}

extension CheckpointReview on AgentFileReview {
  List<AgentCheckpoint> checkpoints(String id) =>
      _steps.reversed.where((s) => s.session == id).toList(growable: false);

  void _saveStep(AgentCheckpoint step) {
    if (step.changes.isEmpty) return;
    _steps.add(step);
    while (_steps.length > 40 ||
        _steps.fold<int>(0, (n, s) => n + s.size) > 6 * 1024 * 1024) {
      _steps.removeAt(0);
    }
    _dirty = true;
  }

  void _invalidate(String path, {String? except}) {
    for (final step in _steps) {
      if (step.session != except) {
        step.changes.removeWhere((c) => c.path == path);
      }
    }
    _steps.removeWhere((s) => s.changes.isEmpty);
  }

  Map<String, AgentFileChange> previewStep(String id, AgentCheckpoint point) {
    if (point.session != id || !_steps.contains(point)) {
      throw StateError('Checkpoint expired.');
    }
    final combined = <String, AgentFileChange>{};
    for (final step
        in _steps.skip(_steps.indexOf(point)).where((s) => s.session == id)) {
      for (final c in step.changes) {
        final previous = combined[c.path];
        if (previous != null && !sameBytes(previous.after, c.before)) {
          throw StateError('Intervening edits in ${c.path}.');
        }
        combined[c.path] = AgentFileChange(
          c.path,
          previous == null ? c.before : previous.before,
          c.after,
        );
      }
    }
    return combined;
  }

  void restoreStep(String id, AgentCheckpoint point) {
    final changes = previewStep(id, point);
    final base = Directory(root).absolute;
    final undo = AgentFileReview(root);
    for (final c in changes.values) {
      final file = File.fromUri(
        base.uri.resolveUri(Uri(pathSegments: c.path.split('/'))),
      );
      final type = FileSystemEntity.typeSync(file.path, followLinks: false);
      if (!_safeParent(base, c.path) ||
          (c.after == null
              ? type != FileSystemEntityType.notFound
              : type != FileSystemEntityType.file ||
                    file.lengthSync() != c.after!.length ||
                    !sameBytes(file.readAsBytesSync(), c.after))) {
        throw StateError('Later changes in ${c.path}. Nothing was restored.');
      }
      undo.record(id, file, c.before, c.after, track: false);
    }
    final tail = _steps
        .skip(_steps.indexOf(point))
        .where((s) => s.session == id)
        .toSet();
    for (final c in undo.pending(id).values) {
      undo.decide(id, c, reject: true);
      final file = File.fromUri(
        base.uri.resolveUri(Uri(pathSegments: c.path.split('/'))),
      );
      record(id, file, c.after, c.before, track: false);
      (_rejected[id] ??= {}).add(c.path);
    }
    _steps.removeWhere(tail.contains);
    _dirty = true;
  }
}
