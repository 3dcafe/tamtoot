import 'package:flutter/material.dart';

class AgentContextMeter extends StatelessWidget {
  const AgentContextMeter(this.stats, {super.key});
  final Map<String, int> stats;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final estimate = stats['input'] == null;
    final input = stats['input'] ?? stats['estimate']!;
    final output = stats['output'];
    final capacity = stats['limit']!;
    final fraction = input / capacity;
    final label = '${estimate ? "≈" : ""}${(fraction * 100).round()}%';
    return TextButton.icon(
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        visualDensity: VisualDensity.compact,
        foregroundColor: fraction >= .85
            ? theme.colorScheme.error
            : theme.colorScheme.onSurfaceVariant,
        textStyle: theme.textTheme.labelSmall,
      ),
      icon: const Icon(Icons.data_usage_outlined, size: 15),
      label: Text(label),
      onPressed: () => showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        useSafeArea: true,
        builder: (ctx) {
          Widget metric(String name, String value) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                Expanded(child: Text(name)),
                Text(value, style: theme.textTheme.labelLarge),
              ],
            ),
          );
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Model context · $label',
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 12),
                LinearProgressIndicator(value: fraction.clamp(0, 1).toDouble()),
                const SizedBox(height: 10),
                metric(
                  'Input tokens',
                  '${estimate ? "≈" : ""}$input / $capacity',
                ),
                if (stats['automatic'] case final int automatic) ...[
                  metric(
                    'Model settings',
                    automatic == 1 ? 'Automatic' : 'Fallback',
                  ),
                  metric('Tool format', switch (stats['toolMode']) {
                    1 => 'Text JSON',
                    2 => 'Native API',
                    _ => 'Off',
                  }),
                  metric('Reasoning', switch (stats['reasoning']) {
                    1 || 3 => 'Off',
                    2 => 'On',
                    4 => 'Minimal',
                    5 => 'Low',
                    6 => 'Medium',
                    7 => 'High',
                    _ => 'Server default',
                  }),
                ],
                metric('Output tokens', output?.toString() ?? 'Not reported'),
                if (stats['firstMs'] case final int ms)
                  metric('First response', '$ms ms'),
                if ((stats['attempts'] ?? 0) > 1)
                  metric('Provider attempts', '${stats['attempts']}'),
                metric('Space reserved for reply', '${stats['reserve'] ?? 0}'),
                metric(
                  'Tools (${stats['tools'] ?? 0})',
                  '≈${stats['schemas'] ?? 0} tokens',
                ),
                if ((stats['turns'] ?? 0) > 0)
                  metric('Earlier turns omitted', '${stats['turns']}'),
                if ((stats['shortened'] ?? 0) > 0)
                  metric('Messages shortened', '${stats['shortened']}'),
                if ((stats['saved'] ?? 0) > 0)
                  metric('Input tokens saved', '≈${stats['saved']}'),
                if (stats['retry'] == 1)
                  const Text(
                    'A shorter history was used after context overflow.',
                  ),
                const Divider(),
                Text(
                  'This request only. ≈ marks estimates. Shortening the request leaves your chat history intact.',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
