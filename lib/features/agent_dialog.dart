import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../app/ide_session.dart';
import '../core/opencode/engine.dart';

/// Full-screen dialog hosting the opencode-backed agent panel.
class AgentDialog extends StatelessWidget {
  const AgentDialog({super.key, required this.session});

  final IdeSession session;

  @override
  Widget build(BuildContext context) => Dialog(
    clipBehavior: Clip.antiAlias,
    child: SizedBox(
      width: 760,
      height: 660,
      child: AgentPanel(
        session: session,
        visible: true,
        onClose: () => Navigator.of(context).pop(),
      ),
    ),
  );
}

/// Agent sidebar backed by the in-process opencode engine port.
///
/// All agent logic — model routing, the session step loop, tools — lives in
/// `lib/core/opencode`, ported from the opencode sources; no external CLI or
/// server is required.
class AgentPanel extends StatefulWidget {
  const AgentPanel({
    super.key,
    required this.session,
    required this.visible,
    this.onClose,
  });

  final IdeSession session;
  final bool visible;
  final VoidCallback? onClose;

  @override
  State<AgentPanel> createState() => _AgentPanelState();
}

class _ChatEntry {
  _ChatEntry({
    required this.role,
    required this.blocks,
    this.createdMs,
    this.durationMs,
    this.replyIntervalMs,
    this.diagnostic = false,
  });
  final String role;
  final List<_Block> blocks;
  final int? createdMs;
  final int? durationMs;
  final int? replyIntervalMs;
  final bool diagnostic;
}

/// One renderable block inside a chat entry: agent prose (`text`, rendered
/// as Markdown), a collapsible `reasoning` block, or a structured `tool`
/// block with status, an input summary and expandable output.
typedef _Block = ({
  String kind,
  String text,
  String? status,
  String? detail,
  String? output,
});

