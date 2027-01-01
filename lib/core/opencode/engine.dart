import 'dart:io';
import 'dart:convert';

import 'message.dart';
import 'next_action.dart';

import 'config.dart';
import 'file_review.dart';
import 'mcp.dart';
import 'runner.dart';
import 'session.dart';
import 'tools.dart' show RemoteCommand, closeCodeGraph, defaultTools, ReadWindow, ToolContext;

export 'runner.dart' show AgentMode;

/// In-process port of the opencode agent engine (model routing, session
/// loop, tools). Exposes the same surface the Tamtoot UI consumed from the
/// `opencode serve` HTTP API, so panels work unchanged against a local
/// engine — no external CLI required.

class OpencodeException implements Exception {
  const OpencodeException(this.message);
  final String message;
  @override
  String toString() => message;
}

class OpencodeEngine {
  OpencodeEngine._(this.projectRoot) : _store = SessionStore(projectRoot);

  final String projectRoot;
  final SessionStore _store;
  OpencodeConfig? _config;
  SessionRunner? _runner;
  final _starting = <String, Object>{};
  final _active = <String, SessionRunner>{};

  /// Exercise the actual agent tools without calling a model or touching user files.
  Future<String?> checkProjectWrites() async {
    var stage = 'create temporary folder';
    try {
      final dir = await Directory(projectRoot).createTemp('.tamtoot-check-');
      final path = '${dir.uri.pathSegments.lastWhere((s) => s.isNotEmpty)}/probe.txt';
      final file = File.fromUri(dir.uri.resolve('probe.txt'));
      try {
        final tools = defaultTools();
        ReadWindow? lastRead;
        Future<void> run(String name, Map<String, dynamic> args) async {
          stage = name;
          final result = await tools.firstWhere((tool) => tool.name == name).execute(
            {'path': path, ...args},
            ToolContext(
              root: projectRoot,
              sessionId: 'probe',
              callId: name,
              lastRead: lastRead,
            ),
          );
          if (name == 'read') {
            lastRead = result.metadata['readWindow'] as ReadWindow?;
          } else {
            lastRead = null;
          }
        }

        await run('write', {'content': 'привет мир'});
        await run('read', {});
        await run('edit', {'oldString': 'мир', 'newString': 'Tamtoot'});
        await run('read', {});
        if (await file.readAsString() != 'привет Tamtoot') {
          return 'Unexpected file contents after edit';
        }
        stage = 'remove temporary file';
      } finally {
        if (await file.exists()) await file.delete();
        await dir.delete();
      }
      return null;
    } catch (error) {
      return '$stage: $error';
    }
  }

  static final _instances = <String, OpencodeEngine>{};

  /// One engine per project root, mirroring one opencode server per project.
  static OpencodeEngine forProject(String projectRoot) =>
      _instances.putIfAbsent(projectRoot, () => OpencodeEngine._(projectRoot));

  /// Drop the cached engine (the panel's "restart" action): configuration
  /// and sessions reload from disk on next use.
  static void restart(String projectRoot) {
    _instances.remove(projectRoot);
    closeCodeGraph(projectRoot);
  }

  Future<OpencodeConfig> readConfig() async =>
      _config ??= await OpencodeConfig.load(projectRoot);

  /// Persist a new configuration and drop the runner so the next prompt
  /// picks it up (the settings editor saves through here). Global saves
  /// apply to every project; a project file overrides the global one.
  Future<void> saveConfig(OpencodeConfig config, {bool global = false}) async {
    if (global) {
      await config.saveGlobal();
    } else {
      await config.save(projectRoot);
    }
    _config = null; // reload so the global/project overlay is re-merged
    _runner = null;
  }

  Future<SessionRunner> _resolveRunner() async {
    final existing = _runner;
    if (existing != null) return existing;
    final runner = SessionRunner(
      enableMcp: true,
      root: projectRoot,
      config: await readConfig(),
      store: _store,
    );
    _runner = runner;
    return runner;
  }

  Future<List<Map<String, dynamic>>> sessions() async => [
    for (final session in await _store.list()) session.summaryJson(),
  ];

  Future<String> createSession({String? title}) async =>
      (await _store.create(title: title ?? 'Tamtoot session')).id;

  List<AgentCheckpoint> checkpoints(String id) => _store.fileReview.checkpoints(id);

  Map<String,AgentFileChange> previewCheckpoint(String id, AgentCheckpoint point) =>
      _store.fileReview.previewStep(id,point);

  void restoreCheckpoint(String id, AgentCheckpoint point) {
    if (!identical(_instances[projectRoot],this) || _starting.isNotEmpty || _active.keys.any(isSessionBusy)) {
      throw StateError('Wait for the agent to finish.');
    }
    _store.fileReview.restoreStep(id,point);
    _store.notifySession(id);
  }

  int pendingCount(String id) => _store.fileReview.count(id);
  bool get durableReview => _store.fileReview.durable;
  bool partialReview(String id) => _store.fileReview.partial(id);
  Future<void> saveReview() => _store.fileReview.flush();

  int omittedFiles(String id) => _store.fileReview.omitted(id);

  Map<String, AgentFileChange> pendingFiles(String id) => _store.fileReview.pending(id);

