part of 'agent_dialog.dart';

class _ConversationView extends ConsumerWidget {
  const _ConversationView({
    super.key,
    required this.thread,
    required this.scroll,
    required this.stickToBottom,
    required this.onJump,
    required this.onReuse,
  });
  final AgentThread thread;
  final ScrollController scroll;
  final bool stickToBottom;
  final VoidCallback onJump;
  final ValueChanged<String> onReuse;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = agentTimelineProvider(thread);
    final state = ref.watch(
      provider.select(
        (value) => (
          count: value.value?.entries.length ?? 0,
          error: value.error,
          loading: value.isLoading,
        ),
      ),
    );
    if (state.error != null) {
      return _ErrorView(
        message: 'Cannot load this conversation. ${state.error}',
        busy: state.loading,
        onRetry: () => ref.invalidate(provider),
      );
    }
    if (state.count == 0) {
      return Center(
        child: Text(
          state.loading
              ? 'Loading conversation…'
              : 'Describe a task or add code with +',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        ListView.builder(
          key: PageStorageKey((thread.api.projectRoot, thread.id)),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          controller: scroll,
          padding: defaultTargetPlatform == TargetPlatform.android
              ? const EdgeInsets.symmetric(horizontal: 8, vertical: 4)
              : const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          itemCount: state.count,
          itemBuilder: (_, index) => Consumer(
            builder: (_, ref, _) {
              final entry = ref.watch(
                provider.select((value) {
                  final entries = value.value?.entries;
                  return entries != null && index < entries.length
                      ? entries[index]
                      : null;
                }),
              );
              if (entry == null) return const SizedBox.shrink();
              return _EntryView(
                key: ValueKey(entry.id),
                entry: entry,
                onReuse: onReuse,
              );
            },
          ),
        ),
        if (!stickToBottom)
          Positioned(
            bottom: 8,
            right: 12,
            child: IconButton.filledTonal(
              tooltip: 'Jump to latest message',
              onPressed: onJump,
              icon: const Icon(Icons.arrow_downward),
            ),
          ),
      ],
    );
  }
}

class _TurnStatus extends ConsumerWidget {
  const _TurnStatus({required this.thread, required this.stopping});
  final AgentThread thread;
  final bool stopping;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(
      agentTimelineProvider(thread).select(
        (value) => (
          started: value.value?.startedMs,
          label: value.value?.activity ?? '',
          waiting: value.value?.waitingUsage,
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          const SizedBox.square(
            dimension: 12,
            child: CircularProgressIndicator(strokeWidth: 1.5),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              stopping
                  ? 'Stopping…'
                  : status.label.isEmpty
                  ? 'Starting…'
                  : status.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ),
          if (!stopping && status.waiting != null)
            AgentContextMeter(status.waiting!),
          if (status.started case final int start) _Elapsed(start: start),
        ],
      ),
    );
  }
}

class _Elapsed extends StatefulWidget {
  const _Elapsed({required this.start});
  final int start;
  @override
  State<_Elapsed> createState() => _ElapsedState();
}

class _ElapsedState extends State<_Elapsed> {
  late final Timer timer;

  @override
  void initState() {
    super.initState();
    timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(
    _formatAgentDuration(DateTime.now().millisecondsSinceEpoch - widget.start),
    style: Theme.of(context).textTheme.labelSmall,
  );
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
  const _EntryView({super.key, required this.entry, required this.onReuse});
  final ValueChanged<String> onReuse;
  final AgentEntry entry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isUser = entry.role == 'user';
    final mobile = defaultTargetPlatform == TargetPlatform.android;
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: EdgeInsets.symmetric(vertical: mobile ? 2 : 4),
        padding: mobile
            ? EdgeInsets.symmetric(
                horizontal: isUser ? 10 : 4,
                vertical: isUser ? 6 : 3,
              )
            : EdgeInsets.all(isUser ? 10 : 4),
        constraints: const BoxConstraints(maxWidth: 560),
        decoration: BoxDecoration(
          color: isUser
              ? mobile
                    ? theme.colorScheme.primaryContainer.withValues(alpha: .55)
                    : theme.colorScheme.primaryContainer
              : Colors.transparent,
          borderRadius: BorderRadius.circular(mobile ? 14 : 8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final block in entry.blocks)
              switch (block.kind) {
                'tool' when block.text == 'check_ui' => AgentWebStatus(
                  block: block,
                ),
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
            if (isUser ||
                entry.durationMs != null ||
                entry.replyIntervalMs != null)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      [
                        if (entry.durationMs case final int duration)
                          '${isUser ? 'Total' : 'Model'} ${_formatAgentDuration(duration)}',
                        if (entry.replyIntervalMs case final int interval)
                          'Interval ${_formatAgentDuration(interval)}',
                      ].join(' · '),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (entry.usage case final stats?) AgentContextMeter(stats),
                  if (isUser && entry.blocks.any((b) => b.kind == 'text'))
                    IconButton(
                      tooltip: 'Reuse in draft',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => onReuse(
                        entry.blocks
                            .where((b) => b.kind == 'text')
                            .map((b) => b.text)
                            .join('\n'),
                      ),
                      icon: const Icon(Icons.edit_note, size: 18),
                    ),
                ],
              ),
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
/// expandable output. Failures open automatically.
class _ToolBlock extends StatelessWidget {
  const _ToolBlock({required this.block});
  final AgentBlock block;

  /// Format tool output for readability: format JSON, truncate garbage.
  String _formatOutput(AgentBlock block) {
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
            failed
                ? Icons.error_outline
                : block.status == 'completed'
                ? Icons.check
                : Icons.build_outlined,
            size: 13,
            color: failed ? theme.colorScheme.error : theme.colorScheme.outline,
          );
    return Theme(
      data: theme.copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        dense: true,
        tilePadding: EdgeInsets.zero,
        childrenPadding: EdgeInsets.zero,
        initiallyExpanded: failed,
        title: Row(
          children: [
            icon,
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                [block.text, ?block.detail].join('  '),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: failed
                      ? theme.colorScheme.error
                      : theme.colorScheme.onSurfaceVariant,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        children: [
          if (block.output != null && block.output!.isNotEmpty)
            Builder(
              builder: (context) => Container(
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
            ),
        ],
      ),
    );
  }
}
