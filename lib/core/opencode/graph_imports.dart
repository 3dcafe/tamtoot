part of 'tools.dart';

class _Directive {
  _Directive(this.kind, this.uri, this.prefix, this.filters);
  final String kind, uri;
  final String? prefix;
  final List<(String, Set<String>)> filters;

  static _Directive? parse(String text) {
    final match = RegExp(r'''^(import|export|part)\s+['"]([^'"]+)['"]''').firstMatch(text);
    if (match == null) return null;
    final rest = text.substring(match.end);
    final prefix = RegExp(r'\bas\s+([\w$]+)').firstMatch(rest)?.group(1);
    final filters = <(String,Set<String>)>[];
    for (final m in RegExp(r'\b(show|hide)\s+([\w$]+(?:\s*,\s*[\w$]+)*)').allMatches(rest)) {
      filters.add((m[1]!, m[2]!.split(RegExp(r'\s*,\s*')).toSet()));
    }
    return _Directive(match[1]!, match[2]!, prefix, filters);
  }

  bool allows(String name) => filters.every((f) =>
      f.$2.contains(name) == (f.$1 == 'show'));
}

String? _projectPackage(String root) {
  try {
    final manifest = File('$root/pubspec.yaml');
    if (FileSystemEntity.typeSync(manifest.path, followLinks: false) != FileSystemEntityType.file ||
        manifest.lengthSync() > 1024 * 1024) {
      return null;
    }
    return RegExp(r'''^name:\s*['"]?([\w]+)''', multiLine: true)
        .firstMatch(manifest.readAsStringSync())?.group(1);
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  }
}

/// Resolve only indexed files. Import strings never trigger filesystem reads.
class _Libraries {
  _Libraries(this.units, String? package, Map<String,String> aliases) {
    for (final u in units.values) {
      for (final name in [...u.classes, ...u.functions.where((n) => !n.contains('.'))]) {
        (definitions[name] ??= {}).add(u.path);
      }
      for (final raw in u.directives) {
        final d = _Directive.parse(raw);
        if (d == null) continue;
        final uri = _dartTarget(u.path, d.uri, package);
        final path = aliases[uri] ?? uri;
        if (path == null || !units.containsKey(path)) continue;
        (links[u.path] ??= []).add((d, path));
        if (d.kind == 'part') parent[path] = u.path;
      }
    }
  }

  final Map<String,_Unit> units;
  final definitions = <String,Set<String>>{};
  final links = <String,List<(_Directive,String)>>{};
  final parent = <String,String>{};
  final memo = <(String,String),String?>{};

  String key(String path, String name) =>
      path.startsWith('package:') || (definitions[name.split('.').first]?.length ?? 0) > 1
          ? '$path::$name' : name;

  String? resolve(String file, String ref) {
    final k = (file,ref);
    if (memo.containsKey(k)) return memo[k];
    return memo[k] = _lookup(file,ref);
  }

  String? _lookup(String file, String ref) {
    final parts = ref.split('.');
    final name = parts.last;
    final prefix = parts.length == 1 ? null : parts.first;
    final candidates = definitions[name];
    if (!file.endsWith('.dart')) {
      return _moduleLookup(file, prefix, name);
    }
    if (candidates == null) return null;
    final library = parent[file] ?? file;
    final found = <String>{};
    void local(String path) {
      if (candidates.contains(path)) found.add(path);
      for (final (directive, target) in links[path] ?? const <(_Directive,String)>[]) {
        if (directive.kind == 'part' && candidates.contains(target)) found.add(target);
      }
    }
    if (prefix == null) local(library);
    if (found.isEmpty && !name.startsWith('_')) {
      final todo = <String>[];
      for (final (directive, target) in links[library] ?? const <(_Directive,String)>[]) {
        if (directive.kind == 'import' && directive.prefix == prefix &&
            directive.allows(name)) {
          todo.add(target);
        }
      }
      final seen = <String>{};
      while (todo.isNotEmpty) {
        final path = todo.removeLast();
        if (!seen.add(path)) continue;
        local(path);
        for (final (directive, target) in links[path] ?? const <(_Directive,String)>[]) {
          if (directive.kind == 'export' && directive.allows(name)) todo.add(target);
        }
      }
    }
    return found.length == 1 ? key(found.single, name) : null;
  }
}
