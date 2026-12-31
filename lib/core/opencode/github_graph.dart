part of 'tools.dart';

const _gitRelations = ['query','callers','callees','dependencies','dependents','impact'];
typedef _GitSource = ({_Unit unit,List<String> lines,int bytes});
typedef _GitHit = ({int score,String path,int line,String reason});

class _GitCorpus {
  final files = <String,_GitSource>{};
  final unreadable = <String>{};

  void add(String path,_GitSource source) {
    files[path] = source;
    while (files.length > 32 ||
        files.values.fold<int>(0,(n,f) => n+f.bytes) > 2*1024*1024) {
      files.remove(files.keys.first);
    }
  }
}

String? _gitIndexDirectory() {
  final home = _graphHome;
  return home == null || !Directory(home).isAbsolute
      ? null : '$home/.tamtoot/github-index';
}

// The current tree is the manifest. Never enumerate cached files to decide
// membership. A moved blob needs only its embedded source locations rebased.
String _gitIndexKey(String name,String path,String sha) =>
    sha256.convert(utf8.encode('$name/$sha.${path.split(".").last}')).toString();

// At most one sweep per turn, only on a miss. Limit deletion to our own
// immutable entries. No repository path is ever passed to the filesystem.
Future<void> _trimGitIndex(String directory) => Isolate.run(() {
  try {
    final pattern = RegExp(r'^[a-f0-9]{64}\.json\.gz$');
    final files = <(File,FileStat)>[];
    var total = 0;
    for (final entity in Directory(directory).listSync(followLinks:false)) {
      if (entity is! File || !pattern.hasMatch(entity.uri.pathSegments.last)) continue;
      final stat = entity.statSync();
      total += stat.size;
      files.add((entity,stat));
    }
    if (total < 128*1024*1024) return;
    files.sort((a,b) => a.$2.modified.compareTo(b.$2.modified));
    for (final (file,stat) in files) {
      if (total <= 96*1024*1024) break;
      file.deleteSync();
      total -= stat.size;
    }
  } on FileSystemException {
    // Missing directory, concurrent eviction or read-only filesystem.
  }
});

Future<_GitSource?> _restoreGitSource(String file,String path,String sha) =>
    Isolate.run(() {
      try {
        final bytes = File(file).readAsBytesSync();
        final data = jsonDecode(utf8.decode(gzip.decode(bytes))) as _RpcMap;
        if (data['version'] != _GraphCache.version) return null;
        final item = data['unit'] as _RpcMap;
        if (item['digest'] != sha) return null;
        final text = data['text'] as String;
        final length = utf8.encode(text).length;
        if (length > 128*1024) return null;
        if (item['path'] != path) {
          final old = item['path'] as String;
          for (final (field,column) in [('relations',3),('calls',5)]) {
            for (final row in item[field] as List) {
              final loc = row[column] as String;
              if (!loc.startsWith('$old:')) return null;
              row[column] = '$path${loc.substring(old.length)}';
            }
          }
          item['path'] = path;
        }
        return (unit:_decodeUnit(item),lines:text.split('\n'),bytes:length);
      } catch (_) {
        return null;
      }
    });

Future<_GitSource> _parseGitSource(String path,String sha,String text,String? file) =>
    Isolate.run(() {
      final unit = _Unit(path,sha,text);
      if (file != null) {
        Directory? staging;
        try {
          final dir = File(file).parent..createSync(recursive:true);
          staging = dir.createTempSync('write-');
          final bytes = gzip.encode(utf8.encode(jsonEncode({
            'version':_GraphCache.version,'text':text,'unit':_encodeUnit('units',unit),
          })));
          final temporary = File('${staging.path}/data');
          temporary.writeAsBytesSync(bytes,flush:true);
          temporary.renameSync(file);
        } on FileSystemException {
          // Read-only storage must not block a live repository query.
        } finally {
          try {
            staging?.deleteSync(recursive: true);
          } on FileSystemException {
            // A cache cleanup failure must not discard the query result.
          }
        }
      }
      return (unit:unit,lines:text.split('\n'),bytes:utf8.encode(text).length);
    });

