// Live Android-host diagnostic: empty project → JS game → edit → C# MVVM → edit.
// Pretends the agent is running on Android: no desktop SDK commands.
// dart run tool/agent_android_diagnostic.dart OLLAMA_URL MODEL
import 'dart:convert';
import 'dart:io';

import 'package:tamtoot/core/opencode/config.dart';
import 'package:tamtoot/core/opencode/llm.dart';
import 'package:tamtoot/core/opencode/message.dart';
import 'package:tamtoot/core/opencode/runner.dart';
import 'package:tamtoot/core/opencode/session.dart';
import 'package:tamtoot/core/opencode/tools.dart';

final _blockedSdk = RegExp(
  r'\b(dotnet|flutter|python|python3|pip|npm|npx|node|choco|winget|apt|sdkmanager)\b',
  caseSensitive: false,
);

class _TraceClient extends LlmClient {
  @override
  Stream<LlmEvent> stream(LlmRequest request) async* {
    await for (final event in super.stream(request)) {
      if (event is LlmToolCallEvent) {
        stdout.writeln('  tool ${event.call.name}');
      }
      yield event;
    }
  }
}

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    throw ArgumentError('OLLAMA_URL MODEL required');
  }
  simulatedHostPlatform = 'android';
  final root = await Directory.systemTemp.createTemp('tamtoot-android-');
  stdout.writeln(root.path);
  stdout.writeln('Host simulation: android');

  final store = SessionStore(root.path);
  final session = await store.create(title: 'Android host diagnostic');
  final tools = [
    for (final tool in defaultTools())
      if (tool.name != 'shell')
        Tool(
          name: tool.name,
          description: tool.description,
          parameters: tool.parameters,
          execute: (input, context) async {
            stdout.writeln('  ${tool.name} ${_brief(input)}');
            return tool.execute(input, context);
          },
        )
      else
        Tool(
          name: tool.name,
          description: tool.description,
          parameters: tool.parameters,
          execute: (input, context) async {
            final command = '${input['command'] ?? ''}';
            stdout.writeln('  shell ${_brief(input)}');
            if (_blockedSdk.hasMatch(command)) {
              throw const ToolFailure(
                'Android host: desktop SDK commands are unavailable. '
                'Create and edit files with write, edit, read, grep and glob.',
              );
            }
            return tool.execute(input, context);
          },
        ),
  ];

  SessionRunner makeRunner() => SessionRunner(
    root: root.path,
    store: store,
    client: _TraceClient(),
    tools: tools,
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
          timeoutSeconds: 180,
        ),
      },
    ),
  );

  for (var index = 0; index < _tasks.length; index++) {
    final task = _tasks[index];
    var prompt = task.prompt;
    for (var attempt = 1; attempt <= 3; attempt++) {
      stdout.writeln('STEP ${index + 1} ${task.id} ATTEMPT $attempt');
      final runner = makeRunner();
      final timer = Stopwatch()..start();
      await runner.prompt(session, prompt);
      while (runner.isBusy(session.id)) {
        if (timer.elapsed.inMinutes >= 8) {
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
      try {
        await task.verify(root.path);
        stdout.writeln('PASS ${task.id}');
        break;
      } catch (error) {
        stderr.writeln('FAIL ${task.id}: $error');
        if (attempt == 3) {
          stderr.writeln('Stopped at ${task.id}');
          exit(1);
        }
        prompt =
            '${task.prompt}\nНезависимая проверка не прошла: $error. '
            'Прочитай текущие файлы и исправь причину. Не устанавливай SDK.';
      }
    }
  }
  stdout.writeln('ALL STEPS PASSED');
}

String _brief(Map<String, dynamic> input) {
  final path = input['path'] ?? input['command'] ?? input['pattern'] ?? '';
  final text = '$path';
  return text.length > 120 ? '${text.substring(0, 120)}…' : text;
}

class _Task {
  const _Task(this.id, this.prompt, this.verify);
  final String id;
  final String prompt;
  final Future<void> Function(String root) verify;
}

final _tasks = <_Task>[
  _Task(
    'tictactoe',
    'Это пустой новый проект на Android. Создай мини-игру крестики-нолики. '
    'Нужны файлы index.html, style.css и game.js. '
    'В index.html поле 3×3: девять клеток button с data-index от 0 до 8, первый ход X. '
    'Подключи style.css и game.js. '
    'game.js должен работать в браузере и в Node: если есть module, сделай '
    'module.exports = { createGame, makeMove, winner }. '
    'createGame() возвращает новое состояние. makeMove(state, index) делает ход '
    'текущего игрока в клетку 0..8 и не меняет занятую клетку. '
    'winner(state) возвращает "X", "O", "draw" или null. '
    'Не вызывай npm, node, python, dotnet и не ставь пакеты. Пиши файлы инструментами.',
    (root) => _runNode(['tool/check_tictactoe.js', root]),
  ),
  _Task(
    'tictactoe-edit',
    'Прочитай текущие файлы игры. Доработай крестики-нолики: добавь кнопку reset '
    'и счёт побед X и O в элементах score-x и score-o. После reset поле пустое, '
    'счёт сохраняется. Сохрани правила победы и ничьей и экспорт createGame, '
    'makeMove, winner. Не устанавливай SDK.',
    (root) => _runNode(['tool/check_tictactoe.js', root, '--edit']),
  ),
  _Task(
    'csharp-mvvm',
    'В этом же проекте создай C# MVVM форму контакта. На Android нет dotnet, '
    'поэтому не вызывай dotnet new и не собирай проект. Сам напиши файлы: '
    'FormApp.csproj с TargetFramework net8.0, Nullable enable, без OutputType Exe '
    '(это библиотека). Models/Contact.cs с public record Contact(string Name, string Email). '
    'ViewModels/ContactFormViewModel.cs: класс ContactFormViewModel : INotifyPropertyChanged. '
    'Свойства Name, Email, CanSave, Saved. CanSave истинно только если Name не пустой '
    'после Trim и Email содержит @. Метод Save(): если CanSave, запиши в Saved строку '
    'Name + " <" + Email + ">" и вызови PropertyChanged. Если CanSave ложно, Saved не меняй. '
    'Используй using System.ComponentModel. Без namespace: типы Contact и '
    'ContactFormViewModel должны быть глобальными. Пиши файлы инструментами.',
    _verifyContactForm,
  ),
  _Task(
    'csharp-mvvm-edit',
    'Прочитай ViewModels/ContactFormViewModel.cs и Models/Contact.cs. '
    'Доработай форму: добавь свойство Phone и поле Phone в Contact. '
    'CanSave дополнительно требует, чтобы Phone после Trim был не пустым и состоял '
    'только из цифр, пробелов, + и -. Save записывает Saved как '
    'Name + " <" + Email + "> " + Phone. Сохрани INotifyPropertyChanged и прежнюю '
    'проверку имени и email. Не вызывай dotnet.',
    _verifyContactFormEdited,
  ),
];

Future<void> _runNode(List<String> args) async {
  final result = await Process.run(
    'node',
    args,
    workingDirectory: Directory.current.path,
  );
  final report = '${result.stdout}${result.stderr}'.trim();
  if (result.exitCode != 0) {
    throw StateError(report.isEmpty ? 'node checker failed' : report);
  }
  stdout.writeln(report);
}

Future<void> _verifyContactForm(String root) =>
    _verifyCsharp(root, edited: false);

Future<void> _verifyContactFormEdited(String root) =>
    _verifyCsharp(root, edited: true);

Future<void> _verifyCsharp(String root, {required bool edited}) async {
  for (final path in [
    'FormApp.csproj',
    'Models/Contact.cs',
    'ViewModels/ContactFormViewModel.cs',
  ]) {
    if (!File('$root${Platform.pathSeparator}$path').existsSync()) {
      throw StateError('Missing $path');
    }
  }
  final verifyDir = Directory('$root${Platform.pathSeparator}.verify');
  if (await verifyDir.exists()) await verifyDir.delete(recursive: true);
  await verifyDir.create();
  await File('${verifyDir.path}/Verify.csproj').writeAsString('''
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
  <ItemGroup>
    <ProjectReference Include="../FormApp.csproj" />
  </ItemGroup>
</Project>
''');
  await File('${verifyDir.path}/Program.cs').writeAsString(
    edited ? _editedVerifier : _createVerifier,
  );
  final build = await Process.run('dotnet', [
    'build',
    'Verify.csproj',
    '--nologo',
    '-p:NuGetAudit=false',
  ], workingDirectory: verifyDir.path);
  if (build.exitCode != 0) {
    throw StateError('${build.stdout}\n${build.stderr}');
  }
  final run = await Process.run('dotnet', [
    'run',
    '--no-build',
    '--nologo',
  ], workingDirectory: verifyDir.path);
  final report = '${run.stdout}${run.stderr}'.trim();
  if (run.exitCode != 0 || !report.contains('CSHARP: PASS')) {
    throw StateError(report.isEmpty ? 'C# verifier failed' : report);
  }
  stdout.writeln(edited ? 'CSHARP_EDIT: PASS' : 'CSHARP: PASS');
}

const _createVerifier = r'''
using System.ComponentModel;

var vm = new ContactFormViewModel();
if (vm is not INotifyPropertyChanged) throw new Exception("ViewModel must implement INotifyPropertyChanged");
if (vm.CanSave) throw new Exception("Empty form must not be savable");
vm.Name = "Анна";
vm.Email = "anna.example";
if (vm.CanSave) throw new Exception("Email without @ must be rejected");
vm.Email = "anna@example.com";
if (!vm.CanSave) throw new Exception("Valid name and email must enable Save");
vm.Save();
if (vm.Saved != "Анна <anna@example.com>") throw new Exception("Unexpected Saved: " + vm.Saved);
var contact = new Contact("Анна", "anna@example.com");
if (contact.Name != "Анна" || contact.Email != "anna@example.com") throw new Exception("Contact record mismatch");
Console.WriteLine("CSHARP: PASS");
''';

const _editedVerifier = r'''
using System.ComponentModel;

var vm = new ContactFormViewModel();
if (vm is not INotifyPropertyChanged) throw new Exception("ViewModel must implement INotifyPropertyChanged");
vm.Name = "Анна";
vm.Email = "anna@example.com";
vm.Phone = "12-34";
if (!vm.CanSave) throw new Exception("Valid phone must enable Save");
vm.Phone = "abc";
if (vm.CanSave) throw new Exception("Letter phone must be rejected");
vm.Phone = "+7 900 123-45-67";
if (!vm.CanSave) throw new Exception("Formatted phone must be accepted");
vm.Save();
if (vm.Saved != "Анна <anna@example.com> +7 900 123-45-67") throw new Exception("Unexpected Saved: " + vm.Saved);
var contact = new Contact("Анна", "anna@example.com", "+7 900 123-45-67");
if (contact.Phone != "+7 900 123-45-67") throw new Exception("Contact phone mismatch");
Console.WriteLine("CSHARP: PASS");
''';
