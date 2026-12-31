part of 'tools.dart';

typedef _Edge = ({String from, String to, String kind, String location});
typedef _CallSite = ({
  String from, String? owner, String name, String? receiver,
  String? hint, String location, int column,
});

/// File-local facts. Resolution against other files happens after each batch.
class _Unit {
  _Unit(this.path, this.digest, String code) {
    _parse(code);
  }

  final String path, digest;
  final directives = <String>[];
  _Unit.cached(this.path, this.digest);
  final classes = <String>{};
  final functions = <String>{};
  final methods = <String, Map<String, int>>{};
  final returns = <String, String>{};
  final fields = <String, Map<String, String>>{};
  final parents = <String, String>{};
  final refs = <String, List<int>>{};
  final columnsByName = <String,List<int>>{};
  final relations = <_Edge>[];
  final calls = <_CallSite>[];
  final declarations = <String,String>{};
  final variables = <String,String>{};

  static final _token = RegExp(
    r'''//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[a-zA-Z_$][\w$]*|=>|\?\.|[(){};.,:=<>?]''',
  );
  static final _id = RegExp(r'^[a-zA-Z_$]');
  static const _control = {
    'if','for','while','switch','catch','assert','return','throw','super','this',
    'try','do','else','await','new','const','in','as','is','case','yield',
  };

