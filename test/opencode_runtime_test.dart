// Focused regressions; no real model required. Live smoke: tool/agent_readme_diagnostic.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/features/agent_entry.dart';
import 'package:tamtoot/features/agent_timeline.dart';
import 'package:tamtoot/core/opencode/config.dart';
import 'package:tamtoot/core/opencode/llm.dart';
import 'package:tamtoot/core/opencode/message.dart';
import 'package:tamtoot/core/opencode/runner.dart';
import 'package:tamtoot/core/opencode/session.dart';
import 'package:tamtoot/core/opencode/tools.dart';

class LateClient extends LlmClient {
  final events = StreamController<LlmEvent>();
  @override
  Stream<LlmEvent> stream(LlmRequest request) => events.stream;
}

class ScriptClient extends LlmClient {
  ScriptClient(this.respond, {this.failFirstStream});
  final LlmException? failFirstStream;
  final List<LlmEvent> Function(LlmRequest) respond;
  final requests = <LlmRequest>[];
  @override
  Stream<LlmEvent> stream(LlmRequest request) async* {
    requests.add(request);
    yield* Stream.fromIterable(respond(request));
    if (requests.length == 1 && failFirstStream != null) throw failFirstStream!;
  }
}

void main() {
  late Directory root;
  late SessionStore store;
  late AgentSession session;
  late OpencodeConfig config;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('agent-runtime-');
    store = SessionStore(root.path);
    session = await store.create();
    config = OpencodeConfig(
      selectedModel: 'ollama/test',
      providers: {
        'ollama': ProviderConfig(
          id: 'ollama',
          type: 'ollama',
          baseURL: 'http://localhost',
        ),
      },
    );
  });
  tearDown(() => root.delete(recursive: true));

  Future<ToolContext> current(
    String path, {
    bool preserve = false,
    String callId = 'e',
  }) async {
    final read = await defaultTools()
        .singleWhere((tool) => tool.name == 'read')
        .execute(
          {'path': path},
          ToolContext(root: root.path, sessionId: 's', callId: 'read-$callId'),
        );
    final window = read.metadata['readWindow'];
    return ToolContext(
      root: root.path,
      sessionId: 's',
      callId: callId,
      preserveExisting: preserve,
      lastRead: window is ReadWindow ? window : null,
    );
  }

  test(
    'global settings use app support and retain project overrides',
    () async {
      final previous = OpencodeConfig.settingsDirectory;
      addTearDown(() {
        OpencodeConfig.settingsDirectory = previous;
      });
      final support = Directory('${root.path}/app support');
      OpencodeConfig.settingsDirectory = () async => support;
      await config.saveGlobal();
      expect(
        await File('${support.path}/.tamtoot/opencode.json').exists(),
        isTrue,
      );
      expect((await OpencodeConfig.loadGlobal()).selectedModel, 'ollama/test');
      await OpencodeConfig(selectedModel: 'ollama/local').save(root.path);
      expect(
        (await OpencodeConfig.load(root.path)).selectedModel,
        'ollama/local',
      );
      expect((await OpencodeConfig.loadGlobal()).selectedModel, 'ollama/test');
      await OpencodeConfig(
        selectedModel: 'ollama/test',
        nativeTools: true,
      ).saveGlobal();
      expect((await OpencodeConfig.loadGlobal()).nativeTools, isTrue);
    },
  );

  Future<void> run(
    SessionRunner runner,
    String task, {
    AgentMode mode = AgentMode.agent,
  }) async {
    await runner.prompt(session, task, mode: mode);
    await Future<void>(() async {
      while (runner.isBusy(session.id)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }).timeout(const Duration(seconds: 5));
  }

  List<LlmEvent> invoke(int n, String name, Map<String, dynamic> args) => [
    LlmToolCallEvent(LlmToolCall(id: 'call-$n', name: name, arguments: args)),
    LlmFinish('tool-calls'),
  ];

  Future<void> scripted(ScriptClient client, String task) => run(
    SessionRunner(
      root: root.path,
      store: store,
      config: config,
      client: client,
    ),
    task,
  );

  test(
    'an alternating inspection cycle changes strategy and makes progress',
    () async {
      late ScriptClient client;
      client = ScriptClient((request) {
        final n = client.requests.length;
        if (n <= 4) {
          return invoke(n, 'glob', {'pattern': n.isOdd ? '*.txt' : '*.js'});
        }
        if (n == 5) {
          return invoke(n, 'write', {'path': 'demo.js', 'content': 'ok'});
        }
        return [LlmTextDelta('done'), LlmFinish('stop')];
      });
      await scripted(client, 'Implement a demo');
      expect(
        client.requests[4].messages.last.text,
        contains('inspection cycle'),
      );
      expect(await File('${root.path}/demo.js').readAsString(), 'ok');
    },
  );

  test('resume restores plan from disk but new tasks omit it', () async {
    late ScriptClient client;
    client = ScriptClient((request) {
      final n = client.requests.length;
      if (n == 1) {
        return invoke(n, 'update_plan', {
          'plan': [
            {'step': 'first unique step', 'status': 'completed'},
            {'step': 'next unique step', 'status': 'pending'},
          ],
        });
      }
      return [LlmTextDelta('ok'), LlmFinish('stop')];
    });
    await scripted(client, 'Prepare a report');
    store = SessionStore(root.path);
    session = (await store.get(session.id))!;
    await scripted(client, 'Продолжай');
    final reminder = client.requests.last.messages.last.text;
    expect(reminder, contains('Prepare a report'));
    expect(reminder, contains('[completed] first unique step'));
    expect(reminder, contains('[pending] next unique step'));
    await scripted(client, 'Another topic');
    expect(client.requests.last.messages.last.text, 'Another topic');
  });

  test('small contexts get smaller complete file pages', () async {
    await File('${root.path}/large.txt').writeAsString('abcdefghij\n' * 1800);
    final sizes = <int>[];
    for (final tokens in [8192, 32768]) {
      config = OpencodeConfig(
        selectedModel: 'ollama/test',
        providers: {
          'ollama': ProviderConfig(
            id: 'ollama',
            type: 'ollama',
            baseURL: 'http://localhost',
            contextTokens: tokens,
          ),
        },
      );
      late ScriptClient client;
      client = ScriptClient((request) {
        if (client.requests.length == 1) {
          return invoke(1, 'read', {'path': 'large.txt'});
        }
        return [LlmTextDelta('ok'), LlmFinish('stop')];
      });
      await scripted(client, 'Inspect text');
      final page = client.requests[1].messages.last.text;
      expect(page, contains('Continue reading with offset'));
      sizes.add(page.length);
    }
    expect(sizes.first, lessThanOrEqualTo(8192));
    expect(sizes.last, greaterThan(sizes.first));
  });

  test('syntax diagnostics work offline and clear after repair', () async {
    final write = defaultTools().singleWhere((t) => t.name == 'write');
    for (final (path, bad, good) in [
      ('a.json', '{"a":}', '{"a":1}'),
      ('a.dart', 'void main( {', 'void main() {}'),
    ]) {
      final ctx = ToolContext(root: root.path, sessionId: 's', callId: path);
      final result = await write.execute({'path': path, 'content': bad}, ctx);
      expect(result.metadata['sourceErrors'], isTrue);
      final repaired = await write.execute({
        'path': path,
        'content': good,
      }, await current(path));
      expect(repaired.metadata['sourceErrors'], isNull);
      expect(await File('${root.path}/$path').readAsString(), good);
    }
  });

  test('a second write cannot hide an unresolved syntax error', () async {
    late ScriptClient client;
    client = ScriptClient((request) {
      final n = client.requests.length;
      if (n == 1) {
        return invoke(n, 'write', {'path': 'bad.json', 'content': '{'});
      }
      if (n == 2) {
        return invoke(n, 'write', {'path': 'ok.txt', 'content': 'ok'});
      }
      if (n == 4) {
        return invoke(n, 'write', {'path': 'bad.json', 'content': '{}'});
      }
      return [LlmTextDelta('done'), LlmFinish('stop')];
    });
    await scripted(client, 'Implement the sample');
    expect(client.requests[3].messages.last.text, contains('bad.json'));
    expect(await File('${root.path}/bad.json').readAsString(), '{}');
    expect(session.messages.last.diagnostic, isFalse);
  });

  test('verification rejects bytes changed before readback', () async {
    final file = await File('${root.path}/demo.txt').writeAsString('manual');
    final ctx = ToolContext(root: root.path, sessionId: 's', callId: 'check');
    await expectLater(
      ctx.verifyWrite(file, null, utf8.encode('agent')),
      throwsA(
        isA<ToolFailure>().having((e) => e.needsFreshRead, 'refresh', isTrue),
      ),
    );
    expect(await file.readAsString(), 'manual');
  });

  test('chat shows the tool number, failure and cancellation', () {
    final message = ChatMessage(
      id: 'a',
      role: 'assistant',
      parts: [
        ToolPart(
          callId: 'r',
          tool: 'read',
          state: ToolState(status: 'completed'),
        ),
        ToolPart(
          callId: 'w',
          tool: 'write',
          state: ToolState(
            status: 'error',
            input: {'path': 'demo.js'},
            error: 'failed',
          ),
        ),
      ],
    );
    expect(
      agentActivity([parseAgentEntry(message.toJson(), null)]),
      '#2 · Failed · write · demo.js',
    );
    message.finish = 'aborted';
    expect(
      parseAgentEntry(message.toJson(), null).blocks.last.text,
      contains('Stopped by user'),
    );
  });

  test(
    'project notes survive reopening and diff starts fresh per turn',
    () async {
      late ScriptClient client;
      client = ScriptClient((request) {
        final step = client.requests.length;
        final calls = <int, (String, Map<String, dynamic>)>{
          1: (
            'project_memory',
            {'key': 'ui', 'note': 'Keep the reset handler'},
          ),
          2: ('write', {'path': 'app.js', 'content': 'reset();'}),
          3: ('project_diff', {}),
          5: ('project_diff', {}),
          6: ('project_memory', {'key': 'ui', 'note': ''}),
        };
        if (step == 4) {
          expect(request.messages.last.text, contains('+reset();'));
        }
        if (step == 5) {
          expect(
            request.messages.last.text,
            contains('Keep the reset handler'),
          );
        }
        if (step == 6) {
          expect(request.messages.last.text, contains('No tracked changes'));
        }
        if (step == 8) {
          expect(
            request.messages.last.text,
            isNot(contains('Keep the reset handler')),
          );
        }
        final call = calls[step];
        if (call == null) return [LlmTextDelta('ok'), LlmFinish('stop')];
        return [
          LlmToolCallEvent(
            LlmToolCall(id: 'memory-$step', name: call.$1, arguments: call.$2),
          ),
          LlmFinish('tool-calls'),
        ];
      });
      for (final prompt in ['Save UI', 'Review', 'Done']) {
        await run(
          SessionRunner(
            root: root.path,
            store: store,
            config: config,
            client: client,
          ),
          prompt,
        );
        store = SessionStore(root.path);
        session = (await store.get(session.id))!;
      }
      expect(client.requests.length, 8);
    },
  );

  test('check_ui rejects outside pages and remote scripts', () async {
    final tool = defaultTools().singleWhere((t) => t.name == 'check_ui');
    final c = ToolContext(root: root.path, sessionId: 's', callId: 'a');
    await File(
      '${root.path}/index.html',
    ).writeAsString('<script src="https://invalid.example/a.js"></script>');
    for (final path in ['../page.html', 'index.html']) {
      await expectLater(
        tool.execute({'path': path}, c),
        throwsA(isA<ToolFailure>()),
      );
    }
  });

  test(
    'check_ui executes local JS and detects missing elements and errors',
    () async {
      final tool = defaultTools().singleWhere((t) => t.name == 'check_ui');
      final c = ToolContext(root: root.path, sessionId: 's', callId: 'a');
      await File(
        '${root.path}/index.html',
      ).writeAsString('<body><script src="app.js"></script></body>');
      final js = File('${root.path}/app.js');
      await js.writeAsString('document.body.id="good";');
      final args = {
        'selectors': ['#good'],
        'width': 360,
      };
      expect((await tool.execute(args, c)).content, startsWith('PASS'));
      await js.writeAsString('throw Error("broken");');
      final result = (await tool.execute(args, c)).content;
      expect(result, startsWith('FAIL'));
      expect(result, contains('#good'));
      expect(result, contains('broken'));
    },
    skip: Platform.environment['TAMTOOT_CHROME_TEST'] != '1',
  );

  test(
    'ten turns preserve earlier features and human edits after restart',
    () async {
      final file = File('${root.path}/app.js');
      final expected = <String>[];
      for (var turn = 1; turn <= 10; turn++) {
        if (turn == 5) {
          expected.add('// human edit');
          await file.writeAsString(expected.join('\n'));
          final id = session.id;
          store = SessionStore(root.path);
          session = (await store.get(id))!;
        }
        final feature = 'function feature$turn() {}';
        late ScriptClient client;
        client = ScriptClient((request) {
          final step = client.requests.length;
          List<LlmEvent> call(String name, Map<String, dynamic> input) => [
            LlmToolCallEvent(
              LlmToolCall(id: 'turn-$turn-$step', name: name, arguments: input),
            ),
            LlmFinish('tool-calls'),
          ];
          if (step == 1) {
            if (turn > 1) {
              expect(request.messages.last.text, contains('app.js'));
              expect(request.messages.expand((m) => m.toolCalls), isEmpty);
            }
            return call('write', {'path': './app.js', 'content': feature});
          }
          if (turn > 1 && step == 2) {
            expect(
              request.messages.reversed.elementAt(1).text,
              contains('Preserved'),
            );
            expect(file.readAsStringSync(), expected.join('\n'));
            expect(request.messages.last.toolName, 'read');
            expect(request.messages.last.text, contains(expected.last));
            if (turn.isEven) {
              return call('edit_lines', {
                'path': 'app.js',
                'startLine': expected.length,
                'endLine': expected.length,
                'content': '${expected.last}\n$feature',
              });
            }
            return call('append', {'path': 'app.js', 'content': feature});
          }
          return [LlmTextDelta('Готово'), LlmFinish('stop')];
        });
        await run(
          SessionRunner(
            root: root.path,
            store: store,
            config: config,
            client: client,
          ),
          'Добавь функцию $turn в файл app.js',
        );
        expected.add(feature);
        expect(await file.readAsString(), expected.join('\n'));
      }
      session = await store.create();
      final client = ScriptClient(
        (_) => [LlmTextDelta('hello'), LlmFinish('stop')],
      );
      await run(
        SessionRunner(
          root: root.path,
          store: store,
          config: config,
          client: client,
        ),
        'Привет',
      );
      expect(client.requests.single.messages.last.text, 'Привет');
    },
  );

  test(
    'a missed edit reads live code once and recovers with an exact anchor',
    () async {
      final file = File('${root.path}/app.js');
      late ScriptClient client;
      client = ScriptClient((request) {
        final step = client.requests.length;
        if (step == 2 || step == 5) {
          return [LlmTextDelta('Готово'), LlmFinish('stop')];
        }
        if (step == 4) {
          expect(request.messages.last.toolName, 'read');
          expect(request.messages.last.text, contains('human();'));
        }
        return [
          LlmToolCallEvent(
            LlmToolCall(
              id: 'miss-$step',
              name: step == 1 ? 'write' : 'edit',
              arguments: step == 1
                  ? {'path': 'app.js', 'content': 'init();'}
                  : {
                      'path': 'app.js',
                      'oldString': step == 3 ? 'missing();' : 'human();',
                      'newString': 'human();\nreset();',
                    },
            ),
          ),
          LlmFinish('tool-calls'),
        ];
      });
      final runner = SessionRunner(
        root: root.path,
        store: store,
        config: config,
        client: client,
      );
      await run(runner, 'Создай файл app.js');
      await file.writeAsString('init();\nhuman();');
      await run(runner, 'Добавь сброс в app.js');
      expect(await file.readAsString(), 'init();\nhuman();\nreset();');
      expect(client.requests, hasLength(5));
    },
  );

  test('assistant replies drop leaked thinking tags', () async {
    final client = ScriptClient(
      (_) => [LlmTextDelta('<think>plan</think>\nГотово.'), LlmFinish('stop')],
    );
    await run(
      SessionRunner(
        root: root.path,
        store: store,
        config: config,
        client: client,
      ),
      'Привет',
    );
    final reply = session.messages.last.parts
        .whereType<TextPart>()
        .map((p) => p.text)
        .join();
    expect(reply, 'Готово.');
    expect(reply, isNot(contains('think')));
  });

  test('assistant replies drop leaked harness reminders', () async {
    final client = ScriptClient(
      (_) => [
        LlmTextDelta(
          '<system-reminder>Follow the latest request.</system-reminder>\nГотово.',
        ),
        LlmFinish('stop'),
      ],
    );
    await run(
      SessionRunner(
        root: root.path,
        store: store,
        config: config,
        client: client,
      ),
      'Привет',
    );
    final reply = session.messages.last.parts
        .whereType<TextPart>()
        .map((p) => p.text)
        .join();
    expect(reply, 'Готово.');
    expect(reply, isNot(contains('system-reminder')));
  });

  test(
    'explicit read loads current session files before asking the model',
    () async {
      late ScriptClient client;
      client = ScriptClient((request) {
        if (client.requests.length == 1) {
          return [
            for (final name in ['index.html', 'app.js'])
              LlmToolCallEvent(
                LlmToolCall(
                  id: name,
                  name: 'write',
                  arguments: {'path': name, 'content': 'old'},
                ),
              ),
            LlmFinish('tool-calls'),
          ];
        }
        return [LlmTextDelta('Готово'), LlmFinish('stop')];
      });
      final runner = SessionRunner(
        root: root.path,
        store: store,
        config: config,
        client: client,
      );
      await run(runner, 'Создай файлы');
      await File('${root.path}/app.js').writeAsString('fresh code');
      await run(runner, 'Прочитай index.html и app.js. Как они связаны?');
      final results = client.requests.last.messages.where(
        (m) => m.role == 'tool',
      );
      expect(results.map((m) => m.toolName), ['read', 'read']);
      expect(results.last.text, contains('fresh code'));
      await run(runner, 'Прочитай app.js', mode: AgentMode.chat);
      expect(client.requests.last.messages.last.text, 'Прочитай app.js');
    },
  );

  test(
    'nested edit restores uniform indentation and rejects ambiguity',
    () async {
      final file = File('${root.path}/app.js');
      const before = '  function draw() {\r\n    shelf();\r\n  }';
      const after = '  function draw() {\r\n    shelf();\r\n    door();\r\n  }';
      const input = {
        'path': 'app.js',
        'oldString': 'function draw() {\n  shelf();\n}',
        'newString': 'function draw() {\n  shelf();\n  door();\n}',
      };
      final edit = defaultTools().singleWhere((tool) => tool.name == 'edit');
      await file.writeAsString('start();\r\n$before\r\nend();');
      await edit.execute(input, await current('app.js', callId: 'c'));
      expect(await file.readAsString(), 'start();\r\n$after\r\nend();');
      await file.writeAsString('$before\r\n$before');
      await expectLater(
        edit.execute(input, await current('app.js', callId: 'dup')),
        throwsA(isA<ToolFailure>()),
      );
      expect(await file.readAsString(), '$before\r\n$before');
    },
  );

  test('whole-file edit cannot bypass protection for earlier work', () async {
    const source = 'body {}\nmain {}';
    final file = await File(
      '${root.path}/style.css',
    ).writeAsString('$source\n');
    final tools = {for (final t in defaultTools()) t.name: t};
    final result = await tools['read']!.execute({
      'path': 'style.css',
    }, ToolContext(root: root.path, sessionId: 's', callId: 'r'));
    final context = ToolContext(
      root: root.path,
      sessionId: 's',
      callId: 'e',
      preserveExisting: true,
      lastRead: result.metadata['readWindow'] as ReadWindow,
    );
    await expectLater(
      tools['edit']!.execute({
        'path': 'style.css',
        'oldString': source,
        'newString': 'button {}',
      }, context),
      throwsA(isA<ToolFailure>()),
    );
    await expectLater(
      tools['edit_lines']!.execute({
        'path': 'style.css',
        'startLine': 1,
        'endLine': 2,
        'content': 'button {}',
      }, context),
      throwsA(isA<ToolFailure>()),
    );
    expect(await file.readAsString(), '$source\n');
    await tools['edit']!.execute({
      'path': 'style.css',
      'oldString': 'main {}',
      'newString': 'main { color: red }',
    }, context);
    expect(await file.readAsString(), 'body {}\nmain { color: red }\n');
  });

  test(
    'edit_lines only accepts fresh visible lines and preserves BOM and CRLF',
    () async {
      final file = File('${root.path}/app.js');
      await file.writeAsString('\uFEFFa\r\nb\r\nc');
      final read = defaultTools().singleWhere((t) => t.name == 'read');
      final edit = defaultTools().singleWhere((t) => t.name == 'edit_lines');
      final result = await read.execute({
        'path': 'app.js',
        'offset': 2,
        'limit': 1,
      }, ToolContext(root: root.path, sessionId: 's', callId: 'r'));
      final context = ToolContext(
        root: root.path,
        sessionId: 's',
        callId: 'e',
        lastRead: result.metadata['readWindow'] as ReadWindow,
      );
      const input = {
        'path': 'app.js',
        'startLine': 2,
        'endLine': 2,
        'content': 'x\ny',
      };
      await expectLater(
        edit.execute({...input, 'startLine': 1}, context),
        throwsA(isA<ToolFailure>()),
      );
      await edit.execute(input, context);
      expect(await file.readAsBytes(), [
        239,
        187,
        191,
        ...'a\r\nx\r\ny\r\nc'.codeUnits,
      ]);
      await file.writeAsString('a\r\nmanual\r\nc');
      await expectLater(
        edit.execute(input, context),
        throwsA(isA<ToolFailure>()),
      );
      expect(await file.readAsString(), 'a\r\nmanual\r\nc');
    },
  );

  test('relative project roots resolve against the process cwd', () async {
    final relativeRoot = 'build/agent-relative-root';
    final dir = Directory(relativeRoot);
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    await File('$relativeRoot/hello.txt').writeAsString('ok');
    final context = ToolContext(
      root: relativeRoot,
      sessionId: 's',
      callId: 'rel',
    );
    final read = defaultTools().singleWhere((tool) => tool.name == 'read');
    final glob = defaultTools().singleWhere((tool) => tool.name == 'glob');
    final listed = await read.execute({'path': 'hello.txt'}, context);
    expect(listed.content, contains('ok'));
    final found = await glob.execute({'pattern': '*.txt'}, context);
    expect(found.content, contains('hello.txt'));
    expect(context.resolve('hello.txt').absolute, startsWith('/'));
    expect(context.resolve('hello.txt').inside, isTrue);
  });

  test(
    'edit matches a line when the model uses different indentation',
    () async {
      final file = File('${root.path}/Program.cs');
      await file.writeAsString(
        '\t\tvar notes = new List<Note>();\napp.Run();\n',
      );
      final edit = defaultTools().singleWhere((tool) => tool.name == 'edit');
      await edit.execute({
        'path': 'Program.cs',
        'oldString': '    var notes = new List<Note>();',
        'newString': '    var notes = NoteStorage.LoadNotes();',
      }, await current('Program.cs'));
      expect(await file.readAsString(), contains('NoteStorage.LoadNotes()'));
    },
  );

  test(
    'replaceAll rejects newline anchors and failed edits show the file',
    () async {
      final file = File('${root.path}/notes.cs');
      await file.writeAsString('one\ntwo\nthree\n');
      final edit = defaultTools().singleWhere((tool) => tool.name == 'edit');
      await expectLater(
        edit.execute({
          'path': 'notes.cs',
          'oldString': '\n',
          'newString': '\nNOTE\n',
          'replaceAll': true,
        }, await current('notes.cs')),
        throwsA(isA<ToolFailure>()),
      );
      expect(await file.readAsString(), 'one\ntwo\nthree\n');
      try {
        await edit.execute({
          'path': 'notes.cs',
          'oldString': 'missing fragment',
          'newString': 'two',
        }, await current('notes.cs'));
        fail('expected a missing-fragment error');
      } on ToolFailure catch (error) {
        expect(error.message, contains('Current contents of notes.cs'));
        expect(error.message, contains('two'));
      }
    },
  );

  test(
    'large reads expose complete editable pages and protect unseen lines',
    () async {
      final tools = {for (final t in defaultTools()) t.name: t};
      final file = File('${root.path}/large.txt');
      final lines = List.generate(600, (i) => '$i ${'я' * 100}');
      await file.writeAsString(lines.join('\n'));
      final page = await tools['read']!.execute({
        'path': 'large.txt',
      }, ToolContext(root: root.path, sessionId: 's', callId: 'read'));
      final window = page.metadata['readWindow'] as ReadWindow;
      expect(window.end, inInclusiveRange(1, lines.length - 1));
      expect(page.content.length, lessThanOrEqualTo(24000));
      expect(page.content, contains(lines[window.end - 1]));
      expect(page.content, contains('offset: ${window.end + 1}'));
      final ctx = ToolContext(
        root: root.path,
        sessionId: 's',
        callId: 'change',
        lastRead: window,
      );
      await expectLater(
        tools['write']!.execute({'path': 'large.txt', 'content': 'oops'}, ctx),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.message,
            'message',
            contains('partial read'),
          ),
        ),
      );
      await tools['edit_lines']!.execute({
        'path': 'large.txt',
        'startLine': window.end,
        'endLine': window.end,
        'content': 'updated',
      }, ctx);
      lines[window.end - 1] = 'updated';
      expect(await file.readAsLines(), lines);
    },
  );

  test('a previously tracked empty file can be filled after reading', () async {
    final file = await File('${root.path}/empty.txt').create();
    final write = defaultTools().singleWhere((tool) => tool.name == 'write');
    await write.execute({
      'path': 'empty.txt',
      'content': 'first',
    }, await current('empty.txt', preserve: true));
    expect(await file.readAsString(), 'first');
  });

  test('edit_lines refreshes the requested range beyond line 200', () async {
    final file = File('${root.path}/notes.txt');
    final lines = List.generate(510, (i) => 'row ${i + 1}');
    await file.writeAsString(lines.join('\n'));
    late ScriptClient client;
    client = ScriptClient((request) {
      final step = client.requests.length;
      if (step > 2) return [LlmTextDelta('ok'), LlmFinish('stop')];
      return [
        LlmToolCallEvent(
          LlmToolCall(
            id: 'range-$step',
            name: 'edit_lines',
            arguments: {
              'path': 'notes.txt',
              'startLine': 500,
              'endLine': 500,
              'content': 'changed',
            },
          ),
        ),
        LlmFinish('tool-calls'),
      ];
    });
    await run(
      SessionRunner(
        root: root.path,
        store: store,
        config: config,
        client: client,
      ),
      'Update the notes',
    );
    expect(client.requests[1].messages.last.text, contains('row 500'));
    lines[499] = 'changed';
    expect(await file.readAsLines(), lines);
  });

  for (final concurrent in [false, true]) {
    test(
      'write refreshes previous work and protects concurrent edits: $concurrent',
      () async {
        final file = File('${root.path}/app.js');
        late ScriptClient client;
        final results = <String>[];
        client = ScriptClient((request) {
          final step = client.requests.length;
          results.add(request.messages.last.text);
          if (step == 2 || step >= (concurrent ? 7 : 5)) {
            return [LlmTextDelta('ok'), LlmFinish('stop')];
          }
          final read = concurrent && step == 3;
          if (concurrent && step == 4) file.writeAsStringSync('manual();');
          return [
            LlmToolCallEvent(
              LlmToolCall(
                id: 'refresh-$step',
                name: read ? 'read' : 'write',
                arguments: {
                  'path': 'app.js',
                  if (!read)
                    'content': step == 1
                        ? 'original();'
                        : concurrent && step == 6
                        ? 'manual(); updated();'
                        : 'original(); updated();',
                },
              ),
            ),
            LlmFinish('tool-calls'),
          ];
        });
        for (final task in ['Implement the script', 'Extend the script']) {
          await run(
            SessionRunner(
              root: root.path,
              store: store,
              config: config,
              client: client,
            ),
            task,
          );
        }
        expect(
          results[concurrent ? 4 : 3],
          contains(concurrent ? 'manual();' : 'original();'),
        );
        if (concurrent) expect(results[5], contains('predates'));
        expect(
          await file.readAsString(),
          concurrent ? 'manual(); updated();' : 'original(); updated();',
        );
      },
    );
  }

  test(
    'write can repair a previously modified file after a fresh read',
    () async {
      final file = File('${root.path}/app.js');
      await file.writeAsString('broken\n');
      final tools = {for (final t in defaultTools()) t.name: t};
      final read = await tools['read']!.execute({
        'path': 'app.js',
      }, ToolContext(root: root.path, sessionId: 's', callId: 'r'));
      await tools['write']!.execute(
        {'path': 'app.js', 'content': 'fixed\n'},
        ToolContext(
          root: root.path,
          sessionId: 's',
          callId: 'w',
          preserveExisting: true,
          lastRead: read.metadata['readWindow'] as ReadWindow,
        ),
      );
      expect(await file.readAsString(), 'fixed\n');
    },
  );

  test(
    'edit preserves an existing HTTP route on a previously modified file',
    () async {
      final file = File('${root.path}/Program.cs');
      await file.writeAsString(
        'app.MapGet("/health", () => Results.Ok());\napp.Run();\n',
      );
      final tools = {for (final t in defaultTools()) t.name: t};
      await tools['edit']!.execute({
        'path': 'Program.cs',
        'oldString': 'app.MapGet("/health", () => Results.Ok());',
        'newString': 'app.MapPost("/notes", () => notes);',
      }, await current('Program.cs', preserve: true, callId: 'e'));
      final inserted = await file.readAsString();
      expect(inserted, contains('MapGet("/health"'));
      expect(inserted, contains('MapPost("/notes"'));
      expect(
        inserted.indexOf('MapPost("/notes"'),
        lessThan(inserted.indexOf('app.Run()')),
      );
      await file.writeAsString(
        'app.MapPost("/notes", (Note note) => {\n'
        '  notes.Add(note);\n'
        '});\n'
        'app.Run();\n',
      );
      await tools['edit']!.execute({
        'path': 'Program.cs',
        'oldString': 'app.MapPost("/notes", (Note note) => {',
        'newString':
            'app.MapPut("/notes/{id}", (string id, Note note) => { return Results.Ok(note); });',
      }, await current('Program.cs', preserve: true, callId: 'put'));
      final withPut = await file.readAsString();
      expect(withPut, contains('MapPost("/notes"'));
      expect(
        withPut.indexOf('MapPut("/notes/{id}"'),
        greaterThan(withPut.indexOf('notes.Add(note);')),
      );
      expect(
        withPut.indexOf('MapPut("/notes/{id}"'),
        lessThan(withPut.indexOf('app.Run()')),
      );
      await tools['edit']!.execute({
        'path': 'Program.cs',
        'oldString': 'app.Run();',
        'newString':
            'app.MapDelete("/notes/{id}", (string id) => Results.NoContent());',
      }, await current('Program.cs', preserve: true, callId: 'run'));
      final withRun = await file.readAsString();
      expect(withRun, contains('app.Run();'));
      expect(
        withRun.indexOf('MapDelete("/notes/{id}"'),
        lessThan(withRun.indexOf('app.Run()')),
      );
      await file.writeAsString(
        'app.MapPost("/notes", (Note note) => {\n'
        '  notes.Add(note);\n'
        '});\n'
        'app.Run();\n',
      );
      await tools['edit']!.execute({
        'path': 'Program.cs',
        'oldString': 'app.MapPost("/notes", (Note note) => {',
        'newString':
            'app.MapPost("/notes", (Note note) => {\n'
            '\tapp.MapGet("/notes/{id}", (string id) => {\n'
            '\t\treturn Results.Ok(id);\n'
            '\t});',
      }, await current('Program.cs', preserve: true, callId: 'nested'));
      final hoisted = await file.readAsString();
      expect(hoisted, contains('notes.Add(note);'));
      expect(
        hoisted.indexOf('MapGet("/notes/{id}"'),
        greaterThan(hoisted.indexOf('notes.Add(note);')),
      );
      expect(
        hoisted.indexOf('MapGet("/notes/{id}"'),
        lessThan(hoisted.indexOf('app.Run()')),
      );
      await file.writeAsString(
        'app.MapPost("/notes", (Note note) => {\n'
        '  notes.Add(note);\n'
        '});\n'
        'app.Run();\n',
      );
      await tools['edit']!.execute({
        'path': 'Program.cs',
        'oldString': 'app.Run();',
        'newString':
            'notes = Load();\n'
            'app.MapPost("/notes", (Note note) => {\n'
            '  notes.Add(note);\n'
            '  Save();\n'
            '});\n'
            'app.Run();',
      }, await current('Program.cs', preserve: true, callId: 'dup'));
      final deduped = await file.readAsString();
      expect('MapPost("/notes"'.allMatches(deduped), hasLength(1));
      expect(deduped, contains('Save();'));
      expect(deduped, contains('app.Run();'));
      final rewritten = withRun.replaceFirst(
        'notes.Add(note);',
        'notes.Add(note);\n  Save();',
      );
      await file.writeAsString(withRun);
      final whole = await tools['read']!.execute({
        'path': 'Program.cs',
      }, ToolContext(root: root.path, sessionId: 's', callId: 'whole-read'));
      await tools['edit']!.execute(
        {'path': 'Program.cs', 'oldString': withRun, 'newString': rewritten},
        ToolContext(
          root: root.path,
          sessionId: 's',
          callId: 'whole',
          preserveExisting: true,
          lastRead: whole.metadata['readWindow'] as ReadWindow,
        ),
      );
      expect(await file.readAsString(), rewritten);
      await file.writeAsString(withRun);
      final read = await tools['read']!.execute({
        'path': 'Program.cs',
      }, ToolContext(root: root.path, sessionId: 's', callId: 'r'));
      try {
        await tools['write']!.execute(
          {
            'path': 'Program.cs',
            'content': 'app.MapPost("/notes", () => notes);\napp.Run();\n',
          },
          ToolContext(
            root: root.path,
            sessionId: 's',
            callId: 'w',
            preserveExisting: true,
            lastRead: read.metadata['readWindow'] as ReadWindow,
          ),
        );
        fail('expected a preserved-route error');
      } on ToolFailure catch (error) {
        expect(error.message, contains('Preserved existing route'));
      }
    },
  );

  test('edit requires a current read of the file', () async {
    final file = File('${root.path}/app.js');
    await file.writeAsString('one\n');
    final edit = defaultTools().singleWhere((tool) => tool.name == 'edit');
    try {
      await edit.execute({
        'path': 'app.js',
        'oldString': 'one',
        'newString': 'two',
      }, ToolContext(root: root.path, sessionId: 's', callId: 'e'));
      fail('expected a fresh-read error');
    } on ToolFailure catch (error) {
      expect(error.needsFreshRead, isTrue);
      expect(error.message, contains('Read app.js'));
    }
    expect(await file.readAsString(), 'one\n');
  });

  test(
    'edit reports compiler errors in the changed C# file',
    () async {
      final backend = Directory('${root.path}/backend')..createSync();
      await File('${backend.path}/notes.csproj').writeAsString('''
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
</Project>
''');
      await File(
        '${backend.path}/Program.cs',
      ).writeAsString('Console.WriteLine("ok");\n');
      final edit = defaultTools().singleWhere((tool) => tool.name == 'edit');
      final result = await edit.execute({
        'path': 'backend/Program.cs',
        'oldString': 'Console.WriteLine("ok");',
        'newString': 'Console.WriteLine(missing);',
      }, await current('backend/Program.cs'));
      expect(
        await File('${backend.path}/Program.cs').readAsString(),
        contains('missing'),
      );
      expect(result.content, contains('please fix'));
      expect(result.content, contains('missing'));
      expect(result.metadata['sourceErrors'], isTrue);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('read hides CRLF carriage returns and edit hoists a C# using', () async {
    final file = File('${root.path}/Program.cs');
    await file.writeAsString(
      'var app = 1;\r\nusing System.Text.Json;\r\napp();\r\n',
    );
    final read = await defaultTools()
        .singleWhere((tool) => tool.name == 'read')
        .execute({
          'path': 'Program.cs',
        }, ToolContext(root: root.path, sessionId: 's', callId: 'r'));
    expect(read.content, isNot(contains('\r')));
    expect(read.content, contains('using System.Text.Json;'));
    try {
      await defaultTools().singleWhere((tool) => tool.name == 'edit').execute({
        'path': 'Program.cs',
        'oldString': 'missing();',
        'newString': 'app();',
      }, await current('Program.cs'));
      fail('expected a missing-fragment error');
    } on ToolFailure catch (error) {
      expect(error.message, contains('Current contents of Program.cs'));
      expect(error.message, isNot(contains('\r')));
    }
    final edit = defaultTools().singleWhere((tool) => tool.name == 'edit');
    await edit.execute({
      'path': 'Program.cs',
      'oldString': 'app();',
      'newString': 'app(2);',
    }, await current('Program.cs'));
    final updated = await file.readAsString();
    expect(updated.startsWith('using System.Text.Json;'), isTrue);
    expect(updated, contains('app(2);'));
    expect(
      updated.indexOf('using System.Text.Json;'),
      lessThan(updated.indexOf('var app')),
    );
  });

  test('a failed check cannot finish the turn', () async {
    late ScriptClient client;
    client = ScriptClient((_) {
      final step = client.requests.length;
      if (step == 1) {
        return [
          LlmToolCallEvent(
            LlmToolCall(
              id: 'write',
              name: 'write',
              arguments: {'path': 'note.txt', 'content': 'saved'},
            ),
          ),
          LlmFinish('tool-calls'),
        ];
      }
      if (step == 2) {
        return [
          LlmToolCallEvent(
            LlmToolCall(
              id: 'check',
              name: 'shell',
              arguments: {'command': 'exit 1'},
            ),
          ),
          LlmFinish('tool-calls'),
        ];
      }
      return [LlmTextDelta('Готово'), LlmFinish('stop')];
    });
    await run(
      SessionRunner(
        root: root.path,
        config: config,
        store: store,
        client: client,
      ),
      'Добавь note.txt и проверь сборку',
    );
    expect(await File('${root.path}/note.txt').readAsString(), 'saved');
    expect(client.requests, hasLength(4));
    expect(
      session.messages.last.parts.whereType<TextPart>().single.text,
      contains('still reports errors'),
    );
  });

  test(
    'edit_lines reports the real file length and shell ignores a missing workdir',
    () async {
      final file = File('${root.path}/Program.cs');
      await file.writeAsString('one\ntwo\nthree\n');
      final tools = {for (final t in defaultTools()) t.name: t};
      final read = await tools['read']!.execute({
        'path': 'Program.cs',
      }, ToolContext(root: root.path, sessionId: 's', callId: 'r'));
      try {
        await tools['edit_lines']!.execute(
          {
            'path': 'Program.cs',
            'startLine': 2,
            'endLine': 6,
            'content': 'two',
          },
          ToolContext(
            root: root.path,
            sessionId: 's',
            callId: 'e',
            lastRead: read.metadata['readWindow'] as ReadWindow,
          ),
        );
        fail('expected an out-of-range error');
      } on ToolFailure catch (error) {
        expect(error.message, contains('has 3 lines'));
      }
      final shell = await tools['shell']!.execute({
        'command': 'pwd',
        'workdir': '/Users/username/project',
      }, ToolContext(root: root.path, sessionId: 's', callId: 'sh'));
      expect(shell.content, contains('Ignored workdir'));
      expect(shell.content, contains(root.path));
    },
  );

  test('append preserves CRLF and ignores a repeated suffix', () async {
    final file = await File('${root.path}/style.css').writeAsString('a {}\r\n');
    final tool = defaultTools().singleWhere((tool) => tool.name == 'append');
    final context = ToolContext(root: root.path, sessionId: 's', callId: 'c');
    for (var i = 0; i < 2; i++) {
      await tool.execute({
        'path': 'style.css',
        'content': 'b {}\nc {}',
      }, context);
    }
    expect(await file.readAsString(), 'a {}\r\nb {}\r\nc {}');
    for (final path in ['../escape.txt', 'missing.txt']) {
      await expectLater(
        tool.execute({'path': path, 'content': 'no'}, context),
        throwsA(isA<ToolFailure>()),
      );
    }
    expect(await File('${root.path}/missing.txt').exists(), isFalse);
  });

  test('stop during prompt persistence never starts the provider', () async {
    final client = ScriptClient((_) => [LlmFinish('stop')]);
    final runner = SessionRunner(
      root: root.path,
      config: config,
      store: store,
      client: client,
    );
    final prompt = runner.prompt(session, 'Создай файл late.txt');
    await runner.stop(session.id).timeout(const Duration(seconds: 3));
    await prompt;
    expect(client.requests, isEmpty);
    expect(runner.isBusy(session.id), isFalse);
  });

  test('stop discards queued and late writes', () async {
    final client = LateClient();
    final runner = SessionRunner(
      root: root.path,
      config: config,
      store: store,
      client: client,
    );
    final listening = Completer<void>();
    client.events.onListen = listening.complete;
    await runner.prompt(session, 'Создай файл late.txt');
    await listening.future.timeout(const Duration(seconds: 3));
    final write = LlmToolCallEvent(
      LlmToolCall(
        id: 'late',
        name: 'write',
        arguments: {'path': 'late.txt', 'content': 'oops'},
      ),
    );
    client.events.add(write);
    await Future<void>.delayed(Duration.zero);
    await runner.stop(session.id).timeout(const Duration(seconds: 3));
    client.events.add(write);
    client.events.add(LlmFinish('stop'));
    await client.events.close();
    expect(runner.isBusy(session.id), isFalse);
    expect(await File('${root.path}/late.txt').exists(), isFalse);
    expect(session.messages.last.finish, 'aborted');
  });

  test('stop during tool execution prevents deferred writes', () async {
    final started = Completer<void>();
    final resume = Completer<void>();
    final write = defaultTools().firstWhere((tool) => tool.name == 'write');
    final runner = SessionRunner(
      root: root.path,
      config: config,
      store: store,
      tools: [
        Tool(
          name: 'write',
          description: 'write',
          parameters: {},
          execute: (args, ctx) async {
            started.complete();
            await resume.future;
            return write.execute(args, ctx);
          },
        ),
      ],
      client: ScriptClient(
        (_) => [
          LlmToolCallEvent(
            LlmToolCall(
              id: 'slow',
              name: 'write',
              arguments: {'path': 'late.txt', 'content': 'oops'},
            ),
          ),
          LlmFinish('tool-calls'),
        ],
      ),
    );
    await runner.prompt(session, 'Создай файл late.txt');
    await started.future.timeout(const Duration(seconds: 3));
    final stopping = runner.stop(session.id);
    resume.complete();
    await stopping;
    expect(await File('${root.path}/late.txt').exists(), isFalse);
  });

  const createRequest = 'Создай файл helloworld.txt с текстом привет мир';
  const textWrite =
      '{"name":"write","arguments":{"path":"helloworld.txt","content":"привет мир"}}';

  for (final request in [
    'Создай текстовый файл со случайным именем и запиши в него "Hello world"',
    'Создай файл с рандомным названием и напиши туда Hello world',
    'Create a text file with a random name containing "Hello world"',
    createRequest,
  ]) {
    test('verify creation despite a prose-only reply: $request', () async {
      final client = ScriptClient(
        (_) => [
          LlmTextDelta('Successfully created a file.'),
          LlmFinish('stop'),
        ],
      );
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        request,
      );
      final files = root.listSync().whereType<File>().where(
        (file) => file.path.endsWith('.txt'),
      );
      final file = files.single;
      expect(
        await file.readAsString(),
        request == createRequest ? 'привет мир' : 'Hello world',
      );
      expect(client.requests, hasLength(1));
      expect(
        session.messages.last.toJson().toString(),
        contains(file.uri.pathSegments.last),
      );
      expect(
        session.messages.last.toJson().toString(),
        isNot(contains('Successfully created')),
      );
    });
  }

  test(
    'Android verifies the latest HTML change without demanding a shell',
    () async {
      simulatedHostPlatform = 'android';
      addTearDown(() => simulatedHostPlatform = null);
      late ScriptClient client;
      client = ScriptClient((request) {
        final n = client.requests.length;
        if (n == 1) {
          return invoke(n, 'write', {
            'path': 'index.html',
            'content': '<button id="save">OK</button>',
          });
        }
        if (n == 3) {
          return invoke(n, 'check_ui', {
            'selectors': ['#save'],
          });
        }
        return [LlmTextDelta('done'), LlmFinish('stop')];
      });
      await scripted(client, 'Добавь кнопку сохранения и проверь страницу');
      expect(client.requests, hasLength(4));
      expect(client.requests[2].messages.last.text, contains('check_ui'));
      expect(
        client.requests.last.messages.last.text,
        startsWith('PASS static HTML'),
      );
      expect(session.messages.last.diagnostic, isFalse);
    },
  );

  test(
    'Android checks static assets and selectors without desktop tools',
    () async {
      simulatedHostPlatform = 'android';
      addTearDown(() => simulatedHostPlatform = null);
      final check = defaultTools().singleWhere((t) => t.name == 'check_ui');
      final ctx = ToolContext(root: root.path, sessionId: 's', callId: 'ui');
      await Directory('${root.path}/js').create();
      final page = File('${root.path}/index.html');
      await page.writeAsString(
        '<button id="save"></button><script src="js/app.js"></script>',
      );
      await expectLater(check.execute({}, ctx), throwsA(isA<ToolFailure>()));
      await File(
        '${root.path}/js/app.js',
      ).writeAsString('throw Error("not executed")');
      final pass = await check.execute({
        'selectors': ['#save'],
      }, ctx);
      expect(pass.content, startsWith('PASS static HTML'));
      expect(pass.metadata['staticOnly'], isTrue);
      final fail = await check.execute({
        'selectors': ['#other'],
      }, ctx);
      expect(fail.metadata['missing'], ['#other']);
      await page.writeAsString('<script src="../escape.js"></script>');
      await expectLater(check.execute({}, ctx), throwsA(isA<ToolFailure>()));
    },
  );

  test('incomplete tool arguments never erase a file or a match', () async {
    final tools = {for (final t in defaultTools()) t.name: t};
    final file = await File('${root.path}/keep.txt').writeAsString('keep me');
    final ctx = await current('keep.txt');
    for (final invalid in [null, 123, false]) {
      await expectLater(
        tools['write']!.execute({'path': 'keep.txt', 'content': ?invalid}, ctx),
        throwsA(isA<ToolFailure>()),
      );
      await expectLater(
        tools['edit']!.execute({
          'path': 'keep.txt',
          'oldString': 'keep',
          'newString': ?invalid,
        }, ctx),
        throwsA(isA<ToolFailure>()),
      );
    }
    expect(await file.readAsString(), 'keep me');
    await tools['edit']!.execute({
      'path': 'keep.txt',
      'oldString': ' me',
      'newString': '',
    }, ctx);
    expect(await file.readAsString(), 'keep');
  });

  test(
    'overflow retry omits large past writes without modifying the journal',
    () async {
      final content = 'abc' * 2000;
      late ScriptClient client;
      client = ScriptClient((request) {
        final step = client.requests.length;
        if (step == 1) {
          return invoke(step, 'write', {
            'path': 'demo.txt',
            'content': content,
          });
        }
        if (step == 2) {
          throw LlmException('full', isContextOverflow: true);
        }
        return [LlmTextDelta('done'), LlmFinish('stop')];
      });
      await scripted(client, 'Implement a sample');
      expect(client.requests, hasLength(3));
      final compact = client.requests.last.messages
          .expand((m) => m.toolCalls)
          .single;
      expect(compact.id, 'call-1');
      expect(compact.arguments['content'], contains('omitted'));
      expect(client.requests.last.messages.last.toolCallId, compact.id);
      final restored = (await SessionStore(root.path).get(session.id))!;
      final part = restored.messages
          .expand((m) => m.parts.whereType<ToolPart>())
          .single;
      expect(part.state.input?['content'], content);
      expect(await File('${root.path}/demo.txt').readAsString(), content);
    },
  );

  test(
    'overflow on a later turn retries once and preserves the latest request',
    () async {
      await scripted(
        ScriptClient((_) => [LlmTextDelta('ok'), LlmFinish('stop')]),
        'old goal',
      );
      final client = ScriptClient(
        (_) => throw LlmException('full', isContextOverflow: true),
      );
      await scripted(client, 'new goal');
      expect(client.requests, hasLength(2));
      expect(client.requests.last.messages.last.text, 'new goal');
      expect(
        client.requests.last.messages.map((m) => m.text),
        isNot(contains('old goal')),
      );
      expect(session.messages.last.diagnostic, isTrue);
    },
  );

  test(
    'Android tool selection omits irrelevant schemas and expands on demand',
    () async {
      simulatedHostPlatform = 'android';
      addTearDown(() => simulatedHostPlatform = null);
      final tools = defaultTools();
      final selected = toolsForTask(
        tools,
        'Добавь стиль в index.html',
        8192,
      ).map((t) => t.name);
      expect(selected, containsAll(['read', 'edit', 'write', 'check_ui']));
      expect(selected, isNot(contains('shell')));
      expect(toolsForTask(tools, 'continue', 8192), same(tools));
      late ScriptClient client;
      client = ScriptClient((request) {
        final n = client.requests.length;
        if (n == 1) return invoke(n, 'project_diff', {});
        return [LlmTextDelta('ok'), LlmFinish('stop')];
      });
      await scripted(client, 'Inspect notes');
      expect(
        client.requests.first.tools.map((t) => t.name),
        isNot(contains('project_diff')),
      );
      expect(
        client.requests.last.tools.map((t) => t.name),
        contains('project_diff'),
      );
    },
  );

  test('Android stages offline assets and returns WebView errors', () async {
    simulatedHostPlatform = 'android';
    addTearDown(() {
      simulatedHostPlatform = null;
      androidPageCheck = null;
    });
    await File('${root.path}/index.html').writeAsString(
      '<link rel="stylesheet" href="style.css"><script src="main.js"></script>',
    );
    await File('${root.path}/style.css').writeAsString('body{color:red}');
    await File('${root.path}/main.js').writeAsString('throw Error("broken");');
    androidPageCheck = (page, width) async {
      expect(width, 360);
      expect(page, contains('sandbox="allow-scripts"'));
      expect(page, contains('data:text&#47;css;base64'));
      expect(page, contains('data:text&#47;javascript;base64'));
      return '{"missing":[],"errors":["broken"],"overflow":false}';
    };
    final ui = defaultTools().singleWhere((t) => t.name == 'check_ui');
    final result = await ui.execute({
      'width': 360,
    }, ToolContext(root: root.path, sessionId: 's', callId: 'ui'));
    expect(result.content, startsWith('FAIL Android WebView'));
    expect(result.content, contains('broken'));
  });

  test('SSH is scoped to one request with no local shell fallback', () async {
    late ScriptClient client;
    client = ScriptClient((request) {
      final n = client.requests.length;
      if (n == 1) {
        return invoke(n, 'ssh_exec', {'command': 'cd demo && flutter test'});
      }
      return [LlmTextDelta('ok'), LlmFinish('stop')];
    });
    final runner = SessionRunner(
      root: root.path,
      config: config,
      store: store,
      client: client,
    );
    final commands = <String>[];
    await runner.prompt(
      session,
      '/ssh run tests',
      remote: (command, stop) async {
        commands.add(command);
        return 'remote passed';
      },
    );
    while (runner.isBusy(session.id)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(commands, ['cd demo && flutter test']);
    expect(client.requests.first.tools.map((t) => t.name), ['ssh_exec']);
    expect(client.requests.last.messages.last.text, 'remote passed');
    await run(runner, 'hello');
    expect(
      client.requests.last.tools.map((t) => t.name),
      isNot(contains('ssh_exec')),
    );
  });

  test('SSH cancellation discards late results', () async {
    final stop = Completer<void>();
    final tool = remoteCommandTool((_, stopped) async {
      await stopped;
      return 'late';
    }, stop.future);
    final result = tool.execute(
      {'command': 'pwd'},
      ToolContext(
        root: root.path,
        sessionId: 's',
        callId: 'ssh',
        isCancelled: () => stop.isCompleted,
      ),
    );
    stop.complete();
    await expectLater(result, throwsA(isA<ToolFailure>()));
  });

  test(
    'measured model usage survives restart without leaking into prompts',
    () async {
      final client = ScriptClient(
        (request) => [
          LlmTextDelta('ready'),
          LlmFinish('stop', inputTokens: 1234, outputTokens: 20),
        ],
      );
      await scripted(client, 'Hello there');
      final restored = (await SessionStore(root.path).get(session.id))!;
      final stats = parseAgentEntry(
        restored.messages.last.toJson(),
        null,
      ).usage!;
      expect(stats['input'], 1234);
      expect(stats['output'], 20);
      expect(stats['attempts'], 1);
      expect(stats['firstMs'], isNonNegative);
      await scripted(client, 'Hello again');
      expect(
        client.requests.last.messages.map((m) => m.text).join(),
        isNot(contains('1234')),
      );
    },
  );

  test('android host simulation is advertised in the system prompt', () async {
    simulatedHostPlatform = 'android';
    addTearDown(() => simulatedHostPlatform = null);
    late ScriptClient client;
    client = ScriptClient((request) {
      expect(request.messages.first.text, contains('Host platform: Android'));
      expect(request.messages.first.text, contains('dotnet'));
      expect(
        request.messages.first.text,
        contains('Android (/system/bin/sh -c)'),
      );
      return [LlmTextDelta('Готово.'), LlmFinish('stop')];
    });
    await run(
      SessionRunner(
        root: root.path,
        store: store,
        config: config,
        client: client,
      ),
      'Привет',
    );
  });

  test('folder and spaced index request use only this turn', () async {
    final client = ScriptClient((_) => [LlmFinish('stop')]);
    final runner = SessionRunner(
      root: root.path,
      store: store,
      config: config,
      client: client,
    );
    await run(runner, 'Crete new8 folder game');
    await run(runner, 'Crete new8 folder game');
    final folder = Directory('${root.path}/game');
    expect(await folder.list().toList(), isEmpty);
    await run(runner, 'create  new index html file');
    final index = File('${root.path}/index.html');
    expect(await index.readAsString(), contains('<!doctype html>'));
    await index.writeAsString('manual');
    await run(runner, 'create new index.html file');
    expect(await index.readAsString(), 'manual');
    expect(await folder.list().toList(), isEmpty);
    expect(client.requests, isEmpty);
    await run(runner, 'create folder chatOnly', mode: AgentMode.chat);
    expect(await Directory('${root.path}/chatOnly').exists(), isFalse);
  });

  for (final separator in [' ', '\n']) {
    test(
      'explicit nested file batch separator ${separator.codeUnitAt(0)}',
      () async {
        final names = [
          'game/main.go',
          'game/game.go',
          'game/game_test.go',
          'game/README.md',
        ];
        const code = 'package main\nfunc main(){println("} {")}\n';
        final reply = names
            .map(
              (path) => jsonEncode({
                'name': 'write',
                'arguments': {'path': path, 'content': code},
              }),
            )
            .join(separator);
        late ScriptClient client;
        client = ScriptClient(
          (_) => [
            LlmTextDelta(client.requests.length == 1 ? reply : 'Done'),
            LlmFinish('stop'),
          ],
        );
        await run(
          SessionRunner(
            root: root.path,
            config: config,
            store: store,
            client: client,
          ),
          'Create files ${names.join(", ")}',
        );
        for (final name in names) {
          expect(await File('${root.path}/$name').readAsString(), code);
        }
      },
    );
  }

  test('stale or incomplete batches do not create any files', () async {
    const first =
        '{"name":"write","arguments":{"path":"game/a.go","content":"a"}}';
    const extra =
        '{"name":"write","arguments":{"path":"game/old.go","content":"b"}}';
    for (final reply in [first, '$first $extra', '$first {']) {
      final client = ScriptClient(
        (_) => [LlmTextDelta(reply), LlmFinish('stop')],
      );
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        'Create files game/a.go, game/b.go',
      );
      expect(await Directory('${root.path}/game').exists(), isFalse);
    }
  });

  test('complete named mkdir stops a provider that never finishes', () async {
    final client = LateClient();
    final runner = SessionRunner(
      root: root.path,
      store: store,
      config: config,
      client: client,
      tools: defaultTools().where((t) => t.name == 'mkdir').toList(),
    );
    addTearDown(() async {
      await runner.stop(session.id);
      await client.events.close();
    });
    client.events.add(LlmTextDelta('{"name":"mkdir","arguments":'));
    client.events.add(LlmTextDelta('{"path":"photos"}}\n\b'));
    await run(runner, 'Create new folder photos');
    expect(await Directory('${root.path}/photos').exists(), isTrue);
    expect(client.events.hasListener, isFalse);
  });

  test('provider assistant suffix only recovers the requested file', () async {
    const path = 'docs/welcome.txt';
    final tools = defaultTools().where((t) => t.name == 'write').toList();
    for (final name in ['other.txt', path]) {
      final client = ScriptClient((request) {
        final reply = jsonEncode({
          'name': 'write',
          'arguments': {'path': name, 'content': 'Привет'},
        });
        return [LlmTextDelta('$reply\nassistant\nCreated.'), LlmFinish('stop')];
      });
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          tools: tools,
          client: client,
        ),
        'Создай файл $path с текстом «Привет»',
      );
      expect(await File('${root.path}/other.txt').exists(), isFalse);
      expect(await File('${root.path}/$path').exists(), name == path);
    }
    expect(await File('${root.path}/$path').readAsString(), 'Привет');
  });

  test('codex-style native tools ignore tool JSON printed as text', () async {
    await File('${root.path}/hello.txt').writeAsString('from disk');
    late ScriptClient client;
    client = ScriptClient((request) {
      if (client.requests.length == 1) {
        return [
          LlmTextDelta('{"name":"read","arguments":{"path":"hello.txt"}}'),
          LlmFinish('stop'),
        ];
      }
      return [LlmTextDelta('Нет native call.'), LlmFinish('stop')];
    });
    await run(
      SessionRunner(
        root: root.path,
        store: store,
        config: OpencodeConfig(
          selectedModel: 'ollama/test',
          nativeTools: true,
          providers: config.providers,
        ),
        client: client,
      ),
      'Прочитай hello.txt',
    );
    expect(
      session.messages
          .expand((message) => message.parts.whereType<ToolPart>())
          .where(
            (part) => part.tool == 'read' && part.state.status == 'completed',
          ),
      isEmpty,
    );
  });

  test(
    'long tool results are compacted before the next model request',
    () async {
      final body = 'alpha\n' * 4000;
      await File('${root.path}/big.txt').writeAsString(body);
      late ScriptClient client;
      client = ScriptClient((request) {
        final step = client.requests.length;
        if (step <= 7) {
          return [
            LlmToolCallEvent(
              LlmToolCall(
                id: 'read-$step',
                name: 'read',
                arguments: {'path': 'big.txt', 'offset': step},
              ),
            ),
            LlmFinish('tool-calls'),
          ];
        }
        final tools = request.messages.where(
          (message) => message.role == 'tool',
        );
        expect(
          tools.any((message) => message.text.contains('[compacted ')),
          isTrue,
        );
        return [LlmTextDelta('Готово.'), LlmFinish('stop')];
      });
      await run(
        SessionRunner(
          root: root.path,
          store: store,
          config: OpencodeConfig(
            selectedModel: 'ollama/test',
            nativeTools: true,
            providers: {
              'ollama': ProviderConfig(
                id: 'ollama',
                type: 'ollama',
                baseURL: 'http://localhost',
                contextTokens: 8192,
              ),
            },
          ),
          client: client,
        ),
        'Прочитай big.txt несколько раз',
      );
    },
  );

  test('text tool call JSON runs when native tool_calls are missing', () async {
    await File('${root.path}/hello.txt').writeAsString('from disk');
    late ScriptClient client;
    client = ScriptClient((request) {
      if (client.requests.length == 1) {
        return [
          LlmTextDelta(
            '{"name":"read","arguments":{"path":"hello.txt"}} </tool_call>',
          ),
          LlmFinish('stop'),
        ];
      }
      return [LlmTextDelta('Прочитано.'), LlmFinish('stop')];
    });
    await run(
      SessionRunner(
        root: root.path,
        store: store,
        config: config,
        client: client,
      ),
      'Прочитай hello.txt',
    );
    expect(client.requests, hasLength(2));
    expect(
      client.requests.last.messages.any(
        (message) =>
            message.role == 'tool' && message.text.contains('from disk'),
      ),
      isTrue,
    );
  });

  test('literal \\n text tool calls still run', () async {
    await File('${root.path}/index.html').writeAsString('<p>old</p>');
    late ScriptClient client;
    client = ScriptClient((request) {
      if (client.requests.length == 1) {
        expect(request.messages.first.text, contains('Host platform:'));
        expect(request.messages.first.text, contains(Platform.operatingSystem));
        return [
          LlmTextDelta(
            r'{"name":"project_diff","arguments":{}}\n'
            r'{"name":"read","arguments":{"path":"index.html"}}\n'
            r'{"name":"write","arguments":{"path":"hello.txt","content":"line1\nline2"}}\n'
            r'{"name":"shell","arguments":{"command":',
          ),
          LlmFinish('length'),
        ];
      }
      return [LlmTextDelta('Готово.'), LlmFinish('stop')];
    });
    await run(
      SessionRunner(
        root: root.path,
        store: store,
        config: config,
        client: client,
      ),
      'Создай простой HTML файл index.html',
    );
    expect(
      client.requests[1].messages.any(
        (message) =>
            message.role == 'tool' && message.text.contains('<p>old</p>'),
      ),
      isTrue,
    );
    expect(await File('${root.path}/hello.txt').exists(), isFalse);
  });

  test('prose recovery leaves an existing file intact', () async {
    final file = await File(
      '${root.path}/helloworld.txt',
    ).writeAsString('original');
    final client = ScriptClient(
      (_) => [LlmTextDelta('Successfully created a file.'), LlmFinish('stop')],
    );
    await run(
      SessionRunner(
        root: root.path,
        config: config,
        store: store,
        client: client,
      ),
      createRequest,
    );
    expect(await file.readAsString(), 'original');
    expect(
      session.messages.map((m) => m.toJson()).toString(),
      isNot(contains('Successfully created')),
    );
  });

  test('native write and edit preserve code beyond 4096 characters', () async {
    final original = 'print(1)\n' * 600;
    final updated = '${original}print(2)\n';
    late ScriptClient client;
    client = ScriptClient((request) {
      final step = client.requests.length;
      if (step > 2) return [LlmTextDelta('Готово'), LlmFinish('stop')];
      return [
        LlmToolCallEvent(
          LlmToolCall(
            id: 'large-$step',
            name: step == 1 ? 'write' : 'edit',
            arguments: {
              'path': 'large.py',
              if (step == 1) 'content': original,
              if (step == 2) ...{'oldString': original, 'newString': updated},
            },
          ),
        ),
        LlmFinish('tool-calls'),
      ];
    });
    await run(
      SessionRunner(
        root: root.path,
        config: config,
        store: store,
        client: client,
      ),
      'Напиши и доработай large.py',
    );
    expect(await File('${root.path}/large.py').readAsString(), updated);
  });

  test('bare write JSON creates the requested file through the tool', () async {
    late ScriptClient client;
    client = ScriptClient((request) {
      if (client.requests.length == 1) {
        return [
          LlmTextDelta(textWrite.substring(0, 20)),
          LlmTextDelta(textWrite.substring(20)),
          LlmFinish('stop'),
        ];
      }
      expect(request.messages.last.toolName, 'write');
      return [LlmTextDelta('Готово'), LlmFinish('stop')];
    });
    await run(
      SessionRunner(
        root: root.path,
        config: config,
        store: store,
        client: client,
      ),
      createRequest,
    );
    expect(client.requests, hasLength(2));
    expect(
      await File('${root.path}/helloworld.txt').readAsString(),
      'привет мир',
    );
  });

  for (final scenario in [
    'chat',
    'existing',
    'prose',
    'other path',
    'negated',
  ]) {
    test('text write is ignored for $scenario', () async {
      final file = File('${root.path}/helloworld.txt');
      if (scenario == 'existing') await file.writeAsString('original');
      final client = ScriptClient(
        (_) => [
          LlmTextDelta(scenario == 'prose' ? 'Example: $textWrite' : textWrite),
          LlmFinish('stop'),
        ],
      );
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        switch (scenario) {
          'other path' => createRequest.replaceFirst('helloworld', 'other'),
          'negated' => 'Не $createRequest',
          _ => createRequest,
        },
        mode: scenario == 'chat' ? AgentMode.chat : AgentMode.agent,
      );
      if (scenario == 'existing') {
        expect(await file.readAsString(), 'original');
      } else {
        expect(await file.exists(), isFalse);
      }
    });
  }

  test(
    'refusal retries once, reads selected README, returns tool result',
    () async {
      await File(
        '${root.path}/README.md',
      ).writeAsString('# Test CRM\nActual project facts');
      late ScriptClient client;
      client = ScriptClient((request) {
        expect(request.tools.map((t) => t.name), contains('read'));
        if (client.requests.length == 1) {
          return [
            LlmTextDelta("I can't directly access the project"),
            LlmFinish('stop'),
          ];
        }
        if (client.requests.length == 2) {
          return [
            LlmToolCallEvent(
              LlmToolCall(
                id: 'read-1',
                name: 'read',
                arguments: {'path': 'README.md'},
              ),
            ),
            LlmFinish('tool-calls'),
          ];
        }
        final result = request.messages.last;
        expect(result.role, 'tool');
        expect(result.toolName, 'read');
        expect(result.toolCallId, 'read-1');
        expect(result.text, contains('Actual project facts'));
        return [
          LlmTextDelta('Это Test CRM: Actual project facts.'),
          LlmFinish('stop'),
        ];
      });
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        'О чем этот проект?',
      );
      expect(client.requests, hasLength(3));
      expect(session.messages.where((m) => m.diagnostic), hasLength(1));
    },
  );

  test('repeated refusal stops without claiming successful access', () async {
    final client = ScriptClient(
      (_) => [LlmTextDelta('I cannot access the project'), LlmFinish('stop')],
    );
    await run(
      SessionRunner(
        root: root.path,
        config: config,
        store: store,
        client: client,
      ),
      'О чем этот проект?',
    );
    expect(client.requests, hasLength(2));
    expect(session.messages.last.diagnostic, isTrue);
    expect(
      session.messages.expand((m) => m.parts).whereType<ToolPart>(),
      isEmpty,
    );
  });

  test('Chat mode does not advertise or execute repository tools', () async {
    final client = ScriptClient((request) {
      expect(request.tools, isEmpty);
      expect(request.toolChoice, 'none');
      return [LlmTextDelta('Привет!'), LlmFinish('stop')];
    });
    await run(
      SessionRunner(
        root: root.path,
        config: config,
        store: store,
        client: client,
      ),
      'Привет',
      mode: AgentMode.chat,
    );
    expect(client.requests, hasLength(1));
  });

  test('read edit verify uses real code and preserves handlers', () async {
    final file = File('${root.path}/card.dart');
    await file.writeAsString(
      'Widget card() => Card(color: Colors.red, child: InkWell(onTap: openCard));',
    );
    late ScriptClient client;
    client = ScriptClient((_) {
      final index = client.requests.length;
      final call = switch (index) {
        1 || 3 => LlmToolCall(
          id: 'read-$index',
          name: 'read',
          arguments: {'path': 'card.dart'},
        ),
        2 => LlmToolCall(
          id: 'edit',
          name: 'edit',
          arguments: {
            'path': 'card.dart',
            'oldString': 'Colors.red',
            'newString': 'Colors.blue',
          },
        ),
        _ => null,
      };
      return call == null
          ? [LlmTextDelta('Готово, проверено.'), LlmFinish('stop')]
          : [LlmToolCallEvent(call), LlmFinish('tool-calls')];
    });
    await run(
      SessionRunner(
        root: root.path,
        config: config,
        store: store,
        client: client,
      ),
      'Измени цвет card.dart на синий',
    );
    final reloaded = (await SessionStore(root.path).get(session.id))!;
    final total = reloaded.messages.first.durationMs!;
    expect(
      reloaded.messages.skip(1).map((message) => message.durationMs),
      everyElement(inInclusiveRange(0, total)),
    );
    expect(await file.readAsString(), contains('Colors.blue'));
    expect(await file.readAsString(), contains('onTap: openCard'));
    expect(
      session.messages
          .expand((m) => m.parts)
          .whereType<ToolPart>()
          .every((p) => p.state.status == 'completed'),
      isTrue,
    );
  });

  test(
    'output limit resumes the task and identical writes preserve the file',
    () async {
      final file = File('${root.path}/gameassist.php');
      await file.writeAsBytes([0xef, 0xbb, 0xbf, ...'<?php'.codeUnits]);
      await file.setLastModified(DateTime.utc(2020));
      final modified = await file.lastModified();

      late ScriptClient client;
      client = ScriptClient((request) {
        switch (client.requests.length) {
          case 1:
            return [LlmTextDelta('Начинаю с'), LlmFinish('length')];
          case 2:
            expect(request.messages.last.text, contains('latest user request'));
            expect(
              request.messages.where((m) => m.role == 'user').first.text,
              'О чем этот проект?',
            );
            return [
              LlmToolCallEvent(
                LlmToolCall(
                  id: 'write-1',
                  name: 'write',
                  arguments: {'path': 'gameassist.php', 'content': '<?php'},
                ),
              ),
              LlmFinish('tool-calls'),
            ];
          case 3:
            expect(request.messages.last.text, contains('already has'));
            return [
              LlmToolCallEvent(
                LlmToolCall(
                  id: 'read-1',
                  name: 'read',
                  arguments: {'path': 'gameassist.php'},
                ),
              ),
              LlmFinish('tool-calls'),
            ];
          default:
            return [LlmTextDelta('Проверил файл.'), LlmFinish('stop')];
        }
      });
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        'О чем этот проект?',
      );

      expect(client.requests, hasLength(4));
      expect(session.messages.where((m) => m.diagnostic), isEmpty);
      expect(await file.lastModified(), modified);
      expect(await file.readAsBytes(), [
        0xef,
        0xbb,
        0xbf,
        ...'<?php'.codeUnits,
      ]);
    },
  );

  test(
    'Ollama retries invisible truncation and shortens the final retry',
    () async {
      const task = 'Что такое URL?';
      final earlierRequest = ChatMessage(
        id: 'earlier-user',
        role: 'user',
        parts: [TextPart('Предыдущая задача')],
      );
      session.messages.add(earlierRequest);
      final provider = ProviderConfig(
        id: 'ollama',
        type: 'ollama',
        baseURL: 'http://localhost',
        outputTokens: 8192,
      );
      late ScriptClient client;
      client = ScriptClient((request) {
        final attempt = client.requests.length;
        expect(
          request.ollamaOutputTokens ?? request.provider.outputTokens,
          [8192, 10240, 12288][attempt - 1],
        );
        expect(request.messages.map((message) => message.role), [
          'system',
          if (attempt < 3) 'user',
          'user',
        ]);
        expect(request.messages.last.text, task);
        return attempt < 3
            ? [LlmReasoningDelta('Варианты реализации'), LlmFinish('length')]
            : [LlmTextDelta('Готово.'), LlmFinish('stop')];
      });
      await run(
        SessionRunner(
          root: root.path,
          config: OpencodeConfig(
            selectedModel: 'ollama/test',
            providers: {'ollama': provider},
          ),
          store: store,
          client: client,
        ),
        task,
      );

      expect(client.requests, hasLength(3));
      expect(session.messages.first, same(earlierRequest));
      expect(session.messages.where((message) => message.synthetic), isEmpty);
      expect(
        session.messages.last.parts.whereType<TextPart>().single.text,
        'Готово.',
      );
    },
  );

  for (final recover in [true, false]) {
    test(
      'repeated unchanged writes give one recovery attempt (recover: $recover)',
      () async {
        final file = File('${root.path}/helpers.php');
        await file.writeAsString('<?php');
        late ScriptClient client;
        client = ScriptClient((request) {
          final attempt = client.requests.length;
          if (attempt == 4) {
            expect(request.messages.last.text, contains('unfinished step'));
            if (recover) {
              return [
                LlmToolCallEvent(
                  LlmToolCall(
                    id: 'verify',
                    name: 'read',
                    arguments: {'path': file.path},
                  ),
                ),
                LlmFinish('tool-calls'),
              ];
            }
          }
          if (recover && attempt == 5) {
            expect(request.messages.last.toolName, 'read');
            return [LlmTextDelta('Проверил файл.'), LlmFinish('stop')];
          }
          return [
            LlmToolCallEvent(
              LlmToolCall(
                id: 'write-$attempt',
                name: 'write',
                arguments: {
                  'path': attempt.isEven ? file.path : 'helpers.php',
                  'content': '<?php',
                },
              ),
            ),
            LlmFinish('tool-calls'),
          ];
        });

        await run(
          SessionRunner(
            root: root.path,
            config: config,
            store: store,
            client: client,
          ),
          'Доработай плагин.',
        );

        expect(client.requests, hasLength(recover ? 5 : 6));
        expect(
          session.messages.where((message) => message.synthetic),
          hasLength(1),
        );
        expect(session.messages.last.diagnostic, !recover);
        expect(
          session.messages.last.parts.whereType<TextPart>().single.text,
          contains(recover ? 'Проверил файл.' : 'after a recovery attempt'),
        );
        expect(await file.readAsString(), '<?php');
      },
    );
  }

  test(
    'advertises and runs the native shell, normalizing the POSIX bash alias',
    () async {
      final shell = Platform.isWindows ? 'Windows (cmd.exe /c)' : '/bin/sh -c';
      final command = Platform.isWindows ? 'echo %OS%' : 'uname -s';
      final output = Platform.isWindows
          ? 'Windows_NT'
          : Platform.isMacOS
          ? 'Darwin'
          : 'Linux';
      late ScriptClient client;
      client = ScriptClient((request) {
        if (client.requests.length == 1) {
          expect(request.messages.first.text, contains(shell));
          return [
            LlmToolCallEvent(
              LlmToolCall(
                id: 'shell-1',
                name: Platform.isWindows ? 'shell' : 'bash',
                arguments: {'command': command},
              ),
            ),
            LlmFinish('tool-calls'),
          ];
        }
        expect(request.messages.last.toolName, 'shell');
        expect(request.messages.last.text, contains(output));
        expect(
          request.messages[request.messages.length - 2].toolCalls.single.name,
          'shell',
        );
        return [LlmTextDelta('Готово.'), LlmFinish('stop')];
      });
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        'Проверь GameAssist.',
      );
      expect(client.requests, hasLength(2));
      expect(session.messages.where((message) => message.diagnostic), isEmpty);
    },
  );

  test(
    'identical shell output triggers recovery before the action budget',
    () async {
      final file = File('${root.path}/admin.php');
      final snapshot = '<?php // ${'x' * 250}';
      await file.writeAsString(snapshot);
      final previousTool = ToolPart(
        callId: 'old-read',
        tool: 'read',
        state: ToolState(status: 'completed', output: 'OLD SNAPSHOT'),
      );
      session.messages.addAll([
        ChatMessage(
          id: 'old-question',
          role: 'user',
          parts: [TextPart('Предыдущая задача')],
        ),
        ChatMessage(id: 'old-tool', role: 'assistant', parts: [previousTool]),
        ChatMessage(
          id: 'old-answer',
          role: 'assistant',
          parts: [TextPart('Предыдущий ответ')],
        ),
      ]);
      late ScriptClient client;
      client = ScriptClient((request) {
        final attempt = client.requests.length;
        expect(
          request.messages.any(
            (message) => message.text.contains('OLD SNAPSHOT'),
          ),
          isFalse,
        );
        expect(
          request.messages.any((message) => message.text == 'Предыдущий ответ'),
          isTrue,
        );
        if (attempt == 3) {
          expect(
            request.messages
                .where((message) => message.role == 'tool')
                .first
                .text,
            snapshot,
          );
          expect(
            request.messages.last.text,
            contains('identical to an earlier'),
          );
        }
        if (attempt == 4) {
          expect(request.messages.last.text, contains('identical output'));
          return [
            LlmToolCallEvent(
              LlmToolCall(
                id: 'update',
                name: 'write',
                arguments: {'path': 'admin.php', 'content': '<?php // updated'},
              ),
            ),
            LlmFinish('tool-calls'),
          ];
        }
        if (attempt == 5) {
          expect(request.messages.last.toolName, 'write');
          return [LlmTextDelta('Готово.'), LlmFinish('stop')];
        }
        return [
          LlmToolCallEvent(
            LlmToolCall(
              id: 'shell-$attempt',
              name: 'shell',
              arguments: {
                'command': Platform.isWindows
                    ? 'type admin.php'
                    : 'cat admin.php',
              },
            ),
          ),
          LlmFinish('tool-calls'),
        ];
      });

      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        'Доработай плагин.',
      );

      expect(client.requests, hasLength(5));
      expect(previousTool.state.output, 'OLD SNAPSHOT');
      expect(session.messages.where((message) => message.diagnostic), isEmpty);
      expect(await file.readAsString(), '<?php // updated');
    },
  );

  test(
    'native plan tool records steps in the session and lets work continue',
    () async {
      late ScriptClient client;
      client = ScriptClient((request) {
        switch (client.requests.length) {
          case 1:
            expect(
              request.tools.map((tool) => tool.name),
              containsAll(['update_plan', 'code_graph']),
            );
            return [
              LlmToolCallEvent(
                LlmToolCall(
                  id: 'plan',
                  name: 'update_plan',
                  arguments: {
                    'plan': [
                      {'step': 'Create hello.txt', 'status': 'in_progress'},
                      {'step': 'Verify the output', 'status': 'pending'},
                    ],
                  },
                ),
              ),
              LlmFinish('tool-calls'),
            ];
          case 2:
            expect(request.messages.last.toolName, 'update_plan');
            expect(
              request.messages.last.text,
              contains('[in_progress] Create hello.txt'),
            );
            return [
              LlmToolCallEvent(
                LlmToolCall(
                  id: 'write-hello',
                  name: 'write',
                  arguments: {'path': 'hello.txt', 'content': 'hello'},
                ),
              ),
              LlmFinish('tool-calls'),
            ];
          default:
            return [LlmTextDelta('Готово.'), LlmFinish('stop')];
        }
      });
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        'Создай файл hello.txt.',
      );

      expect(await File('${root.path}/hello.txt').readAsString(), 'hello');
      expect(client.requests, hasLength(3));
      expect(session.messages.where((message) => message.diagnostic), isEmpty);
    },
  );

  test(
    'a retryable stream interruption preserves text and discards unexecuted calls',
    () async {
      late ScriptClient client;
      client = ScriptClient((request) {
        if (client.requests.length == 1) {
          return [
            LlmTextDelta('Проверяю.'),
            LlmToolCallEvent(
              LlmToolCall(
                id: 'unconfirmed-write',
                name: 'write',
                arguments: {'path': 'unexpected.txt', 'content': 'unexpected'},
              ),
            ),
          ];
        }
        expect(request.messages.last.text, contains('interrupted'));
        expect(request.messages[request.messages.length - 2].text, 'Проверяю.');
        expect(
          request.messages.expand((message) => message.toolCalls),
          isEmpty,
        );
        return [LlmTextDelta('Продолжил.'), LlmFinish('stop')];
      }, failFirstStream: LlmException('Connection dropped', retryable: true));
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        'Продолжай.',
      );

      expect(client.requests, hasLength(2));
      expect(await File('${root.path}/unexpected.txt').exists(), isFalse);
      expect(
        session.messages
            .expand((message) => message.parts)
            .whereType<ToolPart>(),
        isEmpty,
      );
      expect(
        session.messages.last.parts.whereType<TextPart>().single.text,
        'Продолжил.',
      );
    },
  );

  test(
    'an implementation request retries a completion claim without tools',
    () async {
      late ScriptClient client;
      client = ScriptClient((request) {
        switch (client.requests.length) {
          case 1:
            return [LlmTextDelta('Модуль готов.'), LlmFinish('stop')];
          case 2:
            expect(
              request.messages.last.text,
              contains('native project tool call'),
            );
            return [
              LlmToolCallEvent(
                LlmToolCall(
                  id: 'create-age-module',
                  name: 'write',
                  arguments: {
                    'path': 'AgeCalculator.cs',
                    'content': 'class AgeCalculator {}',
                  },
                ),
              ),
              LlmFinish('tool-calls'),
            ];
          default:
            return [LlmTextDelta('Добавил модуль.'), LlmFinish('stop')];
        }
      });
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
        ),
        'Добавь модуль расчёта возраста.',
      );

      expect(client.requests, hasLength(3));
      expect(await File('${root.path}/AgeCalculator.cs').exists(), isTrue);
      expect(
        session.messages.where((message) => message.diagnostic),
        hasLength(1),
      );
    },
  );

  test(
    'partial status redirects implementation to source before editing',
    () async {
      await File('${root.path}/editor.dart').writeAsString('class Editor {}');
      final tools = defaultTools()
        ..removeWhere((tool) => tool.name == 'code_graph')
        ..add(
          Tool(
            name: 'code_graph',
            description: 'Graph',
            parameters: {},
            execute: (_, _) async =>
                ToolResult('Partial scan.\nBackground idle.'),
          ),
        );
      late ScriptClient client;
      client = ScriptClient((request) {
        final step = client.requests.length;
        final names = request.tools.map((tool) => tool.name);
        if (step == 2) {
          expect(names, isNot(contains('code_graph')));
          expect(names, containsAll(['glob', 'grep', 'read']));
          expect(request.messages.last.text, contains('Do not wait'));
        }
        if (step == 3) expect(names, contains('code_graph'));
        if (step >= 4) return [LlmTextDelta('Готово'), LlmFinish('stop')];
        return [
          LlmToolCallEvent(
            LlmToolCall(
              id: 'step-$step',
              name: ['code_graph', 'read', 'write'][step - 1],
              arguments: switch (step) {
                1 => {'operation': 'status'},
                2 => {'path': 'editor.dart'},
                _ => {'path': 'calls.dart', 'content': 'class Calls {}'},
              },
            ),
          ),
          LlmFinish('tool-calls'),
        ];
      });
      await run(
        SessionRunner(
          root: root.path,
          config: config,
          store: store,
          client: client,
          tools: tools,
        ),
        'Можешь начать писать модуль вызовов?',
      );
      expect(client.requests, hasLength(4));
      expect(await File('${root.path}/calls.dart').exists(), isTrue);
    },
  );

  test('duplicate graph query pauses graph until a real file read', () async {
    await File('${root.path}/editor.dart').writeAsString('class Editor {}');
    var queries = 0;
    final tools = defaultTools()
      ..removeWhere((tool) => tool.name == 'code_graph')
      ..add(
        Tool(
          name: 'code_graph',
          description: 'Graph',
          parameters: {},
          execute: (_, _) async {
            queries++;
            return ToolResult('Partial index');
          },
        ),
      );
    late ScriptClient client;
    client = ScriptClient((request) {
      final step = client.requests.length;
      final names = request.tools.map((tool) => tool.name);
      if (step == 3) {
        expect(names, isNot(contains('code_graph')));
        expect(request.messages.last.text, contains('Do not wait'));
      }
      if (step == 4) {
        expect(names, contains('code_graph'));
        return [LlmTextDelta('Found Editor'), LlmFinish('stop')];
      }
      return [
        LlmToolCallEvent(
          LlmToolCall(
            id: 'query-$step',
            name: step == 3 ? 'read' : 'code_graph',
            arguments: switch (step) {
              1 => {'operation': 'query', 'symbol': 'function'},
              2 => {'symbol': 'function', 'operation': 'query'},
              _ => {'path': 'editor.dart'},
            },
          ),
        ),
        LlmFinish('tool-calls'),
      ];
    });
    await run(
      SessionRunner(
        root: root.path,
        config: config,
        store: store,
        client: client,
        tools: tools,
      ),
      'Найди файл редактора',
    );
    expect(queries, 1);
    expect(client.requests, hasLength(4));
  });

  for (final repeat in [false, true]) {
    test(
      'implementation refocuses after read-only stop or repeat=$repeat',
      () async {
        const task = 'Можешь начать писать модуль вызовов?';
        await File('${root.path}/editor.dart').writeAsString('class Editor {}');
        late ScriptClient client;
        client = ScriptClient((request) {
          final step = client.requests.length;
          if (step == 2 && !repeat) {
            return [LlmTextDelta('Что ещё прочитать?'), LlmFinish('stop')];
          }
          if (step == 3) {
            expect(request.messages.last.text, contains(task));
            expect(
              request.messages.last.text,
              contains('Reuse previous reads'),
            );
          }
          if (step > 3) return [LlmTextDelta('Готово'), LlmFinish('stop')];
          return [
            LlmToolCallEvent(
              LlmToolCall(
                id: 'tool-$step',
                name: step == 3 ? 'write' : 'read',
                arguments: step == 3
                    ? {'path': 'calls.dart', 'content': 'class Calls {}'}
                    : {'path': 'editor.dart'},
              ),
            ),
            LlmFinish('tool-calls'),
          ];
        });
        await run(
          SessionRunner(
            root: root.path,
            config: config,
            store: store,
            client: client,
          ),
          task,
        );
        expect(client.requests, hasLength(4));
        expect(await File('${root.path}/calls.dart').exists(), isTrue);
      },
    );
  }

  test('deleted session cannot be resurrected by late persistence', () async {
    final pending = store.persist(session);
    await store.delete(session.id);
    await pending;
    await store.persist(session);
    expect(await SessionStore(root.path).list(), isEmpty);
  });
}
