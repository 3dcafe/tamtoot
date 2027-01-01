import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_entry.dart';
import '../core/opencode/engine.dart';
import 'agent_timeline.dart';

enum _CheckState { running, incomplete, failed, uncertain, adapted, passed }

// Derive presentation from the existing thread snapshot. Never run a check
// or keep a second copy of the conversation when a tile is rebuilt.
final _webStatus = Provider.autoDispose.family<_CheckState, AgentBlock>((
  ref,
  block,
) {
  final output = block.output ?? '';
  if (block.status == 'pending' || block.status == 'running') {
    return _CheckState.running;
  }
  if (block.status == 'error') return _CheckState.failed;
  if (output.startsWith('FAIL ')) {
    return output.contains('locator:')
        ? _CheckState.uncertain
        : _CheckState.failed;
  }
  if (!output.startsWith('PASS ') ||
      output.contains('Load only.') ||
      output.contains('Invalid input unverified.') ||
      output.startsWith('PASS static')) {
    return _CheckState.incomplete;
  }
  return output.contains('\nUI adapted:')
      ? _CheckState.adapted
      : _CheckState.passed;
});

class AgentWebStatus extends ConsumerWidget {
  const AgentWebStatus({
    super.key,
    required this.block,
    this.thread,
    this.busy = false,
  });
  final AgentThread? thread;
  final bool busy;
  final AgentBlock block;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(_webStatus(block));
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final ru = Localizations.localeOf(context).languageCode == 'ru';
    final (title, icon, color) = switch (status) {
      _CheckState.running => (
        ru ? 'Проверяю страницу' : 'Checking page',
        Icons.hourglass_top,
        colors.primary,
      ),
      _CheckState.uncertain => (
        ru ? 'Нужно уточнить элемент' : 'Check element mapping',
        Icons.find_in_page_outlined,
        colors.tertiary,
      ),
      _CheckState.failed => (
        ru ? 'Проверка не прошла' : 'Check failed',
        Icons.error_outline,
        colors.error,
      ),
      _CheckState.incomplete => (
        ru ? 'Частичная проверка' : 'Partial check',
        Icons.info_outline,
        colors.tertiary,
      ),
      _CheckState.adapted => (
        ru ? 'Сценарий адаптирован' : 'Scenario adapted',
        Icons.sync_alt,
        colors.primary,
      ),
      _CheckState.passed => (
        ru ? 'Проверка пройдена' : 'Check passed',
        Icons.check_circle_outline,
        colors.primary,
      ),
    };
    final output = block.output ?? '';
    final count = RegExp(
      r'\nPASS (\d+) saved scenarios',
    ).firstMatch(output)?[1];
    final step = RegExp(r'Step (\d+) ').firstMatch(output)?[1];
    final failure =
        status == _CheckState.failed || status == _CheckState.uncertain;
    final reason = RegExp(r'Step \d+ ([^"\n]+)').firstMatch(output)?[1];
    final detail = [
      block.detail ?? 'index.html',
      if (status == _CheckState.incomplete && output.contains('\nUI adapted:'))
        ru ? 'сценарий адаптирован' : 'scenario adapted',
      if (failure &&
          (output.contains('negative case') || output.contains('(negative ')))
        ru ? 'неверный ввод' : 'invalid input',
      if (step != null) ru ? 'шаг $step' : 'step $step',
      if (failure && step == null && output.contains('Page load:'))
        ru ? 'загрузка страницы' : 'page load',
      if (failure && output.contains('"overflow":true'))
        ru ? 'выход за ширину экрана' : 'horizontal overflow',
      if (count != null) ru ? 'сценариев $count' : '$count saved',
    ].join(' · ');
    return Material(
      color: colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ExpansionTile(
            dense: true,
            tilePadding: const EdgeInsets.symmetric(horizontal: 10),
            childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            shape: const Border(),
            collapsedShape: const Border(),
            title: Row(
              children: [
                Icon(icon, size: 17, color: color),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    title,
                    style: theme.textTheme.labelLarge?.copyWith(color: color),
                  ),
                ),
              ],
            ),
            subtitle: Text(
              failure && reason != null ? '$detail\n$reason' : detail,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall,
            ),
            children: [
              if (output.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 200),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      output,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                )
              else
                const LinearProgressIndicator(),
            ],
          ),
          if (failure && thread != null)
            TextButton.icon(
              onPressed: busy
                  ? null
                  : () async {
                      final current = thread!;
                      if (current.api.isSessionBusy(current.id)) return;
                      final path = block.detail ?? 'index.html';
                      try {
                        await current.api.promptAsync(
                          current.id,
                          ru
                              ? 'Исправь причину сбоя проверки страницы и проверь снова. Сохрани исходные условия и остальные функции.'
                              : 'Fix the failing page check and verify again. Preserve the original assertions and existing functionality.',
                          repairPage: path,
                          mode: AgentMode.agent,
                        );
                        if (context.mounted) Navigator.of(context).pop();
                      } on OpencodeException catch (error) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(error.message)),
                          );
                        }
                      }
                    },
              icon: const Icon(Icons.build_outlined, size: 16),
              label: Text(ru ? 'Исправить и проверить' : 'Fix and recheck'),
            ),
        ],
      ),
    );
  }
}

// Subscribe only while the sheet is open. The chat remains the source of truth.
void showAgentWebChecks(BuildContext context, AgentThread thread) {
  showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => FractionallySizedBox(
      heightFactor: .72,
      child: _PageChecks(thread: thread),
    ),
  );
}

class _PageChecks extends ConsumerWidget {
  const _PageChecks({required this.thread});
  final AgentThread thread;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ru = Localizations.localeOf(context).languageCode == 'ru';
    final timeline = ref.watch(agentTimelineProvider(thread));
    final latest = <String, AgentBlock>{};
    for (final entry
        in timeline.value?.entries.reversed ?? const <AgentEntry>[]) {
      for (final block in entry.blocks.reversed) {
        if (block.kind == 'tool' && block.text == 'check_ui') {
          latest.putIfAbsent(block.detail ?? 'index.html', () => block);
        }
      }
    }
    final rows = latest.values.toList(growable: false);
    return Column(
      children: [
        ListTile(
          title: Text(ru ? 'Проверки страниц' : 'Page checks'),
          subtitle: Text(
            ru
                ? 'Последний результат по каждой странице в этом чате'
                : 'Latest result per page in this chat',
          ),
          trailing: const CloseButton(),
        ),
        Expanded(
          child: rows.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      timeline.hasError
                          ? (ru
                                ? 'Не удалось загрузить историю'
                                : 'History unavailable')
                          : ru
                          ? 'В этом чате ещё не проверяли страницы'
                          : 'No pages checked in this chat yet',
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                  itemCount: rows.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (_, i) => AgentWebStatus(
                    key: ValueKey(rows[i].detail),
                    block: rows[i],
                    thread: thread,
                    busy: timeline.value?.running ?? true,
                  ),
                ),
        ),
      ],
    );
  }
}
