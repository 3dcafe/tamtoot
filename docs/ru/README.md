# Документация Tamtoot на русском языке

Tamtoot — бесплатный редактор кода и обычного текста на Flutter для планшетов и настольных систем. В IDE есть собственный редактор, дерево проекта, вкладки документов, подсветка синтаксиса, поиск по проекту, встроенная работа с Git, HTTP-запросы и подключение локальных или облачных моделей.

## Разделы

- [Установка и первый запуск](getting-started.md) — требования, запуск, сборка и Android-артефакты в GitVerse.
- [Подписанный AAB для RuStore](android-release.md) — локальный ключ, секреты GitHub и получение артефакта.
- [Редактор, проекты и Git](editor-and-git.md) — навигация, подсказки, поиск, сохранение, сравнение, коммиты, Pull, Push и Sync.
- [HTTP-запросы](http-requests.md) — коллекции запросов, переменные, авторизация и совместная работа через `.tamtoot`.
- [Модели и агенты](models-and-agents.md) — Ollama, LM Studio, LocalAI, OpenAI, Anthropic, промты, Agent, YOLO, MCP, хуки и Kanban.
- [Запуск и отладка Flutter](flutter-run-and-debug.md) — путь SDK, проверка, устройства, hot reload, точки остановки, стек и переменные на desktop.
- [Файлы проекта и платформы](project-files-and-platforms.md) — структура `.tamtoot`, приватные данные, ограничения Desktop, Android, iOS и Web.

Технические документы также доступны отдельно: [архитектура](../architecture.md), [форматы данных](../schemas.md), [публичный API расширений](../extension-api.md), [соответствие техническому заданию](../requirements.md) и [проверки проекта](../verification.md).

## Возможности в текущей версии

- Редактирование Markdown с живым предпросмотром: исходный текст слева, оформленный документ справа.
- Подсветка Dart, C#, HTML и JavaScript.
- Лёгкие контекстные подсказки для переменных, параметров, методов, полей, свойств и констант.
- Восстановление последнего проекта, открытых вкладок и несохранённых черновиков.
- Git Smart HTTP без системного исполняемого файла Git: clone, fetch, pull, push, история и создание коммитов.
- Проектные HTTP-запросы, которые можно хранить вместе с исходным кодом.
- Профили моделей, одиночные запросы и ограниченный инструментами агент для работы с проектом.

Tamtoot остаётся развивающейся основой IDE. Полный LSP, отладчик, PTY-терминал, исполняемые сторонние плагины и независимые группы редактора пока не реализованы.

## Предпросмотр Angular

Angular определяется по `angular.json`. **Pin preview** закрепляет интерактивный сайт рядом с редактором. Перетаскивайте разделитель для изменения ширины; двойной клик делит область пополам. Адрес и порт можно изменить в панели. [Настройка и требования платформ](../angular-preview.md).

## Лицензия и авторство

Проект открыт под [MIT License](../../LICENSE).

**Используйте как хотите** — копируйте, меняйте, изучайте, публикуйте и форкайте.
Авторство оригинальной работы принадлежит **Latin Nikolay**.

См. также [CONTRIBUTING](../../CONTRIBUTING.md), [CODE_OF_CONDUCT](../../CODE_OF_CONDUCT.md) и [SECURITY](../../SECURITY.md).

## История обновлений

[Tamtoot 0.1.17 — что нового](../releases/0.1.17.ru.md) · [English release notes](../releases/0.1.17.en.md)

**Главное в 0.1.17** — компактный интерфейс Android, дерево вызовов с просмотром кода, отдельный счётчик обращений из тестов, автонастройка локальных моделей, сохранение контрольных точек и повторные проверки веб-страниц.

[Tamtoot 0.1.16 — что нового](../releases/0.1.16.ru.md) · [English release notes](../releases/0.1.16.en.md)

[Tamtoot 0.1.15 — что нового](../releases/0.1.15.ru.md) · [English release notes](../releases/0.1.15.en.md)

[Tamtoot 0.1.14 — что нового](../releases/0.1.14.ru.md) · [English release notes](../releases/0.1.14.en.md)

[Tamtoot 0.1.13 — что нового](../releases/0.1.13.ru.md) · [English release notes](../releases/0.1.13.en.md)

[Tamtoot 0.1.12 — что нового](../releases/0.1.12.ru.md) · [English release notes](../releases/0.1.12.en.md)

[Tamtoot 0.1.11 — что нового](../releases/0.1.11.ru.md) · [English release notes](../releases/0.1.11.en.md)

[Tamtoot 0.1.10 — что нового](../releases/0.1.10.ru.md) · [English release notes](../releases/0.1.10.en.md)

[Tamtoot 0.1.7 — что нового (дополняется)](../releases/0.1.7.ru.md) · [English release notes](../releases/0.1.7.en.md)

[TamToot 0.1.6 — патч-ноты на русском](../releases/0.1.6.ru.md) · [English release notes](../releases/0.1.6.en.md)

[TamToot 0.1.3 — патч-ноты на русском](../releases/0.1.3.ru.md) · [English release notes](../releases/0.1.3.en.md)

[TamToot 0.1.2 — патч-ноты на русском](../releases/0.1.2.ru.md) · [English release notes](../releases/0.1.2.en.md)
