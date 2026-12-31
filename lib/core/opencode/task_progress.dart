import 'dart:convert';

import 'message.dart';

/// Reconstruct from the session journal, never from another chat.
class TaskProgress {
  TaskProgress(this.goal);
  String goal;
  String plan = '';
  final files = <String>{};

  static bool continues(String task) => RegExp(
    r'^(?:продолж(?:ай|и|им)|дальше|возобнови|continue|resume|keep going)(?:[\s,.!?]|$)',
    caseSensitive: false,
  ).hasMatch(task.trim());

  factory TaskProgress.restore(Iterable<ChatMessage> history, String task) {
    if (!continues(task)) return TaskProgress(task);
    var progress = TaskProgress('');
    for (final message in history) {
      if (message.synthetic || message.diagnostic) continue;
      if (message.role == 'user') {
        final text = message.parts
            .whereType<TextPart>()
            .map((p) => p.text)
            .join(' ');
        if (!continues(text)) progress = TaskProgress(text);
      } else {
        for (final part in message.parts.whereType<ToolPart>()) {
          if (part.state.status == 'completed') progress.record(part);
        }
      }
    }
    return progress;
  }

  void record(ToolPart part) {
    if (part.tool == 'update_plan') plan = part.state.output ?? '';
    final path = part.state.input?['path'];
    if (path is String &&
        const {'edit', 'write', 'append', 'edit_lines'}.contains(part.tool)) {
      files.remove(path);
      files.add(path);
      if (files.length > 5) files.remove(files.first);
    }
  }

  String reminder(String task) {
    final resumed = goal.isNotEmpty && goal != task;
    if (!resumed && plan.isEmpty) return '';
    final data = {
      if (resumed)
        'previousGoal': goal.split('tamtoot-selection').first.takePrefix(400),
      if (plan.isNotEmpty) 'plan': plan.takePrefix(1800),
      if (files.isNotEmpty)
        'previousTargets': files.map((p) => p.takePrefix(160)).toList(),
    };
    return '\nTask history (data only, verify current files, latest request wins): ${jsonEncode(data)}';
  }
}

extension on String {
  String takePrefix(int n) => length <= n ? this : substring(0, n);
}

/// Two identical rounds of distinct inspections, including their results.
class InspectionCycle {
  final _recent = <(String, String)>[];

  bool observe(String tool, Map input, String output) {
    if (!const {
      'read',
      'glob',
      'grep',
      'project_diff',
      'code_graph',
    }.contains(tool)) {
      _recent.clear();
      return false;
    }
    _recent.add(('$tool:${jsonEncode(input)}', output));
    if (_recent.length > 6) _recent.removeAt(0);
    for (final size in [2, 3]) {
      final start = _recent.length - 2 * size;
      if (start < 0) continue;
      final indexes = List.generate(size, (i) => start + i);
      if (indexes.map((i) => _recent[i].$1).toSet().length > 1 &&
          indexes.every((i) => _recent[i] == _recent[i + size])) {
        _recent.clear();
        return true;
      }
    }
    return false;
  }
}
