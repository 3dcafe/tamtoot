import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:isolate';
import 'package:crypto/crypto.dart';

part 'review_storage.dart';
part 'shell_review.dart';
part 'checkpoints.dart';

bool sameBytes(List<int>? left, List<int>? right) {
  if (identical(left, right)) return true;
  if (left == null || right == null || left.length != right.length) {
    return false;
  }
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}

/// Only recorded file writes can authorize a rollback. Never reconstruct
/// these bytes from a model response, Git, or a project-controlled chat log.
class AgentFileChange {
  AgentFileChange(this.path, this.before, this.after, {this.shell = false});
  final bool shell;
  final String path;
  final Uint8List? before;
  final Uint8List? after;
  int get size => (before?.length ?? 0) + (after?.length ?? 0);
}

class AgentFileReview {
  AgentFileReview(this.root);
  static String? storagePath;
  static final _activeCommands = <Set<String>>{};
  static void editorSaved(Uri uri) {
    if (uri.scheme != 'file' || _activeCommands.isEmpty) return;
    for (final paths in _activeCommands) {
      paths.add(File.fromUri(uri).absolute.path);
    }
  }

  late final _journal = _ReviewJournal(root, storagePath);
  bool _dirty = false;
  bool get durable => _journal.available;
  final _partial = <String>{};
  bool partial(String id) => _partial.contains(id);

  Future<void> restore(Iterable<String> ids) async {
    await _journal.restore(this, ids.toSet());
    _dirty = false;
  }

  Future<void> flush() async {
    if (!_dirty) return _journal.writes;
    _dirty = false;
    await _journal.save(this);
    if (!durable) _dirty = true;
  }

  final _steps = <AgentCheckpoint>[];
  final String root;
  final _pending = <String, Map<String, AgentFileChange>>{};
  static const maxBytes = 16 * 1024 * 1024;
  int _bytes = 0;
  final _rejected = <String, Set<String>>{};
  final _omitted = <String, Set<String>>{};

  int count(String id) => _pending[id]?.length ?? 0;

  int omitted(String id) => _omitted[id]?.length ?? 0;

  String reminder(String id) {
    final paths = _rejected[id];
    if (paths == null || paths.isEmpty) return '';
    return '\nThe user reverted your changes to these files: ${jsonEncode(paths.take(24).toList())}. '
        'Earlier tool results for them are stale. Check the current files before editing and do not reapply rejected changes unless requested.';
  }

  Map<String, AgentFileChange> pending(String id) =>
      Map.unmodifiable(_pending[id] ?? const <String, AgentFileChange>{});

  void forget(String id) {
    _dirty = true;
    _steps.removeWhere((s) => s.session == id);
    _partial.remove(id);
    _rejected.remove(id);
    _omitted.remove(id);
    for (final change
        in _pending.remove(id)?.values ?? const <AgentFileChange>[]) {
      _bytes -= change.size;
    }
  }

  void record(
    String id,
    File file,
    List<int>? before,
    List<int>? after, {
    bool shell = false,
    bool track = true,
    List<AgentFileChange>? group,
  }) {
    final prefix = Directory(root).absolute.uri.toFilePath();
    if (!file.path.startsWith(prefix) || sameBytes(before, after)) return;
    final path = file.path
        .substring(prefix.length)
        .replaceAll(Platform.pathSeparator, '/');
    if (!_validPath(path)) return;
    if (!shell) {
      for (final paths in _activeCommands) {
        paths.add(file.path);
      }
    }
    _dirty = true;
    _rejected[id]?.remove(path);
    _omitted[id]?.remove(path);
    // A new writer invalidates any stale authorization for the same file.
    for (final entry in _pending.entries) {
      if (entry.key == id) continue;
      final stale = entry.value.remove(path);
      if (stale != null) _bytes -= stale.size;
    }
    if (track) {
      _invalidate(path, except: id);
      final prior = checkpoints(id)
          .expand((s) => s.changes.reversed)
          .where((c) => c.path == path)
          .firstOrNull;
      if (prior != null && !sameBytes(prior.after, before)) _invalidate(path);
      final size = (before?.length ?? 0) + (after?.length ?? 0);
      if (size > 6 * 1024 * 1024) {
        _steps.removeWhere((s) => s.session == id);
        _partial.add(id);
      } else {
        final delta = AgentFileChange(
          path,
          before == null
              ? null
              : Uint8List.fromList(before).asUnmodifiableView(),
          after == null ? null : Uint8List.fromList(after).asUnmodifiableView(),
          shell: shell,
        );
        if (group == null) {
          _saveStep(AgentCheckpoint(id, [delta]));
        } else {
          group.add(delta);
        }
      }
    }
    final files = _pending.putIfAbsent(id, () => {});
    final old = files.remove(path);
    if (old != null) {
      _bytes -= old.size;
      if (sameBytes(old.after, before)) {
        before = old.before;
        shell = shell || old.shell;
      }
    }
    if (sameBytes(before, after)) return;
    final size = (before?.length ?? 0) + (after?.length ?? 0);
    if (_bytes + size > maxBytes) {
      (_omitted[id] ??= {}).add(path);
      return;
    }
    files[path] = AgentFileChange(
      path,
      before == null ? null : Uint8List.fromList(before).asUnmodifiableView(),
      after == null ? null : Uint8List.fromList(after).asUnmodifiableView(),
      shell: shell,
    );
    _bytes += size;
  }

