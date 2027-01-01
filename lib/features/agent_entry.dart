import 'dart:convert';
import '../core/opencode/message.dart' show ChatMessage;

class AgentEntry {
  AgentEntry({
    required this.id,
    required this.role,
    required this.blocks,
    this.createdMs,
    this.durationMs,
    this.usage,
    this.replyIntervalMs,
    this.diagnostic = false,
  });
  final String id;
  final String role;
  final List<AgentBlock> blocks;
  final int? createdMs;
  final int? durationMs;
  final Map<String, int>? usage;
  final int? replyIntervalMs;
  final bool diagnostic;
}

/// One renderable block inside a chat entry: agent prose (`text`, rendered
/// as Markdown), a collapsible `reasoning` block, or a structured `tool`
/// block with status, an input summary and expandable output.
typedef AgentBlock = ({
  String kind,
  String text,
  String? status,
  String? detail,
  String? output,
});

AgentEntry parseAgentEntry(Map<String, dynamic> message, int? previousReplyMs) {
  final info = message['info'];
  final role = info is Map ? '${info['role'] ?? 'assistant'}' : 'assistant';
  final blocks = <AgentBlock>[];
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
            detail: part['tool'] == 'check_ui' && input is Map
                ? '${input['path'] ?? 'index.html'}'
                : _summarizeInput(input),
            output: (output ?? error) as String?,
          ));
        case 'step-start' || 'step-finish' || 'snapshot':
          break;
        default:
          break;
      }
    }
  }
  if (info is Map && info['finish'] == 'aborted') {
    blocks.add((
      kind: 'text',
      text: 'Stopped by user. Review any changes already made.',
      status: null,
      detail: null,
      output: null,
    ));
  }
  final time = info is Map ? info['time'] : null;
  final created = time is Map ? time['created'] : null;
  final duration = time is Map ? time['duration'] : null;
  final diagnostic = info is Map && info['diagnostic'] == true;
  final createdMs = created is num ? created.toInt() : null;
  return AgentEntry(
    id: info is Map ? '${info['id'] ?? ''}' : '',
    role: role,
    blocks: List.unmodifiable(blocks),
    createdMs: createdMs,
    usage: info is Map ? ChatMessage.parseUsage(info['usage']) : null,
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
    final firstLine = _truncateArgument(oldString, 120).split('\n').first;
    return firstLine.length > 120
        ? '${firstLine.substring(0, 120)}…'
        : firstLine;
  }
  // Keep the summary bounded even for multi-megabyte calls. Never encode
  // a complete nested argument just to display a one-line preview.
  final preview = <String, Object?>{};
  for (final entry in input.entries.take(4)) {
    final value = entry.value;
    preview[_truncateArgument('${entry.key}', 40)] = switch (value) {
      String text => _truncateArgument(text, 80),
      List items => '[${items.length} items]',
      Map fields => '{${fields.length} fields}',
      _ => value,
    };
  }
  return _truncateArgument(jsonEncode(preview), 120);
}

String _truncateArgument(String value, int maxLen) {
  if (value.length <= maxLen) return value;
  return '${value.substring(0, maxLen)}…';
}

/// Use the actual tool arguments, never the truncated label or model prose.
Map<String, Set<String>> latestAgentFiles(List<Map<String, dynamic>> history) {
  final files = <String, Set<String>>{};
  for (final message in history.reversed) {
    final info = message['info'];
    if (info is! Map || info['synthetic'] == true) continue;
    if (info['role'] == 'user') break;
    final parts = message['parts'];
    if (info['role'] != 'assistant' || parts is! List) continue;
    for (final part in parts.reversed) {
      if (part is! Map || part['type'] != 'tool') continue;
      final name = part['tool'];
      final state = part['state'];
      if (name is! String ||
          !const {'write', 'edit', 'edit_lines', 'append'}.contains(name) ||
          state is! Map ||
          state['status'] != 'completed') {
        continue;
      }
      final input = state['input'];
      final path = input is Map ? input['path'] : null;
      if (path is String && path.trim().isNotEmpty) {
        (files[path] ??= <String>{}).add(name);
      }
    }
  }
  return files;
}