class _AgentPanelState extends State<AgentPanel> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  OpencodeEngine? _api;
  Timer? _poller;

  AgentMode _mode = AgentMode.agent;
  var _starting = false;
  String? _error;
  String? _modelLabel;
  var _catalogRevision = 0;
  bool _writeUnavailable = false;
  bool _checkingFiles = false;
  final _seenSessions = <String>{};
  List<Map<String, dynamic>> _sessions = const [];
  String? _sessionId;
  List<_ChatEntry> _entries = const [];
  var _busy = false;
  var _stickToBottom = true;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_trackStickToBottom);
    if (widget.visible) _start();
  }

  /// Auto-scroll only while the user is already at the bottom; scrolling up
  /// to read must not be yanked back down by the 1.5 s poll.
  void _trackStickToBottom() {
    if (!_scroll.hasClients) return;
    _stickToBottom = _scroll.position.extentAfter < 80;
  }

  @override
  void didUpdateWidget(covariant AgentPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_api != null && _api!.projectRoot != _projectPath) {
      _poller?.cancel();
      _api = null;
      _sessionId = null;
      _entries = const [];
      _modelLabel = null;
      _busy = false;
    }
    if (widget.visible && (!oldWidget.visible || _api == null)) {
      _start();
    } else if (!widget.visible && oldWidget.visible) {
      _poller?.cancel();
    } else if (widget.visible &&
        _api != null &&
        widget.session.agentCatalogRevision != _catalogRevision) {
      unawaited(_refreshModelLabel());
    }
  }

  @override
  void dispose() {
    _poller?.cancel();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String? get _projectPath {
    final root = widget.session.workspaceRoot;
    if (root == null) return null;
    try {
      return root.toFilePath();
    } catch (_) {
      return null;
    }
  }

  Future<void> _checkFiles() async {
    final api = _api;
    if (api == null || _checkingFiles) return;
    setState(() => _checkingFiles = true);
    try {
      final issue = await api.checkProjectWrites();
      if (!mounted || api != _api) return;
      setState(() => _writeUnavailable = issue != null);
      widget.session.log(
        issue == null
            ? 'Agent file check passed (write, edit, read, delete): ${api.projectRoot}'
            : 'Agent file check failed in ${api.projectRoot}: $issue',
        error: issue != null,
      );
    } finally {
      if (mounted) setState(() => _checkingFiles = false);
    }
  }

  Future<void> _start() async {
    if (_starting) return;
    final path = _projectPath;
    if (path == null) {
      setState(() => _error = 'Open a project folder to use the agent.');
      return;
    }
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      final api = OpencodeEngine.forProject(path);
      _api = api;
      await _checkFiles();
      if (!mounted || api != _api) return;
      await _loadSessions();
      if (!mounted || api != _api) return;
      _sessionId ??= await api.createSession(title: 'Tamtoot session');
      await _refresh();
      if (!mounted || api != _api) return;
      // Resolved once per engine start; discovery hits the provider's HTTP
      // API, so it is not part of the 1.5 s poll.
      await _refreshModelLabel();
      _poller?.cancel();
      _poller = Timer.periodic(
        const Duration(milliseconds: 1500),
        (_) => _refresh(),
      );
    } on OpencodeException catch (e) {
      setState(() => _error = e.message);
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _refreshModelLabel() async {
    final api = _api;
    if (api == null) return;
    _catalogRevision = widget.session.agentCatalogRevision;
    final providers = await api.providers();
    if (!mounted || api != _api) return;
    final defaults = providers['default'];
    setState(() {
      _modelLabel = defaults is Map && defaults.isNotEmpty
          ? '${defaults.keys.first}/${defaults.values.first}'
          : null;
    });
  }

  Future<void> _loadSessions() async {
    final api = _api;
    if (api == null) return;
    final sessions = await api.sessions();
    if (!mounted) return;
    setState(() {
      _sessions = sessions;
      if (_sessionId == null && sessions.isNotEmpty) {
        _sessionId = sessions.first['id'] as String?;
      }
    });
  }

  Future<void> _refresh() async {
    final api = _api;
    final id = _sessionId;
    if (api == null || id == null || !mounted) return;
    try {
      final raw = await api.messages(id);
      final status = await api.sessionStatus();
      if (!mounted || id != _sessionId || api != _api) return;
      // Assistant messages are created when a step starts, before the first
      // token lands; skip them while they are still empty.
      final state = status[id];
      final running = state is Map && '${state['type'] ?? state}' != 'idle';
      final historical = _seenSessions.add(id) && !_busy && !running;
      final entries = <_ChatEntry>[];
      var refreshFiles = false;
      int? previousReplyMs;
      for (final message in raw) {
        final info = message['info'];
        if (info is Map && info['synthetic'] == true) continue;
        final entry = _toEntry(message, previousReplyMs);
        if (entry.blocks.isEmpty && entry.role != 'user') continue;
        entries.add(entry);
        if (info is Map && info['id'] is String) {
          if (_logAgentEvents(id, info['id'] as String, entry, historical)) {
            refreshFiles = true;
          }
        }
        if (entry.role == 'assistant' && !entry.diagnostic) {
          previousReplyMs = entry.createdMs;
        }
      }
      if (_busy && !running && _mode == AgentMode.agent) {
        final lastUser = entries.lastIndexWhere((entry) => entry.role == 'user');
        final counts = {'read': 0, 'write': 0, 'edit': 0, 'append': 0, 'mkdir': 0};
        var failures = 0;
        for (final entry in entries.skip(lastUser + 1)) {
          for (final block in entry.blocks) {
            final name = block.text == 'edit_lines' ? 'edit' : block.text;
            if (block.kind != 'tool' || !counts.containsKey(name)) continue;
            counts[name] = counts[name]! + 1;
            if (block.status == 'error') failures++;
          }
        }
        widget.session.log(
          'Agent file calls: read=${counts['read']}, write=${counts['write']}, '
          'edit=${counts['edit']}, append=${counts['append']}, mkdir=${counts['mkdir']}, failed=$failures',
        );
      }
      setState(() {
        _entries = entries;
        _busy = running;
      });
      _scrollToEnd();
      if (refreshFiles) {
        try {
          await widget.session.refreshExplorer();
        } catch (error) {
          if (mounted) widget.session.log('Solution refresh failed: $error', error: true);
        }
      }
    } catch (_) {
      // Transient poll failures are ignored; the next tick retries.
    }
  }

  _ChatEntry _toEntry(Map<String, dynamic> message, int? previousReplyMs) {
    final info = message['info'];
    final role = info is Map ? '${info['role'] ?? 'assistant'}' : 'assistant';
    final blocks = <_Block>[];
    final parts = message['parts'];
    if (parts is List) {
      for (final part in parts) {
        if (part is! Map) continue;
        switch (part['type']) {
          case 'text':
            final text = '${part['text'] ?? ''}'.trim();
            if (text.isNotEmpty) {
              blocks.add((
                kind: 'text',
                text: text,
                status: null,
                detail: null,
                output: null,
              ));
            }
          case 'reasoning':
            final text = '${part['text'] ?? ''}'.trim();
            if (text.isNotEmpty) {
              blocks.add((
                kind: 'reasoning',
                text: text,
                status: null,
                detail: null,
                output: null,
              ));
            }
          case 'tool':
            final state = part['state'];
            final status = state is Map ? '${state['status'] ?? ''}' : '';
            final input = state is Map ? state['input'] : null;
            final output = state is Map ? state['output'] : null;
            final error = state is Map ? state['error'] : null;
            blocks.add((
              kind: 'tool',
              text: '${part['tool'] ?? 'tool'}',
              status: status.isEmpty ? null : status,
              detail: _summarizeInput(input),
              output: (output ?? error) as String?,
            ));
          case 'step-start' || 'step-finish' || 'snapshot':
            break;
          default:
            break;
        }
      }
    }
    final time = info is Map ? info['time'] : null;
    final created = time is Map ? time['created'] : null;
    final duration = time is Map ? time['duration'] : null;
    final diagnostic = info is Map && info['diagnostic'] == true;
    final createdMs = created is num ? created.toInt() : null;
    return _ChatEntry(
      role: role,
      blocks: blocks,
      createdMs: createdMs,
      durationMs: duration is num ? duration.toInt() : null,
      diagnostic: diagnostic,
      replyIntervalMs:
          role == 'assistant' &&
              !diagnostic &&
              createdMs != null &&
              previousReplyMs != null &&
              createdMs >= previousReplyMs
          ? createdMs - previousReplyMs
          : null,
    );
  }

  /// One-line summary of a tool call's input: the meaningful argument
  /// (path, command, pattern) when present, otherwise compact JSON.
  /// Truncates excessively long values to prevent garbage from bloating the UI.
  String? _summarizeInput(dynamic input) {
    if (input is! Map) return null;
    for (final key in const ['path', 'command', 'pattern', 'workdir']) {
      final value = input[key];
      if (value is String && value.isNotEmpty) {
        final truncated = _truncateArgument(value, 120);
        return truncated;
      }
    }
    final oldString = input['oldString'];
    if (oldString is String && oldString.isNotEmpty) {
      final firstLine = oldString.split('\n').first;
      return firstLine.length > 120
          ? '${firstLine.substring(0, 120)}…'
          : firstLine;
    }
    final json = jsonEncode(input);
    if (json.length > 200) {
      // Try to format compact JSON for readability, then truncate.
      final formatted = _compactJsonEncode(input.cast<String, dynamic>());
      return formatted.length > 120
          ? '${formatted.substring(0, 120)}…'
          : formatted;
    }
    return json;
  }

  /// Truncate a string value, replacing repeated patterns with a notice.
  String _truncateArgument(String value, int maxLen) {
    if (value.length <= maxLen) return value;
    // Detect repeated garbage like "#<glob>#<glob>..."
    final repeated = RegExp(r'^(.+?)\1{5,}$').firstMatch(value.trim());
    if (repeated != null) {
      return '${repeated.group(1)!} (repeated ${value.length ~/ repeated.group(1)!.length} times, truncated)';
    }
    // Detect very long strings with high character repetition
    final firstChunk = value.substring(0, maxLen);
    final lastChar = value.length > maxLen ? '…' : '';
    return '$firstChunk$lastChar';
  }

  /// Encode a Map as compact but readable JSON (2-space indent).
  String _compactJsonEncode(Map<String, dynamic> json) {
    try {
      final encoder = const JsonEncoder.withIndent('  ');
      // Limit depth: only encode top-level and one level deep to avoid huge output.
      final shallow = <String, dynamic>{};
      for (final entry in json.entries) {
        final value = entry.value;
        if (value is String && value.length > 200) {
          shallow[entry.key] = '${value.substring(0, 200)}…';
        } else if (value is Map) {
          shallow[entry.key] = _flattenMap(value as Map<String, dynamic>);
        } else {
          shallow[entry.key] = value;
        }
      }
      return encoder.convert(shallow);
    } catch (_) {
      return jsonEncode(json);
    }
  }

  /// Flatten a nested map to string values for display.
  Map<String, dynamic> _flattenMap(Map<String, dynamic> map) {
    final result = <String, dynamic>{};
    for (final entry in map.entries) {
      final value = entry.value;
      if (value is String) {
        result[entry.key] = value.length > 200
            ? '${value.substring(0, 200)}…'
            : value;
      } else if (value is Map) {
        result[entry.key] = '…(${value.length} items)';
      } else {
        result[entry.key] = value;
      }
    }
    return result;
  }

  bool _logAgentEvents(
    String id,
    String messageId,
    _ChatEntry entry,
    bool historical,
  ) {
    var changed = false;
    for (final (index, block) in entry.blocks.indexed) {
      final output = block.output;
      if (block.kind == 'tool' && block.status == 'error' && output != null) {
        final display = output.length > 500 ? '${output.substring(0, 500)}…' : output;
        widget.session.logAgentEvent(
          id, messageId, index, 'Agent [${block.text}]: $display',
          historical: historical,
        );
      } else if (block.kind == 'tool' && block.status == 'completed' &&
          const {'write', 'edit', 'edit_lines', 'append', 'mkdir'}.contains(block.text)) {
        final fresh = widget.session.logAgentEvent(
          id, messageId, index,
          'Agent [${block.text}] completed: ${block.detail ?? ''}',
          error: false, historical: historical,
        );
        changed = changed || fresh;
      } else if (entry.diagnostic && block.kind == 'text' && block.text.isNotEmpty) {
        final text = block.text.trimLeft();
        final detail = text.startsWith('{') && text.contains('"arguments"')
            ? 'Model returned a tool call as text. No action was executed from this text.'
            : text;
        widget.session.logAgentEvent(
          id, messageId, index, 'Agent: $detail', historical: historical,
        );
      }
    }
    return changed;
  }

  Future<void> _send() async {
    final api = _api;
    final id = _sessionId;
    final text = _input.text.trim();
    if (api == null || id == null || text.isEmpty || _busy) return;
    _input.clear();
    setState(() {
      _busy = true;
      _stickToBottom = true;
      _entries = [
        ..._entries,
        _ChatEntry(
          role: 'user',
          createdMs: DateTime.now().millisecondsSinceEpoch,
          blocks: [
            (
              kind: 'text',
              text: text,
              status: null,
              detail: null,
              output: null,
            ),
          ],
        ),
      ];
    });
    _scrollToEnd();
    try {
      widget.session.log(
        _mode == AgentMode.chat
            ? 'Chat mode: file tools disabled. Select Agent to modify files.'
            : 'Agent request: ${_modelLabel ?? 'default model'}, root: ${api.projectRoot}',
      );
      await api.promptAsync(id, text, mode: _mode);
      await _loadSessions();
    } on OpencodeException catch (e) {
      setState(() {
        _busy = false;
        _error = e.message;
      });
    }
    unawaited(_refresh());
  }

  Future<void> _abort() async {
    final api = _api;
    final id = _sessionId;
    if (api == null || id == null) return;
    await api.abort(id);
    await _refresh();
  }

  /// Copy the whole session as a plain-text log: roles, prose, reasoning
  /// and tool calls with inputs and outputs — for pasting into an issue or
  /// another tool for analysis.
  Future<void> _copyLog() async {
    final api = _api;
    final id = _sessionId;
    if (api == null || id == null) return;
    final raw = await api.messages(id);
    final buffer = StringBuffer();
    for (final message in raw) {
      final entry = _toEntry(message, null);
      if (entry.blocks.isEmpty) continue;
      buffer.writeln('[${entry.role}]');
      for (final block in entry.blocks) {
        switch (block.kind) {
          case 'tool':
            buffer.writeln(
              '  <tool ${block.text}${block.status == null ? '' : ' — ${block.status}'}>',
            );
            if (block.detail != null) {
              buffer.writeln('  input: ${block.detail}');
            }
            if (block.output != null && block.output!.isNotEmpty) {
              buffer.writeln('  output:');
              buffer.writeln(
                block.output!.split('\n').map((line) => '    $line').join('\n'),
              );
            }
          case 'reasoning':
            buffer.writeln('  <reasoning> ${block.text}');
          default:
            buffer.writeln(block.text);
        }
      }
      buffer.writeln();
    }
    await Clipboard.setData(ClipboardData(text: buffer.toString()));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Session log copied to the clipboard.'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _newSession() async {
    final api = _api;
    if (api == null) return;
    final id = await api.createSession(title: 'Tamtoot session');
    setState(() {
      _sessionId = id;
      _entries = const [];
    });
    await _loadSessions();
    await _refresh();
  }

  Future<void> _deleteSession() async {
    final api = _api;
    final id = _sessionId;
    if (api == null || id == null) return;
    await api.deleteSession(id);
    if (!mounted || _api != api || _sessionId != id) return;
    setState(() {
      _sessionId = null;
      _entries = const [];
      _busy = false;
      _error = null;
    });
    await _loadSessions();
    if (_sessionId == null) await _newSession();
    await _refresh();
  }

  void _scrollToEnd() {
    if (!_stickToBottom) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              const Icon(Icons.smart_toy_outlined, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _modelLabel == null ? 'Agent' : 'Agent — $_modelLabel',
                  style: theme.textTheme.titleSmall,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (_sessions.length > 1)
                Flexible(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: _sessionId,
                    hint: const Text('Session'),
                    items: [
                      for (final s in _sessions)
                        DropdownMenuItem(
                          value: s['id'] as String,
                          child: Text(
                            '${s['title'] ?? s['id']}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (value) {
                      setState(() => _sessionId = value);
                      _refresh();
                    },
                  ),
                ),
              DropdownButton<AgentMode>(
                value: _mode,
                items: const [
                  DropdownMenuItem(
                    value: AgentMode.agent,
                    child: Text('Agent'),
                  ),
                  DropdownMenuItem(value: AgentMode.chat, child: Text('Chat')),
                ],
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _mode = value!),
              ),
              IconButton(
                tooltip: 'Delete session',
                onPressed: _sessionId == null ? null : _deleteSession,
                icon: const Icon(Icons.delete_outline, size: 18),
              ),
              IconButton(
                tooltip: 'New session',
                onPressed: _api == null ? null : _newSession,
                icon: const Icon(Icons.add, size: 18),
              ),
              IconButton(
                tooltip: 'Copy session log',
                onPressed: _api == null ? null : _copyLog,
                icon: const Icon(Icons.copy_all_outlined, size: 18),
              ),
              IconButton(
                tooltip: 'Restart engine and check file access',
                onPressed: _busy || _starting ? null : () {
                  setState(() {
                    _sessionId = null;
                    _modelLabel = null;
                  });
                  final path = _projectPath;
                  if (path != null) OpencodeEngine.restart(path);
                  _start();
                },
                icon: const Icon(Icons.refresh, size: 18),
              ),
              if (widget.onClose != null)
                CloseButton(onPressed: widget.onClose),
            ],
          ),
        ),
        const Divider(height: 1),
        if (_writeUnavailable && !_starting)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: theme.colorScheme.errorContainer,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.warning_amber_rounded,
                    size: 16,
                    color: theme.colorScheme.onErrorContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Project file check failed. See Output for details.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onErrorContainer,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _checkingFiles || _busy ? null : _checkFiles,
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          ),
        Expanded(
          child: _error != null
              ? _ErrorView(message: _error!, busy: _starting, onRetry: _start)
              : _entries.isEmpty
              ? Center(
                  child: Text(
                    _starting
                        ? 'Starting the agent engine…'
                        : 'Ask the agent to change something in this project.',
                    style: theme.textTheme.bodySmall,
                  ),
                )
              : ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.all(12),
                  itemCount: _entries.length,
                  itemBuilder: (_, index) => _EntryView(entry: _entries[index]),
                ),
        ),
        if (_busy) ...[
          if (_entries
                  .where((entry) => entry.role == 'user')
                  .lastOrNull
                  ?.createdMs
              case final int startedMs)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Text(
                'Elapsed: ${_formatAgentDuration(DateTime.now().millisecondsSinceEpoch - startedMs)}',
                style: theme.textTheme.labelSmall,
              ),
            ),
          const LinearProgressIndicator(minHeight: 2),
        ],
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Focus(
                  canRequestFocus: false,
                  onKeyEvent: (_, event) {
                    final keyboard = HardwareKeyboard.instance;
                    if ((event.logicalKey != LogicalKeyboardKey.enter &&
                            event.logicalKey !=
                                LogicalKeyboardKey.numpadEnter) ||
                        keyboard.isShiftPressed ||
                        keyboard.isControlPressed ||
                        keyboard.isAltPressed ||
                        keyboard.isMetaPressed ||
                        _input.value.isComposingRangeValid) {
                      return KeyEventResult.ignored;
                    }
                    if (event is KeyDownEvent) unawaited(_send());
                    return KeyEventResult.handled;
                  },
                  child: TextField(
                    controller: _input,
                    minLines: 1,
                    maxLines: 6,
                    textInputAction: TextInputAction.newline,
                    enabled: _api != null,
                    decoration: const InputDecoration(
                      hintText: 'Message the agent…',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _busy
                  ? IconButton(
                      tooltip: 'Abort',
                      onPressed: _abort,
                      icon: const Icon(Icons.stop_circle_outlined),
                    )
                  : IconButton(
                      tooltip: 'Send',
                      onPressed: _api == null ? null : _send,
                      icon: const Icon(Icons.send),
                    ),
            ],
          ),
        ),
      ],
    );
  }
}