  // False means acceptance kept a later disk version. Never replace the
  // open editor with an obsolete snapshot in this case.
  bool decide(String id, AgentFileChange change, {required bool reject}) {
    final files = _pending[id];
    if (files == null || !identical(files[change.path], change)) {
      throw StateError('The review changed. Reopen the file list.');
    }
    final base = Directory(root).absolute;
    final file = File.fromUri(
      base.uri.resolveUri(Uri(pathSegments: change.path.split('/'))),
    );
    final after = change.after;
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    final safe = _safeParent(base, change.path);
    final unchanged =
        safe &&
        (after == null
            ? type == FileSystemEntityType.notFound
            : type == FileSystemEntityType.file &&
                  file.lengthSync() == after.length &&
                  sameBytes(file.readAsBytesSync(), after));
    if (!unchanged) {
      if (!reject) {
        _dirty = true;
        _invalidate(change.path);
        files.remove(change.path);
        _bytes -= change.size;
        return false;
      }
      throw StateError(
        'File changed after the agent edit. Nothing was overwritten.',
      );
    }
    if (reject) {
      final original = change.before;
      if (original == null) {
        file.deleteSync();
      } else if (after == null) {
        file.parent.createSync(recursive: true);
        if (!_safeParent(base, change.path)) {
          throw StateError('Project path changed.');
        }
        file.createSync(exclusive: true);
        file.writeAsBytesSync(original, flush: true);
      } else {
        // Stage on the same volume so a failed write cannot truncate the file.
        final staging = file.parent.createTempSync('.tamtoot-restore-');
        final temp = File.fromUri(staging.uri.resolve('original'));
        try {
          file.copySync(temp.path);
          temp.writeAsBytesSync(original, flush: true);
          if (!sameBytes(file.readAsBytesSync(), change.after)) {
            throw StateError(
              'File changed during review. Nothing was overwritten.',
            );
          }
          temp.renameSync(file.path);
        } finally {
          if (temp.existsSync()) temp.deleteSync();
          if (staging.existsSync()) staging.deleteSync();
        }
      }
      (_rejected[id] ??= {}).add(change.path);
    }
    _dirty = true;
    _invalidate(change.path);
    files.remove(change.path);
    _bytes -= change.size;
    return true;
  }
}

bool _validPath(String path) =>
    path.isNotEmpty &&
    !path.contains(RegExp(r'[\\:\x00]')) &&
    path
        .split('/')
        .every(
          (part) =>
              part.isNotEmpty &&
              part != '.' &&
              part != '..' &&
              !const {'.git', '.tamtoot'}.contains(part.toLowerCase()),
        );

bool _safeParent(Directory base, String path) {
  if (!_validPath(path) || !base.existsSync()) return false;
  var current = base;
  final parts = path.split('/');
  for (final part in parts.take(parts.length - 1)) {
    current = Directory.fromUri(
      current.uri.resolveUri(Uri(pathSegments: [part])),
    );
    final type = FileSystemEntity.typeSync(current.path, followLinks: false);
    if (type != FileSystemEntityType.directory &&
        type != FileSystemEntityType.notFound) {
      return false;
    }
  }
  return true;
}
