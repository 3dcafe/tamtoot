import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/opencode/next_action.dart';
import 'agent_timeline.dart';

typedef NextActionKey = ({AgentThread thread, String lastId, int revision});

final _suggestion = FutureProvider.autoDispose.family<String?, NextActionKey>((
  ref,
  key,
) async {
  final job = NextAction();
  ref.onDispose(job.cancel);
  try {
    return await key.thread.api.suggestNext(key.thread.id, key.lastId, job);
  } catch (_) {
    // Suggestions are optional. A provider failure must not fail the turn.
    return null;
  }
});

class AgentNextAction extends ConsumerWidget {
  const AgentNextAction({
    super.key,
    required this.request,
    required this.controller,
    required this.dismiss,
  });
  final NextActionKey request;
  final TextEditingController controller;
  final VoidCallback dismiss;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = ref.watch(_suggestion(request)).asData?.value;
    if (text == null) return const SizedBox.shrink();
    final ru = Localizations.localeOf(context).languageCode == 'ru';
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, child) =>
          value.text.isEmpty ? child! : const SizedBox.shrink(),
      child: Row(
        children: [
          Expanded(
            child: TextButton.icon(
              style: TextButton.styleFrom(alignment: Alignment.centerLeft),
              icon: const Icon(Icons.arrow_forward, size: 18),
              label: Text(text, maxLines: 2, overflow: TextOverflow.ellipsis),
              onPressed: () {
                if (controller.text.isNotEmpty ||
                    request.thread.api.isSessionBusy(request.thread.id)) {
                  return;
                }
                controller.value = TextEditingValue(
                  text: text,
                  selection: TextSelection.collapsed(offset: text.length),
                );
                dismiss();
              },
            ),
          ),
          IconButton(
            tooltip: ru ? 'Скрыть предложение' : 'Dismiss suggestion',
            onPressed: dismiss,
            icon: const Icon(Icons.close, size: 18),
          ),
        ],
      ),
    );
  }
}