String _formatAgentDuration(int milliseconds) {
  final seconds = Duration(milliseconds: milliseconds).inSeconds;
  if (seconds <= 0) return '<1 s';
  if (seconds < 60) return '$seconds s';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return '$minutes min ${seconds % 60} s';
  return '${minutes ~/ 60} h ${minutes % 60} min';
}

class _EntryView extends StatelessWidget {
  const _EntryView({required this.entry});
  final _ChatEntry entry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isUser = entry.role == 'user';
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.all(10),
        constraints: const BoxConstraints(maxWidth: 560),
        decoration: BoxDecoration(
          color: isUser
              ? theme.colorScheme.primaryContainer
              : theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (entry.durationMs != null || entry.replyIntervalMs != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  [
                    if (entry.durationMs case final int duration)
                      '${isUser ? 'Total' : 'Model response'}: ${_formatAgentDuration(duration)}',
                    if (entry.replyIntervalMs case final int interval)
                      'Between response starts: ${_formatAgentDuration(interval)}',
                  ].join(' · '),
                  style: theme.textTheme.labelSmall,
                ),
              ),
            for (final block in entry.blocks)
              switch (block.kind) {
                'tool' => _ToolBlock(block: block),
                'reasoning' => _ReasoningBlock(text: block.text),
                _ => MarkdownBody(
                  data: block.text,
                  selectable: true,
                  styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
                    p: theme.textTheme.bodyMedium,
                    code: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      backgroundColor: theme.colorScheme.surfaceContainer,
                    ),
                    codeblockDecoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainer,
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                ),
              },
          ],
        ),
      ),
    );
  }
}

