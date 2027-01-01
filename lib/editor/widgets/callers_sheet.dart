import 'navigation_tabs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/opencode/tools.dart'
    show EditorCall, editorCallPreview, isTestSource;

final _preview = FutureProvider.autoDispose
    .family<Map<int, String>, (String, EditorCall)>(
      (ref, key) => editorCallPreview(key.$1, key.$2),
    );

String callSummary(List<EditorCall> calls, bool ru) {
  final tests = calls.where((c) => isTestSource(c.path)).length;
  if (tests == 0) return callCount(calls.length, ru);
  return '${callCount(calls.length - tests, ru)} + $tests ${ru ? "из тестов" : "in tests"}';
}

String callCount(int n, bool ru) {
  if (!ru) return '$n ${n == 1 ? "call" : "calls"}';
  final suffix = n % 100 >= 11 && n % 100 <= 14
      ? 'вызовов'
      : switch (n % 10) {
          1 => 'вызов',
          2 || 3 || 4 => 'вызова',
          _ => 'вызовов',
        };
  return '$n $suffix';
}

Future<EditorCall?> showCallersSheet(
  BuildContext context,
  String root,
  String path,
  List<EditorCall> calls,
) => showModalBottomSheet<EditorCall>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  builder: (context) => _Callers(root: root, path: path, calls: calls),
);

class _Callers extends StatefulWidget {
  const _Callers({required this.root, required this.path, required this.calls});
  final String root, path;
  final List<EditorCall> calls;
  @override
  State<_Callers> createState() => _CallersState();
}

class _CallersState extends State<_Callers> {
  final search = TextEditingController();
  final scroll = ScrollController();
  late final ordered = [...widget.calls]
    ..sort((a, b) {
      if (a.path != b.path) {
        if (a.path == widget.path) return -1;
        if (b.path == widget.path) return 1;
        return a.path.compareTo(b.path);
      }
      return a.line == b.line
          ? a.column.compareTo(b.column)
          : a.line.compareTo(b.line);
    });
  late final targets = ordered.map((e) => e.target).toSet();
  final rows = <Object>[];
  late final tests = widget.calls.where((c) => isTestSource(c.path)).length;
  bool searching = false;
  bool? testFilter;
  int count = 0;
  EditorCall? preview;

  @override
  void initState() {
    super.initState();
    filter();
  }

