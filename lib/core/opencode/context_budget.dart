import 'dart:convert';
import 'dart:math' as math;

import 'llm.dart';

/// Token estimates are local to one turn. Never use history stored in the
/// project to set limits for a different provider or model.
class ContextBudget {
  ContextBudget(this.capacity);
  final int capacity;
  double _scale = 1;
  final _schemaCosts = <String, int>{};

  // Sample large strings to keep per-step cost bounded on phones.
  int _estimate(String text) {
    if (text.isEmpty) return 0;
    final step = (text.length / 256).ceil();
    var samples = 0, weight = 0;
    for (var i = 0; i < text.length; i += step) {
      final code = text.codeUnitAt(i);
      weight += code < 128
          ? 2
          : code < 2048
          ? 3
          : 6;
      samples++;
    }
    return (text.length * weight / (6 * samples)).ceil();
  }

  int _message(LlmMessage m) {
    var count = 6 + _estimate(m.text);
    for (final call in m.toolCalls) {
      count += 12 + _estimate(call.name);
      for (final entry in call.arguments.entries) {
        final v = entry.value;
        count +=
            3 +
            _estimate(entry.key) +
            _estimate(v is String ? v : jsonEncode(v));
      }
    }
    return count;
  }

  void observe(int? measured, int estimated) {
    if (measured == null || measured <= 0 || estimated <= 0) return;
    final ratio = (measured / estimated).clamp(.65, 1.8);
    _scale = (_scale * (.5 + .5 * ratio)).clamp(.8, 2.0);
  }

  int pageLimit(int input, int output, int maximum) {
    final available = (capacity - input - output).clamp(0, capacity);
    return math.min(capacity, available * 2).clamp(1024, maximum);
  }

  ({List<LlmMessage> messages, Map<String, int> stats}) prepare(
    List<LlmMessage> history, {
    required int current,
    required List<LlmToolDef> tools,
    required int output,
    required bool emergency,
  }) {
    final messages = [...history];
    final schemas = tools.fold<int>(
      0,
      (n, t) =>
          n +
          _schemaCosts.putIfAbsent(
            t.name,
            () => _estimate(jsonEncode(t.toJson())) + 8,
          ),
    );
    final reserve = math.min(output, capacity ~/ 2);
    final target = emergency
        ? (capacity - reserve) * .65
        : (capacity - reserve) * .95;
    final costs = messages.map(_message).toList();
    var total = costs.fold<int>(schemas, (a, b) => a + b);
    final initial = total;
    var trimmed = 0, omitted = 0;
    bool over() => total * _scale > target;
    void replace(int i, LlmMessage m) {
      total -= costs[i];
      messages[i] = m;
      total += costs[i] = _message(m);
      trimmed++;
    }

    // Drop complete old exchanges, never split a tool call from its result
    // or mistake an internal reminder for the current user's request.
    var first = 1;
    while (first < current && over()) {
      do {
        total -= costs[first++];
      } while (first < current && messages[first].role != 'user');
      omitted++;
    }
    // A previous write can be much larger than its acknowledgement.
    for (var i = current; i < messages.length && (over() || emergency); i++) {
      final message = messages[i];
      if (message.toolCalls.isEmpty) continue;
      var changed = false;
      final calls = <LlmToolCall>[];
      for (final call in message.toolCalls) {
        if (!const {
          'write',
          'edit',
          'edit_lines',
          'append',
        }.contains(call.name)) {
          calls.add(call);
          continue;
        }
        final args = {...call.arguments};
        for (final key in ['content', 'oldString', 'newString']) {
          final value = args[key];
          if (value is! String || value.length <= 512) continue;
          args[key] =
              '[omitted ${value.length} chars from past call; read current file]';
          changed = true;
        }
        calls.add(LlmToolCall(id: call.id, name: call.name, arguments: args));
      }
      if (changed) {
        replace(
          i,
          LlmMessage(role: message.role, text: message.text, toolCalls: calls),
        );
      }
    }
    final lastResult = messages.lastIndexWhere((m) => m.role == 'tool');
    for (var i = current; i < lastResult && over(); i++) {
      final m = messages[i];
      if (m.role != 'tool' || m.text.length <= 480) continue;
      final end = (m.text.codeUnitAt(359) & 0xfc00) == 0xd800 ? 359 : 360;
      replace(
        i,
        LlmMessage(
          role: 'tool',
          toolCallId: m.toolCallId,
          toolName: m.toolName,
          text:
              '${m.text.substring(0, end)}\n[compacted ${m.text.length} chars; re-read for exact text]',
        ),
      );
    }
    if (first > 1) messages.removeRange(1, first);
    return (
      messages: messages,
      stats: {
        'limit': capacity,
        'estimate': (total * _scale).ceil(),
        'reserve': reserve,
        'schemas': (schemas * _scale).ceil(),
        'tools': tools.length,
        'saved': ((initial - total) * _scale).round(),
        'turns': omitted,
        'shortened': trimmed,
        if (emergency) 'retry': 1,
      },
    );
  }
}
