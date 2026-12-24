// dart run tool/agent_mobile_diagnostic.dart OLLAMA_URL MODEL [--resume PATH N]
// Runs 20 local-agent iterations: C# notes API, then a Flutter mobile client.
import 'dart:io';

import 'package:tamtoot/core/opencode/config.dart';
import 'package:tamtoot/core/opencode/llm.dart';
import 'package:tamtoot/core/opencode/message.dart';
import 'package:tamtoot/core/opencode/runner.dart';
import 'package:tamtoot/core/opencode/session.dart';
import 'package:tamtoot/core/opencode/tools.dart';

const flutterBin = '/Users/latin/Documents/Flutter/3_44_1/bin';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    throw ArgumentError('OLLAMA_URL MODEL required');
  }
  Directory root;
  var iteration = 0;
  AgentSession? restored;
  SessionStore? restoredStore;
  if (args.contains('--resume')) {
    final i = args.indexOf('--resume');
    root = Directory(args[i + 1]).absolute;
    iteration = int.parse(args[i + 2]);
    restoredStore = SessionStore(root.path);
    restored = (await restoredStore.list()).single;
    final snapshot = Directory('${root.path}/step-$iteration');
    if (await snapshot.exists()) {
      await for (final entity in root.list()) {
        final name = entity.path.split(Platform.pathSeparator).last;
        if (name.startsWith('step-') || name == '.tamtoot') continue;
        await entity.delete(recursive: true);
      }
      await _copyProject(snapshot, root);
    }
    await for (final entity in root.list()) {
      final name = entity.path.split(Platform.pathSeparator).last;
      final match = RegExp(r'^step-(\d+)$').firstMatch(name);
      if (match != null && int.parse(match.group(1)!) > iteration) {
        await entity.delete(recursive: true);
      }
    }
    stdout.writeln('Resumed $iteration steps from ${root.path}');
  } else {
    root = await Directory('build/mobile-notes').create(recursive: true).then((
      dir,
    ) async {
      final stamp = DateTime.now().toIso8601String().replaceAll(':', '');
      return (await dir.createTemp('run-$stamp-')).absolute;
    });
  }
  stdout.writeln(root.path);

  final store = restoredStore ?? SessionStore(root.path);
  final session = restored ?? await store.create(title: 'Mobile notes 20 steps');
  final pathEnv = [
    flutterBin,
    '/usr/local/share/dotnet',
    Platform.environment['PATH'] ?? '',
  ].join(':');

  SessionRunner makeRunner() {
    return SessionRunner(
      root: root.path,
      store: store,
      config: OpencodeConfig(
        selectedModel: 'ollama/${args[1]}',
        providers: {
          'ollama': ProviderConfig(
            id: 'ollama',
            type: 'ollama',
            baseURL: args[0],
            think: false,
            contextTokens: 32768,
            outputTokens: 4096,
            timeoutSeconds: 1200,
          ),
        },
      ),
      tools: [
        for (final tool in defaultTools())
          Tool(
            name: tool.name,
            description: tool.description,
            parameters: tool.parameters,
            execute: (input, context) async {
              stdout.writeln('  ${tool.name} ${_brief(input)}');
              return tool.execute(input, context);
            },
          ),
      ],
    );
  }

  Future<void> restoreLastPass() async {
    if (iteration > 0) {
      final snapshot = Directory('${root.path}/step-$iteration');
      if (!await snapshot.exists()) return;
      await for (final entity in root.list()) {
        final name = entity.path.split(Platform.pathSeparator).last;
        if (name.startsWith('step-') || name == '.tamtoot') continue;
        await entity.delete(recursive: true);
      }
      await _copyProject(snapshot, root);
      return;
    }
    await for (final entity in root.list()) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (name.startsWith('step-') || name == '.tamtoot') continue;
      await entity.delete(recursive: true);
    }
  }

  Future<String> verify(int step) async {
    final stale = Directory('${root.path}/step-$step');
    if (await stale.exists()) await stale.delete(recursive: true);
    final result = await Process.run(
      'python3',
      ['tool/check_mobile.py', root.path, '--step', '$step', '--live'],
      workingDirectory: Directory.current.path,
      environment: {...Platform.environment, 'PATH': pathEnv},
    );
    final report = '${result.stdout}${result.stderr}'.trim();
    if (result.exitCode > 1) {
      throw StateError('Checker unavailable: $report');
    }
    final lines = report.split('\n').where((line) => line.trim().isNotEmpty);
    final last = lines.isEmpty ? report : lines.last;
    if (last == '$step: PASS') {
      final snapshot = Directory('${root.path}/step-$step');
      if (await snapshot.exists()) await snapshot.delete(recursive: true);
      await snapshot.create();
      await _copyProject(root, snapshot);
    }
    return last;
  }

  for (final task in mobileTasks.skip(iteration)) {
    var feedback = '';
    for (var attempt = 1; attempt <= 3; attempt++) {
      final runner = makeRunner();
      final timer = Stopwatch()..start();
      stdout.writeln('STEP ${iteration + 1} ATTEMPT $attempt');
      await runner.prompt(
        session,
        '$task\n'
        'Работай в корне текущего проекта. Папки: backend для C#, mobile для Flutter. '
        'API слушай на http://127.0.0.1:5088. Не коммить и не пушь. '
        'Если backend или mobile уже созданы, не вызывай dotnet new и flutter create повторно. '
        'Используй инструменты, читай файлы перед правкой, сохраняй уже работающее. '
        'Для правки бери короткий уникальный фрагмент. Не ставь replaceAll на перевод строки. '
        'Не удаляй app.Run() из backend/Program.cs. Типы C# объявляй только после app.Run(). Не указывай выдуманный workdir. '
        'Проверь сборку через shell: dotnet build для backend, flutter analyze для mobile. '
        'Ответь одним-двумя короткими предложениями. $feedback',
      );
      while (runner.isBusy(session.id)) {
        if (timer.elapsed.inMinutes >= 60) {
          await runner.stop(session.id);
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      final reply = session.messages.reversed
          .where((message) => message.role == 'assistant')
          .expand((message) => message.parts.whereType<TextPart>())
          .map((part) => part.text)
          .where((text) => text.trim().isNotEmpty)
          .firstOrNull;
      stdout.writeln('${timer.elapsed} ${reply ?? ''}');
      final report = await verify(iteration + 1);
      stdout.writeln(report);
      if (report == '${iteration + 1}: PASS') break;
      if (attempt == 3) {
        await restoreLastPass();
        stderr.writeln(report);
        exit(1);
      }
      await restoreLastPass();
      feedback =
          'Независимая проверка не прошла: $report. Файлы возвращены к последней успешной версии. Прочитай их заново и добавь только недостающее. Не чини уже откатанный код и не ломай рабочие обработчики.';
    }
    iteration++;
  }
}

String _brief(Map<String, dynamic> input) {
  final path = input['path'] ?? input['command'] ?? input['pattern'] ?? '';
  final text = '$path';
  return text.length > 120 ? '${text.substring(0, 120)}…' : text;
}

Future<void> _copyProject(Directory root, Directory snapshot) async {
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    final relative = entity.path.substring(root.path.length + 1);
    if (relative.startsWith('step-') ||
        relative.startsWith('.tamtoot') ||
        relative.contains('/.dart_tool') ||
        relative.contains('/bin/') ||
        relative.contains('/obj/') ||
        relative.contains('/build/') ||
        relative.startsWith('build/') ||
        relative.contains('/.git')) {
      continue;
    }
    final dest = '${snapshot.path}/$relative';
    if (entity is Directory) {
      await Directory(dest).create(recursive: true);
    } else if (entity is File) {
      await File(dest).parent.create(recursive: true);
      await entity.copy(dest);
    }
  }
}

