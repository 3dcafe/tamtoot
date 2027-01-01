part of 'tools.dart';

/// The worker resolves just one level. Keys are project-qualified; matching
/// short names alone would mix unrelated classes in different libraries.
extension _CallHierarchy on _NavigationIndex {
  String hierarchy(String raw) {
    final args = jsonDecode(raw) as List;
    final unit = project.units[args[0]];
    if (unit == null) return '[]';
    final declaration = unit.declarations['${args[1]}:${args[2]}'];
    if (declaration == null || declaration != args[3]) return '[]';
    final key = libs.key(unit.path, declaration);
    final incoming = args[4] == true;
    final edges = (incoming ? project.incoming : project.outgoing)[key];
    final neighbors = <String, Set<EditorCall>>{};
    final sites = _CallSites(project);
    for (final edge in edges ?? const <_Edge>[]) {
      if (edge.kind != 'calls' || (incoming ? edge.to : edge.from) != key) {
        continue;
      }
      (neighbors[incoming ? edge.from : edge.to] ??= {}).addAll(
        sites.forEdge(edge),
      );
    }
    final rows = <List<Object>>[];
    for (final neighbor in neighbors.keys) {
      final label = _bare(neighbor);
      final matches = definitions[label.split('.').last];
      if (matches == null) continue;
      for (final (file, line, column, qualified) in matches) {
        if (qualified == neighbor) {
          rows.add([
            file,
            line,
            column,
            label,
            [
              for (final call in neighbors[neighbor]!)
                [call.path, call.line, call.column, call.caller, call.target],
            ],
          ]);
        }
      }
    }
    return jsonEncode(rows);
  }
}

typedef CallBranch = ({SymbolLocation symbol, List<EditorCall> sites});

Future<List<CallBranch>> editorCallBranch(
  String root,
  SymbolLocation node,
  bool incoming,
) async {
  final base = Directory(root).absolute.path;
  final worker = _workers.putIfAbsent(base, () => _GraphWorker(base));
  final response = await worker.request(
    'hierarchy',
    jsonEncode([node.path, node.line, node.column, node.label, incoming]),
  );
  if (!response.startsWith('[')) throw ToolFailure(response);
  final result = [
    for (final row in jsonDecode(response) as List)
      (
        symbol: (
          path: row[0] as String,
          line: row[1] as int,
          column: row[2] as int,
          label: row[3] as String,
        ),
        sites:
            <EditorCall>[
              for (final site in row[4] as List)
                (
                  path: site[0] as String,
                  line: site[1] as int,
                  column: site[2] as int,
                  caller: site[3] as String,
                  target: site[4] as String,
                ),
            ]..sort(
              (a, b) => a.path != b.path
                  ? a.path.compareTo(b.path)
                  : a.line != b.line
                  ? a.line.compareTo(b.line)
                  : a.column.compareTo(b.column),
            ),
      ),
  ];
  result.sort((left, right) {
    final a = left.symbol, b = right.symbol;
    final order = a.label.compareTo(b.label);
    if (order != 0) return order;
    return a.path == b.path
        ? a.line.compareTo(b.line)
        : a.path.compareTo(b.path);
  });
  return result;
}

/// Plain text only. Keep the lookbehind bounded even for generated sources.
Future<String?> editorDeclarationComment(
  String root,
  SymbolLocation node,
) async {
  final context = ToolContext(
    root: root,
    sessionId: '',
    callId: 'documentation',
  );
  final resolved = context.resolve(node.path);
  if (!resolved.inside || node.line <= 0) return null;
  final file = File(resolved.absolute);
  await _checkExistingFile(context, file, node.path);
  if (await file.length() > 2 * 1024 * 1024) return null;
  final lines = <String>[];
  var row = 0;
  await for (final line
      in file
          .openRead()
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
    if (row == node.line) {
      if (node.column < 0 ||
          node.column >= line.length ||
          !line.startsWith(node.label.split('.').last, node.column)) {
        return null;
      }
      return declarationComment(lines);
    }
    if (row >= node.line - 40) lines.add(line.trim());
    row++;
  }
  return null;
}

String? declarationComment(List<String> lines) {
  var i = lines.length - 1;
  while (i >= 0 &&
      RegExp(r'^(?:@[\w.]+(?:\(.*\))?|\[\w.*\])$').hasMatch(lines[i].trim())) {
    i--;
  }
  if (i < 0) return null;
  final result = <String>[];
  if (lines[i].trim().endsWith('*/')) {
    var closed = false;
    for (; i >= 0; i--) {
      var line = lines[i].trim().replaceFirst(RegExp(r'\*/$'), '');
      if (line.startsWith('/*')) {
        result.add(line.replaceFirst(RegExp(r'^/\*+\s?'), ''));
        closed = true;
        break;
      }
      if (line.contains('/*') || line.contains('*/')) return null;
      result.add(line.replaceFirst(RegExp(r'^\*\s?'), ''));
    }
    if (!closed) return null;
  } else {
    for (; i >= 0; i--) {
      final line = lines[i].trim();
      if (!line.startsWith('//')) break;
      result.add(line.replaceFirst(RegExp(r'^//[/!]?\s?'), ''));
    }
  }
  final text = result.reversed
      .join('\n')
      .replaceAll(RegExp(r'</?(?:summary|remarks|returns|para)>'), '')
      .trim();
  if (text.isEmpty) return null;
  return String.fromCharCodes(text.runes.take(1200));
}

class _CallSites {
  _CallSites(this.project);
  final _ProjectIndex project;
  final location = RegExp(r'^(.+?):(\d+)(?::(\d+) \[LSP\])?$');
  // Structural and analyzer edges are line-based. Recover precise call
  // columns from parsed invocations, excluding non-call symbol references.
  // Index each relevant caller once per request on the graph isolate.
  final byFile = <String, Map<(String, String, String), List<int>>>{};
  Map<(String, String, String), List<int>> positions(String file) {
    final result = <(String, String, String), List<int>>{};
    for (final site in project.units[file]!.calls) {
      final target = project.callTargets[(site.location, site.column)];
      if (target == null) continue;
      (result[(site.location, target, site.from)] ??= []).add(site.column);
    }
    return result;
  }

  Iterable<EditorCall> forEdge(_Edge edge) sync* {
    final key = edge.to;
    final match = location.firstMatch(edge.location);
    if (match == null) return;
    final caller = match[1]!;
    if (!project.units.containsKey(caller) || caller.startsWith('package:')) {
      return;
    }
    final row = int.parse(match[2]!) - 1;
    final from = _bare(edge.from);
    final lsp = int.tryParse(match[3] ?? '');
    final columns = lsp == null
        ? byFile.putIfAbsent(caller, () => positions(caller))[(
                edge.location,
                key,
                from,
              )] ??
              const [0]
        : [lsp - 1];
    for (final column in columns) {
      yield (
        caller: from,
        target: _bare(key),
        path: caller,
        line: row,
        column: column,
      );
    }
  }
}

final _testSource = RegExp(
  r'(^|/)(?:test|tests|__tests__|integration_test|androidTest|[^/]+\.tests?)/|(?:_test|\.spec|\.test)\.|(?:Test|Tests|Spec)\.(?:cs|java|kt)$',
  caseSensitive: false,
);
bool isTestSource(String path) => _testSource.hasMatch(path);
