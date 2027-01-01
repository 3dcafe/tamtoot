import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/ide_session.dart';
import '../core/opencode/engine.dart';
import 'ssh_connection_dialog.dart';
import '../core/ssh/ssh_profiles.dart';
import 'agent_change_review.dart';
import 'agent_entry.dart';
import 'agent_context_meter.dart';
import 'agent_files.dart';
import 'agent_templates.dart';
import 'agent_timeline.dart';
import 'agent_web_status.dart';
import 'agent_next_action.dart';

part 'agent_messages.dart';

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
class AgentPanel extends ConsumerStatefulWidget {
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
  ConsumerState<AgentPanel> createState() => _AgentPanelState();
}

class _AgentPanelState extends ConsumerState<AgentPanel> {
  final _input = TextEditingController();
  final _drafts = <String, TextEditingValue>{};
  final _readingHistory = <String>{};
  bool _switching = false;
  bool _stopping = false;
  bool get _busy {
    final id = _sessionId;
    return id != null && (_api?.isSessionBusy(id) ?? false);
  }

  Future<void> _reviewFiles(AgentThread thread) async {
    final timeline = ref.read(agentTimelineProvider(thread)).value;
    if (timeline == null) return;
    final opened = await reviewAgentFiles(
      context,
      widget.session,
      timeline.files,
    );
    if (mounted && opened) widget.onClose?.call();
  }

  Future<void> _expandDraft({String? previous}) async {
    final id = _sessionId;
    final api = _api;
    if (id == null || api == null || _switching) return;
    if (previous != null && previous != _input.text) {
      final combined = [
        _input.text,
        previous,
      ].where((text) => text.isNotEmpty).join('\n\n');
      _input.value = TextEditingValue(
        text: combined,
        selection: TextSelection.collapsed(offset: combined.length),
      );
    }
    FocusScope.of(context).unfocus();
    await showDialog<void>(
      context: context,
      useSafeArea: false,
      builder: (dialog) => Dialog.fullscreen(
        child: Scaffold(
          appBar: AppBar(
            title: const Text('Message draft'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('Done'),
              ),
            ],
          ),
          body: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: TextFormField(
                initialValue: _input.text,
                autofocus: true,
                expands: true,
                minLines: null,
                maxLines: null,
                textAlignVertical: TextAlignVertical.top,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                decoration: const InputDecoration(
                  border: InputBorder.none,
                  hintText:
                      'Describe the task, constraints and expected result…',
                ),
                onChanged: (text) {
                  if (!mounted || id != _sessionId || api != _api) return;
                  _input.value = TextEditingValue(
                    text: text,
                    selection: TextSelection.collapsed(offset: text.length),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _selectSession(String? next, {bool discard = false}) {
    final current = _sessionId;
    if (current == next && !discard) return;
    if (current != null) {
      if (discard) _readingHistory.remove(current);
      if (discard || _input.text.isEmpty) {
        _drafts.remove(current);
      } else {
        _drafts[current] = _input.value.copyWith(composing: TextRange.empty);
      }
    }
    _nextAction = null;
    _sessionId = next;
    _input.value = _drafts.remove(next) ?? TextEditingValue.empty;
    _stickToBottom = !_readingHistory.contains(next);
    _scrollToEnd();
  }

  // Insert an editable snapshot. Never send editor contents automatically.
  void _insertContext(String action) {
    final template = agentDraftTemplates[action];
    if (template != null) {
      final draft = [
        template,
        _input.text,
      ].where((s) => s.isNotEmpty).join('\n\n');
      _input.value = TextEditingValue(
        text: draft,
        selection: TextSelection.collapsed(offset: draft.length),
      );
      return;
    }
    final doc = widget.session.documents.active;
    final root = widget.session.workspaceRoot;
    if (doc == null || root == null) return;
    final uri = doc.uri;
    final prefix = root.path.endsWith('/') ? root.path : '${root.path}/';
    final path =
        uri != null &&
            uri.scheme == root.scheme &&
            uri.authority == root.authority &&
            uri.path.startsWith(prefix)
        ? Uri.decodeFull(uri.path.substring(prefix.length))
        : 'Editor buffer';
    final editor = doc.editor;
    final range = editor.selection;
    final first = editor.buffer.positionAt(range.start).line + 1;
    if (action == 'file' && (path == 'Editor buffer' || doc.dirty)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Save this file in the project or attach selected code instead.',
          ),
        ),
      );
      return;
    }
    var contextText = '$path (line $first)';
    if (action == 'selection') {
      if (range.isCollapsed || range.end - range.start > 8000) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Select up to 8,000 characters in the editor first.'),
          ),
        );
        return;
      }
      final code = editor.buffer.getText(range.start, range.end);
      final last = editor.buffer.positionAt(range.end - 1).line + 1;
      var length = 3;
      for (final run in RegExp(r'`+').allMatches(code)) {
        if (run.end - run.start >= length) length = run.end - run.start + 1;
      }
      final fence = '`' * length;
      contextText =
          '$path (lines $first–$last)\n${fence}tamtoot-selection\n$code\n$fence';
    }
    final text = [
      _input.text.trimRight(),
      contextText,
    ].where((part) => part.isNotEmpty).join('\n\n');
    _input.value = TextEditingValue(
      text: '$text\n',
      selection: TextSelection.collapsed(offset: text.length + 1),
    );
  }

