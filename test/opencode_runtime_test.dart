// Focused regressions; no real model required. Live smoke: tool/agent_readme_diagnostic.dart.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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

  test('global settings use app support and retain project overrides',() async {
    final previous = OpencodeConfig.settingsDirectory;
    addTearDown(() { OpencodeConfig.settingsDirectory = previous; });
    final support = Directory('${root.path}/app support');
    OpencodeConfig.settingsDirectory = () async => support;
    await config.saveGlobal();
    expect(await File('${support.path}/.tamtoot/opencode.json').exists(),isTrue);
    expect((await OpencodeConfig.loadGlobal()).selectedModel,'ollama/test');
    await OpencodeConfig(selectedModel:'ollama/local').save(root.path);
    expect((await OpencodeConfig.load(root.path)).selectedModel,'ollama/local');
    expect((await OpencodeConfig.loadGlobal()).selectedModel,'ollama/test');
  });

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

  test('stop during prompt persistence never starts the provider', () async {
    final client = ScriptClient((_) => [LlmFinish('stop')]);
    final runner = SessionRunner(
      root: root.path, config: config, store: store, client: client,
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
      root: root.path, config: config, store: store, client: client,
    );
    final listening = Completer<void>();
    client.events.onListen = listening.complete;
    await runner.prompt(session, 'Создай файл late.txt');
    await listening.future.timeout(const Duration(seconds: 3));
    final write = LlmToolCallEvent(LlmToolCall(
      id: 'late', name: 'write', arguments: {'path': 'late.txt', 'content': 'oops'},
    ));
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
      root: root.path, config: config, store: store,
      tools: [
        Tool(name: 'write', description: 'write', parameters: {}, execute: (args, ctx) async {
          started.complete();
          await resume.future;
          return write.execute(args, ctx);
        }),
      ],
      client: ScriptClient((_) => [
        LlmToolCallEvent(LlmToolCall(
          id: 'slow', name: 'write', arguments: {'path': 'late.txt', 'content': 'oops'},
        )),
        LlmFinish('tool-calls'),
      ]),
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
      SessionRunner(root: root.path, config: config, store: store, client: client),
      createRequest,
    );
    expect(client.requests, hasLength(2));
    expect(await File('${root.path}/helloworld.txt').readAsString(), 'привет мир');
  });

  for (final scenario in ['chat', 'existing', 'prose', 'other path', 'negated']) {
    test('text write is ignored for $scenario', () async {
      final file = File('${root.path}/helloworld.txt');
      if (scenario == 'existing') await file.writeAsString('original');
      final client = ScriptClient((_) => [
        LlmTextDelta(scenario == 'prose' ? 'Example: $textWrite' : textWrite),
        LlmFinish('stop'),
      ]);
      await run(
        SessionRunner(root: root.path, config: config, store: store, client: client),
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

  test('partial status redirects implementation to source before editing', () async {
    await File('${root.path}/editor.dart').writeAsString('class Editor {}');
    final tools = defaultTools()
      ..removeWhere((tool) => tool.name == 'code_graph')
      ..add(
        Tool(
          name: 'code_graph',
          description: 'Graph',
          parameters: {},
          execute: (_, _) async => ToolResult('Partial scan.\nBackground idle.'),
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
  });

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
    test('implementation refocuses after read-only stop or repeat=$repeat', () async {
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
          expect(request.messages.last.text, contains('Reuse previous reads'));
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
    });
  }

  test('deleted session cannot be resurrected by late persistence', () async {
    final pending = store.persist(session);
    await store.delete(session.id);
    await pending;
    await store.persist(session);
    expect(await SessionStore(root.path).list(), isEmpty);
  });
}
