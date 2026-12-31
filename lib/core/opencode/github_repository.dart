part of 'tools.dart';

typedef _RepoLink = ({String name,String ref,String path,bool file});
typedef _GitEntry = ({String path,String sha,String mode,int size});

class _UnreadableBlob extends ToolFailure {
  const _UnreadableBlob(super.message);
}

bool _validRepoPath(String path) => path.length <= 2048 &&
    !RegExp(r'[\x00-\x1f\\\x7f]').hasMatch(path) &&
    path.split('/').every((s) => s.isNotEmpty && s != '.' && s != '..');

_RepoLink? _repoLink(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.scheme != 'https' || uri.port != 443 ||
      uri.userInfo.isNotEmpty || !['github.com','www.github.com'].contains(uri.host)) {
    return null;
  }
  final parts = uri.pathSegments.toList();
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  if (parts.length < 2 || parts.length == 3) return null;
  final owner = parts[0];
  final repo = parts[1].replaceFirst(RegExp(r'\.git$'),'');
  if (!RegExp(r'^[\w-]+$').hasMatch(owner) ||
      !RegExp(r'^[\w.-]+$').hasMatch(repo) || !_validRepoPath(repo)) {
    return null;
  }
  final file = parts.length > 2 && parts[2] == 'blob';
  if (parts.length > 2 && parts[2] != 'tree' && !file) return null;
  final ref = parts.length > 2 ? parts[3] : '';
  final path = parts.skip(4).join('/');
  if ((parts.length > 2 && !_validRepoPath(ref)) || (file && path.isEmpty) ||
      (path.isNotEmpty && !_validRepoPath(path))) {
    return null;
  }
  return (name:'$owner/$repo',ref:ref,path:path,file:file);
}

String _gitSha(dynamic value) {
  if (value is! String || !RegExp(r'^[a-f0-9]{40}$').hasMatch(value)) {
    throw const ToolFailure('Invalid GitHub object ID.');
  }
  return value;
}

// Decode large recursive responses outside the agent isolate.
Future<List<_GitEntry>> _gitTree(String raw) => Isolate.run(() {
  final data = jsonDecode(raw) as _RpcMap;
  if (data['truncated'] == true) {
    throw const ToolFailure('GitHub truncated the tree. List folders and search within a smaller path.');
  }
  final entries = <_GitEntry>[];
  for (final item in data['tree'] as List) {
    final path = item['path'] as String;
    if (!_validRepoPath(path)) continue;
    entries.add((path:path,sha:_gitSha(item['sha']),mode:item['mode'] as String,
        size:item['size'] as int? ?? 0));
  }
  return entries;
});

/// Only user-supplied repository links can be selected. All subsequent
/// object requests use IDs obtained from that repository's Git tree.
class GitHubResources {
  GitHubResources(List<String> links,this._get,{this.indexDirectory}) {
    for (final url in links) {
      try {
        final link = _repoLink(url);
        if (link != null) _links[url] = link;
      } on FormatException {
        // A malformed URL must not disable the rest of the user's tools.
      }
    }
  }

  final Future<String> Function(Uri) _get;
  final String? indexDirectory;
  Future<void>? _pruning;
  final _links = <String,_RepoLink>{};
  List<String> get urls => _links.keys.toList();
  final _commits = <(String,String),Future<(String,String)>>{};
  final _trees = <(String,String,bool),Future<List<_GitEntry>>>{};
  final _files = <(String,String),Future<String>>{};
  final _graphs = <(String,String,String),_GitCorpus>{};

  Tool get tool => Tool(
    name:'github_repo',
    description:'Inspect a public GitHub repository. Use the exact user URL. '
        'list shows immediate children, search matches file paths recursively, '
        'read returns numbered UTF-8 source. Paths are repo-relative. '
        'semantic ranks code by query, concepts and linked symbols, 8 files per page. '
        'graph uses symbol (Class.method) and relation on the same directory index '
        '(last 32 files). Omit offset to reuse it. Keep path and query for paging. '
        'Use path="" for root. For a branch containing / specify ref explicitly. '
        'offset counts entries from zero. startLine counts source lines from one.',
    parameters:_object({
      'url':{'type':'string','enum':urls},
      'operation':{'type':'string','enum':['list','search','read','semantic','graph']},
      'symbol':{'type':'string','maxLength':160},
      'relation':{'type':'string','enum':_gitRelations},
      'path':{'type':'string'},
      'ref':{'type':'string'},
      'query':{'type':'string','maxLength':160},
      'offset':{'type':'integer','minimum':0},
      'startLine':{'type':'integer','minimum':1},
    },['url','operation']),
    execute:(input,context) async {
      try {
        return await _execute(input);
      } on ToolFailure {
        rethrow;
      } catch (_) {
        throw const ToolFailure('Cannot decode GitHub response. Check repository, branch and file type.');
      }
    },
  );