  final _scroll = ScrollController();
  OpencodeEngine? _api;

  AgentMode _mode = AgentMode.agent;
  NextActionKey? _nextAction;
  var _starting = false;
  String? _error;
  ({OpencodeEngine api, int revision}) _modelKey(OpencodeEngine api) =>
      (api: api, revision: widget.session.agentCatalogRevision);
  bool _writeUnavailable = false;
  bool _checkingFiles = false;
  OpencodeEngine? _checkedEngine;
  final _seenSessions = <String>{};
  List<Map<String, dynamic>> _sessions = const [];
  String? _sessionId;
  var _stickToBottom = true;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_trackStickToBottom);
    if (widget.visible) _start();
  }

  /// Auto-scroll only while the user is already at the bottom; scrolling up
  /// to read must not be interrupted by a streaming reply.
  void _trackStickToBottom() {
    if (_scroll.positions.length != 1) return;
    final atBottom = _scroll.position.extentAfter < 80;
    if (atBottom != _stickToBottom && mounted) {
      final id = _sessionId;
      if (id != null) {
        if (atBottom) {
          _readingHistory.remove(id);
        } else {
          _readingHistory.add(id);
        }
      }
      setState(() => _stickToBottom = atBottom);
    }
  }

  @override
  void didUpdateWidget(covariant AgentPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_api != null && _api!.projectRoot != _projectPath) {
      _api = null;
      _drafts.clear();
      _readingHistory.clear();
      _stickToBottom = true;
      _input.clear();
      _sessions = const [];
      _seenSessions.clear();
      _sessionId = null;
    }
    if (widget.visible && !oldWidget.visible) _scrollToEnd();
    if (widget.visible &&
        (!oldWidget.visible || (_api == null && _projectPath != null))) {
      _start();
    }
  }

  @override
  void dispose() {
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
      _checkedEngine = issue == null ? api : null;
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
      if (!identical(_checkedEngine, api)) {
        await _checkFiles();
      }
      if (!mounted || api != _api) return;
      await _loadSessions();
      if (!mounted || api != _api) return;
      if (_sessionId == null) {
        final id = await api.createSession(title: 'Tamtoot session');
        if (!mounted || api != _api) return;
        _selectSession(id);
      }
    } on OpencodeException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  String _sessionLabel(Map<String, dynamic> session) {
    final title = session['title'] ?? session['id'];
    final count = _api?.pendingCount(session['id'] as String) ?? 0;
    return count == 0 ? '$title' : '$count pending · $title';
  }

  Future<void> _loadSessions() async {
    final api = _api;
    if (api == null) return;
    final sessions = await api.sessions();
    if (!mounted || api != _api) return;
    setState(() {
      _sessions = sessions;
      if (_sessionId == null && sessions.isNotEmpty) {
        final initial = sessions.firstWhere(
          (item) => api.pendingCount(item['id'] as String) > 0,
          orElse: () => sessions.first,
        );
        _selectSession(initial['id'] as String?);
      }
    });
  }

  Future<void> _onTimeline(
    AgentThread thread,
    AgentTimeline? previous,
    AgentTimeline next,
  ) async {
    final (:api, :id) = thread;
    if (!mounted || api != _api || id != _sessionId) return;
    final historical = _seenSessions.add(id) && !next.running;
    final finished = previous?.running == true && !next.running;
    final entries = next.entries;
    if (next.running && _nextAction != null) setState(() => _nextAction = null);
    if (finished &&
        _mode == AgentMode.agent &&
        entries.isNotEmpty &&
        entries.last.role == 'assistant' &&
        !entries.last.diagnostic) {
      setState(
        () => _nextAction = (
          thread: thread,
          lastId: entries.last.id,
          revision: widget.session.agentCatalogRevision,
        ),
      );
    }
    var refreshFiles = false;
    for (final entry in next.updated) {
      if (entry.id.isNotEmpty &&
          _logAgentEvents(id, entry.id, entry, historical)) {
        refreshFiles = true;
      }
    }
    if (finished && api.pendingFiles(id).values.any((change) => change.shell)) {
      refreshFiles = true;
    }
    if (finished && _mode == AgentMode.agent) {
      final lastUser = entries.lastIndexWhere((entry) => entry.role == 'user');
      final counts = {
        'read': 0,
        'write': 0,
        'edit': 0,
        'append': 0,
        'mkdir': 0,
      };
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
    _scrollToEnd();
    if (refreshFiles) {
      try {
        await widget.session.refreshExplorer();
      } catch (error) {
        if (mounted && api == _api) {
          widget.session.log('Solution refresh failed: $error', error: true);
        }
      }
    }
  }

  bool _logAgentEvents(
    String id,
    String messageId,
    AgentEntry entry,
    bool historical,
  ) {
    var changed = false;
    for (final (index, block) in entry.blocks.indexed) {
      final output = block.output;
      if (block.kind == 'tool' && block.status == 'error' && output != null) {
        final display = output.length > 500
            ? '${output.substring(0, 500)}…'
            : output;
        widget.session.logAgentEvent(
          id,
          messageId,
          index,
          'Agent [${block.text}]: $display',
          historical: historical,
        );
      } else if (block.kind == 'tool' &&
          block.status == 'completed' &&
          const {
            'write',
            'edit',
            'edit_lines',
            'append',
            'mkdir',
          }.contains(block.text)) {
        final fresh = widget.session.logAgentEvent(
          id,
          messageId,
          index,
          'Agent [${block.text}] completed: ${block.detail ?? ''}',
          error: false,
          historical: historical,
        );
        changed = changed || fresh;
      } else if (entry.diagnostic &&
          block.kind == 'text' &&
          block.text.isNotEmpty) {
        final text = block.text.trimLeft();
        final detail = text.startsWith('{') && text.contains('"arguments"')
            ? 'Model returned a tool call as text. No action was executed from this text.'
            : text;
        widget.session.logAgentEvent(
          id,
          messageId,
          index,
          'Agent: $detail',
          historical: historical,
        );
      }
    }
    return changed;
  }

  Future<String?> _remote(String command, Future<void> stopped) async {
    if (!mounted || !widget.visible) return null;
    final navigator = Navigator.of(context, rootNavigator: true);
    var cancelled = false;
    Future<T?> ask<T>(WidgetBuilder builder) async {
      if (!mounted || cancelled || !navigator.mounted) return null;
      final route = DialogRoute<T>(context: context, builder: builder);
      unawaited(
        stopped.then((_) {
          cancelled = true;
          if (navigator.mounted && route.isActive) navigator.removeRoute(route);
        }),
      );
      return navigator.push(route);
    }

    final session = widget.session;
    unawaited(stopped.then((_) => cancelled = true));
    await session.sshProfiles.restore();
    if (!mounted || cancelled || session != widget.session) return null;
    final profiles = session.sshProfiles.profiles;
    final profile = await ask<SshProfile>(
      (ctx) => SimpleDialog(
        title: const Text('Remote SSH command'),
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: SelectableText(command),
          ),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              'Uses the remote checkout. Files are not synced. Remote changes cannot be undone here. Review output before sharing.',
            ),
          ),
          if (profiles.isEmpty)
            const ListTile(title: Text('Add a profile in SSH settings first.')),
          for (final p in profiles)
            ListTile(
              title: Text(p.name),
              subtitle: Text('${p.username}@${p.host}:${p.port}'),
              onTap: () => Navigator.pop(ctx, p),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
    if (profile == null || !mounted || cancelled) return null;
    return ask<String>(
      (_) => SshConnectionDialog(
        session: widget.session,
        profile: profile,
        agentCommand: command,
      ),
    );
  }

  Future<void> _send() async {
    final api = _api;
    final id = _sessionId;
    final text = _input.text.trim();
    if (api == null ||
        id == null ||
        text.isEmpty ||
        _busy ||
        _switching ||
        _stopping) {
      return;
    }
    _readingHistory.remove(id);
    final draft = _input.value;
    _input.clear();
    setState(() => _stickToBottom = true);
    try {
      final modelLabel = ref.read(agentModelProvider(_modelKey(api))).value;
      widget.session.log(
        _mode == AgentMode.chat
            ? 'Chat mode: file tools disabled. Select Agent to modify files.'
            : 'Agent request: ${modelLabel ?? 'default model'}, root: ${api.projectRoot}',
      );
      await api.promptAsync(
        id,
        text,
        mode: _mode,
        remote: text.startsWith('/ssh ') ? _remote : null,
      );
    } on OpencodeException catch (e) {
      if (!mounted || api != _api || id != _sessionId) return;
      final pending = [
        draft.text,
        _input.text,
      ].where((part) => part.isNotEmpty).join('\n\n');
      _input.value = TextEditingValue(
        text: pending,
        selection: TextSelection.collapsed(offset: pending.length),
      );
      setState(() {
        _error = e.message;
      });
    }
    if (!mounted || api != _api || id != _sessionId) return;
    await _loadSessions();
  }

  Future<void> _abort() async {
    final api = _api;
    final id = _sessionId;
    if (api == null || id == null) return;
    if (_stopping) return;
    setState(() => _stopping = true);
    try {
      await api.abort(id);
    } catch (error) {
      if (mounted && api == _api) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Stop failed: $error')));
      }
    } finally {
      if (mounted) setState(() => _stopping = false);
    }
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
      final entry = parseAgentEntry(message, null);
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
    if (!mounted || api != _api) return;
    setState(() => _selectSession(id));
    await _loadSessions();
  }

  Future<void> _deleteSession() async {
    final api = _api;
    final id = _sessionId;
    if (api == null || id == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete this session?'),
        content: const Text(
          'This removes the conversation, draft and undo snapshots. Project files stay unchanged.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (!mounted ||
        confirmed != true ||
        api != _api ||
        id != _sessionId ||
        _busy) {
      return;
    }
    await api.deleteSession(id);
    if (!mounted || _api != api || _sessionId != id) return;
    setState(() {
      _selectSession(null, discard: true);
      _error = null;
    });
    await _loadSessions();
    if (!mounted || api != _api) return;
    if (_sessionId == null) await _newSession();
  }

  Future<void> _changeSession(Future<void> Function() change) async {
    if (_switching || _busy || _starting || _stopping) return;
    setState(() => _switching = true);
    try {
      await change();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$error')));
      }
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  void _scrollToEnd() {
    if (!_stickToBottom) return;
    final id = _sessionId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          id == _sessionId &&
          _stickToBottom &&
          _scroll.positions.length == 1) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mobile = defaultTargetPlatform == TargetPlatform.android;
    final ru = Localizations.localeOf(context).languageCode == "ru";
    final locked =
        _busy || _starting || _switching || _stopping || _api == null;
    final editor = widget.session.documents.active?.editor;
    final view = View.of(context);
    final compact =
        MediaQuery.sizeOf(context).height -
            view.viewInsets.bottom / view.devicePixelRatio <
        450;
    final api = _api;
    final id = _sessionId;
    final modelLabel = api == null
        ? null
        : ref.watch(agentModelProvider(_modelKey(api))).value;
    final omitted = api == null || id == null ? 0 : api.omittedFiles(id);
    final pending = api == null || id == null ? 0 : api.pendingCount(id);
    final AgentThread? thread = widget.visible && api != null && id != null
        ? (api: api, id: id)
        : null;
    var hasFiles = false;
    if (thread != null) {
      final provider = agentTimelineProvider(thread);
      final status = ref.watch(
        provider.select(
          (value) => (
            idleRevision: value.value?.running == true
                ? null
                : value.value?.revision,
            files: value.value?.files.isNotEmpty ?? false,
          ),
        ),
      );
      hasFiles = status.files;
      ref.listen(provider, (before, after) {
        final next = after.asData?.value;
        if (next != null) unawaited(_onTimeline(thread, before?.value, next));
      });
    }
    final conversation = Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 12, right: 4),
          child: Row(
            children: [
              Expanded(
                child: PopupMenuButton<String>(
                  tooltip: modelLabel ?? 'Model and sessions',
                  onSelected: (value) => _changeSession(() async {
                    setState(() => _selectSession(value));
                  }),
                  itemBuilder: (_) => [
                    PopupMenuItem<String>(
                      enabled: false,
                      child: Text(modelLabel ?? 'Agent'),
                    ),
                    for (final item in _sessions)
                      CheckedPopupMenuItem<String>(
                        value: item['id'] as String,
                        checked: item['id'] == _sessionId,
                        enabled: !locked,
                        child: Text(
                          _sessionLabel(item),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  child: SizedBox(
                    height: 44,
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            _sessions.length > 1
                                ? '${_sessions.where((s) => s['id'] == id).firstOrNull?['title'] ?? 'Sessions'}'
                                : modelLabel ?? 'Session',
                            style: theme.textTheme.titleSmall,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const Icon(Icons.expand_more, size: 18),
                      ],
                    ),
                  ),
                ),
              ),
              if (mobile)
                PopupMenuButton<AgentMode>(
                  enabled: !_busy,
                  tooltip: _mode == AgentMode.agent ? 'Agent' : 'Chat',
                  initialValue: _mode,
                  onSelected: (mode) => setState(() => _mode = mode),
                  itemBuilder: (_) => [
                    for (final mode in [AgentMode.agent, AgentMode.chat])
                      CheckedPopupMenuItem(
                        value: mode,
                        checked: _mode == mode,
                        child: Text(mode == AgentMode.agent ? 'Agent' : 'Chat'),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          _mode == AgentMode.agent
                              ? Icons.auto_awesome_outlined
                              : Icons.chat_bubble_outline,
                          size: 16,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _mode == AgentMode.agent ? 'Agent' : 'Chat',
                          style: theme.textTheme.labelMedium,
                        ),
                      ],
                    ),
                  ),
                )
              else
                DropdownButton<AgentMode>(
                  underline: const SizedBox.shrink(),
                  value: _mode,
                  items: const [
                    DropdownMenuItem(
                      value: AgentMode.agent,
                      child: Text('Agent'),
                    ),
                    DropdownMenuItem(
                      value: AgentMode.chat,
                      child: Text('Chat'),
                    ),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _mode = value!),
                ),
              PopupMenuButton<String>(
                tooltip: 'Session actions',
                onSelected: (action) {
                  switch (action) {
                    case 'checkpoint':
                      if (api != null && id != null && !_busy) {
                        showAgentCheckpoints(
                          context,
                          widget.session,
                          api,
                          id,
                        ).then((_) {
                          if (mounted) setState(() {});
                        });
                      }
                    case 'web-checks':
                      if (thread != null) showAgentWebChecks(context, thread);
                    case 'files':
                      if (thread != null) unawaited(_reviewFiles(thread));
                    case 'new':
                      unawaited(_changeSession(_newSession));
                    case 'delete':
                      unawaited(_changeSession(_deleteSession));
                    case 'copy':
                      unawaited(_copyLog());
                    case 'restart':
                      final path = _projectPath;
                      if (path == null || locked) return;
                      OpencodeEngine.restart(path);
                      unawaited(_start());
                  }
                },
                itemBuilder: (_) => [
                  if (mobile &&
                      api != null &&
                      id != null &&
                      !_busy &&
                      api.checkpoints(id).isNotEmpty)
                    PopupMenuItem(
                      value: 'checkpoint',
                      child: Text(
                        ru
                            ? 'Восстановить контрольную точку'
                            : 'Restore checkpoint',
                      ),
                    ),
                  if (thread != null)
                    PopupMenuItem(
                      value: 'web-checks',
                      child: Row(
                        children: [
                          const Icon(Icons.fact_check_outlined, size: 20),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              Localizations.localeOf(context).languageCode ==
                                      'ru'
                                  ? 'Проверки страниц'
                                  : 'Page checks',
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (hasFiles)
                    const PopupMenuItem(
                      value: 'files',
                      child: Text('Latest files and Git diff'),
                    ),
                  PopupMenuItem(
                    value: 'new',
                    enabled: !locked,
                    child: const Text('New session'),
                  ),
                  PopupMenuItem(
                    value: 'copy',
                    enabled: _sessionId != null,
                    child: const Text('Copy session log'),
                  ),
                  PopupMenuItem(
                    value: 'restart',
                    enabled: !locked,
                    child: const Text('Restart engine and check file access'),
                  ),
                  PopupMenuItem(
                    value: 'delete',
                    enabled: !locked && _sessionId != null,
                    child: const Text('Delete session'),
                  ),
                ],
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
              : thread == null
              ? (_starting
                    ? const Center(child: CircularProgressIndicator())
                    : const SizedBox.shrink())
              : _ConversationView(
                  key: ValueKey(thread),
                  thread: thread,
                  scroll: _scroll,
                  stickToBottom: _stickToBottom,
                  onJump: () {
                    _readingHistory.remove(thread.id);
                    setState(() => _stickToBottom = true);
                    _scrollToEnd();
                  },
                  onReuse: (text) => _expandDraft(previous: text),
                ),
        ),
        if (!_busy && api != null && id != null && api.partialReview(id))
          Text(
            'Terminal snapshot incomplete. Some files could not be tracked.',
            style: theme.textTheme.bodySmall,
          ),
        if (omitted > 0 && !_busy)
          Text(
            'Snapshot limit reached. Undo unavailable for $omitted files.',
            style: theme.textTheme.bodySmall,
          ),
        if (api != null &&
            id != null &&
            !_busy &&
            (pending > 0 || (!mobile && api.checkpoints(id).isNotEmpty)))
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (!mobile && api.checkpoints(id).isNotEmpty)
                IconButton(
                  tooltip: 'Restore checkpoint',
                  icon: const Icon(Icons.restore),
                  onPressed: () async {
                    await showAgentCheckpoints(
                      context,
                      widget.session,
                      api,
                      id,
                    );
                    if (mounted) setState(() {});
                  },
                ),
              if (pending > 0)
                TextButton.icon(
                  icon: const Icon(Icons.difference_outlined, size: 18),
                  label: Text(
                    mobile
                        ? '${ru ? "Правки" : "Changes"} · $pending'
                        : 'Review changes · $pending',
                  ),
                  onPressed: () async {
                    await showAgentChanges(context, widget.session, api, id);
                    if (mounted) setState(() {});
                  },
                ),
            ],
          ),
        if (_nextAction case final key?
            when !locked &&
                key.thread == thread &&
                _mode == AgentMode.agent &&
                key.revision == widget.session.agentCatalogRevision)
          AgentNextAction(
            request: key,
            controller: _input,
            dismiss: () => setState(() => _nextAction = null),
          ),
        if (_busy && thread != null)
          _TurnStatus(thread: thread, stopping: _stopping),
        const Divider(height: 1),
        Padding(
          padding: mobile
              ? const EdgeInsets.fromLTRB(8, 4, 4, 4)
              : const EdgeInsets.all(8),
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
                    maxLines: compact
                        ? 2
                        : mobile
                        ? 4
                        : 6,
                    textInputAction: TextInputAction.newline,
                    enabled: _sessionId != null && !_switching,
                    decoration: InputDecoration(
                      prefixIcon: PopupMenuButton<String>(
                        tooltip: 'Draft and editor context',
                        icon: const Icon(Icons.add_circle_outline, size: 21),
                        onSelected: (action) {
                          if (action == 'ssh') {
                            _input.text = '/ssh ${_input.text}';
                            _input.selection = TextSelection.collapsed(
                              offset: _input.text.length,
                            );
                          } else if (action == 'expand') {
                            unawaited(_expandDraft());
                          } else {
                            _insertContext(action);
                          }
                        },
                        itemBuilder: (_) => [
                          if (_mode == AgentMode.agent)
                            const PopupMenuItem(
                              value: 'ssh',
                              child: Text('Remote command · SSH'),
                            ),
                          const PopupMenuItem(
                            value: 'expand',
                            child: Text('Edit full screen'),
                          ),
                          const PopupMenuItem(
                            value: 'optimize',
                            child: Text('Optimize performance'),
                          ),
                          const PopupMenuItem(
                            value: 'riverpod',
                            child: Text('Refactor with Riverpod'),
                          ),
                          if (editor != null) ...[
                            const PopupMenuItem(
                              value: 'file',
                              child: Text('File and line number'),
                            ),
                            PopupMenuItem(
                              value: 'selection',
                              enabled: !editor.selection.isCollapsed,
                              child: const Text('Selected code'),
                            ),
                          ],
                        ],
                      ),
                      hintText: mobile
                          ? (ru ? 'Сообщение…' : 'Message…')
                          : 'Message the agent…',
                      filled: mobile ? true : null,
                      fillColor: mobile
                          ? theme.colorScheme.surfaceContainerLow
                          : null,
                      isDense: true,
                      border: mobile
                          ? OutlineInputBorder(
                              borderRadius: BorderRadius.circular(14),
                              borderSide: BorderSide.none,
                            )
                          : const OutlineInputBorder(),
                    ),
                  ),
                ),
              ),
              SizedBox(width: mobile ? 2 : 8),
              _busy
                  ? IconButton(
                      tooltip: 'Abort',
                      onPressed: _stopping ? null : _abort,
                      icon: Icon(
                        Icons.stop_circle_outlined,
                        color: mobile ? theme.colorScheme.error : null,
                      ),
                    )
                  : IconButton(
                      tooltip: 'Send',
                      onPressed: _sessionId == null || _switching || _stopping
                          ? null
                          : _send,
                      icon: Icon(
                        mobile ? Icons.arrow_upward_rounded : Icons.send,
                      ),
                    ),
            ],
          ),
        ),
      ],
    );
    if (!mobile) return conversation;
    // Keep the composer reachable with the IME open in landscape.
    return LayoutBuilder(
      builder: (_, bounds) {
        final minHeight =
            210.0 +
            (_writeUnavailable && !_starting ? 110 : 0) +
            (pending > 0 ? 48 : 0) +
            (_nextAction != null ? 84 : 0) +
            (omitted > 0 ? 52 : 0);
        return SingleChildScrollView(
          reverse: true,
          primary: false,
          child: SizedBox(
            height: bounds.maxHeight
                .clamp(minHeight, double.infinity)
                .toDouble(),
            child: conversation,
          ),
        );
      },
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
