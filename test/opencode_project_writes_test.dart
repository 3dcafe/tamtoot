import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/core/opencode/engine.dart';

void main() {
  test('project write check succeeds twice and removes only its probe', () async {
    final root = await Directory.systemTemp.createTemp('tamtoot-project-');
    final path = '${root.path}${Platform.pathSeparator}';
    addTearDown(() async {
      OpencodeEngine.restart(path);
      await root.delete(recursive: true);
    });
    final engine = OpencodeEngine.forProject(path);
    expect(await engine.checkProjectWrites(), isNull);
    expect(await root.list().toList(), isEmpty);

    final original = await File('${path}probe.txt').writeAsString('user data');
    expect(await engine.checkProjectWrites(), isNull);
    expect(await original.readAsString(), 'user data');
    expect(await root.list().toList(), hasLength(1));
  });
}
