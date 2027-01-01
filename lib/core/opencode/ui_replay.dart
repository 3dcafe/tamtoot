part of 'tools.dart';

/// Each saved run has independent bindings, including negative cases. Only
/// action locators may change. The assertion, expected value and input stay fixed.
class _UiReplay {
  _UiReplay(this.original);
  final Map<String, dynamic> original;
  final bindings = <Map<String, dynamic>>[];
  final scenarios = <List>[];
  int moves = 0;

  Map hints(int index) {
    final stored = original['bindings'];
    return stored is List && index < stored.length && stored[index] is Map
        ? stored[index] as Map
        : const {};
  }

  static Map<String, dynamic> capture(String title) {
    final raw = jsonDecode(title)['found'];
    if (raw is! Map) return {};
    return {
      for (final entry in raw.entries)
        if (entry.value is List &&
            entry.value.length == 3 &&
            entry.value.every((v) => v is String && v.length <= 64))
          entry.key as String: entry.value,
    };
  }

  void accept(List steps, String title) {
    bindings.add(capture(title));
    final moved = jsonDecode(title)['moved'];
    final replacements = <String, String>{};
    final result = <Map>[];
    for (var i = 0; i < steps.length; i++) {
      final step = steps[i] as Map;
      final selector = step['selector'] as String;
      final action = step['op'] == 'fill' || step['op'] == 'click';
      final next = moved is Map ? moved['$i'] : null;
      if (action &&
          next is String &&
          next.isNotEmpty &&
          next.length <= 128 &&
          hints(scenarios.length).containsKey('$i')) {
        replacements[selector] = next;
        moves++;
      }
      result.add({...step, 'selector': replacements[selector] ?? selector});
    }
    scenarios.add(result);
  }

  Map<String, dynamic> get updated => {
    ...original,
    'actions': scenarios.first,
    'negative': scenarios.skip(1).toList(),
    'bindings': bindings,
  };
}
