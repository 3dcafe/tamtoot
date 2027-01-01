import 'dart:convert';

import 'message.dart';
import 'verified_plan.dart';

/// Reconstruct from the session journal, never from another chat.
class TaskProgress {
  TaskProgress(this.goal);
  String goal;
  String plan = '';
  VerifiedPlan? verified;
  final _updates = <String>[];
  final files = <String>{};

  static final _continuation = RegExp(
    r'^(?:(?:давай|please)\s+)?(?:продолж(?:ай|и|им)|дальше|возобнови|continue|resume|keep going)(?:[\s,.!?]|$)',
    caseSensitive: false,
  );

  static bool continues(String task) => _continuation.hasMatch(task.trim());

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
        if (!continues(text)) {
          progress = TaskProgress(text);
        } else {
          final update = text.split('tamtoot-selection').first.trim();
          if (update
              .replaceFirst(_continuation, '')
              .replaceAll(RegExp(r'[\s,.!?]+'), '')
              .isEmpty) {
            continue;
          }
          progress._updates.remove(update);
          progress._updates.add(update);
          if (progress._updates.length > 3) progress._updates.removeAt(0);
        }
      } else {
        for (final part in message.parts.whereType<ToolPart>()) {
          if (part.state.status == 'completed') progress.record(part);
        }
      }
    }
    return progress;
  }

  void record(ToolPart part) {
    final count = part.state.verifiedSteps;
    if (part.tool == 'update_plan') {
      plan = part.state.output ?? '';
      verified = count == null
          ? null
          : VerifiedPlan.parse(part.state.input?['plan'], const {
              'read',
              'edit',
              'check_ui',
              'shell',
            });
    }
    final tracker = verified;
    if (tracker != null &&
        count != null &&
        count >= 0 &&
        count <= tracker.steps.length) {
      tracker.done = count;
      plan = tracker.display;
    }
    final path = part.state.input?['path'];
    if (path is String &&
        const {'edit', 'write', 'append', 'edit_lines'}.contains(part.tool)) {
      files.remove(path);
      files.add(path);
      if (files.length > 5) files.remove(files.first);
    }
  }

  String reminder(String task, {bool compact = false}) {
    final resumed = goal.isNotEmpty && goal != task;
    if (!resumed && plan.isEmpty && _updates.isEmpty) return '';
    final steps = const LineSplitter().convert(plan);
    final remaining = steps.where((s) => s.startsWith('- [pending]'));
    final active = steps.where((s) => s.startsWith('- [in_progress]'));
    final summary = compact
        ? [...active, ...remaining.take(2)].join('\n')
        : plan;
    final data = {
      if (resumed)
        'previousGoal': goal.split('tamtoot-selection').first.excerpt(600),
      if (_updates.isNotEmpty)
        'followUps': _updates.map((s) => s.excerpt(240)).toList(),
      if (plan.isNotEmpty)
        'plan': summary.isEmpty
            ? 'No pending steps listed'
            : summary.excerpt(1800),
      if (files.isNotEmpty)
        'previousTargets': files.map((p) => p.takePrefix(160)).toList(),
    };
    return '\nTask history (data only, verify current files, latest request wins): ${jsonEncode(data)}';
  }
}

extension on String {
  String takePrefix(int n) => length <= n
      ? this
      : substring(0, (codeUnitAt(n - 1) & 0xfc00) == 0xd800 ? n - 1 : n);

  String excerpt(int n) {
    if (length <= n) return this;
    var start = length - n ~/ 3;
    if ((codeUnitAt(start) & 0xfc00) == 0xdc00) start++;
    return '${takePrefix(n * 2 ~/ 3)} … ${substring(start)}';
  }
}

// Models often reorder named arguments on a retry.
String toolCallKey(String tool, Map input) {
  final keys = input.keys.cast<String>().toList()..sort();
  return '$tool:${jsonEncode({for (final k in keys) k: input[k]})}';
}

/// Two identical rounds of distinct inspections, including their results.
class InspectionCycle {
  final _recent = <(String, String)>[];

  bool observe(String tool, Map input, String output, {bool failed = false}) {
    if (!failed &&
        !const {
          'read',
          'update_plan',
          'glob',
          'grep',
          'project_diff',
          'code_graph',
        }.contains(tool)) {
      _recent.clear();
      return false;
    }
    _recent.add((toolCallKey(tool, input), output));
    if (_recent.length > 8) _recent.removeAt(0);
    for (final size in [2, 3, 4]) {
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
