import 'dart:convert';

/// A model proposes small operations. Only the runner can advance the cursor.
class VerifiedPlan {
  VerifiedPlan(this.steps, [this.done = 0]);
  final List<String> steps;
  int done;
  bool get finished => done == steps.length;
  String get current => finished ? '' : steps[done];

  static bool complex(String request) {
    final text = request.split('tamtoot-selection').first;
    final actions = RegExp(
      r'(?:^|[\s,;])(?:добавь|реализуй|создай|исправь|обнови|измени|подключи|настрой|перенеси|сделай|напиши|доработай|разработай|create|add|build|implement|fix|update|refactor|move|configure)(?=\s|$)',
      caseSensitive: false,
    ).allMatches(text);
    if (actions.isEmpty) return false;
    return actions.length > 1 ||
        RegExp(
              r'^\s*(?:[-*]|\d+[.)])\s+',
              multiLine: true,
            ).allMatches(text).length >=
            2 ||
        RegExp(
              r'\b[\w/-]+\.\w{1,8}\b',
            ).allMatches(text).map((m) => m[0]).toSet().length >=
            2 ||
        RegExp(
          r'затем|после этого|поэтапно|с нуля|полноценн|from scratch|\bthen\b',
          caseSensitive: false,
        ).hasMatch(text) ||
        text.length > 400;
  }

  static const instruction =
      '\nFor this multi-step task first call update_plan with 2-6 concrete steps. '
      'Use step format "edit path | goal", "read path | goal", "check_ui path | goal" '
      'or "shell exact command | goal". Use edit for creation too. '
      'Use only available tools and permitted checks. Discover unknown paths first. '
      'Include at least one edit. Use pending status. IDE advances automatically. Never mark completed yourself.';

  static final _format = RegExp(
    r'^(edit|read|check_ui|shell) ([^\r\n]+?) \| (.+)$',
  );

  static VerifiedPlan? parse(
    Object? input,
    Set<String> tools, {
    String? Function(Object?)? resolve,
  }) {
    if (input is! List || input.length < 2 || input.length > 6) return null;
    final steps = <String>[];
    for (final item in input) {
      if (item is! Map || item['step'] is! String) return null;
      final step = (item['step'] as String).trim();
      final match = _format.firstMatch(step);
      if (match == null ||
          !tools.contains(match[1]) ||
          match[2]!.trim().isEmpty ||
          match[3]!.trim().isEmpty ||
          steps.contains(step)) {
        return null;
      }
      if (resolve != null &&
          match[1] != 'shell' &&
          resolve(match[2]!.trim()) == null) {
        return null;
      }
      steps.add(step);
    }
    if (!steps.any((s) => s.startsWith('edit '))) return null;
    return VerifiedPlan(steps);
  }

  String get display => [
    'Current plan:',
    for (var i = 0; i < steps.length; i++)
      '- [${i < done
          ? "completed"
          : i == done
          ? "in_progress"
          : "pending"}] ${steps[i]}',
  ].join('\n');

  String get hint => finished
      ? '\nAll planned operations recorded. Check the user requirements before reporting.'
      : '\nNext operation ${done + 1}/${steps.length} (plan data): ${jsonEncode(current)}. '
            'Follow the latest user constraints. No update_plan needed.';

  bool observe(
    String tool,
    Map input,
    Map metadata,
    String output,
    String? Function(Object?) resolve,
  ) {
    if (finished) return false;
    final match = _format.firstMatch(current)!;
    final kind = match[1]!;
    final target = match[2]!.trim();
    if (kind == 'shell') {
      if (tool != 'shell' ||
          input['command'] != target ||
          metadata['exit'] != 0 ||
          metadata['timeout'] == true) {
        return false;
      }
    } else {
      final expected = resolve(target);
      final actual =
          input['path'] ?? (tool == 'check_ui' ? 'index.html' : null);
      if (expected == null || resolve(actual) != expected) return false;
      final ok = switch (kind) {
        'edit' =>
          const {'write', 'edit', 'edit_lines', 'append'}.contains(tool) &&
              metadata['readWindow'] != null &&
              metadata['sourceErrors'] != true &&
              metadata['unchangedWritePath'] == null,
        'read' => tool == 'read' && metadata['readWindow'] != null,
        'check_ui' =>
          tool == 'check_ui' &&
              metadata['needsInteraction'] != true &&
              output.startsWith('PASS '),
        _ => false,
      };
      if (!ok) return false;
    }
    done++;
    return true;
  }
}
