// dart run tool/agent_creation_diagnostic.dart OLLAMA_URL MODEL
import 'dart:io';
import 'package:tamtoot/core/opencode/config.dart';
import 'package:tamtoot/core/opencode/llm.dart';
import 'package:tamtoot/core/opencode/runner.dart';
import 'package:tamtoot/core/opencode/session.dart';
import 'package:tamtoot/core/opencode/tools.dart';

class LiveClient extends LlmClient {
  int responses = 0;
  @override
  Stream<LlmEvent> stream(LlmRequest request) {
    var counted = false;
    return super.stream(request).map((event) {
      if (!counted && (event is LlmTextDelta || event is LlmToolCallEvent)) {
        responses++;
        counted = true;
      }
      if (event is LlmToolCallEvent) {
        stdout.writeln('native ${event.call.name} ${event.call.arguments["path"]}');
      }
      return event;
    });
  }
}

Future<void> main(List<String> args) async {
  final base = await Directory('build/agent-creation').create(recursive: true);
  final root = (await base.createTemp('run-')).absolute;
  stdout.writeln('${root.path} model=${args[1]}');
  final store = SessionStore(root.path);
  final session = await store.create();
  final client = LiveClient();
  final runner = SessionRunner(
    root: root.path,
    store: store,
    client: client,
    config: OpencodeConfig(
      selectedModel: 'ollama/${args[1]}',
      providers: {
        'ollama': ProviderConfig(
          id: 'ollama',
          type: 'ollama',
          baseURL: args[0],
          think: false,
        ),
      },
    ),
    // Custom tools force the provider round trip instead of local shortcuts.
    tools: [
      for (final t in defaultTools())
        if (const {'mkdir', 'read', 'write'}.contains(t.name))
          Tool(
            name: t.name,
            description: t.description,
            parameters: t.parameters,
            execute: (input, c) async {
              final path = input['path'];
              if (path is! String ||
                  !c.resolve(path).inside ||
                  path.split(RegExp(r'[/\\]')).any((s) => s.startsWith('.'))) {
                throw const ToolFailure('Use a project-relative path.');
              }
              return t.execute(input, c);
            },
          ),
    ],
  );
  final expected = <String, String?>{};
  for (final (task, path, kind) in [
    ('Crete new8 folder game', 'game', 'dir'),
    ('Crete new8 folder game', 'game', 'dir'),
    ('create  new index html file', 'index.html', 'html'),
    ('Create new folder gallery', 'gallery', 'dir'),
    (
      'Create a new file gallery/about.html with an HTML heading Gallery',
      'gallery/about.html',
      'Gallery',
    ),
    ('Создай папку notes', 'notes', 'dir'),
    (
      'Создай файл notes/start.txt с текстом «Привет мир»',
      'notes/start.txt',
      'Привет мир',
    ),
  ]) {
    stdout.writeln('TASK $task');
    final before = client.responses;
    await runner.prompt(session, task);
    final timer = Stopwatch()..start();
    while (runner.isBusy(session.id)) {
      if (timer.elapsed.inSeconds > 150) {
        await runner.stop(session.id);
        throw StateError('Timeout');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final actual = <String, String?>{};
    await for (final e in root.list(recursive: true, followLinks: false)) {
      final key = e.path
          .substring(root.path.length + 1)
          .replaceAll(Platform.pathSeparator, '/');
      if (key == '.tamtoot' || key.startsWith('.tamtoot/')) continue;
      if (e is Link) throw StateError('Unexpected link');
      actual[key] = e is File ? await e.readAsString() : null;
    }
    final content = actual[path];
    final valid = switch (kind) {
      'dir' => actual.containsKey(path) && content == null,
      'html' =>
        content != null &&
            RegExp(r'<html\b', caseSensitive: false).hasMatch(content),
      'Gallery' =>
        content != null &&
            RegExp(
              r'<h[1-6][^>]*>\s*Gallery\s*</h[1-6]>',
              caseSensitive: false,
            ).hasMatch(content),
      _ => content?.trim() == kind,
    };
    final intact = expected.entries.every(
      (e) => actual.containsKey(e.key) && actual[e.key] == e.value,
    );
    expected.putIfAbsent(path, () => content);
    final ok =
        valid &&
        intact &&
        client.responses > before &&
        actual.keys.toSet().difference(expected.keys.toSet()).isEmpty;
    stdout.writeln(
      '${ok ? "PASS" : "FAIL"} $path responses=${client.responses - before} tree=${actual.keys.toList()}',
    );
    if (!ok) exitCode = 1;
  }
}