const mobileTasks = [
  'Создай backend ASP.NET Core Minimal API (.NET 8) в папке backend. Можно выполнить dotnet new web -o backend --framework net8.0. Затем прочитай backend/Program.cs и добавь GET /health с JSON {"ok":true}. Обязательно оставь app.Run(); в конце файла. Не запускай сервер надолго: для проверки достаточно dotnet build backend. Адрес API: http://127.0.0.1:5088.',
  'Прочитай backend/Program.cs. Создай отдельный файл backend/Note.cs с public record Note(string Id, string Title, string Body, bool Done); В Program.cs добавь список заметок и GET /notes, который возвращает JSON-массив. Не объявляй тип Note внутри Program.cs. Сохрани GET /health и app.Run(). Пока список может быть пустым. Собери dotnet build backend.',
  'Прочитай backend/Program.cs и backend/Note.cs. Добавь POST /notes. Входной JSON: title, body, done. Создай новый id через Guid.NewGuid().ToString(). У record свойства только init, поэтому собери заметку так: var created = note with { Id = Guid.NewGuid().ToString() }; notes.Add(created); return Results.Created("/notes/" + created.Id, created); Сохрани GET /health, GET /notes и app.Run(). Собери dotnet build backend.',
  'GET /notes/{id} возвращает заметку. Если id нет — 404.',
  'PUT /notes/{id} обновляет title, body и done. Возвращает обновлённую заметку. Нет id — 404.',
  'DELETE /notes/{id} удаляет заметку. Успех 200 или 204. Нет id — 404.',
  'GET /notes?q= фильтрует по title и body без учёта регистра. Пустой или отсутствующий q возвращает все. Параметр сделай необязательным: string? q = null. Сохрани GET /notes без query.',
  'Сохраняй заметки в backend/notes.json после каждого изменения и загружай файл при старте. Если файла нет — пустой список. Подключи это в Program.cs: загрузи список при старте и сохраняй после POST, PUT и DELETE. Пиши файл рядом с Program.cs. Сервер стартует из папки backend, поэтому в коде используй notes.json и не склеивай путь backend/backend/notes.json. Обнови существующие обработчики, не добавляй второй POST/PUT/DELETE на тот же путь. using пиши в начале файла. Можно заменить Program.cs целиком, если сохранишь все текущие маршруты и app.Run(). Не ограничивайся созданием пустого notes.json.',
  'Включи CORS: разреши любой origin, методы GET POST PUT DELETE OPTIONS и заголовок Content-Type.',
  'Добавь GET /notes/stats с JSON total, done, open. total = done + open.',
  'Создай Flutter-приложение командой flutter create --project-name notes_mobile mobile. В lib/main.dart объяви виджет NotesApp с конструктором const NotesApp({super.key}). Русский заголовок Заметки. Ключи виджетов: notes-list, empty-state, create-note. Пока список пустой. Проверь flutter analyze.',
  'Подключи пакет http. NotesApp читает GET /notes с адреса из String.fromEnvironment("API_BASE", defaultValue: "http://127.0.0.1:5088"). Покажи title каждой заметки с ключом note-title. Сохрани empty-state если список пуст.',
  'По create-note открывай экран создания. Поля title-field и body-field, кнопка save-note. Сохранение делает POST /notes и возвращает к списку.',
  'По нажатию на заметку открывай редактирование с ключом edit-note. save-note делает PUT /notes/{id} и обновляет список.',
  'Добавь удаление с ключом delete-note и подтверждением. DELETE /notes/{id}, затем обнови список.',
  'Добавь поиск search-field. При вводе запрашивай GET /notes?q= и обновляй список.',
  'На элементе списка добавь переключатель note-done. Изменение отправляет PUT с новым done.',
  'Покажи загрузку, ошибку сети с ключом error-state и кнопку retry для повторного запроса.',
  'Добавь обновление списка ключом refresh, достаточно кнопки или RefreshIndicator. После успешной загрузки кэшируй последний JSON и покажи его, если сеть недоступна.',
  'Доработай мобильную вёрстку: крупные кнопки, отступы SafeArea, удобно на узком экране. Сохрани все ключи и функции. Тема может быть светлой или тёмной.',
];
