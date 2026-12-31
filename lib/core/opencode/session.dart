import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'message.dart';
import 'file_review.dart';

/// Durable session state, ported from opencode's session schema
/// (packages/core/src/session/schema.ts + store.ts). Persisted as one JSON
/// file per session under `.tamtoot/opencode/sessions/`.

class AgentSession {
  AgentSession({
    required this.id,
    required this.title,
    List<ChatMessage>? messages,
  }) : messages = messages ?? [],
       createdMs = DateTime.now().millisecondsSinceEpoch;

  final String id;
  String title;
  final List<ChatMessage> messages;
  int createdMs;

  Map<String, dynamic> summaryJson() => {
    'id': id,
    'title': title,
    'time': {'created': createdMs},
  };

  Map<String, dynamic> toJson() => {
    ...summaryJson(),
    'messages': [for (final message in messages) message.toJson()],
  };

  factory AgentSession.fromJson(Map<String, dynamic> json) {
    final session = AgentSession(
      id: '${json['id'] ?? ''}',
      title: '${json['title'] ?? 'Session'}',
      messages: [
        if (json['messages'] is List)
          for (final item in json['messages'] as List)
            if (item is Map)
              ChatMessage.fromJson(Map<String, dynamic>.from(item)),
      ],
    );
    final time = json['time'];
    if (time is Map && time['created'] is num) {
      session.createdMs = (time['created'] as num).toInt();
    }
    return session;
  }
}

class SessionStore {
  SessionStore(this.root);

  final String root;
  late final fileReview = AgentFileReview(root);
  final Map<String, AgentSession> _sessions = {};
  Future<void>? _loading;
  final _revisions = <String, int>{};

  int revision(String id) => _revisions[id] ?? 0;
  final _events = StreamController<String>.broadcast();
  Stream<String> get events => _events.stream;

  final _checkpoints = <String>{};

  void publishDelta(String id) {
    if (_events.hasListener) _events.add(id);
  }

  // Keep at most one optional streaming write in flight per conversation.
  // A failed checkpoint is retried by the next mandatory persist.
  void checkpoint(AgentSession session) {
    if (!_checkpoints.add(session.id)) {
      publishDelta(session.id);
      return;
    }
    unawaited(
      persist(session).then<void>(
        (_) {
          _checkpoints.remove(session.id);
        },
        onError: (Object error, StackTrace stack) {
          _checkpoints.remove(session.id);
        },
      ),
    );
  }

  void notifySession(String id) {
    _revisions[id] = revision(id) + 1;
    _events.add(id);
  }

  final _deleted = <String>{};
  Future<void> _writes = Future.value();

  Future<void> _serialize(Future<void> Function() operation) {
    final next = _writes.then((_) => operation());
    _writes = next.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return next;
  }

  Directory get _dir {
    final sep = Platform.pathSeparator;
    return Directory([root, '.tamtoot', 'opencode', 'sessions'].join(sep));
  }

  // Concurrent panels must await the same scan, including the first load.
  Future<void> _ensureLoaded() =>
      _loading ??= _load().catchError((Object error, StackTrace stack) {
        _loading = null;
        Error.throwWithStackTrace(error, stack);
      });

  Future<void> _load() async {
    final dir = _dir;
    if (!dir.existsSync()) {
      await fileReview.restore(const []);
      return;
    }
    await for (final entity in dir.list()) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      try {
        final data = jsonDecode(await entity.readAsString());
        if (data is! Map) continue;
        final session = AgentSession.fromJson(Map<String, dynamic>.from(data));
        if (session.id.isNotEmpty &&
            entity.uri.pathSegments.last == '${session.id}.json') {
          _sessions[session.id] = session;
        }
      } catch (_) {
        // A corrupt session file is skipped, never fatal.
      }
    }
    await fileReview.restore(_sessions.keys);
  }

  Future<List<AgentSession>> list() async {
    await _ensureLoaded();
    final sessions = _sessions.values.toList()
      ..sort((a, b) => b.createdMs.compareTo(a.createdMs));
    return sessions;
  }

  Future<AgentSession> create({String? title}) async {
    await _ensureLoaded();
    final id = 'ses_${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
    final session = AgentSession(id: id, title: title ?? 'Session');
    _sessions[id] = session;
    await persist(session);
    return session;
  }

  Future<AgentSession?> get(String id) async {
    await _ensureLoaded();
    return _sessions[id];
  }

  Future<void> delete(String id) async {
    await _ensureLoaded();
    fileReview.forget(id);
    await fileReview.flush();
    _sessions.remove(id);
    notifySession(id);
    _deleted.add(id);
    await _serialize(() async {
      if (!RegExp(r'^ses_[a-zA-Z0-9_]+$').hasMatch(id)) return;
      final sep = Platform.pathSeparator;
      final file = File('${_dir.path}$sep$id.json');
      if (file.existsSync()) await file.delete();
    });
  }

  Future<void> persist(AgentSession session) {
    final snapshot = jsonEncode(session.toJson());
    notifySession(session.id);
    return _serialize(() async {
      if (_deleted.contains(session.id)) return;
      await fileReview.flush();
      final dir = _dir;
      await dir.create(recursive: true);
      final sep = Platform.pathSeparator;
      final target = File('${dir.path}$sep${session.id}.json');
      if (!Platform.isAndroid) {
        await target.writeAsString(snapshot);
        return;
      }
      // A process kill during streaming must leave the previous JSON readable.
      // Keep the staging file on the same filesystem for atomic replacement.
      final pending = File(
        '${target.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.pending',
      );
      await pending.create(exclusive: true);
      try {
        await pending.writeAsString(snapshot);
        await pending.rename(target.path);
      } catch (_) {
        if (await pending.exists()) await pending.delete();
        rethrow;
      }
    });
  }
}
