part of 'tools.dart';

/// Turn-local checks. Never run shell commands or an unrelated project page.
class AndroidWebReview {
  AndroidWebReview(this.context);
  final ToolContext context;
  late final _memory = _UiMemory(context);
  final _pages = <String, Map<String, dynamic>>{};
  final _pending = <String>{};
  final _attempts = <String, int>{};
  final _failures = <String, String>{};
  final _locked = <String>{};
  final _untried = <String>{};
  bool get needsInteraction => _failures.isEmpty && _untried.isNotEmpty;
  int _runs = 0;
  bool nudged = false;

  static bool allowed(String task) =>
      _hostAndroid &&
      androidPageCheck != null &&
      !RegExp(
        r'не\s+(?:надо\s+|нужно\s+)?(?:запуск|выполня|проверя|тестир)|без\s+(?:тест|запуск|провер)|(?:do not|don.t|never|skip|no)\s+(?:run|execut|test|check|verif)',
        caseSensitive: false,
      ).hasMatch(task);

  void retry(Map<String, dynamic> args) {
    final page = context.resolve(args['path'] as String);
    if (!page.inside) throw const ToolFailure('Page outside project.');
    _schedule(page.absolute);
    _pages[page.absolute] = args;
    _locked.add(page.absolute);
  }

  Map<String, dynamic>? next() {
    if (_runs >= 6) return null;
    for (final page in _pending) {
      if ((_attempts[page] ?? 0) < 3) return _pages[page];
    }
    return null;
  }

  String get issue {
    if (_failures.isNotEmpty) return _failures.values.first;
    if (needsInteraction) {
      return 'Interaction or validation still unverified: ${_untried.first}';
    }
    if (_pending.isNotEmpty) {
      return 'Page check budget exhausted. Unverified: ${_pending.first}';
    }
    return '';
  }

  Future<void> changed(String path) async {
    if (path.endsWith('.html')) {
      _schedule(path);
      return;
    }
    if (!path.endsWith('.js') && !path.endsWith('.css')) return;
    await _memory.load();
    final asset = File(context.resolve(path).absolute);
    final candidates = {
      ..._pages.keys,
      ..._memory.pages,
      '${asset.parent.path}/index.html',
      '${asset.parent.parent.path}/index.html',
      context.resolve('index.html').absolute,
    };
    for (final candidate in candidates) {
      context.checkActive();
      final resolved = context.resolve(candidate);
      if (!resolved.inside) continue;
      final file = File(resolved.absolute);
      try {
        await _checkExistingFile(context, file, candidate);
        if (await file.length() > 524288) continue;
        final doc = html.parse(await file.readAsString());
        for (final el in doc.querySelectorAll(
          'script[src],link[rel=stylesheet]',
        )) {
          final ref = el.attributes['src'] ?? el.attributes['href'];
          if (ref != null &&
              context.resolve('${file.parent.path}/$ref').absolute ==
                  asset.path) {
            _schedule(resolved.absolute);
            break;
          }
        }
      } on ToolFailure {
        continue;
      } on FileSystemException {
        continue;
      } on FormatException {
        continue;
      }
    }
  }

  void _schedule(String path) {
    final key = context.resolve(path).absolute;
    _pages.putIfAbsent(key, () => {'path': path, 'width': 390});
    _pending.add(key);
    _memory.changed(key);
  }

  void record(
    Map<String, dynamic> args,
    String output, {
    required bool passed,
    required bool controlsFound,
  }) {
    final path = args['path'] ?? 'index.html';
    if (path is! String) return;
    final key = context.resolve(path).absolute;
    if (!_pages.containsKey(key)) {
      if (!context.resolve(path).inside ||
          !(output.startsWith('PASS Android WebView ') ||
              output.startsWith('FAIL Android WebView '))) {
        return;
      }
      _pages[key] = args;
    }
    // A passing result from another viewport or weaker selector list cannot
    // retire a failed check. Retain the original arguments for the retry.
    final previous = _pages[key]!;
    final priorActions = previous['actions'];
    _runs++;
    _attempts.update(key, (n) => n + 1, ifAbsent: () => 1);
    if (!passed && !output.startsWith('FAIL ')) {
      // Invalid arguments, unavailable renderer or missing local resource.
      // Keep the mobile defaults so the next attempt can use corrected input.
      _pending.remove(key);
      _failures[key] = '$path: page check unavailable. See tool output.';
      return;
    }
    final nextActions = args['actions'];
    if (passed &&
        priorActions is List &&
        priorActions.isNotEmpty &&
        (nextActions is! List || nextActions.isEmpty)) {
      return;
    }
    if (_locked.contains(key) &&
        ((previous['width'] ?? 390) != (args['width'] ?? 390) ||
            _actionScript(priorActions, true) !=
                _actionScript(args['actions'], true) ||
            _actionScript(previous['invalidActions'], true) !=
                _actionScript(args['invalidActions'], true) ||
            jsonEncode(previous['selectors'] ?? []) !=
                jsonEncode(args['selectors'] ?? []))) {
      return;
    }
    _pages[key] = args;
    _pending.remove(key);
    if (passed && controlsFound) {
      _untried.add(key);
      _locked.remove(key);
      _failures.remove(key);
      return;
    }
    _untried.remove(key);
    if (passed) {
      _locked.remove(key);
      _failures.remove(key);
    } else {
      _locked.add(key);
      _failures[key] =
          '$path: ${output.substring(0, math.min(500, output.length))}';
    }
    nudged = false;
  }
}
