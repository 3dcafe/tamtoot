part of 'tools.dart';

/// Only completed, interactive checks are baselines. Never load recipes from
/// the workspace or accept JavaScript as a saved action.
class _UiMemory {
  _UiMemory(this.context);
  final ToolContext context;
  static Future<void> _writes = Future.value();
  File? _file;
  bool _loaded = false;
  final _items = <Map<String, dynamic>>[];
  final _dirty = <String>{};
  bool unavailable = false;

  Iterable<String> get pages => _items.map((e) => e['page'] as String);
  void changed(String page) => _dirty.add(page);
  List<Map<String, dynamic>> pending(String page) => _dirty.contains(page)
      ? _items.where((e) => e['page'] == page).toList()
      : [];
  void verified(String page) => _dirty.remove(page);

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final storage = AgentFileReview.storagePath;
      if (storage == null) {
        unavailable = true;
        return;
      }
      final root = await Directory(context.root).resolveSymbolicLinks();
      final dir = await Directory(
        '$storage/ui-checks-v1',
      ).create(recursive: true);
      if (Directory(
        await dir.resolveSymbolicLinks(),
      ).uri.toString().startsWith(Directory(root).uri.toString())) {
        unavailable = true;
        return;
      }
      final file = File(
        '${dir.path}/${sha256.convert(utf8.encode(root))}.json',
      );
      _items.addAll(await _read(file));
      _file = file;
    } catch (_) {
      unavailable = true;
    }
  }

  Future<List<Map<String, dynamic>>> _read(File file) async {
    if (!await file.exists()) return [];
    if (await file.length() > 524288) throw const FormatException();
    final entries = jsonDecode(await file.readAsString()) as List;
    return [
      for (final item in entries.take(18))
        if (item is Map<String, dynamic> &&
            item['page'] is String &&
            context.resolve(item['page']).inside &&
            item['page'].endsWith('.html') &&
            item['width'] is int &&
            item['width'] >= 240 &&
            item['width'] <= 2560 &&
            item['actions'] is List &&
            item['actions'].isNotEmpty &&
            item['negative'] is List &&
            item['negative'].length <= 3 &&
            item['selectors'] is List &&
            _valid(item))
          item,
    ];
  }

  bool _valid(Map<String, dynamic> item) {
    try {
      final selectors = item['selectors'] as List;
      if (selectors.length > 30 ||
          selectors.any((s) => s is! String || s.length > 128)) {
        return false;
      }
      for (final steps in [item['actions'], ...item['negative'] as List]) {
        if (steps is! List ||
            steps.isEmpty ||
            _actionScript(steps, true) == '[]') {
          return false;
        }
      }
      return true;
    } on ToolFailure {
      return false;
    }
  }

  static final _private = RegExp(
    r'password|passwd|secret|access.token|api.key|bearer |парол|секрет|токен|\b\d{13,19}\b|[\w.+-]+@(?!example\.(?:com|org|net)\b)[\w.-]+',
    caseSensitive: false,
  );

  void _insert(List<Map<String, dynamic>> items, Map<String, dynamic> recipe) {
    final encoded = jsonEncode(recipe);
    items.removeWhere((e) => jsonEncode(e) == encoded);
    items.insert(0, recipe);
    var count = 0;
    items.removeWhere((e) => e['page'] == recipe['page'] && ++count > 3);
    if (items.length > 18) items.removeRange(18, items.length);
  }

  Future<String> save(
    Map<String, dynamic> recipe, {
    Map<String, dynamic>? replacing,
  }) async {
    final data = jsonEncode(recipe);
    if (_private.hasMatch(data) || utf8.encode(data).length > 24576) {
      return 'Not saved: sensitive or large input.';
    }
    if (replacing != null) _items.remove(replacing);
    _insert(_items, recipe);
    final file = _file;
    if (file == null) return 'Scenario kept for this turn only.';
    // Merge concurrent chats before replacing the project journal atomically.
    await (_writes = _writes.then((_) async {
      try {
        final items = await _read(file);
        if (replacing != null) {
          items.removeWhere(
            (item) => jsonEncode(item) == jsonEncode(replacing),
          );
        }
        _insert(items, recipe);
        final temp = File('${file.path}.tmp');
        await temp.writeAsString(jsonEncode(items), flush: true);
        await temp.rename(file.path);
      } catch (_) {
        unavailable = true;
      }
    }));
    return unavailable
        ? 'Scenario storage unavailable.'
        : 'Scenario saved locally.';
  }
}
