import 'navigation_tabs.dart';
import 'callers_sheet.dart';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/opencode/tools.dart'
    show
        CallBranch,
        EditorCall,
        isTestSource,
        SymbolLocation,
        editorCallBranch,
        editorDeclarationComment;

typedef _BranchKey = ({String root, SymbolLocation symbol, bool incoming});
final _branch = FutureProvider.autoDispose.family<List<CallBranch>, _BranchKey>(
  (ref, key) => editorCallBranch(key.root, key.symbol, key.incoming),
);
final _docs = FutureProvider.autoDispose
    .family<String?, (String, SymbolLocation)>(
      (ref, key) => editorDeclarationComment(key.$1, key.$2),
    );

Future<SymbolLocation?> showCallTree(
  BuildContext context,
  String root,
  List<SymbolLocation> definitions,
) => showModalBottomSheet<SymbolLocation>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (_) => FractionallySizedBox(
    heightFactor: .82,
    child: _Tree(root: root, definitions: definitions),
  ),
);

class _Tree extends ConsumerStatefulWidget {
  const _Tree({required this.root, required this.definitions});
  final String root;
  final List<SymbolLocation> definitions;
  @override
  ConsumerState<_Tree> createState() => _TreeState();
}

class _TreeState extends ConsumerState<_Tree> {
  bool incoming = true;
  bool fullDocs = false;
  late final expanded = <String>{
    for (final dir in ['in', 'out'])
      if (widget.definitions.length == 1) '$dir/0',
  };
  String? preview;
  int index = 0;
  final history =
      <
        ({
          bool incoming,
          Set<String> paths,
          String? preview,
          int index,
          double offset,
        })
      >[];
  void navigate(VoidCallback change) {
    history.add((
      incoming: incoming,
      paths: {...expanded},
      preview: preview,
      index: index,
      offset: scroll.hasClients ? scroll.offset : 0.0,
    ));
    if (history.length > 60) history.removeAt(0);
    setState(change);
  }

  void collapse(String path, {bool onlyPreview = false}) {
    setState(() {
      if (!onlyPreview) expanded.remove(path);
      if (onlyPreview || preview?.startsWith('$path/') == true) preview = null;
      while (history.isNotEmpty) {
        final last = history.last;
        if (last.incoming != incoming ||
            last.preview != preview ||
            last.paths.length != expanded.length ||
            !last.paths.containsAll(expanded)) {
          break;
        }
        history.removeLast();
      }
    });
  }