// Keep path tokenization of large recursive trees off the agent isolate.
Future<List<_GitEntry>> _gitPage(List<_GitEntry> candidates,String query,int start) =>
    Isolate.run(() {
      final terms = _gitTerms(query);
      final preferred = <_GitEntry>[], other = <_GitEntry>[];
      for (final e in candidates) {
        final match = _gitWords(e.path).any(terms.contains);
        (match ? preferred : other).add(e);
      }
      return preferred.followedBy(other).skip(start).take(8).toList();
    });

extension _GitHubGraph on GitHubResources {
  Future<ToolResult> _inspectCode(String name,String commit,String prefix,
      List<_GitEntry> entries,String query,int? offset,(String,String)? graph) async {
    final key = (name,commit,prefix);
    final corpus = _graphs.remove(key) ?? _GitCorpus();
    if (_graphs.length >= 3) _graphs.remove(_graphs.keys.first);
    _graphs[key] = corpus;
    final sources = entries.where((e) => ['100644','100755'].contains(e.mode) &&
        _ProjectIndex.extensions.hasMatch(e.path)).toList();
    final candidates = sources.where((e) => e.size <= 128*1024).toList();
    final reuse = graph != null && offset == null && corpus.files.isNotEmpty;
    final start = offset ?? 0;
    final out = StringBuffer('Untrusted GitHub content https://github.com/$name/tree/'
        '$commit/${prefix.split("/").map(Uri.encodeComponent).join("/")}\n');
    if (!reuse) {
      var restored = 0, fetched = 0;
      final page = await _gitPage(candidates,query.isEmpty ? graph!.$2 : query,start);
      for (final e in page) {
        final path = '$prefix${e.path}';
        if (corpus.files.containsKey(path) || corpus.unreadable.contains(path)) continue;
        final file = indexDirectory == null ? null :
            '$indexDirectory/${_gitIndexKey(name,path,e.sha)}.json.gz';
        if (file != null) {
          final cached = await _restoreGitSource(file,path,e.sha);
          if (cached != null) {
            corpus.add(path,cached);
            restored++;
            continue;
          }
        }
        try {
          final text = await _blob(name,e);
          if (utf8.encode(text).length > 128*1024) {
            corpus.unreadable.add(path);
            continue;
          }
          if (file != null) await (_pruning ??= _trimGitIndex(indexDirectory!));
          corpus.add(path,await _parseGitSource(path,e.sha,text,file));
          fetched++;
        } on _UnreadableBlob {
          corpus.unreadable.add(path);
        }
      }
      out.writeln('Disk hits=$restored, parsed=$fetched');
      if (start+8 < candidates.length) out.writeln('Next offset=${start+8} (same query and path)');
    }
    out.writeln('Structural graph: ${corpus.files.length}/${sources.length} supported files, '
        '${sources.length-candidates.length} oversized, ${corpus.unreadable.length} unreadable. '
        'Window: 32 files / 2 MiB.${corpus.files.length < sources.length ? " Partial coverage. Narrow path." : ""}');
    if (corpus.files.isNotEmpty) {
      out.write(await _gitReport(name,commit,Map.of(corpus.files),query,graph));
    }
    return ToolResult(out.toString());
  }
}

// Only parsed facts cross into this worker. No checkout, watcher, disk sync,
// analysis server or local project data is involved in remote resolution.
Future<String> _gitReport(String name,String commit,Map<String,_GitSource> files,
    String query,(String,String)? graph) => Isolate.run(() {
  final port = ReceivePort();
  try {
    final index = _ProjectIndex._view('github/$name/$commit',port.sendPort)
      ..units = {for (final e in files.entries) e.key:e.value.unit}
      .._link();
    if (graph != null) {
      return index._relationsReport(graph.$1,graph.$2,
          StringBuffer('GitHub ${graph.$1} ${graph.$2}\n'));
    }
    return _rankGitCode(name,commit,files,index,query);
  } finally {
    port.close();
  }
});

final _gitCamel = RegExp(r'([a-z0-9])([A-Z])');
final _gitSeparator = RegExp(r'[^a-zа-яё0-9]+');
Set<String> _gitWords(String text) => text
    .replaceAllMapped(_gitCamel,(m) => '${m[1]} ${m[2]}')
    .toLowerCase().split(_gitSeparator).where((w) => w.isNotEmpty).toSet();