  bool decideFile(String id, AgentFileChange change, {required bool reject}) {
    if (!identical(_instances[projectRoot], this) ||
        _starting.isNotEmpty || _active.keys.any(isSessionBusy)) {
      throw StateError('Wait for the agent to finish and reopen the review.');
    }
    return _store.fileReview.decide(id, change, reject: reject);
  }

  Future<void> deleteSession(String id) async {
    await abort(id);
    _active.remove(id);
    await _store.delete(id);
  }

  Stream<String> changes(String id) => _store.events.where((event) => event == id);

  Future<List<Map<String, dynamic>>> messages(String sessionId, {int from = 0}) async {
    final session = await _store.get(sessionId);
    if (session == null) return const [];
    return [for (final message in session.messages.skip(from)) message.toJson()];
  }

  // A rebuilt panel must not pay for a second request for the same reply.
  final _suggestedReply = <String,String>{};

  Future<String?> suggestNext(String id, String lastId, NextAction job) async {
    final config = await readConfig();
    if (!config.suggestNext || isSessionBusy(id)) return null;
    final session = await _store.get(id);
    if (session == null || isSessionBusy(id) || _suggestedReply[id] == lastId ||
        session.messages.lastOrNull?.id != lastId) {
      return null;
    }
    _suggestedReply[id] = lastId;
    return job.generate(config, session.messages, lastId);
  }

  /// Start a turn. Subscribers receive progress through [changes].
  Future<void> promptAsync(
    String sessionId,
    String text, {
    String? repairPage,
    String? providerId,
    String? modelId,
    String? agent,
    AgentMode mode = AgentMode.agent,
    RemoteCommand? remote,
  }) async {
    if (_starting.containsKey(sessionId) || _active[sessionId]?.isBusy(sessionId) == true) {
      throw const OpencodeException('The agent is already working on this session.');
    }
    final token = Object();
    _starting[sessionId] = token;
    _store.notifySession(sessionId);
    try {
      final session = await _store.get(sessionId);
      if (session == null) throw OpencodeException('Session not found: $sessionId');
      final runner = await _resolveRunner();
      if (_starting[sessionId] != token) return;
      _active[sessionId] = runner;
      PageRetry? retry;
      if (repairPage != null) {
        final last = session.messages.reversed
            .expand((m) => m.parts.reversed.whereType<ToolPart>())
            .where((p) => p.tool == 'check_ui' &&
                (p.state.input?['path'] ?? 'index.html') == repairPage).firstOrNull;
        if(last == null || last.state.input == null ||
            !(last.state.status=='error' || (last.state.output??'').startsWith('FAIL '))) {
          throw const OpencodeException('This page no longer has a failed check.');
        }
        final args = {...last.state.input!, 'path':repairPage};
        final failure=last.state.error ?? last.state.output ?? '';
        retry = (args:args, detail:jsonEncode({
          'path':repairPage,
          'error':failure.substring(0,failure.length.clamp(0,800)),
        }));
      }
      await runner.prompt(session, text, mode: mode, remote: remote, retryCheck:retry);
    } on Exception catch (e) {
      throw OpencodeException('$e');
    } finally {
      if (_starting[sessionId] == token) _starting.remove(sessionId);
      _store.notifySession(sessionId);
    }
  }

  Future<void> abort(String sessionId) async {
    _starting.remove(sessionId);
    await _active[sessionId]?.stop(sessionId);
    _store.notifySession(sessionId);
  }

  // Avoid enumerating all conversations just to update one visible panel.
  bool isSessionBusy(String id) =>
      _starting.containsKey(id) || _active[id]?.isBusy(id) == true;

  int sessionRevision(String id) => _store.revision(id);

  /// Map of session id → status (`idle` | `busy`), the port of
  /// `GET /session/status`.
  Future<Map<String, dynamic>> sessionStatus() async {
    final result = <String, dynamic>{};
    for (final session in await _store.list()) {
      result[session.id] = {
        'type': isSessionBusy(session.id) ? 'busy' : 'idle',
      };
    }
    return result;
  }

  /// Configured providers plus live Ollama model discovery, the port of
  /// `GET /config/providers`.
  Future<Map<String, dynamic>> providers() async {
    final config = await readConfig();
    final ollamaModels = await OpencodeConfig.discoverOllamaModels(
      config.providers['ollama'],
    );
    final selected = config.selectedModel;
    final providers = <Map<String, dynamic>>[
      for (final provider in config.providers.values)
        {
          'id': provider.id,
          'name': provider.displayName,
          'models': {
            for (final model in {
              ...provider.type == 'ollama' ? ollamaModels : provider.models,
              if (selected != null && selected.startsWith('${provider.id}/'))
                selected.substring(provider.id.length + 1),
            })
              model: {'name': model},
          },
        },
    ];
    final resolved = await config.resolveModel();
    return {
      'providers': providers,
      'default': {if (resolved != null) resolved.provider.id: resolved.model},
    };
  }

  Future<Map<String, dynamic>> mcpStatus() async {
    final probe = McpConnections(projectRoot);
    try {
      await probe.connect();
      return probe.status;
    } finally {
      probe.close();
    }
  }

}