  void filter() {
    final query = search.text.trim().toLowerCase();
    rows.clear();
    count = 0;
    String? last;
    for (final item in ordered) {
      if (testFilter != null && isTestSource(item.path) != testFilter) continue;
      if (query.isNotEmpty &&
          !'${item.caller} ${item.path} ${item.target} ${item.line + 1}'
              .toLowerCase()
              .contains(query)) {
        continue;
      }
      if (last != item.path) rows.add(last = item.path);
      rows.add(item);
      count++;
    }
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  @override
  void dispose() {
    search.dispose();
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final ru = Localizations.localeOf(context).languageCode == 'ru';
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final short = MediaQuery.sizeOf(context).height - keyboard < 260;
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: FractionallySizedBox(
        heightFactor: short ? 1 : .82,
        child: Column(
          children: [
            if (!searching)
              Padding(
                padding: const EdgeInsets.only(left: 16, right: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        targets.length == 1
                            ? targets.first
                            : (ru ? 'Места вызова' : 'Call sites'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    Text(
                      callCount(count, ru),
                      style: theme.textTheme.labelMedium,
                    ),
                    IconButton(
                      tooltip: ru ? 'Поиск' : 'Search',
                      icon: const Icon(Icons.search),
                      onPressed: () => setState(() => searching = true),
                    ),
                    const CloseButton(),
                  ],
                ),
              ),
            if (searching)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                child: TextField(
                  controller: search,
                  autofocus: searching,
                  autocorrect: false,
                  enableSuggestions: false,
                  onChanged: (_) => setState(filter),
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                    prefixIcon: IconButton(
                      tooltip: MaterialLocalizations.of(
                        context,
                      ).backButtonTooltip,
                      icon: const Icon(Icons.arrow_back, size: 20),
                      onPressed: () {
                        FocusScope.of(context).unfocus();
                        setState(() {
                          search.clear();
                          searching = false;
                          filter();
                        });
                      },
                    ),
                    hintText: ru
                        ? 'Метод, файл или строка'
                        : 'Method, file or line',
                    suffixIcon: search.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              search.clear();
                              setState(filter);
                            },
                          ),
                  ),
                ),
              ),
            if (tests > 0 && !short)
              NavigationTabs<bool?>(
                options: {
                  null: ru ? 'Все' : 'All',
                  false: '${ru ? "Код" : "Code"} · ${ordered.length - tests}',
                  true: '${ru ? "Тесты" : "Tests"} · $tests',
                },
                selected: testFilter,
                onChanged: (value) => setState(() {
                  testFilter = value;
                  filter();
                }),
              ),
            Expanded(
              child: rows.isEmpty
                  ? Center(child: Text(ru ? 'Совпадений нет' : 'No matches'))
                  : ListView.builder(
                      controller: scroll,
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      itemCount: rows.length,
                      itemBuilder: (context, index) {
                        final row = rows[index];
                        if (row is String) {
                          return Container(
                            color: colors.surfaceContainerHigh,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 7,
                            ),
                            child: Tooltip(
                              message: row,
                              child: Row(
                                children: [
                                  if (isTestSource(row)) ...[
                                    Icon(
                                      Icons.science_outlined,
                                      size: 16,
                                      color: colors.primary,
                                    ),
                                    const SizedBox(width: 6),
                                  ],
                                  Flexible(
                                    child: Text(
                                      row.split('/').last,
                                      style: theme.textTheme.labelMedium,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  if (row.contains('/')) ...[
                                    const SizedBox(width: 8),
                                    Flexible(
                                      child: Text(
                                        row.substring(0, row.lastIndexOf('/')),
                                        style: theme.textTheme.bodySmall
                                            ?.copyWith(
                                              color: colors.onSurfaceVariant,
                                            ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          );
                        }
                        final item = row as EditorCall;
                        final open = preview == item;
                        return Column(
                          children: [
                            ListTile(
                              dense: true,
                              leading: Text(
                                '${item.line + 1}:${item.column + 1}',
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: colors.primary,
                                ),
                              ),
                              title: Text(
                                item.caller,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: targets.length > 1
                                  ? Text(item.target)
                                  : null,
                              trailing: IconButton(
                                tooltip: ru ? 'Фрагмент кода' : 'Preview code',
                                icon: Icon(
                                  open ? Icons.expand_less : Icons.code,
                                ),
                                onPressed: () => setState(
                                  () => preview = open ? null : item,
                                ),
                              ),
                              onTap: () => Navigator.pop(context, item),
                            ),
                            if (open)
                              CallPreview(root: widget.root, call: item),
                          ],
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class CallPreview extends ConsumerWidget {
  const CallPreview({super.key, required this.root, required this.call});
  final String root;
  final EditorCall call;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final data = ref.watch(_preview((root, call)));
    final colors = Theme.of(context).colorScheme;
    if (data.isLoading) return const LinearProgressIndicator();
    final lines = data.asData?.value;
    if (lines == null || !lines.containsKey(call.line)) {
      return Text(
        Localizations.localeOf(context).languageCode == 'ru'
            ? 'Фрагмент недоступен'
            : 'Preview unavailable',
      );
    }
    return Container(
      width: double.infinity,
      color: colors.surfaceContainerLow,
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final e in lines.entries)
              Text(
                '${e.key + 1}  ${e.value}',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: e.key == call.line
                      ? colors.primary
                      : colors.onSurfaceVariant,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
