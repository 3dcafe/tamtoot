import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/opencode/engine.dart';
import 'agent_entry.dart';

typedef AgentThread = ({OpencodeEngine api, String id});

// Use the configured model directly. Only automatic selection needs network
// discovery. A settings revision or a new engine invalidates the lookup.
final agentModelProvider = FutureProvider.autoDispose
    .family<String?, ({OpencodeEngine api, int revision})>((ref, key) async {
      final config = await key.api.readConfig();
      final model = await config.resolveModel();
      return model == null ? null : '${model.provider.id}/${model.model}';
    });

/// A snapshot for one conversation. Older entries retain their identity so
/// Riverpod can skip rebuilding their Markdown and expanded tool results.
class AgentTimeline {
  const AgentTimeline({
    required this.entries,
    required this.updated,
    required this.files,
    required this.running,
    required this.revision,
    required this.startedMs,
    required this.activity,
    this.waitingUsage,
  });

  final List<AgentEntry> entries;
  final List<AgentEntry> updated;
  final Map<String, Set<String>> files;
  final bool running;
  final int revision;
  final int? startedMs;
  final String activity;
  final Map<String, int>? waitingUsage;
}

final agentTimelineProvider = StreamProvider.autoDispose
    .family<AgentTimeline, AgentThread>((ref, thread) {
      final output = StreamController<AgentTimeline>();
      final cursor = _ConversationCursor();
      Timer? timer;
      var disposed = false;
      var reading = false;
      var pending = false;

      Future<void> read() async {
        if (disposed) return;
        if (reading) {
          pending = true;
          return;
        }
        reading = true;
        try {
          do {
            pending = false;
            final snapshot = await cursor.read(thread);
            if (!disposed) output.add(snapshot);
          } while (pending && !disposed);
        } catch (error, stack) {
          if (!disposed) output.addError(error, stack);
        } finally {
          reading = false;
        }
      }

      final subscription = thread.api.changes(thread.id).listen((_) {
        if (disposed) return;
        if (!thread.api.isSessionBusy(thread.id)) {
          timer?.cancel();
          timer = null;
          unawaited(read());
          return;
        }
        // Coalesce bursts of tool state changes without delaying completion.
        timer ??= Timer(const Duration(milliseconds: 100), () {
          timer = null;
          unawaited(read());
        });
      });
      ref.onDispose(() {
        disposed = true;
        timer?.cancel();
        unawaited(subscription.cancel());
        unawaited(output.close());
      });
      unawaited(read());
      return output.stream;
    });

class _ConversationCursor {
  int offset = 0;
  List<AgentEntry> settled = const [];
  int? lastReply;
  List<AgentEntry> previousTail = const [];
  Map<String, Set<String>> files = const {};

  Future<AgentTimeline> read(AgentThread thread) async {
    final raw = await thread.api.messages(thread.id, from: offset);
    final running = thread.api.isSessionBusy(thread.id);
    // The user's duration and tool results are mutable until the turn ends.
    // The offset counts raw messages, including hidden harness messages.
    final active = running
        ? raw.lastIndexWhere((message) {
            final info = message['info'];
            return info is Map &&
                info['role'] == 'user' &&
                info['synthetic'] != true;
          })
        : -1;
    final boundary = active < 0 ? raw.length : active;
    final updated = <AgentEntry>[];
    var previous = lastReply;
    int? started;
    Map<String, int>? waitingUsage;
    var stableCount = 0;
    for (var i = 0; i < raw.length; i++) {
      final info = raw[i]['info'];
      if (info is Map && info['synthetic'] == true) continue;
      final entry = parseAgentEntry(raw[i], previous);
      if (entry.blocks.isEmpty && entry.role != 'user') {
        if (running && i == raw.length - 1) waitingUsage = entry.usage;
        continue;
      }
      final old = updated.length < previousTail.length
          ? previousTail[updated.length]
          : null;
      final unchanged =
          old != null &&
          old.id == entry.id &&
          old.createdMs == entry.createdMs &&
          old.durationMs == entry.durationMs &&
          mapEquals(old.usage, entry.usage) &&
          old.replyIntervalMs == entry.replyIntervalMs &&
          old.diagnostic == entry.diagnostic &&
          old.role == entry.role &&
          listEquals(old.blocks, entry.blocks);
      updated.add(unchanged ? old : entry);
      if (entry.role == 'user') started = entry.createdMs;
      if (entry.role == 'assistant' && !entry.diagnostic) {
        previous = entry.createdMs;
      }
      if (i < boundary) {
        stableCount = updated.length;
        lastReply = previous;
      }
    }
    final entries = updated.isEmpty
        ? settled
        : List<AgentEntry>.unmodifiable([...settled, ...updated]);
    if (boundary > 0) {
      offset += boundary;
      settled = stableCount == updated.length
          ? entries
          : List.unmodifiable(entries.take(settled.length + stableCount));
    }
    previousTail = running ? updated.sublist(stableCount) : const [];
    if (raw.isNotEmpty) files = latestAgentFiles(raw);
    return AgentTimeline(
      entries: entries,
      updated: List.unmodifiable(updated),
      files: files,
      running: running,
      revision: thread.api.sessionRevision(thread.id),
      startedMs: running ? started : null,
      waitingUsage: waitingUsage,
      activity: waitingUsage != null
          ? 'Waiting for first response…'
          : running
          ? agentActivity(updated)
          : '',
    );
  }
}

String agentActivity(List<AgentEntry> entries) {
  var count = 0;
  String? label;
  for (final entry in entries.reversed) {
    if (entry.role == 'user') break;
    for (final block in entry.blocks.reversed) {
      if (block.kind == 'tool') {
        count++;
        final detail = block.detail == null ? '' : ' · ${block.detail}';
        label ??= switch (block.status) {
          'running' || 'pending' => '${block.text}$detail',
          'error' => 'Failed · ${block.text}$detail',
          _ when block.output?.contains('<diagnostics file=') == true =>
            'Check failed$detail',
          _ => 'Waiting for model · ${block.text}$detail',
        };
      } else if (block.kind == 'reasoning') {
        label ??= 'Thinking…';
      } else if (block.kind == 'text') {
        label ??= 'Responding…';
      }
    }
  }
  final status = label ?? 'Waiting for model…';
  return count == 0 ? status : '#$count · $status';
}
