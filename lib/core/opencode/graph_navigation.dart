part of 'tools.dart';

typedef SymbolLocation = ({String path,int line,int column,String label});

Future<List<SymbolLocation>> editorLocations(String root,String path,String name,
    int line,int column,{required bool usages}) async {
  final base = Directory(root).absolute.path;
  final worker = _workers.putIfAbsent(base,() => _GraphWorker(base));
  final response = await worker.request('navigate',jsonEncode([path,name,line,column,usages]));
  if (!response.startsWith('[')) throw ToolFailure(response);
  return [
    for (final row in jsonDecode(response) as List)
      (path:row[0] as String,line:row[1] as int,column:row[2] as int,label:row[3] as String),
  ];
}

// Created on the first explicit navigation request and discarded on relink.
// Coordinates are zero-based. Only workspace files can be opened by the IDE.
class _NavigationIndex {
  _NavigationIndex(this.project)
      : libs = _Libraries(project.units,project.package,project.packageAliases) {
    for (final unit in project.units.values) {
      if (unit.path.startsWith('package:')) continue;
      for (final d in unit.declarations.entries) {
        final parts = d.key.split(':');
        final name = d.value.split('.').last;
        final key = libs.key(unit.path,d.value);
        (definitions[name] ??= []).add((unit.path,int.parse(parts.first),
            int.parse(parts.last),key));
      }
    }
    for (final edge in project.edges) {
      if (edge.kind != 'calls') continue;
      final loc = edge.location.replaceFirst(_lspSuffix,'');
      (calls[(loc,_bare(edge.to).split('.').last)] ??= {}).add(edge.to);
    }
  }

  static final _lspSuffix = RegExp(r':\d+ \[LSP\]$');
  final _ProjectIndex project;
  final _Libraries libs;
  final definitions = <String,List<(String,int,int,String)>>{};
  final calls = <(String,String),Set<String>>{};

  String? _resolve(_Unit unit,String name,int line,int column) {
    final decl = unit.declarations['$line:$column'];
    if (decl != null) return libs.key(unit.path,decl);
    final location = '${unit.path}:${line+1}';
    final exact = project.callTargets[(location,column)];
    if (exact != null) return exact;
    final targets = calls[(location,name)];
    if (targets != null) return targets.length == 1 ? targets.single : null;
    return libs.resolve(unit.path,name);
  }

  String lookup(String raw) {
    final args = jsonDecode(raw) as List;
    final path = args[0] as String, name = args[1] as String;
    final unit = project.units[path];
    if (unit == null || name.isEmpty) return '[]';
    final selected = _resolve(unit,name,args[2] as int,args[3] as int);
    final symbol = selected == null ? name : _bare(selected).split('.').last;
    final matches = definitions[symbol] ?? const <(String,int,int,String)>[];
    if (args[4] != true) {
      return jsonEncode([
        for (final (file,line,column,key) in matches)
          if (selected == null || selected == key) [file,line,column,_bare(key)],
      ]);
    }
    final result = <List<Object>>[];
    final aliases = <String,Set<String>>{};
    if (selected != null) {
      for (final edge in project.incoming[selected] ?? const <_Edge>[]) {
        if (edge.to != selected || edge.kind != 'calls') continue;
        final loc = edge.location.replaceFirst(_lspSuffix,'');
        final file = loc.substring(0,loc.lastIndexOf(':'));
        if (aliases.containsKey(file)) continue;
        aliases[file] = {
          for (final call in project.units[file]?.calls ?? const <_CallSite>[])
            if (project.callTargets[(call.location,call.column)] == selected) call.name,
        };
      }
    }
    for (final source in project.units.values) {
      if (source.path.startsWith('package:')) continue;
      for (final token in {symbol,if (source == unit) name,...?aliases[source.path]}) {
        _collect(result,source,token,selected,token != symbol);
      }
    }
    return jsonEncode(result);
  }

  void _collect(List<List<Object>> result,_Unit source,String name,String? selected,bool alias) {
      final lines = source.refs[name];
      if (lines == null) return;
      final columns = source.columnsByName[name];
      final matches = definitions[name] ?? const <(String,int,int,String)>[];
      final seen = <(int,int)>{};
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i]-1;
        final column = columns == null || i >= columns.length ? -1 : columns[i];
        if (!seen.add((line,column))) continue;
        if (column < 0
            ? matches.any((d) => d.$1 == source.path && d.$2 == line)
            : source.declarations.containsKey('$line:$column')) {
          continue;
        }
        final resolved = _resolve(source,name,line,column);
        if (alias && resolved == null) continue;
        if (selected != null && resolved != null && resolved != selected) continue;
        final label = resolved == null || selected == null ? '$name (possible)' : _bare(resolved);
        result.add([source.path,line,column,label]);
      }
  }
}

/// Resolve inside the workspace before streaming a small context window.
/// No language server or agent session is started for a preview.
Future<Map<int, String>> editorCallPreview(String root, EditorCall call) async {
  final context = ToolContext(root: root, sessionId: '', callId: 'preview');
  final resolved = context.resolve(call.path);
  if (!resolved.inside || call.line < 0) return {};
  final file = File(resolved.absolute);
  await _checkExistingFile(context, file, call.path);
  if (await file.length() > 2 * 1024 * 1024) return {};
  final rows = <int, String>{};
  var row = 0;
  await for (final line in file.openRead().transform(utf8.decoder).transform(const LineSplitter())) {
    if (row >= call.line - 1) {
      final start = row == call.line ? (call.column - 64).clamp(0, line.length) : 0;
      final end = math.min(start + 180, line.length);
      rows[row] = '${start > 0 ? "…" : ""}${line.substring(start, end)}${end < line.length ? "…" : ""}';
    }
    if (row++ >= call.line + 1) break;
  }
  return rows;
}
