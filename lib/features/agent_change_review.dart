import 'dart:convert';

import 'package:flutter/material.dart';

import '../app/ide_session.dart';
import '../core/git/text_diff.dart';
import '../core/opencode/engine.dart';
import '../core/opencode/file_review.dart';
import '../workspace/documents/document_service.dart';

/// Decisions are scoped to a captured version, even if another panel is open.
Future<void> showAgentChanges(
  BuildContext context,
  IdeSession session,
  OpencodeEngine api,
  String id,
) async {
  final root = session.workspaceRoot;
  if (root == null || root.toFilePath() != api.projectRoot) return;
  FocusScope.of(context).unfocus();
  await showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheet) => StatefulBuilder(
      builder: (context, update) {
        final changes = api.pendingFiles(id).values.toList();
        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * .75,
            ),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: changes.length + 1,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (_, index) {
                if (index == 0) {
                  return ListTile(
                    title: Text('Changes · ${changes.length}'),
                    subtitle: Text(
                      api.durableReview
                          ? 'Changes are on disk. You can resume this review after restarting.'
                          : 'Storage unavailable. Review before restarting.',
                    ),
                  );
                }
                final change = changes[index - 1];
                final parts = change.path.split('/');
                final detail = [
                  if (change.before == null) 'New file',
                  if (change.after == null) 'Deleted',
                  if (change.shell) 'Terminal',
                  if (parts.length > 1) parts.take(parts.length - 1).join('/'),
                ].join(' · ');
                return ListTile(
                  title: Text(parts.last),
                  subtitle: Text(detail.isEmpty ? 'Modified' : detail),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    final done = await showDialog<bool>(
                      context: context,
                      useSafeArea: false,
                      builder: (_) => _ReviewFile(
                        change: change,
                        api: api,
                        id: id,
                        root: root,
                        session: session,
                      ),
                    );
                    if (done != true || !sheet.mounted || !context.mounted) {
                      return;
                    }
                    if (api.pendingFiles(id).isEmpty) {
                      Navigator.pop(sheet);
                    } else {
                      update(() {});
                    }
                  },
                );
              },
            ),
          ),
        );
      },
    ),
  );
}

class _ReviewFile extends StatefulWidget {
  const _ReviewFile({
    required this.change,
    required this.api,
    required this.id,
    required this.root,
    required this.session,
  });
  final AgentFileChange change;
  final OpencodeEngine api;
  final String id;
  final Uri root;
  final IdeSession session;

  @override
  State<_ReviewFile> createState() => _ReviewFileState();
}

class _ReviewFileState extends State<_ReviewFile> {
  late final TextDiff? diff = _diff();
  // Keep three context lines around each edit on small displays.
  late final List<DiffLine>? visibleLines = _visibleLines();
  List<DiffLine>? _visibleLines() {
    final rows = diff?.lines;
    if (rows == null || rows.length < 15) return rows;
    final result = <DiffLine>[];
    var end = 0;
    for (var i = 0; i < rows.length; i++) {
      if (rows[i].kind == ' ') continue;
      final start = (i - 3).clamp(0, rows.length);
      if (start > end) result.add(const DiffLine(' ', '…', null, null));
      if (end < start) end = start;
      while (end <= i + 3 && end < rows.length) {
        result.add(rows[end++]);
      }
    }
    return result;
  }

  bool deciding = false;
  String? error;

  TextDiff? _diff() {
    final change = widget.change;
    if (change.size > 2 * 1024 * 1024) return null;
    try {
      final before = change.before;
      final after = change.after;
      if (before?.contains(0) == true || after?.contains(0) == true) {
        return null;
      }
      return compareText(
        before == null ? null : utf8.decode(before),
        after == null ? null : utf8.decode(after),
      );
    } on FormatException {
      return null;
    }
  }

