// Opt-in end-to-end agent test. Requires .NET 8 and an Ollama endpoint.
// dart run tool/agent_csharp_diagnostic.dart OLLAMA_URL MODEL
import 'dart:convert';
import 'dart:io';

import 'package:tamtoot/core/opencode/config.dart';
import 'package:tamtoot/core/opencode/llm.dart';
import 'package:tamtoot/core/opencode/message.dart';
import 'package:tamtoot/core/opencode/runner.dart';
import 'package:tamtoot/core/opencode/session.dart';
import 'package:tamtoot/core/opencode/tools.dart';

class _TraceClient extends LlmClient {
  @override
  Stream<LlmEvent> stream(LlmRequest request) async* {
    final timer = Stopwatch()..start();
    var reasoning = 0;
    await for (final event in super.stream(request)) {
      if (event is LlmReasoningDelta) reasoning += event.text.length;
      if (event is LlmToolCallEvent) {
        stdout.writeln('  ${timer.elapsed.inSeconds}s: ${event.call.name}');
      }
      if (event is LlmFinish) {
        stdout.writeln(
          '  ${timer.elapsed.inSeconds}s: ${event.reason}; reasoning chars=$reasoning',
        );
      }
      yield event;
    }
  }
}

Future<void> main(List<String> args) async {
  if (args.length != 2) throw ArgumentError('OLLAMA_URL MODEL required');
  final temp = Platform.isMacOS
      ? Directory('/private/tmp')
      : Directory.systemTemp;
  final workspace = await temp.createTemp('tamtoot-csharp-');
  stdout.writeln('Workspace: ${workspace.path}');
  final project = await Directory('${workspace.path}/project').create();
  await File('${project.path}/Profile.csproj').writeAsString('''
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
</Project>
''');
  final store = SessionStore(workspace.path);
  final session = await store.create(title: 'C# five-turn diagnostic');
  final toolContext = ToolContext(
    root: project.path,
    sessionId: session.id,
    callId: 'fixture',
  );
  var writable = <String>{};
  Future<String> Function()? verifyAfterEdit;
  Stopwatch? verifiedAt;
  final tools = [
    for (final tool in defaultTools())
      if (tool.name == 'read' || tool.name == 'glob' || tool.name == 'grep')
        tool
      else if (tool.name == 'write' || tool.name == 'edit')
        Tool(
          name: tool.name,
          description: tool.description,
          parameters: tool.parameters,
          execute: (input, context) async {
            final path = context
                .resolve(input['path'] as String? ?? '')
                .absolute;
            if (!writable.contains(path)) {
              throw const ToolFailure(
                'This test stage permits edits only to the files listed in the prompt.',
              );
            }
            if (verifiedAt != null) {
              return ToolResult(
                'Changes are already independently verified. Finish this turn.',
              );
            }
            final result = await tool.execute(input, context);
            final check = await verifyAfterEdit?.call();
            return check == null
                ? result
                : ToolResult(
                    '${result.content}\n$check',
                    metadata: result.metadata,
                  );
          },
        ),
  ];
  final runner = SessionRunner(
    root: project.path,
    store: store,
    client: _TraceClient(),
    // The test driver owns process execution and provides real check results.
    tools: tools,
    config: OpencodeConfig(
      selectedModel: 'ollama/${args[1]}',
      providers: {
        'ollama': ProviderConfig(
          id: 'ollama',
          type: 'ollama',
          baseURL: args[0],
          think: false,
          timeoutSeconds: 90,
        ),
      },
    ),
  );
  Future<String> runProgram(String input) async {
    final process = await Process.start('dotnet', [
      '${workspace.path}/artifacts/bin/Profile/debug/Profile.dll',
    ], workingDirectory: project.path);
    final stdoutText = process.stdout.transform(utf8.decoder).join();
    final stderrText = process.stderr.transform(utf8.decoder).join();
    process.stdin.write(input);
    await process.stdin.close();
    final exit = await process.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        process.kill();
        throw StateError('The generated program did not exit.');
      },
    );
    if (exit != 0) throw StateError(await stderrText);
    return stdoutText;
  }

  final prompts = [
    'В существующем проекте C# создай Program.cs. Консольная программа читает имя одной строкой из stdin через Console.ReadLine(), '
        'читай stdin даже при перенаправленном вводе, без Console.IsInputRedirected. '
        'Сохраняй введённое значение в profile.txt в текущей рабочей папке (Directory.GetCurrentDirectory()) и выводит имя. При запуске без '
        'ввода или с пустой строкой показывает сохранённое имя. Непустой ввод '
        'должен создать или перезаписать profile.txt. Используй только .NET 8.',
    'Доработай эту же программу: теперь введённая строка содержит ФИО полностью. '
        'Сохраняй и выводи его целиком, не отбрасывай части. Сохрани поддержку чтения '
        'предыдущего значения из profile.txt при пустом вводе. Перед чтением строки '
        'выводи приглашение «ФИО:» отдельной строкой.',
    'Добавь отдельный модуль AgeCalculator.cs, вычисляющий полное число лет по дате рождения '
        'с учётом дня рождения. Сохрани обработку ФИО: пустая первая строка выводит '
        'сохранённое значение из profile.txt, непустая сохраняется и выводится. После строки ФИО '
        'добавь ещё один Console.ReadLine() после существующего вывода имени. '
        'Используй edit, чтобы сохранить ветки записи и загрузки ФИО в Program.cs. '
        'Вторая строка даты в формате YYYY-MM-DD необязательна. Для корректной '
        'даты выведи целый возраст отдельной строкой. Пустая дата не мешает чтению ФИО.',
    'Преобразуй текущий Profile.csproj в ASP.NET Core (.NET 8, Microsoft.NET.Sdk.Web). '
        'Сделай Minimal API в Program.cs через WebApplication.CreateBuilder, MapGet, '
        'MapPost с типизированным JSON-параметром и Results.Ok. '
        'Раздавай wwwroot через app.UseDefaultFiles() и app.UseStaticFiles(). '
        'Вызови AgeCalculator.CalculateAge(date) без директивы using AgeCalculator. '
        'DTO запроса объяви в конце Program.cs как record ProfileRequest(string FullName, string? BirthDate). '
        'Для необязательного возраста используй int? age, не age = null в анонимном объекте. '
        'Создай форму wwwroot/index.html '
        'с полями fullName и birthDate и отправкой JSON через fetch POST /api/profile. '
        'POST сохраняет ФИО в существующий profile.txt и возвращает JSON fullName и age. '
        'При отсутствии даты age может быть null. GET /api/profile возвращает сохранённое fullName. '
        'Раздавай форму на GET /. Сборку и запуск выполнит внешний тест.',
    'В существующем ASP.NET Core проекте настрой точный CORS origin http://localhost:5173, '
        'разреши GET, POST, Content-Type и Authorization. Используй JwtBearer 8.0.15. '
        'POST /api/login принимает JSON username и password, возвращает JSON token с подписанным '
        'JWT (проверь подпись и срок действия), при неверных данных должен вернуть 401. '
        'Читай Auth:Username, Auth:Password и Auth:SigningKey из конфигурации, не добавляй '
        'секреты в репозиторий. Защити GET и POST /api/profile через Bearer JWT. '
        'Дополни HTML логином и отправкой Bearer токена из JS, сохрани форму ФИО и даты. '
        'Токен держи в памяти страницы. Сборку и запуск выполнит внешний тест.',
  ];
  Future<void> verifyTurn(int index) async {
    final build = await Process.run('dotnet', [
      'build',
      'Profile.csproj',
      '--nologo',
      '-p:NuGetAudit=false',
      '--artifacts-path',
      '${workspace.path}/artifacts',
    ], workingDirectory: project.path);
    if (build.exitCode != 0) {
      throw StateError('${build.stdout}\n${build.stderr}');
    }
    if (index >= 3) {
      await _verifyWeb(project, workspace, authenticated: index == 4);
      return;
    }
    final name = index == 0 ? 'Николай' : 'Латин Николай Иванович';
    final today = DateTime.now();
    final birthday = '${today.year - 30}-01-01';
    final output = await runProgram(
      index == 2 ? '$name\n$birthday\n' : '$name\n',
    );
    final saved = await File('${project.path}/profile.txt').readAsString();
    final recalled = await runProgram('\n');
    if (saved.trim() != name ||
        !output.contains(name) ||
        !recalled.contains(name)) {
      throw StateError(
        'Сценарий передал имя через stdin, без аргументов командной строки. '
        'Ожидалось сохранение в profile.txt и вывод при повторном пуске с пустой строкой. '
        'Получено при записи: $output; файл: $saved; повторное чтение: $recalled',
      );
    }
    if (index >= 1 && !const LineSplitter().convert(output).contains('ФИО:')) {
      throw StateError('The full-name prompt is missing: $output');
    }
    if (index == 2 &&
        (!File('${project.path}/AgeCalculator.cs').existsSync() ||
            !const LineSplitter()
                .convert(output)
                .any((line) => line.trim() == '30'))) {
      throw StateError('Missing age module or incorrect age: $output');
    }
  }

  for (var index = 0; index < prompts.length; index++) {
    final timer = Stopwatch()..start();
    final before = await _sourceFiles(project);
    final paths = [
      'Program.cs',
      if (index == 2) 'AgeCalculator.cs',
      if (index >= 3) ...['Profile.csproj', 'wwwroot/index.html'],
    ];
    writable = {for (final path in paths) toolContext.resolve(path).absolute};
    verifiedAt = null;
    verifyAfterEdit = () async {
      try {
        await verifyTurn(index);
        verifiedAt = Stopwatch()..start();
        stdout.writeln('  Independent verification passed after edit.');
        return 'Independent verification passed. Finish this turn now.';
      } catch (error) {
        final details = error.toString();
        return 'Independent verification has not passed: '
            '${details.length > 1500 ? details.substring(0, 1500) : details}';
      }
    };
    final request =
        '${prompts[index]} Разрешено изменять только ${paths.join(', ')}. '
        'Проверку запускает внешний тест. Внеси правки инструментами, затем '
        'закончи ответ максимум двумя предложениями.';
    var prompt = request;
    for (var attempt = 1; ; attempt++) {
      final start = session.messages.length;
      final attemptTimer = Stopwatch()..start();
      stdout.writeln('Turn ${index + 1}, attempt $attempt');
      await runner.prompt(session, prompt);
      while (runner.isBusy(session.id) &&
          attemptTimer.elapsed < const Duration(minutes: 2) &&
          (verifiedAt?.elapsed ?? Duration.zero) <
              const Duration(seconds: 15)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      final timedOut = runner.isBusy(session.id);
      if (timedOut) await runner.stop(session.id);
      final turn = session.messages.skip(start).toList();
      try {
        if (timedOut && verifiedAt == null) {
          await verifyTurn(index);
          throw StateError(
            'Проверки прошли, но агент не завершил запрос за две минуты.',
          );
        }
        final after = await _sourceFiles(project);
        final changed = {
          ...before.keys,
          ...after.keys,
        }.where((path) => before[path] != after[path]).toList();
        if (changed.isEmpty) throw StateError('Исходные файлы не изменились.');
        stdout.writeln('  Changed: ${changed.join(', ')}');
        if (verifiedAt == null) await verifyTurn(index);
        if (verifiedAt != null &&
            (turn.last.finish != 'stop' || turn.last.diagnostic)) {
          stdout.writeln(
            '  Agent stopped after the independent check had passed.',
          );
        } else if (turn.last.finish != 'stop' || turn.last.diagnostic) {
          final details = turn.last.parts
              .whereType<TextPart>()
              .map((part) => part.text)
              .join();
          throw StateError('Агент не завершил запрос штатно. $details');
        }
        stdout.writeln('PASS turn ${index + 1}: ${timer.elapsed.inSeconds}s');
        break;
      } on StateError catch (error) {
        if (attempt >= 3) rethrow;
        final details = error.message.toString();
        stderr.writeln('  Verification failed: $details');
        prompt =
            'Исправь этот же этап: $request '
            'Независимая проверка не прошла: ${details.length > 2400 ? details.substring(0, 2400) : details} '
            'Проверь нужные исходники и исправь причину. Следующий этап ещё не начат.';
      } on FileSystemException catch (error) {
        if (attempt >= 3) rethrow;
        stderr.writeln('  Verification failed: $error');
        prompt =
            'Исправь этот же этап: $request '
            'При проверке отсутствует ожидаемый файл: ${error.path}. Проверь исходники.';
      }
    }
  }
}