  void _parse(String code) {
    if (!path.endsWith('.dart')) _moduleDirectives(path, code, directives);
    final words = <String>[];
    final lines = <int>[];
    final columns = <int>[];
    var lineStart = 0;
    final ends = <int,int>{};
    final stack = <int>[];
    var line = 1;
    var pos = 0;
    for (final match in _token.allMatches(code)) {
      while (pos < match.start) {
        if (code.codeUnitAt(pos++) == 10) {
          line++;
          lineStart = pos;
        }
      }
      final word = match[0]!;
      if (word.startsWith('/')) continue;
      if (word.startsWith('"') || word.startsWith("'")) {
        if (path.endsWith('.dart') && words.isNotEmpty &&
            const {'import','export','part'}.contains(words.last)) {
          final end = code.indexOf(';', match.end);
          if (end >= 0 && end - match.end < 4096) {
            directives.add('${words.last} ${code.substring(match.start, end)}');
          }
        }
        continue;
      }
      if (_id.hasMatch(word)) {
        (refs[word] ??= []).add(line);
        (columnsByName[word] ??= []).add(match.start-lineStart);
      }
      if (word == '(' || word == '{') stack.add(words.length);
      if ((word == ')' || word == '}') && stack.isNotEmpty) {
        final open = stack.removeLast();
        ends[open] = words.length;
        ends[words.length] = open;
      }
      words.add(word);
      lines.add(line);
      columns.add(match.start - lineStart);
    }
    String at(int i) => i >= 0 && i < words.length ? words[i] : '';
    final prefixes = directives.map(_Directive.parse).whereType<_Directive>()
        .map((d) => d.prefix).whereType<String>().toSet();
    prefixes.addAll(directives.where((d) => d.startsWith('namespace:'))
        .map((d) => d.substring(10).split(' ').first));
    String qualified(int i) => at(i-1) == '.' && prefixes.contains(at(i-2))
        ? '${at(i-2)}.${at(i)}' : at(i);
    String loc(int i) => '$path:${lines[i]}';
    bool identifier(int i) => _id.hasMatch(at(i)) && !_control.contains(at(i));
    void relation(String from, String to, String kind, int i) {
      relations.add((from: from, to: to, kind: kind, location: loc(i)));
    }

    final bodies = <int,String>{};
    for (var i = 0; i < words.length; i++) {
      if (!const {'class','interface','mixin','struct','enum','record'}.contains(at(i)) ||
          !identifier(i+1) || at(i-1) == '.') {
        continue;
      }
      final name = at(i+1);
      var kind = '';
      var generic = 0;
      for (var j = i+2; j < words.length && j < i+256; j++) {
        final word = at(j);
        if (word == ';' || word == '}') break;
        if (word == '{') {
          bodies[j] = name;
          classes.add(name);
          declarations['${lines[i+1]-1}:${columns[i+1]}'] = name;
          fields[name] = {};
          break;
        }
        if (word == '<') generic++;
        if (word == '>') generic--;
        if (generic > 0) continue;
        if (const {'extends','implements','with','on',':'}.contains(word)) {
          kind = word == ':' ? 'extends' : word;
        } else if (kind.isNotEmpty && identifier(j) && at(j+1) != '.') {
          relation(name, qualified(j), kind, j);
          if (kind == 'extends') parents.putIfAbsent(name, () => qualified(j));
          if (at(j+1) != ',') kind = '';
        }
      }
    }

    // Extract type information both from explicit declarations and from
    // constructor initializers (including "final service = Service()").
    void binding(int i, Map<String,String> scope, String from) {
      if (!identifier(i)) return;
      var prev = i-1;
      if (at(prev) == '?') prev--;
      if (at(prev) == '>') {
        var depth = 1;
        while (--prev >= 0 && depth > 0) {
          if (at(prev) == '>') depth++;
          if (at(prev) == '<') depth--;
        }
      }
      String? type;
      if (at(i+1) == ':' && identifier(i+2)) {
        type = prefixes.contains(at(i+2)) && at(i+3) == '.'
            ? qualified(i+4) : at(i+2);
      } else if (identifier(prev) && !const {'final','var','late','static','required','public','private','val','let'}.contains(at(prev))) {
        type = qualified(prev);
      } else if (at(i+1) == '=') {
        var rhs = i+2;
        if (at(rhs) == 'new' || at(rhs) == 'const') rhs++;
        if (prefixes.contains(at(rhs)) && at(rhs+1) == '.') rhs += 2;
        if (identifier(rhs) && at(rhs+1) == '(') type = qualified(rhs);
      }
      if (type == null || at(i+1) == '(') return;
      scope[at(i)] = type;
      relation(from, type, 'uses', i);
    }

    String? owner;
    var classEnd = -1;
    final script = _scriptFile.hasMatch(path);
    final lsp = script || path.endsWith('.cs');
    int arguments(int i) {
      var p = i+1;
      if (lsp && at(p) == '<') {
        var depth = 1;
        p++;
        while (p < words.length && p < i+128 && depth > 0) {
          if (at(p) == '<') depth++;
          if (at(p) == '>') depth--;
          if (at(p) == ';' || at(p) == '{') return -1;
          p++;
        }
      }
      return at(p) == '(' ? p : -1;
    }
    if (lsp) {
      for (var i = 1; i < words.length; i++) {
        if (identifier(i) && (const {'const','var','let'}.contains(at(i-1)) ||
            (at(i+1) == '=' && identifier(i-1)))) {
          variables['${lines[i]-1}:${columns[i]}'] = at(i);
        }
      }
    }
    for (var i = 0; i < words.length; i++) {
      if (i >= classEnd) owner = null;
      if (bodies.containsKey(i)) {
        owner = bodies[i];
        classEnd = ends[i] ?? words.length;
        continue;
      }
      if (!identifier(i)) continue;
      final arrow = script && at(i+1) == '=' &&
          (at(i+2) == '(' || (at(i+2) == 'async' && at(i+3) == '('));
      final open = arrow ? (at(i+2) == '(' ? i+2 : i+3) : arguments(i);
      if (open < 0 || at(i-1) == '.') {
        if (owner != null && at(i-1) != '.') binding(i, fields[owner]!, owner);
        continue;
      }
      final end = ends[open];
      if (end == null) continue;
      var body = end+1;
      if (at(body) == 'async' || at(body) == 'sync') body++;
      if (at(body) == ':') {
        while (body < words.length && !const {'{','=>',';','}'}.contains(at(body))) {
          body++;
        }
      }
      if (arrow && at(body) != '=>') continue;
      if (at(body) == '=>' && at(body+1) == '{') body++;
      final abstractMethod = owner != null && at(body) == ';' &&
          identifier(i-1) && at(i-1) != 'new';
      if (at(body) != '{' && at(body) != '=>' && !abstractMethod) continue;
      final name = owner == null ? at(i) : '$owner.${at(i)}';
      functions.add(name);
      declarations['${lines[i]-1}:${columns[i]}'] = name;
      if (owner != null) {
        (refs[name] ??= []).add(lines[i]);
        (methods[owner] ??= {})[at(i)] = lines[i];
      }
      if (identifier(i-1)) {
        returns[name] = qualified(i-1);
        relation(name, qualified(i-1), 'returns', i);
      }
      final params = <String,String>{};
      for (var j = open+1; j < end; j++) {
        binding(j, params, name);
      }
      if (abstractMethod) {
        i = body;
        continue;
      }
      var finish = ends[body] ?? words.length;
      if (at(body) == '=>') {
        finish = body+1;
        while (finish < words.length && at(finish) != ';' && at(finish) != '}') {
          finish = math.max(finish, ends[finish] ?? finish) + 1;
        }
      }
      final scopes = [params];
      for (var j = body+1; j < finish; j++) {
        if (at(j) == '{') scopes.add({});
        if (at(j) == '}' && scopes.length > 1) scopes.removeLast();
        if (!identifier(j)) continue;
        if (arguments(j) < 0) {
          if (at(j-1) != '.' && at(j-1) != '?.') binding(j, scopes.last, name);
          continue;
        }
        String? receiver, hint;
        if (at(j-1) == '.' || at(j-1) == '?.') {
          receiver = qualified(j-2);
          if (receiver == ')') {
            final open = ends[j-2];
            if (open != null && identifier(open-1)) hint = qualified(open-1);
          } else if (at(j-4) != 'this') {
            for (final scope in scopes.reversed) {
              hint = scope[receiver];
              if (hint != null) break;
            }
          }
        }
        calls.add((from: name, owner: owner, name: at(j),
            receiver: receiver, hint: hint, location: loc(j), column: columns[j]));
      }
      i = finish;
    }
  }
}