  Future<void> _decide(bool reject) async {
    if (deciding) return;
    final session = widget.session;
    final change = widget.change;
    final before = change.before;
    final uri = Uri.directory(
      widget.api.projectRoot,
    ).resolveUri(Uri(pathSegments: change.path.split('/')));
    setState(() {
      deciding = true;
      error = null;
    });
    try {
      if (reject && before == null) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Delete new file?'),
            content: Text(change.path),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Delete'),
              ),
            ],
          ),
        );
        if (!mounted || confirmed != true) return;
      }
      if (session.workspaceRoot != widget.root || session.gitBusy) {
        throw StateError('Project changed or Git is busy. Reopen the review.');
      }
      final doc = session.documents.documents
          .where((d) => d.uri == uri)
          .firstOrNull;
      if (reject && doc?.dirty == true) {
        throw StateError(
          'Unsaved edits in this tab. The disk copy was left unchanged.',
        );
      }
      // Decode before committing the decision. Never reload a dirty buffer.
      final bytes = reject ? before : change.after;
      final refresh =
          doc != null && !doc.dirty && doc.kind != DocumentKind.image;
      final text = refresh && bytes != null ? utf8.decode(bytes) : null;
      final current = widget.api.decideFile(widget.id, change, reject: reject);
      final saving = widget.api.saveReview();
      if (!current) {
        await saving;
        session.log('Kept later disk changes in ${change.path}.');
        if (mounted) Navigator.pop(context, true);
        return;
      }
      if (doc != null && !doc.dirty) {
        if (bytes == null) {
          await session.documents.close(doc);
        } else if (text != null && doc.savedText != text) {
          final selection = doc.editor.selection;
          doc.editor.reloadFromDisk(text);
          doc.editor.select(selection.anchor, selection.extent);
          doc.savedText = doc.editor.text;
        }
      }
      session.documents.onSaved?.call(uri);
      session.changed();
      await saving;
      if (mounted) Navigator.pop(context, true);
      try {
        await session.refreshExplorer();
      } catch (e) {
        session.log('Refresh failed: $e', error: true);
      }
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => deciding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final data = diff;
    final rows = visibleLines;
    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            widget.change.path,
            style: theme.textTheme.titleSmall,
            maxLines: 2,
          ),
        ),
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              if (widget.change.shell)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  child: Text(
                    'Terminal snapshot. Check for other edits made while the command ran.',
                  ),
                ),
              if (data != null)
                ListTile(
                  dense: true,
                  title: Text(
                    widget.change.before == null
                        ? 'New file'
                        : widget.change.after == null
                        ? 'Deleted file'
                        : 'Agent changes',
                  ),
                  trailing: Text('+${data.added}   −${data.removed}'),
                ),
              const Divider(height: 1),
              Expanded(
                child:
                    rows == null ||
                        rows.isEmpty ||
                        (data!.added + data.removed == 0)
                    ? Center(
                        child: Text(
                          rows == null
                              ? 'Preview unavailable for binary or large files.'
                              : 'Only file presence, encoding or line endings changed.',
                        ),
                      )
                    : ListView.builder(
                        itemCount: rows.length,
                        itemBuilder: (_, i) {
                          final row = rows[i];
                          final color = row.kind == '+'
                              ? Colors.green
                              : row.kind == '-'
                              ? colors.error
                              : null;
                          return ColoredBox(
                            color:
                                color?.withValues(alpha: .12) ??
                                Colors.transparent,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 3,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SizedBox(
                                    width: 50,
                                    child: Text(
                                      '${row.newLine ?? row.oldLine ?? ''} ${row.kind}',
                                      style: theme.textTheme.labelSmall,
                                    ),
                                  ),
                                  Expanded(
                                    child: SelectableText(
                                      row.text,
                                      style: const TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text(error!, style: TextStyle(color: colors.error)),
                ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: deciding ? null : () => _decide(true),
                        child: const Text('Reject'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton(
                        onPressed: deciding ? null : () => _decide(false),
                        child: const Text('Accept'),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> showAgentCheckpoints(
  BuildContext context,
  IdeSession session,
  OpencodeEngine api,
  String id,
) async {
  final points = api.checkpoints(id);
  final selected = await showModalBottomSheet<AgentCheckpoint>(
    context: context,
    showDragHandle: true,
    useSafeArea: true,
    builder: (ctx) => ListView.builder(
      shrinkWrap: true,
      itemCount: points.length + 1,
      itemBuilder: (_, i) {
        if (i == 0) {
          return const ListTile(
            title: Text('Restore before a step'),
            subtitle: Text(
              'Recent tracked edits only. Accepted files and remote commands are excluded.',
            ),
          );
        }
        final point = points[i - 1];
        return ListTile(
          leading: Icon(
            point.changes.first.shell ? Icons.terminal : Icons.edit_outlined,
          ),
          title: Text(
            point.changes.first.path,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            'Step ${points.length - i + 1} · ${point.changes.length} file(s)',
          ),
          onTap: () => Navigator.pop(ctx, point),
        );
      },
    ),
  );
  if (selected == null || !context.mounted) return;
  try {
    final changes = api.previewCheckpoint(id, selected);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Undo this step and later edits?'),
        content: SingleChildScrollView(
          child: Text(
            changes.values
                .map(
                  (c) =>
                      '${c.before == null ? "Delete" : "Restore"} · ${c.path}',
                )
                .join('\n'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Restore'),
          ),
        ],
      ),
    );
    if (!context.mounted || confirmed != true) return;
    if (session.workspaceRoot?.toFilePath() != api.projectRoot ||
        session.gitBusy ||
        !identical(points.first, api.checkpoints(id).firstOrNull)) {
      throw StateError('Project changed. Reopen checkpoints.');
    }
    final root = Uri.directory(api.projectRoot);
    final updates = <Uri, String?>{};
    for (final c in changes.values) {
      final uri = root.resolveUri(Uri(pathSegments: c.path.split('/')));
      final doc = session.documents.documents
          .where((d) => d.uri == uri)
          .firstOrNull;
      if (doc?.dirty == true) throw StateError('Save ${c.path} first.');
      if (doc != null && doc.kind == DocumentKind.image) {
        throw StateError('Close ${c.path} before restoring.');
      }
      updates[uri] = doc != null && c.before != null
          ? utf8.decode(c.before!)
          : null;
    }
    api.restoreCheckpoint(id, selected);
    final saving = api.saveReview();
    final closing = <Future<void>>[];
    for (final entry in updates.entries) {
      final doc = session.documents.documents
          .where((d) => d.uri == entry.key)
          .firstOrNull;
      if (doc != null && !doc.dirty) {
        if (entry.value == null) {
          closing.add(session.documents.close(doc));
        } else {
          doc.editor.reloadFromDisk(entry.value!);
          doc.savedText = doc.editor.text;
        }
      }
      session.documents.onSaved?.call(entry.key);
    }
    await Future.wait([saving, ...closing]);
    session.changed();
    await session.refreshExplorer();
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }
}