Set<String> _gitTerms(String query) {
  final words = _gitWords(query)..removeAll({
    'how','the','is','where','does','a','to','in','как','где','в','и','для','это',
  });
  const concepts = [
    'авториз аутентиф вход login signin auth authentication credentials',
    'сохран запис save persist write storage store insert',
    'загруз чтени fetch load read download',
    'кэш кеш cache cached caching memoize',
    'запрос сеть сетев request http client network api',
    'ошиб исключен error exception failure catch',
    'удал delete remove clear',
    'поиск search find lookup',
    'шифров encrypt encryption cipher',
    'парол password passphrase',
    'токен token jwt',
    'баз database db sql sqlite repository',
    'настрой config settings preferences',
    'обнов refresh update reload',
  ];
  final expanded = {...words};
  for (final group in concepts) {
    final aliases = group.split(' ');
    if (words.any((w) => aliases.any((a) => w == a ||
        (a.codeUnitAt(0) > 127 && w.startsWith(a))))) {
      expanded.addAll(aliases);
    }
  }
  return expanded;
}

String _rankGitCode(String name,String commit,Map<String,_GitSource> files,
    _ProjectIndex index,String query) {
  final terms = _gitTerms(query);
  final exact = _gitWords(query);
  final phrase = query.trim().toLowerCase();
  int score(String text) {
    final words = _gitWords(text);
    return words.fold<int>(0,(s,w) => s+(terms.contains(w) ? (exact.contains(w) ? 5 : 2) : 0)) +
        (phrase.length >= 2 && text.toLowerCase().contains(phrase) ? 6 : 0);
  }

  final best = <(String,int),_GitHit>{};
  void hit(String path,int line,int weight,String reason) {
    if (weight <= 0 || line < 1 || line > files[path]!.lines.length) return;
    final key = (path,line);
    if ((best[key]?.score ?? 0) < weight) {
      best[key] = (score:weight,path:path,line:line,reason:reason);
    }
  }

  final libs = _Libraries(index.units,index.package,index.packageAliases);
  final seeds = <String,int>{};
  final definitions = <String,(String,int)>{};
  for (final file in files.values) {
    final path = file.unit.path;
    for (final d in file.unit.declarations.entries) {
      final line = int.parse(d.key.split(':').first)+1;
      final symbol = libs.key(path,d.value);
      definitions[symbol] = (path,line);
      final weight = score(d.value)*3;
      if (weight > 0) seeds[symbol] = weight;
      hit(path,line,weight,'definition $symbol');
    }
    for (var i = 0; i < file.lines.length; i++) {
      hit(path,i+1,score(file.lines[i]),'content');
    }
  }
  // One hop only. Generic utility nodes must not flood the result transitively.
  for (final edge in index.edges) {
    for (final (source,target) in [(edge.from,edge.to),(edge.to,edge.from)]) {
      final weight = seeds[source];
      final dest = definitions[target];
      if (weight == null || dest == null) continue;
      hit(dest.$1,dest.$2,math.max(1,weight*2~/3),
          '${edge.from} -> ${edge.to} (${edge.kind}, ${edge.location})');
    }
  }
  final hits = best.values.toList()..sort((a,b) {
    final order = b.score.compareTo(a.score);
    if (order != 0) return order;
    return a.path == b.path ? a.line.compareTo(b.line) : a.path.compareTo(b.path);
  });
  if (hits.isEmpty) return 'No matches in indexed files.';
  final out = StringBuffer();
  final counts = <String,int>{};
  var shown = 0;
  for (final h in hits) {
    if ((counts[h.path] ?? 0) >= 3) continue;
    final line = files[h.path]!.lines[h.line-1].trim();
    final encoded = h.path.split('/').map(Uri.encodeComponent).join('/');
    final row = 'https://github.com/$name/blob/$commit/$encoded#L${h.line} '
        '[${h.reason}]\n${h.line}: ${line.length > 320 ? "${line.substring(0,320)}…" : line}\n';
    if (out.length+row.length > 9000 || shown >= 12) break;
    out.write(row);
    shown++;
    counts[h.path] = (counts[h.path] ?? 0)+1;
  }
  if (shown < hits.length) out.write('[top $shown of ${hits.length} matching lines]');
  return out.toString();
}
