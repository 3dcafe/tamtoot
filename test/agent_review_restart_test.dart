import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/core/opencode/engine.dart';
import 'package:tamtoot/core/opencode/file_review.dart';
import 'package:tamtoot/core/opencode/session.dart';
import 'package:tamtoot/core/opencode/tools.dart';

void main() {
  late Directory root;
  late Directory privateStorage;
  late SessionStore store;
  late String id;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('agent-review-project-');
    privateStorage = await Directory.systemTemp.createTemp(
      'agent-review-store-',
    );
    final previous = AgentFileReview.storagePath;
    AgentFileReview.storagePath = privateStorage.path;
    addTearDown(() async {
      OpencodeEngine.restart(root.path);
      AgentFileReview.storagePath = previous;
      await root.delete(recursive: true);
      await privateStorage.delete(recursive: true);
    });
    store = SessionStore(root.path);
    id = (await store.create()).id;
  });

  Future<OpencodeEngine> restart() async {
    OpencodeEngine.restart(root.path);
    final engine = OpencodeEngine.forProject(root.path);
    await engine.sessions();
    return engine;
  }

  test('checkpoint rewinds an intermediate step after restart', () async {
    final file = File('${root.path}/step.txt');
    final review = store.fileReview;
    for (final v in ['one', 'two', 'three']) {
      final before = file.existsSync() ? file.readAsBytesSync() : null;
      await file.writeAsString(v);
      review.record(id, file, before, utf8.encode(v));
    }
    await review.flush();
    final engine = await restart();
    final steps = engine.checkpoints(id);
    expect(steps, hasLength(3));
    engine.restoreCheckpoint(id, steps[1]);
    expect(file.readAsStringSync(), 'one');
    await engine.saveReview();
    final restored = await restart();
    expect(restored.checkpoints(id), hasLength(1));
    expect(utf8.decode(restored.pendingFiles(id)['step.txt']!.after!), 'one');
    restored.restoreCheckpoint(id, restored.checkpoints(id).single);
    expect(file.existsSync(), isFalse);
    expect(restored.pendingCount(id), 0);
  });

  test('shell checkpoint preflights every file before rollback', () async {
    final a = await File('${root.path}/a.txt').writeAsString('before');
    final b = File('${root.path}/b.txt');
    final finish = await store.fileReview.startCommand(id);
    await a.writeAsString('after');
    await b.writeAsString('created');
    await finish();
    final engine = await restart();
    final step = engine.checkpoints(id).single;
    expect(step.changes, hasLength(2));
    await b.writeAsString('human');
    expect(() => engine.restoreCheckpoint(id, step), throwsStateError);
    expect(a.readAsStringSync(), 'after');
    expect(b.readAsStringSync(), 'human');
    await b.writeAsString('created');
    engine.restoreCheckpoint(id, step);
    expect(a.readAsStringSync(), 'before');
    expect(b.existsSync(), isFalse);
  });

  test('review survives restart and restores only pre-agent bytes', () async {
    final original = [239, 187, 191, ...utf8.encode('Привет\r\n')];
    final file = await File('${root.path}/my file.txt').writeAsBytes(original);
    final append = defaultTools().singleWhere((t) => t.name == 'append');
    for (final text in ['first', 'second']) {
      await append.execute(
        {'path': 'my file.txt', 'content': text},
        ToolContext(
          root: root.path,
          sessionId: id,
          callId: text,
          fileReview: store.fileReview,
        ),
      );
    }
    await store.fileReview.flush();
    final engine = await restart();
    expect(engine.durableReview, isTrue);
    final change = engine.pendingFiles(id).values.single;
    expect(change.before, orderedEquals(original));
    expect(engine.decideFile(id, change, reject: true), isTrue);
    await engine.saveReview();
    expect(await file.readAsBytes(), orderedEquals(original));
    expect((await restart()).pendingCount(id), 0);
  });

  test(
    'command changes can be reviewed separately after a nonzero exit',
    () async {
      final a = await File('${root.path}/a.txt').writeAsString('mine');
      final b = await File('${root.path}/b.txt').writeAsString('previous');
      final finish = await store.fileReview.startCommand(id);
      final shell = defaultTools().singleWhere((t) => t.name == 'shell');
      await shell.execute({
        'command': Platform.isWindows
            ? 'echo agent>a.txt & del b.txt & echo created>c.txt & exit /b 1'
            : 'echo agent > a.txt; rm b.txt; echo created > c.txt; exit 1',
      }, ToolContext(root: root.path, sessionId: id, callId: 'shell'));
      await finish();
      final engine = await restart();
      final changes = engine.pendingFiles(id);
      expect(changes.keys, unorderedEquals(['a.txt', 'b.txt', 'c.txt']));
      expect(changes.values.every((change) => change.shell), isTrue);
      await a.writeAsString('later user edit');
      expect(
        () => engine.decideFile(id, changes['a.txt']!, reject: true),
        throwsStateError,
      );
      expect(await a.readAsString(), 'later user edit');
      expect(engine.decideFile(id, changes['b.txt']!, reject: true), isTrue);
      expect(await b.readAsString(), 'previous');
      expect(engine.decideFile(id, changes['c.txt']!, reject: false), isTrue);
      expect(await File('${root.path}/c.txt').exists(), isTrue);
      await engine.saveReview();
      expect((await restart()).pendingFiles(id).keys, ['a.txt']);
    },
  );
}
