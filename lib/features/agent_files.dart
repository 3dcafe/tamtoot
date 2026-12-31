import 'dart:io';

import 'package:flutter/material.dart';

import '../app/ide_session.dart';
import '../core/git/git_service.dart';
import '../core/opencode/tools.dart' show ToolContext;
import '../workspace/documents/document_service.dart';
import 'git_diff.dart';

Future<Uri> _projectFile(Uri root, String path) async {
  final resolver = ToolContext(
    root: root.toFilePath(),
    sessionId: '',
    callId: '',
  );
  final resolved = resolver.resolve(path);
  if (!resolved.inside) throw StateError('File outside the current project.');
  final file = File(resolved.absolute);
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw StateError('This file is missing or is not a regular file.');
  }
  final base = await Directory.fromUri(root).resolveSymbolicLinks();
  final target = await file.resolveSymbolicLinks();
  if (!target.startsWith(
    base.endsWith(Platform.pathSeparator)
        ? base
        : '$base${Platform.pathSeparator}',
  )) {
    throw StateError('File outside the current project.');
  }
  return file.uri;
}

Future<bool> reviewAgentFiles(
  BuildContext context,
  IdeSession session,
  Map<String, Set<String>> files,
) async {
  final root = session.workspaceRoot;
  if (root == null || root.scheme != 'file') return false;
  final git = session.workspaceHasGit && session.git is GitFileChangesProvider;
  FocusScope.of(context).unfocus();
  final choice = await showModalBottomSheet<({String path, bool compare})>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(sheet).height * .72,
        ),
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: const Text('Files edited in the latest request'),
              subtitle: git
                  ? const Text(
                      'Git shows all saved changes since HEAD, including your own edits.',
                    )
                  : null,
            ),
            for (final item in files.entries)
              ListTile(
                leading: const Icon(Icons.description_outlined),
                title: Text(item.key),
                subtitle: Text(item.value.join(' · ')),
                onTap: () =>
                    Navigator.pop(sheet, (path: item.key, compare: false)),
                trailing: git
                    ? IconButton(
                        icon: const Icon(Icons.difference_outlined),
                        tooltip: 'Compare with HEAD',
                        onPressed: () => Navigator.pop(sheet, (
                          path: item.key,
                          compare: true,
                        )),
                      )
                    : null,
              ),
          ],
        ),
      ),
    ),
  );
  if (choice == null || !context.mounted || session.workspaceRoot != root) {
    return false;
  }
  try {
    final uri = await _projectFile(root, choice.path);
    if (!context.mounted || session.workspaceRoot != root) return false;
    if (choice.compare) {
      await showDialog<void>(
        context: context,
        builder: (_) =>
            GitDiffDialog(session: session, uri: uri, previewDisk: true),
      );
      return false;
    }
    final docs = session.documents;
    final doc = docs.documents.where((d) => d.uri == uri).firstOrNull;
    if (doc != null) {
      if (doc.dirty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Unsaved edits kept. The agent changed the disk copy. Compare before saving.',
            ),
          ),
        );
        docs.activeId = doc.id;
        session.changed(persist: false);
        return true;
      }
      final revision = doc.editor.revision;
      if (doc.kind != DocumentKind.image) {
        final disk = await docs.files.read(uri);
        if (!context.mounted || session.workspaceRoot != root) return false;
        if (doc.uri != uri ||
            !docs.documents.contains(doc) ||
            doc.dirty ||
            doc.editor.revision != revision) {
          throw StateError('Editor changed while opening. Try again.');
        }
        if (disk != doc.savedText) {
          doc.editor.reloadFromDisk(disk);
          doc.savedText = doc.editor.text;
        }
      }
    }
    await session.jumpToSource(uri, 0, 0);
    return session.workspaceRoot == root && docs.active?.uri == uri;
  } catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Cannot open file. $error')));
    }
    return false;
  }
}
