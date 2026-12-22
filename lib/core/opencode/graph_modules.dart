part of 'tools.dart';

final _scriptFile = RegExp(r'\.[jt]sx?$');
final _managedFile = RegExp(r'\.(java|kt|cs)$');

void _moduleDirectives(String path, String source, List<String> out) {
  if (!_scriptFile.hasMatch(path) && !_managedFile.hasMatch(path)) return;
  final code = source.replaceAll(RegExp(r'//[^\n]*|/\*[\s\S]*?\*/'), ' ');
  if (_scriptFile.hasMatch(path)) {
    final imports = RegExp(
      r'''(?:^|;)\s*import\s+(?:type\s+)?([^;'"]+?)\s+from\s*['"](\.[^'"]+)['"]''',
      multiLine: true,
    );
    for (final m in imports.allMatches(code)) {
      final clause = m[1]!.trim();
      final uri = m[2]!;
      final first = RegExp(r'^([\w$]+)(?:\s*,|$)').firstMatch(clause);
      if (first != null) out.add('named:${first[1]} default $uri');
      final ns = RegExp(r'\*\s+as\s+([\w$]+)').firstMatch(clause);
      if (ns != null) out.add('namespace:${ns[1]} $uri');
      final names = RegExp(r'\{([^}]*)\}').firstMatch(clause);
      if (names == null) continue;
      for (final item in names[1]!.split(',')) {
        final pair = item.trim().replaceFirst(RegExp(r'^type\s+'), '').split(RegExp(r'\s+as\s+'));
        if (pair.first.isNotEmpty) out.add('named:${pair.last} ${pair.first} $uri');
      }
    }
    for (final m in RegExp(
      r'\bexport\s+(default\s+)?(?:(?:abstract|async|declare)\s+)*(?:class|function|interface|const|let|var|enum)\s+([\w$]+)',
    ).allMatches(code)) {
      out.add(m[1] == null ? 'public:${m[2]}' : 'default:${m[2]}');
    }
    for (final m in RegExp(r'''export\s+\*\s+from\s*['"](\.[^'"]+)['"]''').allMatches(code)) {
      out.add('star:${m[1]}');
    }
    for (final m in RegExp(
      r'''\bexport\s*\{([^}]*)\}(?:\s*from\s*['"](\.[^'"]+)['"])?''',
    ).allMatches(code)) {
      for (final item in m[1]!.split(',')) {
        final pair = item.trim().split(RegExp(r'\s+as\s+'));
        if (pair.first.isEmpty) continue;
        out.add('forward:${pair.last} ${pair.first} ${m[2] ?? ""}');
      }
    }
    return;
  }

  for (final m in RegExp(
    r'(?:^|[;{}])\s*(package|namespace|import|using)\s+(?:([\w$]+)\s*=\s*)?([\w$]+(?:\.[\w$*]+)*)(?:\s+as\s+([\w$]+))?',
    multiLine: true,
  ).allMatches(code)) {
    final kind = m[1];
    final target = m[3]!;
    if (kind == 'package' || kind == 'namespace') {
      out.add('scope:$target');
    } else if (target.endsWith('.*')) {
      out.add('wild:${target.substring(0,target.length-2)}');
    } else if (kind == 'using' && m[2] == null) {
      out.add('wild:$target');
    } else {
      out.add('type:${m[2] ?? m[4] ?? target.split(".").last} $target');
    }
  }
}

extension _Modules on _Libraries {
  String? _scriptTarget(String file, String uri) {
    final path = _relativeModule(file,uri);
    if (path == null) return null;
    if (_scriptFile.hasMatch(path) && units.containsKey(path)) return path;
    for (final base in [path, '$path/index', if (path.endsWith('.js')) path.substring(0,path.length-3)]) {
      for (final ext in ['ts','tsx','js','jsx']) {
        final candidate = '$base.$ext';
        if (units.containsKey(candidate)) return candidate;
      }
    }
    return null;
  }

  String? _moduleLookup(String file, String? prefix, String name) {
    final directives = units[file]!.directives;
    final candidates = definitions[name] ?? const <String>{};
    if (prefix == null && candidates.contains(file)) return key(file,name);
    final found = <String>{};
    if (_scriptFile.hasMatch(file)) {
      for (final item in directives) {
        final marker = prefix == null ? 'named:$name ' : 'namespace:$prefix ';
        if (!item.startsWith(marker)) continue;
        final tail = item.substring(marker.length);
        final original = prefix == null ? tail.split(' ').first : name;
        final uri = prefix == null ? tail.substring(original.length+1) : tail;
        final target = _scriptTarget(file,uri);
        if (target == null) continue;
        final todo = [(target,original)];
        final visited = <(String,String)>{};
        while (todo.isNotEmpty) {
          final (current,symbol) = todo.removeLast();
          if (!visited.add((current,symbol))) continue;
          for (final directive in units[current]!.directives) {
            if (symbol == 'default' && directive.startsWith('default:')) {
              final actual = directive.substring(8);
              if (definitions[actual]?.contains(current) == true) found.add(key(current,actual));
            } else if (directive == 'public:$symbol' && definitions[symbol]?.contains(current) == true) {
              found.add(key(current,symbol));
            } else if (directive.startsWith('forward:$symbol ')) {
              final tail = directive.substring(symbol.length+9);
              final actual = tail.split(' ').first;
              final uri = tail.substring(actual.length+1);
              if (uri.isEmpty) {
                if (definitions[actual]?.contains(current) == true) found.add(key(current,actual));
              } else {
                final next = _scriptTarget(current,uri);
                if (next != null) todo.add((next,actual));
              }
            } else if (symbol != 'default' && directive.startsWith('star:')) {
              final next = _scriptTarget(current,directive.substring(5));
              if (next != null) todo.add((next,symbol));
            }
          }
        }
      }
    } else if (_managedFile.hasMatch(file)) {
      if (prefix != null) return null;
      final explicit = directives.where((d) => d.startsWith('type:$name ')).toList();
      final targets = <String>{};
      if (explicit.isNotEmpty) {
        for (final d in explicit) {
          targets.add(d.split(' ').last);
        }
      } else {
        for (final d in directives) {
          if (d.startsWith('scope:') || d.startsWith('wild:')) {
            targets.add('${d.split(":").last}.$name');
          }
        }
        if (!directives.any((d) => d.startsWith('scope:'))) targets.add(name);
      }
      for (final target in targets) {
        final actual = target.split('.').last;
        for (final candidate in definitions[actual] ?? const <String>{}) {
          if (!_managedFile.hasMatch(candidate) || file.endsWith('.cs') != candidate.endsWith('.cs')) continue;
          final scopes = units[candidate]!.directives.where((d) => d.startsWith('scope:'));
          if ((scopes.isEmpty && target == actual) ||
              scopes.any((s) => '${s.substring(6)}.$actual' == target)) {
            found.add(key(candidate,actual));
          }
        }
      }
    } else if (prefix == null) {
      for (final candidate in candidates) {
        if (candidate.split('.').last == file.split('.').last) found.add(key(candidate,name));
      }
    }
    return found.length == 1 ? found.single : null;
  }
}
