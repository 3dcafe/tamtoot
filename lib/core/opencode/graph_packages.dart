part of 'tools.dart';

String? _relativeModule(String file, String uri) {
  if (uri.contains(':') || uri.contains('\\') || uri.startsWith('/')) return null;
  final parts = file.split('/')..removeLast();
  final floor = file.startsWith('package:') ? 1 : 0;
  for (final segment in uri.split('/')) {
    if (segment == '.' || segment.isEmpty) continue;
    if (segment == '..') {
      if (parts.length <= floor) return null;
      parts.removeLast();
    } else {
      parts.add(segment);
    }
  }
  return parts.join('/');
}

String? _dartTarget(String file, String uri, String? package) {
  if (!uri.startsWith('package:')) return _relativeModule(file, uri);
  final slash = uri.indexOf('/');
  if (slash < 9) return null;
  final name = uri.substring(8, slash);
  if (!RegExp(r'^\w+$').hasMatch(name)) return null;
  final relative = _relativeModule('', uri.substring(slash+1));
  if (relative == null || !relative.endsWith('.dart')) return null;
  return name == package ? 'lib/$relative' : 'package:$name/$relative';
}

bool _inside(String path, String dir) =>
    path == dir || path.startsWith('$dir${Platform.pathSeparator}');

/// Project metadata can select libraries but cannot authorize arbitrary paths.
Map<String,String> _packageRoots(String root) {
  final env = Platform.environment;
  final home = env['HOME'] ?? env['USERPROFILE'];
  final candidates = [
    root,
    if (env['PUB_CACHE'] != null) env['PUB_CACHE']!
    else if (Platform.isWindows && env['LOCALAPPDATA'] != null)
      '${env["LOCALAPPDATA"]}/Pub/Cache'
    else if (home != null) '$home/.pub-cache',
    if (env['FLUTTER_ROOT'] != null) '${env["FLUTTER_ROOT"]}/packages',
    ...?env['TAMTOOT_DART_ROOTS']?.split(Platform.isWindows ? ';' : ':'),
  ];
  final allowed = <String>[];
  for (final path in candidates) {
    try {
      final dir = Directory(path);
      if (dir.isAbsolute && dir.existsSync()) allowed.add(dir.resolveSymbolicLinksSync());
    } on FileSystemException {
      continue;
    }
  }
  final roots = <String,String>{};
  try {
    final config = File('$root/.dart_tool/package_config.json');
    if (FileSystemEntity.typeSync('$root/.dart_tool', followLinks: false) != FileSystemEntityType.directory ||
        FileSystemEntity.typeSync(config.path, followLinks: false) != FileSystemEntityType.file ||
        config.lengthSync() > 2 * 1024 * 1024) {
      return roots;
    }
    final data = jsonDecode(config.readAsStringSync());
    if (data is! Map || data['configVersion'] != 2 || data['packages'] is! List) return roots;
    for (final p in data['packages'] as List) {
      if (p is! Map || p['name'] is! String || p['rootUri'] is! String) continue;
      try {
        final base = config.uri.resolve(p['rootUri'] as String);
        if (base.scheme != 'file' || base.host.isNotEmpty) continue;
        final sub = p['packageUri'] ?? '';
        if (sub is! String || sub.contains(':') || sub.startsWith('/')) continue;
        final dir = Directory.fromUri(base);
        final library = Directory.fromUri(dir.uri.resolve(sub));
        if (Platform.isWindows && library.path.startsWith(r'\\')) continue;
        final normalized = library.uri.normalizePath().toFilePath();
        if (!allowed.any((a) => _inside(normalized, a))) continue;
        final resolved = library.resolveSymbolicLinksSync();
        if (allowed.any((a) => _inside(resolved, a))) roots[p['name'] as String] = resolved;
      } on Exception {
        continue;
      }
    }
  } on Exception {
    // A project may be opened before pub get, or during a config rewrite.
  }
  return roots;
}

extension _ExternalPackages on _ProjectIndex {
  int _loadPackages(String? local, Set<String> seen, int bytes, bool force, bool verify,
      _SourceBuffer buffer) {
    final roots = _packageRoots(root);
    final queue = seen.where((p) => p.endsWith('.dart')).toList();
    final attempted = <String>{};
    final redirects = <String,String>{};
    var changed = 0;
    missingPackages.clear();
    final String project;
    try {
      project = Directory(root).resolveSymbolicLinksSync();
    } on FileSystemException {
      externalCount = 0;
      mappingChanged = packageAliases.isNotEmpty;
      packageAliases.clear();
      return 0;
    }
    while (queue.isNotEmpty) {
      final path = queue.removeLast();
      for (final raw in units[path]!.directives) {
        final d = _Directive.parse(raw);
        if (d == null) continue;
        final target = _dartTarget(path,d.uri,local);
        if (target == null || !target.startsWith('package:') ||
            !target.endsWith('.dart') || !attempted.add(target)) {
          continue;
        }
        final slash = target.indexOf('/');
        final name = target.substring(8,slash);
        final dir = roots[name];
        if (dir == null) {
          missingPackages.add(name);
          continue;
        }
        try {
          final relative = target.substring(slash+1);
          if (relative.split('/').any((s) => s.startsWith('.') || s.endsWith(' ') ||
              s.endsWith('.') || s.contains(':'))) {
            continue;
          }
          final file = File('$dir/$relative');
          final real = file.resolveSymbolicLinksSync();
          if (!_inside(real,dir)) continue;
          if (_inside(real,project)) {
            final key = real.substring(project.length+1).replaceAll('\\','/');
            if (seen.contains(key)) redirects[target] = key;
            continue;
          }
          final stat = file.statSync();
          if (stat.type != FileSystemEntityType.file || stat.size > _SourceBuffer.limit) {
            skipped++;
            continue;
          }
          bytes += stat.size;
          if (seen.length >= 6000 || bytes > 32*1024*1024) {
            limited = true;
            break;
          }
          final stamp = (stat.size, stat.modified, stat.changed);
          if (!verify && externalPaths[target] == real && stamps[target] == stamp &&
              units.containsKey(target)) {
            seen.add(target);
            queue.add(target);
            continue;
          }
          final digest = buffer.read(file,stat.size);
          if (force || units[target]?.digest != digest) {
            units[target] = _Unit(target,digest,buffer.decode());
            changed++;
          } else if (generation == 0) {
            cache.reused++;
          }
          stamps[target] = stamp;
          externalPaths[target] = real;
          seen.add(target);
          queue.add(target);
        } on Exception {
          skipped++;
        }
      }
    }
    externalCount = seen.where((p) => p.startsWith('package:')).length;
    mappingChanged = redirects.length != packageAliases.length ||
        redirects.entries.any((e) => packageAliases[e.key] != e.value);
    packageAliases = redirects;
    return changed;
  }
}
