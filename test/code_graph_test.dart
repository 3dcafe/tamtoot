import 'package:flutter_test/flutter_test.dart';

import '../tool/check_code_graph.dart' as checks;

void main() {
  test('code graph call edges, freshness and Tamtoot self-check', checks.main);
}