Future<Map<String, String>> _sourceFiles(Directory project) async {
  final files = <String, String>{};
  final prefix = '${project.path}${Platform.pathSeparator}';
  await for (final entity in project.list(
    recursive: true,
    followLinks: false,
  )) {
    if (entity is! File) continue;
    final path = entity.path.substring(prefix.length);
    final topLevel = path.split(Platform.pathSeparator).first;
    if (const {'bin', 'obj', '.tamtoot'}.contains(topLevel)) continue;
    if (RegExp(r'\.(cs|csproj|html|js|json)$').hasMatch(path)) {
      files[path] = await entity.readAsString();
    }
  }
  return files;
}

Future<void> _verifyWeb(
  Directory project,
  Directory workspace, {
  required bool authenticated,
}) async {
  final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = listener.port;
  await listener.close();
  final base = Uri.parse('http://127.0.0.1:$port');
  final process = await Process.start(
    'dotnet',
    [
      '${workspace.path}/artifacts/bin/Profile/debug/Profile.dll',
      '--urls',
      base.toString(),
    ],
    workingDirectory: project.path,
    environment: {
      'Auth__Username': 'fixture-user',
      'Auth__Password': 'fixture-password',
      'Auth__SigningKey': 'fixture-signing-key-not-for-production-1234',
    },
  );
  final logs = StringBuffer();
  process.stdout.transform(utf8.decoder).listen(logs.write);
  process.stderr.transform(utf8.decoder).listen(logs.write);
  final http = HttpClient()..connectionTimeout = const Duration(seconds: 2);
  try {
    Future<({int status, HttpHeaders headers, String body})> request(
      String method,
      String path, {
      Map<String, String> headers = const {},
      Object? json,
    }) async {
      final outgoing = await http.openUrl(method, base.resolve(path));
      headers.forEach(outgoing.headers.set);
      if (json != null) {
        outgoing.headers.contentType = ContentType.json;
        outgoing.add(utf8.encode(jsonEncode(json)));
      }
      final response = await outgoing.close().timeout(
        const Duration(seconds: 4),
      );
      final body = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 4));
      return (
        status: response.statusCode,
        headers: response.headers,
        body: body,
      );
    }

    var html = '';
    for (var attempt = 0; attempt < 30; attempt++) {
      try {
        final response = await request('GET', '/');
        if (response.status != 200) {
          throw StateError('GET /: ${response.status}');
        }
        html = response.body;
        break;
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    if (!html.contains('<form') ||
        !html.contains('fullName') ||
        !html.contains('birthDate')) {
      throw StateError('Profile HTML form missing. $logs');
    }
    var scripts = html;
    for (final tag in RegExp(
      r'''<script[^>]+src=["']([^"']+)["']''',
    ).allMatches(html)) {
      final source = base.resolve(tag.group(1)!);
      if (source.origin == base.origin) {
        scripts += (await request('GET', source.path)).body;
      }
    }
    if (!scripts.contains('fetch(') || !scripts.contains('/api/profile')) {
      throw StateError('HTML does not call the profile API.');
    }
    const route = '/api/profile';
    const name = 'Латин Николай Иванович';
    final input = {
      'fullName': name,
      'birthDate': '${DateTime.now().year - 30}-01-01',
    };
    final headers = <String, String>{};
    if (authenticated) {
      if (!scripts.contains('/api/login') || !scripts.contains('Bearer ')) {
        throw StateError(
          'HTML does not support login and Bearer authentication.',
        );
      }
      const origin = 'http://localhost:5173';
      const other = 'http://localhost:5174';
      Future<({int status, HttpHeaders headers, String body})> preflight(
        String value,
      ) => request(
        'OPTIONS',
        route,
        headers: {
          'Origin': value,
          'Access-Control-Request-Method': 'POST',
          'Access-Control-Request-Headers': 'authorization,content-type',
        },
      );
      final allowed = await preflight(origin);
      final denied = await preflight(other);
      if (allowed.status != 204 ||
          allowed.headers.value('access-control-allow-origin') != origin ||
          !(allowed.headers.value('access-control-allow-headers') ?? '')
              .toLowerCase()
              .contains('authorization') ||
          denied.headers.value('access-control-allow-origin') != null) {
        throw StateError(
          'CORS policy did not distinguish allowed and denied origins.',
        );
      }
      final anonymous = await request('GET', route);
      final anonymousWrite = await request('POST', route, json: input);
      final bad = await request(
        'POST',
        '/api/login',
        json: {'username': 'fixture-user', 'password': 'wrong'},
      );
      if (anonymous.status != 401 ||
          anonymousWrite.status != 401 ||
          bad.status != 401) {
        throw StateError(
          'Unauthenticated profile access or wrong credentials were accepted.',
        );
      }
      final login = await request(
        'POST',
        '/api/login',
        json: {'username': 'fixture-user', 'password': 'fixture-password'},
      );
      final token = login.status == 200
          ? (jsonDecode(login.body) as Map)['token']
          : null;
      if (token is! String || token.split('.').length != 3) {
        throw StateError('Login did not return a JWT (HTTP ${login.status}).');
      }
      final segments = token.split('.');
      final signature = segments[2];
      segments[2] =
          '${signature.startsWith('A') ? 'B' : 'A'}${signature.substring(1)}';
      final tampered = await request(
        'GET',
        route,
        headers: {
          HttpHeaders.authorizationHeader: 'Bearer ${segments.join('.')}',
        },
      );
      if (tampered.status != 401) {
        throw StateError('A tampered JWT was accepted.');
      }
      headers[HttpHeaders.authorizationHeader] = 'Bearer $token';
    }
    final saved = await request('POST', route, headers: headers, json: input);
    final data = saved.status == 200 ? jsonDecode(saved.body) : null;
    final loaded = await request('GET', route, headers: headers);
    if (data is! Map ||
        data['fullName'] != name ||
        data['age'] != 30 ||
        loaded.status != 200 ||
        (jsonDecode(loaded.body) as Map)['fullName'] != name) {
      throw StateError(
        'Profile API did not save and reload the name or calculate age: ${saved.status} ${saved.body}',
      );
    }
  } finally {
    http.close(force: true);
    process.kill();
    await process.exitCode;
  }
}