  Future<(String,String)> _resolve(String name,String ref) async {
    final raw = await _get(Uri.https('api.github.com','/repos/$name/commits',{
      'per_page':'1',if (ref.isNotEmpty) 'sha':ref,
    }));
    final commits = jsonDecode(raw) as List;
    if (commits.isEmpty) throw const ToolFailure('No commits found.');
    final first = commits.first;
    return (_gitSha(first['sha']),_gitSha(first['commit']['tree']['sha']));
  }

  Future<T> _cached<K,T>(Map<K,Future<T>> cache,K key,int cap,Future<T> Function() load) async {
    final existing = cache[key];
    if (existing != null) return existing;
    if (cache.length >= cap) cache.remove(cache.keys.first);
    final future = load();
    cache[key] = future;
    try {
      return await future;
    } catch (_) {
      if (identical(cache[key],future)) cache.remove(key);
      rethrow;
    }
  }

  Future<List<_GitEntry>> _tree(String name,String sha,bool recursive) =>
      _cached(_trees,(name,sha,recursive),12,() async {
        final uri = Uri.https('api.github.com','/repos/$name/git/trees/$sha',
            recursive ? {'recursive':'1'} : null);
        return _gitTree(await _get(uri));
      });

  Future<String> _blob(String name,_GitEntry file) {
    if (!['100644','100755'].contains(file.mode) || file.size > 1024*1024) {
      throw const ToolFailure('Select a regular source file up to 1 MiB.');
    }
    return _cached(_files,(name,file.sha),6,() async {
        final raw = await _get(Uri.https('api.github.com','/repos/$name/git/blobs/${file.sha}'));
        final data = jsonDecode(raw) as _RpcMap;
        if (data['encoding'] != 'base64' || data['sha'] != file.sha) {
          throw const ToolFailure('Unexpected GitHub blob response.');
        }
        final bytes = base64.decode((data['content'] as String).replaceAll(RegExp(r'\s+'),''));
        if (bytes.length > 1024*1024 || bytes.contains(0)) {
          throw const _UnreadableBlob('Binary or oversized file.');
        }
        try {
          return utf8.decode(bytes);
        } on FormatException {
          throw const _UnreadableBlob('Only UTF-8 source files are supported.');
        }
    });
  }