  void back() {
    if (history.isEmpty) return;
    final state = history.removeLast();
    setState(() {
      incoming = state.incoming;
      expanded
        ..clear()
        ..addAll(state.paths);
      preview = state.preview;
      index = state.index;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) {
        scroll.jumpTo(math.min(state.offset, scroll.position.maxScrollExtent));
      }
    });
  }

  final scroll = ScrollController();
  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ru = Localizations.localeOf(context).languageCode == 'ru';
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    // Flatten only expanded paths. Repeated nodes in different paths share
    // the same provider, while cycle detection is local to each path.
    final rows = <Widget Function()>[];
    void addNode(
      SymbolLocation node,
      String path,
      Set<SymbolLocation> ancestors, [
      List<EditorCall> sites = const [],
    ]) {
      final depth = ancestors.length;
      final recursive = ancestors.contains(node);
      final open = expanded.contains(path);
      final indent = math.min(depth, 5) * 12.0;
      final key = (root: widget.root, symbol: node, incoming: incoming);
      rows.add(
        () => Padding(
          key: ValueKey(path),
          padding: EdgeInsets.only(left: indent),
          child: Row(
            children: [
              if (recursive)
                Tooltip(
                  message: ru ? 'Рекурсивный вызов' : 'Recursive call',
                  child: const SizedBox(
                    width: 48,
                    child: Icon(Icons.loop, size: 19),
                  ),
                )
              else
                IconButton(
                  tooltip: ru
                      ? (open ? 'Свернуть' : 'Раскрыть')
                      : (open ? 'Collapse' : 'Expand'),
                  icon: Icon(open ? Icons.expand_more : Icons.chevron_right),
                  onPressed: () {
                    if (open) {
                      collapse(path);
                    } else {
                      navigate(() => expanded.add(path));
                    }
                  },
                ),
              Expanded(
                child: ListTile(
                  contentPadding: const EdgeInsets.only(right: 12),
                  dense: true,
                  title: Text(
                    node.label,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: depth == 0 ? colors.primary : null,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Tooltip(
                    message: node.path,
                    child: Text(
                      "${node.path.split('/').last} · ${node.line + 1}",
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  trailing: sites.isEmpty
                      ? const Icon(Icons.open_in_new, size: 16)
                      : null,
                  onTap: () => Navigator.pop(context, node),
                ),
              ),
              if (sites.isNotEmpty)
                IconButton(
                  tooltip: ru ? 'Место вызова' : 'Call site',
                  icon: Icon(preview == path ? Icons.expand_less : Icons.code),
                  onPressed: () {
                    if (preview == path) {
                      collapse(path, onlyPreview: true);
                    } else {
                      navigate(() {
                        preview = path;
                        index = 0;
                      });
                    }
                  },
                ),
            ],
          ),
        ),
      );
      if (preview == path && sites.isNotEmpty) {
        final i = math.min(index, sites.length - 1);
        final call = sites[i];
        rows.add(
          () => Column(
            children: [
              Row(
                children: [
                  if (isTestSource(call.path))
                    const Icon(Icons.science_outlined, size: 18),
                  Expanded(
                    child: TextButton.icon(
                      icon: const Icon(Icons.open_in_new, size: 16),
                      label: Text(
                        '${call.path} · ${call.line + 1}:${call.column + 1}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onPressed: () => Navigator.pop<SymbolLocation>(context, (
                        path: call.path,
                        line: call.line,
                        column: call.column,
                        label: call.target,
                      )),
                    ),
                  ),
                  if (sites.length > 1) ...[
                    IconButton(
                      tooltip: ru ? 'Предыдущий вызов' : 'Previous call',
                      icon: const Icon(Icons.chevron_left),
                      onPressed: i == 0
                          ? null
                          : () => setState(() => index = i - 1),
                    ),
                    Text('${i + 1}/${sites.length}'),
                    IconButton(
                      tooltip: ru ? 'Следующий вызов' : 'Next call',
                      icon: const Icon(Icons.chevron_right),
                      onPressed: i + 1 == sites.length
                          ? null
                          : () => setState(() => index = i + 1),
                    ),
                  ],
                ],
              ),
              CallPreview(key: ValueKey(call), root: widget.root, call: call),
            ],
          ),
        );
      }
      if (!open || recursive) return;
      final children = ref.watch(_branch(key));
      final values = children.asData?.value;
      if (values == null || values.isEmpty) {
        rows.add(
          () => Padding(
            padding: EdgeInsets.fromLTRB(indent + 44, 4, 12, 12),
            child: children.isLoading
                ? const LinearProgressIndicator()
                : children.hasError
                ? TextButton.icon(
                    icon: const Icon(Icons.refresh),
                    label: Text(ru ? 'Повторить' : 'Retry'),
                    onPressed: () => ref.invalidate(_branch(key)),
                  )
                : Text(
                    ru
                        ? 'В проекте больше нет известных вызовов'
                        : 'No further indexed calls in the project',
                    style: theme.textTheme.bodySmall,
                  ),
          ),
        );
        return;
      }
      final visited = {...ancestors, node};
      for (var i = 0; i < values.length; i++) {
        addNode(values[i].symbol, '$path/$i', visited, values[i].sites);
      }
    }

    for (var i = 0; i < widget.definitions.length; i++) {
      addNode(widget.definitions[i], '${incoming ? "in" : "out"}/$i', {});
    }
    final docs = widget.definitions.length == 1
        ? ref
              .watch(_docs((widget.root, widget.definitions.first)))
              .asData
              ?.value
        : null;
    return PopScope<SymbolLocation>(
      canPop: history.isEmpty,
      onPopInvokedWithResult: (popped, result) {
        if (!popped) back();
      },
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Row(
                children: [
                  if (history.isNotEmpty) BackButton(onPressed: back),
                  Expanded(
                    child: Text(
                      ru ? 'Дерево вызовов' : 'Call hierarchy',
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  CloseButton(onPressed: () => Navigator.pop(context)),
                ],
              ),
            ),
            NavigationTabs<bool>(
              options: {
                true: ru ? 'Кто вызывает' : 'Callers',
                false: ru ? 'Что вызывает' : 'Callees',
              },
              selected: incoming,
              onChanged: (value) {
                if (incoming == value) return;
                navigate(() {
                  incoming = value;
                  preview = null;
                });
                if (scroll.hasClients) scroll.jumpTo(0);
              },
            ),
            Expanded(
              child: ListView.builder(
                controller: scroll,
                itemCount: rows.length + (docs == null ? 0 : 1),
                itemBuilder: (context, index) {
                  if (docs != null && index == 0) {
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
                      child: LayoutBuilder(
                        builder: (context, bounds) {
                          final style = theme.textTheme.bodySmall;
                          final measure = TextPainter(
                            text: TextSpan(text: docs, style: style),
                            textDirection: Directionality.of(context),
                            textScaler: MediaQuery.textScalerOf(context),
                            maxLines: 2,
                          )..layout(maxWidth: bounds.maxWidth);
                          final clipped = measure.didExceedMaxLines;
                          measure.dispose();
                          if (!clipped) {
                            return SelectableText(docs, style: style);
                          }
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (fullDocs)
                                SelectableText(docs, style: style)
                              else
                                Text(
                                  docs,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: style,
                                ),
                              TextButton(
                                onPressed: () =>
                                    setState(() => fullDocs = !fullDocs),
                                child: Text(
                                  ru
                                      ? (fullDocs ? 'Свернуть' : 'Подробнее')
                                      : (fullDocs ? 'Less' : 'More'),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    );
                  }
                  return rows[index - (docs == null ? 0 : 1)]();
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
