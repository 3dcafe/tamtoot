part of 'tools.dart';

final _reservedNames = '''
abstract as assert async await base break case catch class const continue covariant
default deferred do dynamic else enum export extends extension external factory false
final finally for get hide if implements import in interface is late library mixin
new null of on operator part required rethrow return sealed set show static super
switch sync this throw true try typedef var void when while with yield function
let delete typeof instanceof package private protected public native throws
namespace using struct virtual override readonly out ref internal object string
int bool float double long short char byte decimal unsigned signed auto template
union friend inline volatile register sizeof synchronized boolean debugger
arguments eval module declare type any unknown never from constructor
fun val companion data suspend where trait impl fn mut pub use match self crate
mod move unsafe loop func protocol defer guard associatedtype fileprivate init
inout deinit subscript go chan range select map fallthrough goto params lock
checked unchecked fixed implicit explicit event delegate stackalloc extern
'''.split(RegExp(r'\s+')).toSet();

String? renameNameError(String oldName,String next) {
  if (next == oldName) return 'Enter a different name.';
  if (!RegExp(r'^[A-Za-z_][A-Za-z_0-9]*$').hasMatch(next) || next.length > 200) {
    return 'Use letters A–Z, digits and underscores. Start with a letter or underscore.';
  }
  if (_reservedNames.contains(next) || next == '_') return 'Reserved identifier.';
  return null;
}

typedef RenameSite = ({int line,int column});
typedef RenameSource = ({String path,String digest,List<RenameSite> sites});
typedef RenameMatches = ({List<RenameSource> sources,List<String> skipped});

Future<RenameMatches> renameMatches(String root,String path,String name,
    int line,int column,String replacement) async {
  final base = Directory(root).absolute.path;
  final worker = _workers.putIfAbsent(base,() => _GraphWorker(base));
  final result = await worker.request('rename',jsonEncode([path,name,line,column,replacement]));
  if (!result.startsWith('{')) throw ToolFailure(result);
  final data = jsonDecode(result) as _RpcMap;
  final sources = <RenameSource>[];
  for (final row in data['files'] as List) {
    sources.add((path:row[0] as String,digest:row[1] as String,sites:[
      for (final site in row[2] as List) (line:site[0] as int,column:site[1] as int),
    ]));
  }
  return (sources:sources,skipped:List<String>.from(data['skipped']));
}

extension _RenameSymbol on _NavigationIndex {
  String rename(String raw) {
    final request = jsonDecode(raw) as List;
    final path = request[0] as String, name = request[1] as String;
    final line = request[2] as int, column = request[3] as int;
    final next = request[4] as String;
    final error = renameNameError(name,next);
    if (error != null) throw ToolFailure(error);
    final unit = project.units[path];
    if (unit == null || project.limited || project.edges.length >= 100000) {
      throw const ToolFailure('Incomplete index. Open a smaller workspace to rename safely.');
    }
    final key = _resolve(unit,name,line,column);
    if (key == null || _bare(key).split('.').last != name) {
      throw const ToolFailure('Select the original declaration, not an alias or unresolved reference.');
    }
    final parts = _bare(key).split('.');
    final isMethod = parts.length > 1;
    if (isMethod && parts.first == name) {
      throw const ToolFailure('Select the class declaration to rename a constructor.');
    }
    final family = <String>{key};
    // An override and its contract must move together.
    if (isMethod) {
      final todo = [key];
      while (todo.isNotEmpty) {
        final current = todo.removeLast();
        for (final edge in [...?project.incoming[current],...?project.outgoing[current]]) {
          if (edge.kind != 'overrides' && edge.kind != 'implements') continue;
          final other = current == edge.from ? edge.to : edge.from;
          if (_bare(other).split('.').last == name && family.add(other)) todo.add(other);
        }
      }
    }
    final declarations = definitions[name] ?? const <(String,int,int,String)>[];
    final owners = <String>{};
    for (final member in family) {
      final found = declarations.where((d) => d.$4 == member).toList();
      if (found.length != 1) {
        throw const ToolFailure('Ambiguous, overloaded or external declaration. Rename cancelled.');
      }
      final owner = _bare(member).split('.').first;
      owners.add(owner);
      final declaring = project.units[found.single.$1]!;
      if (isMethod && (declaring.fields[owner]?.containsKey(next) == true || next == owner)) {
        throw ToolFailure('Name already used in $owner.');
      }
    }
    for (final d in definitions[next] ?? const <(String,int,int,String)>[]) {
      final symbol = _bare(d.$4).split('.');
      if (isMethod ? symbol.length > 1 && owners.contains(symbol.first) : symbol.length == 1) {
        throw ToolFailure('Name already declared in ${d.$1}:${d.$2+1}.');
      }
    }
    final files = <List<Object>>[];
    final isType = !isMethod && declarations.any((d) =>
        d.$4 == key && project.units[d.$1]!.classes.contains(name));
    final skipped = <String>[];
    if (project.skipped > 0) skipped.add('${project.skipped} files outside index limits');
    var originFound = false;
    for (final original in project.units.values) {
      if (original.path.startsWith('package:') || !original.refs.containsKey(name)) continue;
      // Older structural caches contain lines only. Recover columns on demand.
      var source = original;
      if (!source.columnsByName.containsKey(name)) {
        final text = File('${project.root}/${source.path}').readAsStringSync();
        if (sha256.convert(utf8.encode(text)).toString() != source.digest) {
          throw const ToolFailure('Source changed. Retry rename.');
        }
        source = _Unit(source.path,source.digest,text);
      }
      final lines = source.refs[name]!;
      final columns = source.columnsByName[name]!;
      final namedImport = !isMethod && source.directives.any((d) =>
          d.startsWith('named:$name $name '));
      final sites = <List<int>>[];
      for (var i = 0; i < lines.length; i++) {
        final row = lines[i]-1, col = columns[i];
        final decl = source.declarations['$row:$col'];
        final target = decl != null ? libs.key(source.path,decl) :
            project.callTargets[('${source.path}:${row+1}',col)] ??
            ((!isType && !namedImport) || project.semantic.resolved.containsKey(source.path)
                ? null : libs.resolve(source.path,name));
        final constructor = !isMethod && target == '$key.$name';
        if (target == null) {
          skipped.add('${source.path}:${row+1}:${col+1}');
          continue;
        }
        if (!family.contains(target) && !constructor) continue;
        sites.add([row,col]);
        if (source.path == path && row == line && col == column) originFound = true;
      }
      if (sites.isNotEmpty) files.add([source.path,source.digest,sites]);
    }
    if (!originFound) throw const ToolFailure('Cannot verify reference. Select the declaration.');
    return jsonEncode({'files':files,'skipped':skipped});
  }
}