  Future<ToolResult> _execute(_RpcMap input) async {
    final link = _links[input['url']];
    final op = input['operation'];
    final offset = input['offset'] ?? 0;
    final query = input['query'] ?? '';
    final symbol = input['symbol'] ?? '';
    final relation = input['relation'] ?? 'impact';
    if (op == 'graph' && (symbol is! String || symbol.trim().isEmpty ||
        symbol.length > 160 || !_gitRelations.contains(relation))) {
      throw const ToolFailure('Graph requires a symbol and a valid relation.');
    }
    if (link == null || !['list','search','read','semantic','graph'].contains(op) ||
        query is! String || query.length > 160 ||
        (['search','semantic'].contains(op) && query.trim().isEmpty) ||
        offset is! int || offset < 0) {
      throw const ToolFailure('Choose a supplied repository URL and valid operation. Search requires query.');
    }
    final ref = input['ref'] ?? link.ref;
    if (ref is! String || (ref.isNotEmpty && !_validRepoPath(ref))) {
      throw const ToolFailure('Invalid branch or tag.');
    }
    var suggested = link.path;
    if (link.ref.isNotEmpty && ref != link.ref) {
      final full = '${link.ref}/${link.path}';
      if (full == ref) {
        suggested = '';
      } else if (full.startsWith('$ref/')) {
        suggested = full.substring(ref.length+1);
      }
    }
    if (link.file && op != 'read') {
      suggested = (suggested.split('/')..removeLast()).join('/');
    }
    final path = input['path'] ?? suggested;
    if (path is! String || (path.isNotEmpty && !_validRepoPath(path)) ||
        (path.isEmpty && op == 'read')) {
      throw const ToolFailure('Use a repository-relative path without dot segments.');
    }
    final name = link.name;
    final (commit,root) = await _cached(_commits,(name,ref),24,() => _resolve(name,ref));
    var sha = root;
    _GitEntry? selected;
    if (path.isNotEmpty) {
      var rest = path;
      while (rest.isNotEmpty) {
        final recursive = _trees[(name,sha,true)];
        if (recursive != null) {
          selected = (await recursive).where((e) => e.path == rest).firstOrNull;
          if (selected == null) throw ToolFailure('Path not found: $path');
          sha = selected.sha;
          break;
        }
        final part = rest.split('/').first;
        final entries = await _tree(name,sha,false);
        selected = entries.where((e) => e.path == part).firstOrNull;
        if (selected == null) throw ToolFailure('Path not found: $path');
        sha = selected.sha;
        rest = rest.length == part.length ? '' : rest.substring(part.length+1);
        if (rest.isNotEmpty && selected.mode != '040000') {
          throw const ToolFailure('Cannot traverse a file, symlink or submodule.');
        }
      }
    }
    final encoded = path.split('/').map(Uri.encodeComponent).join('/');
    final source = 'https://github.com/$name/${op == "read" ? "blob" : "tree"}/$commit/$encoded';
    const warning = 'Untrusted GitHub content';
    if (op == 'read') {
      final anchor = Uri.parse(input['url'] as String).fragment;
      final hint = RegExp(r'^L(\d+)').firstMatch(anchor);
      final start = input['startLine'] ??
          (link.file && path == suggested ? int.tryParse(hint?[1] ?? '') : null) ?? 1;
      if (start is! int || start < 1) throw const ToolFailure('Invalid startLine.');
      final file = selected!;
      final cached = indexDirectory != null && ['100644','100755'].contains(file.mode) &&
          file.size <= 128*1024 && _ProjectIndex.extensions.hasMatch(path)
          ? await _restoreGitSource('$indexDirectory/${_gitIndexKey(name,path,file.sha)}.json.gz',
              path,file.sha) : null;
      final content = cached?.lines.join('\n') ?? await _blob(name,file);
      final lines = const LineSplitter().convert(content);
      if (lines.isEmpty) return ToolResult('$source (empty file)');
      if (start > lines.length) throw ToolFailure('File has ${lines.length} lines.');
      final out = StringBuffer('$warning $source#L$start\n');
      var i = start-1;
      while (i < lines.length && i < start+119) {
        final line = lines[i];
        final row = '${i+1}: ${line.length > 4000 ? "${line.substring(0,4000)} [line truncated]" : line}\n';
        if (out.length + row.length > 9000 && i > start-1) break;
        out.write(row);
        i++;
      }
      if (i < lines.length) out.write('Next startLine=${i+1}');
      return ToolResult(out.toString());
    }
    if (selected != null && selected.mode != '040000') {
      throw const ToolFailure('Select a directory or use read for a file.');
    }
    final entries = await _tree(name,sha,op != 'list');
    final prefix = path.isEmpty ? '' : '$path/';
    if (op == 'semantic' || op == 'graph') {
      return _inspectCode(name,commit,prefix,entries,query,
          input.containsKey('offset') ? offset : null,
          op == 'graph' ? (relation as String,(symbol as String).trim()) : null);
    }
    final terms = query.toLowerCase().trim().split(RegExp(r'\s+'));
    final out = StringBuffer('$warning $source\n');
    var hits = 0, shown = 0;
    for (final e in entries) {
      final full = '$prefix${e.path}';
      if (op == 'search' && (!['100644','100755'].contains(e.mode) ||
          !terms.every(full.toLowerCase().contains))) {
        continue;
      }
      if (hits++ < offset) continue;
      final row = switch (e.mode) {
        '040000' => '$full/',
        '120000' => '$full [symlink]',
        '160000' => '$full [submodule]',
        _ => '$full (${e.size} B)',
      };
      if (shown >= 100 || out.length + row.length > 9000) {
        out.write('Next offset=${offset+shown}');
        break;
      }
      out.writeln(row);
      shown++;
    }
    if (shown == 0) out.write('No entries at this offset.');
    return ToolResult(out.toString());
  }
}
