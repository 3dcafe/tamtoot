// dart run tool/agent_write_diagnostic.dart OLLAMA_URL MODEL [--web | --furniture]
// --furniture runs generated pages in headless Chrome with a temporary profile.
// --guided limits each furniture step to one new file or one appended module.
import 'dart:io';
import 'package:tamtoot/core/opencode/config.dart';
import 'package:tamtoot/core/opencode/llm.dart';
import 'package:tamtoot/core/opencode/message.dart';
import 'package:tamtoot/core/opencode/runner.dart';
import 'package:tamtoot/core/opencode/session.dart';
import 'package:tamtoot/core/opencode/tools.dart';

Future<void> main(List<String> args) async {
  final root = await Directory.systemTemp.createTemp('tamtoot-write-');
  stdout.writeln(root.path);
  final furniture = args.contains('--furniture');
  final web = args.contains('--web');
  final guided = furniture && args.contains('--guided');
  if (web) {
    await File('${root.path}/index.html').writeAsString('''<!doctype html>
<html lang="ru"><meta charset="utf-8"><title>Счётчик</title>
<link rel="stylesheet" href="style.css">
<main><output id="count">0</output><button id="plus">+1</button></main>
<script src="app.js"></script></html>''');
  }
  final store = SessionStore(root.path);
  final session = await store.create();
  var iteration = 0;
  if (guided && args.contains('--resume')) {
    final i = args.indexOf('--resume');
    final from = Directory(args[i + 1]);
    final completed = int.parse(args[i + 2]);
    if (completed < 1 || completed >= 10) {
      throw ArgumentError('Expected 1..9 completed steps');
    }
    final previous = (await SessionStore(from.path).list()).single;
    session.messages.addAll(
      previous.messages.takeWhile(
        (message) =>
            message.role != 'user' ||
            !message.parts.whereType<TextPart>().any(
              (p) => p.text.contains(furnitureTasks[completed].trim()),
            ),
      ),
    );
    await store.persist(session);
    for (var step = 1; step <= completed; step++) {
      final snapshot = await Directory('${root.path}/step-$step').create();
      for (final name in ['index.html', 'app.js', 'style.css']) {
        final file = File('${from.path}/step-$step/$name');
        if (await file.exists()) {
          await file.copy('${snapshot.path}/$name');
          if (step == completed) await file.copy('${root.path}/$name');
        }
      }
    }
    iteration = completed;
    stdout.writeln('Restored $completed snapshots from ${from.path}');
  }
  Future<String> verify() async {
    final snapshot = await Directory(
      '${root.path}/step-${iteration + 1}',
    ).create();
    for (final name in ['index.html', 'style.css', 'app.js']) {
      final file = File('${root.path}/$name');
      final destination = File('${snapshot.path}/$name');
      if (await file.exists()) {
        await file.copy(destination.path);
      } else if (await destination.exists()) {
        await destination.delete();
      }
    }
    final result = await Process.run('python3', [
      'tool/check_furniture.py',
      root.path,
      '--step',
      '${iteration + 1}',
    ]);
    if (result.exitCode > 1) {
      throw StateError(
        'Browser check unavailable: ${result.stdout} ${result.stderr}',
      );
    }
    return result.stdout.toString().trim();
  }

  SessionRunner makeRunner(String target, List<int>? before) {
    var saved = false;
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
          ),
        },
      ),
      tools: [
        for (final tool in defaultTools())
          if (furniture &&
              const {'project_memory', 'project_diff'}.contains(tool.name))
            tool
          else if (furniture && tool.name == 'check_ui')
            Tool(
              name: tool.name,
              description:
                  'Test all required furniture functions for this step in Chrome.',
              parameters: tool.parameters,
              execute: (_, c) async {
                final report = await verify();
                stdout.writeln('check_ui $report');
                if (guided && saved && report != '${iteration + 1}: PASS') {
                  c.checkActive();
                  final file = File('${root.path}/$target');
                  if (before == null) {
                    if (await file.exists()) await file.delete();
                  } else {
                    await file.writeAsBytes(before);
                  }
                  saved = false;
                  return ToolResult(
                    '$report. Failed module rolled back. Submit a complete corrected module.',
                  );
                }
                return ToolResult(report);
              },
            )
          else if ((!guided ||
                  tool.name == 'read' ||
                  tool.name == (iteration < 3 ? 'write' : 'append')) &&
              const {
                'read',
                'edit',
                'edit_lines',
                'write',
                'append',
              }.contains(tool.name))
            Tool(
              name: tool.name,
              description: tool.description,
              parameters: tool.parameters,
              execute: (input, context) async {
                final supplied = input['path'];
                final prefix = '${root.path}${Platform.pathSeparator}';
                final path = supplied is String && supplied.startsWith(prefix)
                    ? supplied.substring(prefix.length)
                    : supplied;
                if (path is! String ||
                    !((web || furniture)
                        ? const {
                            'index.html',
                            'style.css',
                            'app.js',
                          }.contains(path)
                        : RegExp(r'^[\w.-]+\.(txt|py)$').hasMatch(path))) {
                  throw const ToolFailure(
                    'Use only filenames from the task in the project root, without a directory prefix.',
                  );
                }
                if (guided && tool.name != 'read') {
                  if (path != target || saved) {
                    throw ToolFailure(
                      'Only one change to $target per attempt. Review with check_ui.',
                    );
                  }
                }
                stdout.writeln('${tool.name} $path');
                final result = await tool.execute({
                  ...input,
                  'path': path,
                }, context);
                if (guided && tool.name != 'read') saved = true;
                return result;
              },
            ),
      ],
    );
  }

  for (final task
      in furniture
          ? furnitureTasks.skip(iteration)
          : web
          ? [
              'Прочитай index.html. Создай style.css и app.js для этого счётчика. Центрируй main, сделай кнопку синей (#2563eb). При каждом клике на #plus увеличивай число в #count на 1. HTML не меняй. Запиши оба файла инструментами.',
              'Прочитай app.js и style.css и дополни их, сохранив всё работающее. В HTML кнопки сброса нет, HTML не меняй. В app.js создай новую кнопку через document.createElement, задай ей id reset и текст Сброс, вставь её в main и по клику обнуляй #count. В style.css добавь красный фон #dc2626 для #reset. Сохрани оба файла и проверь, что кнопка создана до назначения обработчика.',
            ]
          : [
              'Создай текстовый файл со случайным именем и запиши в него "Hello world"',
              'Напиши простую программу на Python в файле sum.py. Она принимает два целых числа из аргументов командной строки и печатает только их сумму.',
              'Доработай sum.py, чтобы он печатал сумму любого количества целых аргументов, включая отрицательные. Без аргументов печатай 0.',
            ]) {
    final target = iteration == 0
        ? 'index.html'
        : iteration == 1 || iteration == 9
        ? 'style.css'
        : 'app.js';
    final file = File('${root.path}/$target');
    final before = await file.exists() ? await file.readAsBytes() : null;
    var feedback = '';
    for (var attempt = 1; attempt <= 4; attempt++) {
      final runner = makeRunner(target, before);
      final timer = Stopwatch()..start();
      stdout.writeln('STEP ${iteration + 1} ATTEMPT $attempt');
      final hint = iteration >= 3 && iteration <= 8
          ? 'Добавляй функционал через append в app.js отдельным блоком (()=>{ ... })(); Создай новые элементы управления динамически через JS в .controls вместо изменения index.html. Сначала проверь, какие события отправляет render(). Назначь обработчики новым элементам и вызови обновление после регистрации. Не меняй предыдущие функции.'
          : iteration == 2
          ? 'В конце render() обязательно document.dispatchEvent(new Event("rack-render")); Для input и change используй делегирование на document.'
          : '';
      final instruction = iteration < 3
          ? 'Create ONLY $target via write. ${iteration == 2 ? "No CSS transform. scale = Math.min(400 / height, (rack.parentElement.clientWidth - 48) / width). Multiply both dimensions once. Listen for input and change on document." : ""}'
          : iteration == 9
          ? 'Use append for style.css only. Add responsive styles only.'
          : 'Use append once for app.js. Only NEW code, self-contained IIFE. Create controls dynamically once via document.querySelector(".controls").insertAdjacentHTML("beforeend", ...). Insert HTML BEFORE querying new controls. Bind input and change directly on the new element. Use a uniquely named local update function and call it immediately. Never rely on rack-render. Do not copy previous code.';
      final checkpoint = session.messages.length;
      await runner.prompt(
        session,
        guided
            ? '$task $instruction No external resources. Verify via check_ui. Use project_memory for verified facts. $feedback ${guidedHints[iteration]}'
            : furniture
            ? '$task $hint Без внешних ресурсов. Используй инструменты, проверь project_diff и check_ui. Запомни проверенные факты через project_memory. Отвечай кратко. $feedback'
            : task,
      );
      while (runner.isBusy(session.id)) {
        if (guided && timer.elapsed.inSeconds >= 110) {
          await runner.stop(session.id);
          while (runner.isBusy(session.id)) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          break;
        }
        if (timer.elapsed.inMinutes >= 4) {
          await runner.stop(session.id);
          throw StateError('Timeout');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      stdout.writeln(
        '${timer.elapsed} ${session.messages.last.parts.whereType<TextPart>().map((p) => p.text).join()}',
      );
      if (!furniture) break;
      final report = await verify();
      stdout.writeln(report);
      if (report == '${iteration + 1}: PASS') break;
      if (attempt == 4) throw StateError(report);
      if (guided) {
        session.messages.removeRange(checkpoint, session.messages.length);
        await store.persist(session);
        if (before != null) {
          await file.writeAsBytes(before);
        } else if (await file.exists()) {
          await file.delete();
        }
        feedback =
            'Failed attempt rolled back. Chrome reported $report. Retry this step from the previous working version.';
        continue;
      }
      feedback =
          'Уже есть частичная реализация. Chrome обнаружил ошибки: $report. Прочитай файлы. Исправь только ошибки без дублирования кода.';
    }
    if (web) {
      final snapshot = await Directory(
        '${root.path}/step-${iteration + 1}',
      ).create();
      for (final name in ['index.html', 'style.css', 'app.js']) {
        final file = File('${root.path}/$name');
        if (await file.exists()) await file.copy('${snapshot.path}/$name');
      }
    }
    iteration++;
    if (task.contains('sum.py')) {
      final code = await File('${root.path}/sum.py').readAsString();
      stdout.writeln(code);
    }
  }
}

const furnitureTasks = [
  'С нуля создай index.html для русского конструктора стеллажа «Мастерская». Только этот файл. Подключи style.css и app.js с defer. В main две секции: слева .preview с пустым div#rack, справа .controls с тремя подписанными ползунками range #width (60–200, 120), #height (80–240, 180), #depth (20–60, 35) в см и output с id widthVal, heightVal, depthVal. Добавь viewport.',
  'Прочитай index.html. Создай только style.css. Сделай красивый интерфейс: светлый тёплый фон, тёмно-зелёные акценты, две колонки, на телефоне одна, карточки с отступами и аккуратными заголовками, ползунки во всю ширину. В .preview центрируй #rack с деревянной рамой, светлой внутренней стенкой и тенью. #rack position:relative, box-sizing:border-box.',
  'Прочитай index.html. Создай app.js. В глобальной функции render() читай размеры по id через document.getElementById. Обновляй три output в см. Меняй ширину и высоту #rack пропорционально с единым масштабом, впиши в родителя и 400px по высоте. Глубиной регулируй тень. Вызывай render при input на document, resize и при старте. Используй const и явные DOM-ссылки.',
  'Прочитай index.html и app.js. Добавь в .controls ползунок #shelves 1–8, по умолчанию 4 и output #shelvesVal. В render очищай #rack и рисуй внутри него заданное количество равномерно распределённых горизонтальных деревянных полок div.shelf, задай position absolute и стили через JS. Не дублируй при изменениях.',
  'Прочитай index.html и app.js. Добавь в .controls select #wood с вариантами oak, walnut, white (Дуб, Орех, Белый). В render меняй цвет рамы и каждой полки по материалу. ',
  'Прочитай index.html и app.js. Добавь в .controls чекбокс #doors «Фасады». В render при включении добавляй поверх полок два прямоугольника .door по 50% ширины с цветом материала и ручками. При отключении их убирай. Стили можно задать в JS. ',
  'Прочитай index.html и app.js. Добавь заметную итоговую цену #price в .controls. В render рассчитывай цену в рублях: округли (ширина*высота*0.4 + глубина*30 + число полок*500) * коэффициент материала (oak 1, walnut 1.3, white 0.9), затем добавь 3000 за фасады если включены. Обновляй сразу. ',
  'Добавь кнопку type=button #reset «Сбросить» в .controls и обработчик в app.js. Верни значения 120,180,35,4,oak,фасады отключены. Обнови render(). Сначала читай текущие файлы, правь точечно.',
  'Добавь в .controls кнопки #save «Сохранить» и #load «Восстановить». В app.js привяжи сохранение и загрузку всех 6 параметров в localStorage с вызовом render после загрузки. Если нет данных покажи сообщение. Прочитай нужные файлы и правь точечно.',
  'Прочитай index.html и style.css. Доработай только style.css: единый дизайн для кнопок, выбора материала, цены и переключателя фасадов. На ширине 360px исключи горизонтальную прокрутку, проверь min-width:0, box-sizing и перенос кнопок. Сохрани всю функциональность.',
];

const guidedHints = [
  '',
  '',
  '',
  'Сначала вставь HTML. Только после этого получи DOM-ссылки. Отдельная функция drawShelves() читает #shelves и рисует полки. Нужен прямой обработчик input у ползунка #shelves. При запуске тоже вызови drawShelves().',
  'На change у #wood и на input у #shelves заново окрашивай рамку и полки. Не меняй разметку стеллажа.',
  'Обработчик change у #doors. Удалять только старые .door, затем добавлять две .door в #rack если checked. Повторять после input у #shelves.',
  'Считай из текущих значений DOM. Подпишись на input и change на document. Пиши целые рубли без копеек.',
  'После установки значений каждому полю отправь input и change с bubbles:true, чтобы все ранее созданные обработчики сработали. Сначала полки, потом цвет и двери.',
  'Сначала прочитай app.js. В пустом localStorage при загрузке нужен alert, элемента #noData нет. Восстанавливай через value и checked. Для каждого поля отправь input и change с bubbles:true. Сначала полки, потом цвет и двери.',
  'Только новые CSS правила, без HTML.',
];
