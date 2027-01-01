import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/core/opencode/config.dart';
import 'package:tamtoot/core/opencode/llm.dart';
import 'package:tamtoot/core/opencode/model_capabilities.dart';
import 'package:tamtoot/core/opencode/runner.dart';
import 'package:tamtoot/core/opencode/session.dart';

void main() {
  late Directory root;
  late HttpServer server;
  late List<Map> probes, chats;
  late Object metadata;
  var rejectNative = false;
  late List<String> replies;
  late ProviderConfig provider;
  late AgentSession session;
  late SessionStore store;
  late SessionRunner runner;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('adaptive-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    probes = [];
    chats = [];
    replies = [];
    rejectNative = false;
    metadata = {
      'model_info': {
        'general.architecture': 'local',
        'local.context_length': 65536,
        'general.parameter_count': 3000000000,
      },
      'capabilities': ['completion', 'tools', 'thinking'],
      'thinking': {
        'values': [false, true],
      },
    };
    server.listen((req) async {
      final raw = await utf8.decoder.bind(req).join();
      final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map;
      final res = req.response;
      res.headers.contentType = ContentType.json;
      if (req.uri.path == '/api/show' || req.uri.path == '/v1/models') {
        probes.add(body);
        if (metadata is int) {
          res.statusCode = metadata as int;
        } else {
          res.write(jsonEncode(metadata));
        }
      } else if (req.uri.path == '/api/chat') {
        chats.add(body);
        if (rejectNative && body.containsKey('tools')) {
          res.statusCode = 400;
          res.write(jsonEncode({'error': 'demo does not support tools'}));
          await res.close();
          return;
        }
        res.writeln(
          jsonEncode({
            'done': true,
            'done_reason': 'stop',
            'message': {
              'role': 'assistant',
              'content': replies.isEmpty ? 'ok' : replies.removeAt(0),
            },
          }),
        );
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
    provider = ProviderConfig(
      id: 'ollama',
      baseURL: 'http://127.0.0.1:${server.port}',
      type: 'ollama',
      autoTune: true,
      think: false,
    );
    store = SessionStore(root.path);
    session = await store.create();
    runner = SessionRunner(
      root: root.path,
      store: store,
      config: OpencodeConfig(
        selectedModel: 'ollama/demo',
        providers: {'ollama': provider},
      ),
    );
  });
  tearDown(() async {
    await server.close(force: true);
    await root.delete(recursive: true);
  });
  Future<void> run(String task) async {
    await runner.prompt(session, task);
    while (runner.isBusy(session.id)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test(
    'Ollama probes once and adapts each turn without sending work to show',
    () async {
      await run('Hello');
      await run('Analyze architecture');
      expect(probes, [
        {'model': 'demo'},
      ]);
      expect(chats.first['options']['num_ctx'], 8192);
      expect(chats.first['think'], false);
      expect(chats.last['think'], true);
      expect(chats.last['options']['num_ctx'], 16384);
      expect(chats.first['tools'], isNotEmpty);
      expect(session.messages.last.usage?['automatic'], 1);
      expect(provider.contextTokens, 32768);
    },
  );
  test('named reasoning levels and hard limits reach the wire', () async {
    metadata = {
      'context_length': 4096,
      'thinking': {
        'values': ['low', 'medium', 'high'],
      },
    };
    await run('Hello');
    expect(chats.single['think'], 'low');
    expect(chats.single['options']['num_ctx'], 4096);
    expect(chats.single['options']['num_predict'], 2048);
  });
  test(
    'text-only server reads a real file without native tool metadata',
    () async {
      metadata = {
        'capabilities': ['completion'],
      };
      await File('${root.path}/notes.txt').writeAsString('kept');
      replies = [
        '<tool_call>{"name":"read","arguments":{"path":"notes.txt"}}</tool_call>',
        'ok',
      ];
      await run('inspect notes');
      expect(chats, hasLength(2));
      expect(chats.first.containsKey('tools'), false);
      expect(chats.first['messages'].first['content'], contains('<tool_call>'));
      final messages = chats.last['messages'] as List;
      expect(messages.last['content'], contains('kept'));
      expect(
        messages.any((m) => m['role'] == 'tool' || m.containsKey('tool_calls')),
        false,
      );
      expect(session.messages.last.usage?['toolMode'], 1);
    },
  );
  test('missing metadata uses configured settings', () async {
    metadata = 404;
    await run('hello');
    expect(chats.single['options']['num_ctx'], 32768);
    expect(chats.single['think'], false);
    expect(session.messages.last.usage?['automatic'], 0);
  });
  test('native rejection retries once and remembers text mode', () async {
    rejectNative = true;
    await run('hello');
    expect(chats, hasLength(2));
    expect(chats.first.containsKey('tools'), true);
    expect(chats.last.containsKey('tools'), false);
    await run('hello again');
    expect(chats, hasLength(3));
    expect(chats.last.containsKey('tools'), false);
    expect(probes, hasLength(1));
  });
  test('strict native mode never downgrades on rejection', () async {
    runner.config.nativeTools = true;
    rejectNative = true;
    await run('hello');
    expect(chats, hasLength(1));
    expect(session.messages.last.diagnostic, true);
  });
  test('manual mode skips the probe and survives config reload', () async {
    final cfg = OpencodeConfig(
      selectedModel: 'ollama/demo',
      providers: {
        'ollama': ProviderConfig(
          id: 'ollama',
          type: 'ollama',
          baseURL: provider.baseURL,
          contextTokens: 65536,
          think: true,
        ),
      },
    );
    await cfg.save(root.path);
    runner = SessionRunner(
      root: root.path,
      store: store,
      config: await OpencodeConfig.load(root.path),
    );
    await run('hello');
    expect(probes, isEmpty);
    expect(chats.single['options']['num_ctx'], 65536);
    expect(chats.single['think'], true);
  });
  test(
    'compatible catalog selects exact model and does not infer tools from ID',
    () async {
      metadata = {
        'data': [
          {'id': 'other', 'context_length': 512},
          {
            'id': 'demo',
            'max_model_len': 12000,
            'supports_function_calling': false,
            'supported_reasoning_efforts': ['low', 'medium'],
          },
        ],
      };
      final compatible = ProviderConfig(
        id: 'proxy',
        type: 'openai-compatible',
        baseURL: '${provider.baseURL}/v1',
        autoTune: true,
      );
      final catalog = ModelCatalog();
      final selected = await catalog.lookup(compatible, 'demo');
      expect(selected!.tools, false);
      expect(selected.tune(compatible, 'debug', 0).thinkingLevel, 'medium');
      expect(selected.tune(compatible, 'debug', 0).contextTokens, 12000);
      expect(await catalog.lookup(compatible, 'unknown'), isNull);
      expect(probes, hasLength(2));
    },
  );
}