/// Collapsible reasoning block — long chains of thought stay out of the way.
class _ReasoningBlock extends StatelessWidget {
  const _ReasoningBlock({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        dense: true,
        tilePadding: EdgeInsets.zero,
        childrenPadding: EdgeInsets.zero,
        title: Text(
          'Reasoning',
          style: theme.textTheme.bodySmall?.copyWith(
            fontStyle: FontStyle.italic,
            color: theme.colorScheme.outline,
          ),
        ),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: SelectableText(
              text,
              style: theme.textTheme.bodySmall?.copyWith(
                fontStyle: FontStyle.italic,
                color: theme.colorScheme.outline,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Structured tool block: name, live status, a one-line input summary and
/// expandable output. Running tools stay expanded, completed ones collapse.
class _ToolBlock extends StatelessWidget {
  const _ToolBlock({required this.block});
  final _Block block;

  /// Format tool output for readability: format JSON, truncate garbage.
  String _formatOutput(_Block block) {
    final raw = block.output!;
    // Truncate excessively long outputs (model generated garbage)
    if (raw.length > 10000) {
      final truncated = raw.substring(0, 10000);
      return '$truncated\n\n[Output truncated: ${raw.length} chars total. Only first 10000 shown.]';
    }
    // Try to parse and re-format JSON for readability
    try {
      final parsed = jsonDecode(raw);
      if (parsed is Map || parsed is List) {
        // It's JSON - format it nicely
        final formatted = const JsonEncoder.withIndent('  ').convert(parsed);
        return formatted;
      }
    } catch (_) {
      // Not JSON, use as-is
    }
    // Check for repeated garbage patterns in non-JSON output
    final repeated = RegExp(r'^(.+?)\1{10,}$').firstMatch(raw.trim());
    if (repeated != null) {
      final pattern = repeated.group(1)!;
      final count = raw.length ~/ pattern.length;
      return '$pattern (repeated ~$count times — model output corruption, truncated)';
    }
    return raw;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final running = block.status == 'running' || block.status == 'pending';
    final failed = block.status == 'error';
    final icon = running
        ? SizedBox(
            width: 13,
            height: 13,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: theme.colorScheme.outline,
            ),
          )
        : Icon(
            failed ? Icons.error_outline : Icons.build_outlined,
            size: 13,
            color: failed ? theme.colorScheme.error : theme.colorScheme.outline,
          );
    return Theme(
      data: theme.copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        dense: true,
        tilePadding: EdgeInsets.zero,
        childrenPadding: EdgeInsets.zero,
        initiallyExpanded: running,
        title: Row(
          children: [
            icon,
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                '${block.text}${block.status == null ? '' : ' — ${block.status}'}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: failed ? theme.colorScheme.error : null,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        subtitle: block.detail == null
            ? null
            : Text(
                block.detail!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.outline,
                  fontFamily: 'monospace',
                  fontSize: 11,
                ),
              ),
        children: [
          if (block.output != null && block.output!.isNotEmpty)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainer,
                borderRadius: BorderRadius.circular(6),
              ),
              constraints: const BoxConstraints(maxHeight: 220),
              child: SingleChildScrollView(
                child: SelectableText(
                  _formatOutput(block),
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                    fontSize: 11,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({
    required this.message,
    required this.busy,
    required this.onRetry,
  });
  final String message;
  final bool busy;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline, size: 32),
          const SizedBox(height: 12),
          SelectableText(message, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: busy ? null : onRetry,
            icon: const Icon(Icons.refresh),
            label: Text(busy ? 'Starting…' : 'Retry'),
          ),
        ],
      ),
    ),
  );
}
