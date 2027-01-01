import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:analyzer/dart/analysis/utilities.dart' show parseString;
import 'package:crypto/crypto.dart' show Digest, sha256;
import 'package:html/parser.dart' as html;
import 'package:html/dom.dart' as dom;
import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart' show ResolvedUnitResult;
import 'package:analyzer/dart/ast/ast.dart' as ast;
import 'package:analyzer/dart/ast/visitor.dart' show RecursiveAstVisitor;
import 'package:analyzer/dart/element/element.dart' as el;
import 'package:analyzer/dart/element/type.dart' as types;

import 'llm.dart';
import 'file_review.dart';

part 'agent_tools.dart';
part 'read_page.dart';
part 'code_graph.dart';
part 'continuity.dart';
part 'android_web_review.dart';
part 'ui_actions.dart';
part 'ui_memory.dart';
part 'ui_replay.dart';
part 'graph_navigation.dart';
part 'graph_hierarchy.dart';
part 'graph_rename.dart';
part 'web_resource.dart';
part 'github_repository.dart';
part 'github_graph.dart';
part 'web_markdown.dart';
part 'graph_parser.dart';
part 'graph_cache.dart';
part 'graph_delta.dart';
part 'graph_writer.dart';
part 'graph_compaction.dart';
part 'graph_metrics.dart';
part 'graph_semantic_cache.dart';
part 'graph_imports.dart';
part 'graph_linker.dart';
part 'graph_packages.dart';
part 'graph_modules.dart';
part 'graph_semantics.dart';
part 'graph_lsp.dart';
part 'lsp_client.dart';

/// Built-in coding tools, ported from opencode's tool plugins
/// (packages/core/src/tool/plugin/{read,edit,write,shell,glob,grep}.ts).
///
/// Paths resolve against the project root; absolute paths inside the root are
/// accepted, mutations outside the root are rejected (the port of opencode's
/// FileAccess boundary, minus its interactive approvals).

class ToolFailure implements Exception {
  const ToolFailure(this.message, {this.needsFreshRead = false, this.readOffset});
  // A hint for a read only. Never use a guessed position for a mutation.
  final int? readOffset;
  final bool needsFreshRead;
  final String message;
  @override
  String toString() => message;
}

class ToolContext {
  ToolContext({
    required this.root,
    required this.sessionId,
    required this.callId,
    this.outputLimit = maxToolOutputChars,
    this.uiTask = '',
    this.webReview,
    this.createOnly = false,
    this.preserveExisting = false,
    this.lastRead,
    this.review,
    this.fileReview,
    this.isCancelled,
    this.onProcess,
  });

  final String uiTask;
  final AndroidWebReview? webReview;
  final int outputLimit;
  final bool createOnly;
  final bool preserveExisting;
  final ReadWindow? lastRead;
  final TurnReview? review;
  final AgentFileReview? fileReview;

  Future<void> writeTracked(File file, List<int>? before, List<int> after) async {
    if (before != null && fileReview != null) {
      await _checkExistingFile(this, file, file.path);
      if (!sameBytes(await file.readAsBytes(), before)) {
        throw const ToolFailure('File changed before writing. Read it again.', needsFreshRead: true);
      }
    }
    checkActive();
    if (before == null) {
      final base = Directory(await Directory(root).resolveSymbolicLinks()).uri;
      final parent = Directory(await file.parent.resolveSymbolicLinks()).uri;
      if (!parent.toString().startsWith(base.toString())) {
        throw const ToolFailure('Cannot create a file outside the project.');
      }
      checkActive();
      await file.create(exclusive: true);
      checkActive();
    }
    await file.writeAsBytes(after);
    await verifyWrite(file, before, after);
  }

  Future<void> verifyWrite(File file, List<int>? before, List<int> after) async {
    if (!sameBytes(await file.readAsBytes(), after)) {
      throw ToolFailure('Content verification failed: ${file.path}. Read again before editing.', needsFreshRead: true);
    }
    fileReview?.record(sessionId, file, before, after);
  }
  final bool Function()? isCancelled;
  final void Function(Process?)? onProcess;

  void checkActive() {
    if (isCancelled?.call() == true) {
      throw const ToolFailure('Tool execution interrupted');
    }
  }

  /// Absolute project root; relative tool paths resolve against it.
  final String root;
  final String sessionId;
  final String callId;

  static final _sep = Platform.pathSeparator;

  /// Resolve a model-supplied path to an absolute one inside or outside the
  /// root. Returns the absolute path and whether it is inside the root.
  ({String absolute, bool inside}) resolve(String path) {
    final normalizedRoot = _absoluteRoot(root);
    if (path.isEmpty) return (absolute: normalizedRoot, inside: true);
    final isAbsolute = _isAbsolute(path);
    final absolute = isAbsolute ? path : '$normalizedRoot$_sep$path';
    final normalized = _normalize(absolute);
    final inside =
        normalized == normalizedRoot ||
        normalized.startsWith('$normalizedRoot$_sep');
    return (absolute: normalized, inside: inside);
  }

  static bool _isAbsolute(String path) => Platform.isWindows
      ? RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path) || path.startsWith(r'\\')
      : path.startsWith('/');

  /// Relative roots must become absolute before [_normalize], otherwise a
  /// Unix path such as `build/app` is rewritten as `/build/app`.
  static String _absoluteRoot(String path) {
    if (_isAbsolute(path)) return _normalize(path);
    return _normalize('${Directory.current.path}$_sep$path');
  }

  static String _normalize(String path) {
    final segments = <String>[];
    for (final segment in path.split(RegExp(r'[\\/]'))) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        if (segments.isNotEmpty && segments.last != '..') segments.removeLast();
      } else {
        segments.add(segment);
      }
    }
    final prefix = Platform.isWindows && path.length > 1 && path[1] == ':'
        ? ''
        : _sep;
    return prefix + segments.join(_sep);
  }

  void assertCanMutate(String path) {
    final resolved = resolve(path);
    if (!resolved.inside) {
      throw ToolFailure('Refusing to modify a file outside the project: $path');
    }
  }
}

class ToolResult {
  ToolResult(this.content, {this.metadata = const {}});
  final String content;
  final Map<String, dynamic> metadata;
}

class Tool {
  Tool({
    required this.name,
    required this.description,
    required this.parameters,
    required this.execute,
  });

  final String name;
  final String description;
  final Map<String, dynamic> parameters;
  final Future<ToolResult> Function(
    Map<String, dynamic> input,
    ToolContext context,
  )
  execute;

  LlmToolDef definition() =>
      LlmToolDef(name: name, description: description, parameters: parameters);
}

Map<String, dynamic> _object(
  Map<String, dynamic> properties,
  List<String> required,
) => {'type': 'object', 'properties': properties, 'required': required};

typedef _Match = ({int start, int end});
typedef _ReplaceFn = String Function(_Match);

List<Tool> defaultTools() => [
  _read(),
  _write(),
  _mkdir(),
  _edit(),
  _editLines(),
  _append(),
  _shell(),
  _glob(),
  _grep(),
  codeGraphTool(),
  _updatePlan(),
  _projectMemory(),
  _projectDiff(),
  _checkUi(),
];

Tool _updatePlan() => Tool(
  name: 'update_plan',
  description:
      'Record the current plan for a multi-step task. Send the full plan '
      'each time. Keep at most one step in progress and mark a step complete '
      'after the work or verification succeeds.',
  parameters: _object(
    {
      'plan': {
        'type': 'array',
        'minItems': 1,
        'maxItems': 8,
        'items': _object(
          {
            'step': {
              'type': 'string',
              'description': 'A short, verifiable step',
            },
            'status': {
              'type': 'string',
              'enum': ['pending', 'in_progress', 'completed'],
            },
          },
          ['step', 'status'],
        ),
      },
    },
    ['plan'],
  ),
  execute: (input, context) async {
    final plan = input['plan'];
    if (plan is! List || plan.isEmpty || plan.length > 8) {
      throw const ToolFailure('Provide a plan with one to eight steps.');
    }
    final lines = <String>[];
    var inProgress = 0;
    for (final item in plan) {
      final step = item is Map ? item['step'] : null;
      final status = item is Map ? item['status'] : null;
      if (step is! String ||
          step.trim().isEmpty ||
          step.length > 200 ||
          !const ['pending', 'in_progress', 'completed'].contains(status)) {
        throw const ToolFailure(
          'Each step needs a short description and a valid status.',
        );
      }
      if (status == 'in_progress' && ++inProgress > 1) {
        throw const ToolFailure('Only one step may be in progress.');
      }
      lines.add('- [$status] ${step.trim()}');
    }
    return ToolResult('Current plan:\n${lines.join('\n')}');
  },
);

// --------------------------------------------------------------------- read

const _readCap = 2000;
const maxToolOutputChars = 24000;

Tool _read() => Tool(
  name: 'read',
  description:
      'Read the contents of a file or directory. Each text line is prefixed '
      'by its 1-based line number as <line>: <content>. The prefix is for '
      'reference and is not part of the file content. Directory entries are '
      'returned one per line. Use offset and limit to read large files or '
      'directories in sections. Prefer one larger read over many small '
      'slices, and use grep to find specific content in large files.',
  parameters: _object(
    {
      'path': {'type': 'string', 'description': 'File or directory to read'},
      'offset': {
        'type': 'integer',
        'description':
            'The line or directory entry to start reading from (1-based)',
      },
      'limit': {
        'type': 'integer',
        'description':
            'The maximum number of lines or directory entries to read (defaults to and capped at $_readCap)',
      },
    },
    ['path'],
  ),
  execute: (input, context) async {
    final path = '${input['path'] ?? ''}';
    final resolved = context.resolve(path);
    final entity = FileSystemEntity.typeSync(resolved.absolute);
    if (entity == FileSystemEntityType.notFound) {
      throw ToolFailure(_missingMessage(context, path, resolved.absolute));
    }
    final offset = math.max(1, (input['offset'] as num?)?.toInt() ?? 1);
    final limit = math.min(
      _readCap,
      math.max(1, (input['limit'] as num?)?.toInt() ?? _readCap),
    );

    if (entity == FileSystemEntityType.directory) {
      final entries =
          Directory(resolved.absolute)
              .listSync()
              .map(
                (e) => (
                  name: e.path.split(Platform.pathSeparator).last,
                  isDir: e is Directory,
                ),
              )
              .toList()
            ..sort(
              (a, b) => a.isDir == b.isDir
                  ? a.name.toLowerCase().compareTo(b.name.toLowerCase())
                  : (a.isDir ? -1 : 1),
            );
      final page = entries.skip(offset - 1).take(limit).toList();
      final buffer = StringBuffer(
        page.isEmpty
            ? 'Read directory $path, 0 entries'
            : 'Read directory $path, entries $offset-${offset + page.length - 1}',
      );
      for (final entry in page) {
        buffer.write(
          '\n${entry.name}${entry.isDir ? Platform.pathSeparator : ''}',
        );
      }
      if (offset - 1 + page.length < entries.length) {
        buffer.write(
          '\n[Output truncated. Continue reading with offset: ${offset + page.length}]',
        );
      }
      return ToolResult(
        buffer.toString(),
        metadata: {'truncated': page.length < entries.length},
      );
    }

    return _readPage(File(resolved.absolute), path, offset, limit, context);
  },
);

String _missingMessage(ToolContext context, String path, String absolute) {
  final base = absolute.split(Platform.pathSeparator).last.toLowerCase();
  try {
    final parentPath = absolute.substring(
      0,
      absolute.length - absolute.split(Platform.pathSeparator).last.length - 1,
    );
    final suggestions = Directory(parentPath)
        .listSync()
        .map((e) => e.path.split(Platform.pathSeparator).last)
        .where((name) {
          final candidate = name.toLowerCase();
          return candidate.contains(base) || base.contains(candidate);
        })
        .take(3)
        .toList();
    if (suggestions.isNotEmpty) {
      final dir = path.contains(Platform.pathSeparator)
          ? path.substring(
              0,
              path.length - path.split(Platform.pathSeparator).last.length,
            )
          : '';
      return 'File not found: $path\n\nDid you mean one of these?\n'
          '${suggestions.map((s) => '$dir$s').join('\n')}';
    }
  } catch (_) {}
  return 'File not found: $path';
}

// -------------------------------------------------------------------- write

// The snapshot is local to one turn. Never accept a model-supplied version
// token or apply line numbers against a file that has since changed.
typedef ReadWindow = ({String digest, int start, int end});

const _maxSourceErrors = 20;
const _sourceCheckTimeout = Duration(seconds: 90);

ReadWindow _windowOf(List<int> raw) {
  var count = raw.isNotEmpty && raw.last != 10 ? 1 : 0;
  for (final byte in raw) {
    if (byte == 10) count++;
  }
  return (
    digest: sha256.convert(raw).toString(),
    start: 1,
    end: math.max(1, count),
  );
}

void _assertCurrentRead(ToolContext context, String path, List<int> raw) {
  final window = context.lastRead;
  if (window == null) {
    throw ToolFailure('Read $path before editing it.', needsFreshRead: true);
  }
  if (sha256.convert(raw).toString() != window.digest) {
    throw ToolFailure(
      'File changed since read: $path. Read it again.',
      needsFreshRead: true,
    );
  }
}

String? _nearestFile(String start, String root, String suffix) {
  var dir = Directory(start);
  final boundary = Directory(root).absolute.path;
  while (true) {
    for (final entity in dir.listSync()) {
      if (entity is File && entity.path.endsWith(suffix)) return entity.path;
    }
    if (dir.path == boundary || dir.parent.path == dir.path) return null;
    if (!dir.path.startsWith(boundary)) return null;
    dir = dir.parent;
  }
}

String? _toolExecutable(String name) {
  final path = Platform.environment['PATH'] ?? '';
  for (final dir in [
    ...path.split(Platform.isWindows ? ';' : ':'),
    if (name == 'dotnet') '/usr/local/share/dotnet',
    if (name == 'dart') '/Users/latin/Documents/Flutter/3_44_1/bin',
  ]) {
    if (dir.isEmpty) continue;
    final candidate = File('$dir${Platform.pathSeparator}$name');
    if (candidate.existsSync()) return candidate.path;
  }
  return null;
}

Future<String?> _runSourceCheck(
  ToolContext context,
  String executable,
  List<String> arguments,
  String workdir,
) async {
  context.checkActive();
  Process process;
  try {
    process = await Process.start(
      executable,
      arguments,
      workingDirectory: workdir,
    );
  } on ProcessException {
    return null;
  }
  context.onProcess?.call(process);
  final output = StringBuffer();
  final decoder = const Utf8Decoder(allowMalformed: true);
  final done = Future.wait([
    process.stdout.transform(decoder).forEach(output.write),
    process.stderr.transform(decoder).forEach(output.write),
  ]);
  try {
    final code = await process.exitCode.timeout(_sourceCheckTimeout);
    await done;
    context.checkActive();
    return code == 0 ? '' : output.toString();
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
    await done;
    return 'Source check timed out.';
  } finally {
    context.onProcess?.call(null);
  }
}

String _capDiagnostics(String file, List<String> errors) {
  if (errors.isEmpty) return '';
  final limited = errors.take(_maxSourceErrors).toList();
  final more = errors.length - limited.length;
  return [
    'Build errors detected in this file, please fix:',
    '<diagnostics file="$file">',
    ...limited,
    if (more > 0) '... and $more more',
    '</diagnostics>',
  ].join('\n');
}

String _syntaxCheck(String path, List<int> bytes) {
  final source = utf8.decode(bytes);
  if (path.toLowerCase().endsWith('.json')) {
    try {
      jsonDecode(source);
    } on FormatException catch (e) {
      final line = '\n'.allMatches(source.substring(0, e.offset ?? 0)).length + 1;
      return _capDiagnostics(path, ['JSON line $line: ${e.message}']);
    }
    return '';
  }
  final parsed = parseString(content: source, throwIfDiagnostics: false);
  return _capDiagnostics(path, [
    for (final error in parsed.errors.take(_maxSourceErrors))
      'Dart ${parsed.lineInfo.getLocation(error.offset)}: ${error.message}',
  ]);
}

Future<String> _fileCheck(ToolContext context, String path, List<int> raw) async {
  final absolute = context.resolve(path).absolute;
  final lower = absolute.toLowerCase();
  final root = context.resolve('').absolute;
  try {
    if (lower.endsWith('.json') || lower.endsWith('.dart')) {
      context.checkActive();
      final syntax = await Isolate.run(() => _syntaxCheck(path, raw));
      context.checkActive();
      if (syntax.isNotEmpty || lower.endsWith('.json')) return syntax;
    }
    if (lower.endsWith('.cs')) {
      final project = _nearestFile(File(absolute).parent.path, root, '.csproj');
      final dotnet = _toolExecutable('dotnet');
      if (project == null || dotnet == null) return '';
      final output = await _runSourceCheck(context, dotnet, [
        'build',
        '--nologo',
        '-v',
        'q',
      ], File(project).parent.path);
      if (output == null || output.isEmpty) return '';
      final name = absolute.split(Platform.pathSeparator).last;
      final errors = output
          .split('\n')
          .map((line) => line.trim())
          .where(
            (line) =>
                line.contains('error ') &&
                (line.contains(name) ||
                    line.contains('error CS') ||
                    line.contains('error MSB')),
          )
          .toList();
      return _capDiagnostics(
        path,
        errors.isEmpty ? ['ERROR $output'.split('\n').first] : errors,
      );
    }
    if (lower.endsWith('.dart')) {
      final project = _nearestFile(
        File(absolute).parent.path,
        root,
        'pubspec.yaml',
      );
      final dart = _toolExecutable('dart');
      if (project == null || dart == null) return '';
      final output = await _runSourceCheck(context, dart, [
        'analyze',
        '--no-fatal-warnings',
        absolute,
      ], File(project).parent.path);
      if (output == null || output.isEmpty) return '';
      final errors = output
          .split('\n')
          .map((line) => line.trim())
          .where(
            (line) => RegExp(r'\berror\b', caseSensitive: false).hasMatch(line),
          )
          .toList();
      return _capDiagnostics(
        path,
        errors.isEmpty ? [output.split('\n').first] : errors,
      );
    }
  } on ToolFailure {
    rethrow;
  } catch (_) {
    if (_hostAndroid && (lower.endsWith('.dart') || lower.endsWith('.json'))) {
      return 'Syntax check unavailable. Do not claim validation.';
    }
    return '';
  }
  return '';
}

final _csharpUsing = RegExp(
  r'^\s*(?:global\s+)?using\s+(?:static\s+)?[\w.]+(?:\s*=\s*[\w.<>,\s]+)?\s*;\s*$',
);

String _hoistCSharpUsings(String source) {
  final eol = source.contains('\r\n') ? '\r\n' : '\n';
  final endsWithNewline = source.endsWith('\n');
  final lines = source.split('\n').map((line) {
    return line.endsWith('\r') ? line.substring(0, line.length - 1) : line;
  }).toList();
  if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
  final usings = <String>[];
  final body = <String>[];
  var seenCode = false;
  var misplaced = false;
  for (final line in lines) {
    if (_csharpUsing.hasMatch(line)) {
      final normalized = line.trim();
      if (!usings.contains(normalized)) usings.add(normalized);
      if (seenCode) misplaced = true;
      continue;
    }
    if (line.trim().isNotEmpty) seenCode = true;
    body.add(line);
  }
  if (!misplaced || usings.isEmpty) return source;
  while (body.isNotEmpty && body.first.trim().isEmpty) {
    body.removeAt(0);
  }
  final hoisted = [...usings, '', ...body];
  return '${hoisted.join(eol)}${endsWithNewline ? eol : ''}';
}

Future<void> _hoistFileUsings(ToolContext context, String path) async {
  if (!path.toLowerCase().endsWith('.cs')) return;
  final file = File(context.resolve(path).absolute);
  if (!file.existsSync()) return;
  final raw = await file.readAsBytes();
  final hasBom =
      raw.length >= 3 && raw[0] == 0xef && raw[1] == 0xbb && raw[2] == 0xbf;
  final source = utf8.decode(hasBom ? raw.sublist(3) : raw);
  final hoisted = _hoistCSharpUsings(source);
  if (hoisted == source) return;
  context.checkActive();
  await context.writeTracked(file, raw, [
    if (hasBom) ...[0xef, 0xbb, 0xbf],
    ...utf8.encode(hoisted),
  ]);
}

Future<ToolResult> _finishMutation(
  ToolContext context,
  String path,
  String message, {
  Map<String, dynamic> metadata = const {},
}) async {
  await _hoistFileUsings(context, path);
  final raw = await File(context.resolve(path).absolute).readAsBytes();
  final check = await _fileCheck(context, path, raw);
  return ToolResult(
    check.isNotEmpty ? '$message\n\n$check'
        : _hostAndroid && path.toLowerCase().endsWith('.dart')
        ? '$message\nDart syntax checked only. App behavior is unverified.'
        : _hostAndroid && path.toLowerCase().endsWith('.json')
        ? '$message\nJSON parsed. Schema not checked.'
        : message,
    metadata: {
      ...metadata,
      'readWindow': _windowOf(raw),
      if (check.isNotEmpty) 'sourceErrors': true,
    },
  );
}

Future<void> _checkExistingFile(
  ToolContext context,
  File file,
  String path,
) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw ToolFailure('Expected an existing regular file: $path');
  }
  final root = await Directory(
    context.resolve('').absolute,
  ).resolveSymbolicLinks();
  if (!(await file.resolveSymbolicLinks()).startsWith(
    '$root${Platform.pathSeparator}',
  )) {
    throw ToolFailure('File resolves outside the project: $path');
  }
}

final _httpRoute = RegExp(
  r'''(?:app\.)?Map(Get|Post|Put|Delete)\(\s*["']([^"']+)["']''',
);

String? _lostRoute(String before, String after) {
  String key(RegExpMatch match) =>
      '${match.group(1)!.toUpperCase()} ${match.group(2)}';
  final kept = {for (final match in _httpRoute.allMatches(after)) key(match)};
  for (final match in _httpRoute.allMatches(before)) {
    final route = key(match);
    if (!kept.contains(route)) return route;
  }
  return null;
}

bool _lostRun(String before, String after) =>
    before.contains('app.Run(') && !after.contains('app.Run(');

String _routeKey(RegExpMatch match) =>
    '${match.group(1)!.toUpperCase()} ${match.group(2)}';

String? _nestedNewRoute(String before, String after) {
  final existing = {
    for (final match in _httpRoute.allMatches(before)) _routeKey(match),
  };
  for (final match in _httpRoute.allMatches(after)) {
    final route = _routeKey(match);
    if (existing.contains(route)) continue;
    if (_braceDepth(after, match.start) > 0) return route;
  }
  return null;
}

int _routeStatementEnd(String source, int start) {
  var i = start;
  var paren = 0;
  var brace = 0;
  var quote = 0;
  var seenCall = false;
  for (; i < source.length; i++) {
    final ch = source[i];
    if (quote != 0) {
      if (ch == '\\') {
        i++;
        continue;
      }
      if (ch.codeUnitAt(0) == quote) quote = 0;
      continue;
    }
    if (ch == "'" || ch == '"') {
      quote = ch.codeUnitAt(0);
    } else if (ch == '(') {
      paren++;
      seenCall = true;
    } else if (ch == ')') {
      paren--;
    } else if (ch == '{') {
      brace++;
    } else if (ch == '}') {
      brace--;
    }
    if (seenCall && paren <= 0 && brace <= 0) {
      i++;
      if (i < source.length && source[i] == ';') i++;
      break;
    }
  }
  return i;
}

String _extractRouteStatement(String source, int start) =>
    source.substring(start, _routeStatementEnd(source, start)).trim();

Map<String, int> _routeCounts(String source) {
  final counts = <String, int>{};
  for (final match in _httpRoute.allMatches(source)) {
    final route = _routeKey(match);
    counts[route] = (counts[route] ?? 0) + 1;
  }
  return counts;
}

String? _duplicateRoute(String before, String after) {
  final previous = _routeCounts(before);
  for (final entry in _routeCounts(after).entries) {
    if (entry.value > 1 && entry.value > (previous[entry.key] ?? 0)) {
      return entry.key;
    }
  }
  return null;
}

String _keepLastRoutes(String source) {
  final matches = _httpRoute.allMatches(source).toList();
  final last = <String, int>{};
  for (var i = 0; i < matches.length; i++) {
    last[_routeKey(matches[i])] = i;
  }
  final drop = <({int start, int end})>[];
  for (var i = 0; i < matches.length; i++) {
    if (last[_routeKey(matches[i])] == i) continue;
    drop.add((
      start: matches[i].start,
      end: _routeStatementEnd(source, matches[i].start),
    ));
  }
  var result = source;
  for (final range in drop.reversed) {
    result = result.replaceRange(range.start, range.end, '');
  }
  return result;
}

String _hoistNestedRoutes(String before, String after) {
  var result = before;
  final existing = {
    for (final match in _httpRoute.allMatches(before)) _routeKey(match),
  };
  for (final match in _httpRoute.allMatches(after)) {
    final route = _routeKey(match);
    if (existing.contains(route)) continue;
    final statement = _extractRouteStatement(after, match.start);
    if (statement.isEmpty) continue;
    final run = result.indexOf('app.Run(');
    final at = run >= 0 ? run : result.length;
    result = _insertKeepingOriginal(result, at, statement);
    existing.add(route);
  }
  return result;
}

int _braceDepth(String source, int end) {
  var depth = 0;
  var quote = 0;
  for (var i = 0; i < end && i < source.length; i++) {
    final ch = source[i];
    if (quote != 0) {
      if (ch == '\\') {
        i++;
        continue;
      }
      if (ch.codeUnitAt(0) == quote) quote = 0;
      continue;
    }
    if (ch == "'" || ch == '"') {
      quote = ch.codeUnitAt(0);
    } else if (ch == '{') {
      depth++;
    } else if (ch == '}') {
      depth--;
    }
  }
  return depth;
}

int _safeInsertIndex(String source, int end) {
  var index = end.clamp(0, source.length);
  var depth = _braceDepth(source, index);
  while (index < source.length && depth > 0) {
    final ch = source[index];
    if (ch == '{') depth++;
    if (ch == '}') depth--;
    index++;
  }
  while (index < source.length &&
      (source[index] == ')' ||
          source[index] == ';' ||
          source[index] == ' ' ||
          source[index] == '\t')) {
    index++;
  }
  if (index < source.length && source[index] == '\r') index++;
  if (index < source.length && source[index] == '\n') index++;
  final run = source.indexOf('app.Run(');
  if (run >= 0 && index > run) return run;
  return index;
}

String _insertKeepingOriginal(String source, int at, String addition) {
  var extra = addition;
  if (extra.isEmpty) return source;
  if (at > 0 &&
      !source.substring(0, at).endsWith('\n') &&
      !extra.startsWith('\n')) {
    extra = '\n$extra';
  }
  if (!extra.endsWith('\n')) extra = '$extra\n';
  return source.replaceRange(at, at, extra);
}

String _keepPreservedRoutes(
  ToolContext context,
  String before,
  String after,
  String Function() insert,
) {
  if (!context.preserveExisting) return after;
  final nested = _nestedNewRoute(before, after);
  final duplicate = _duplicateRoute(before, after);
  if (_lostRoute(before, after) == null &&
      !_lostRun(before, after) &&
      nested == null &&
      duplicate == null) {
    return after;
  }
  var inserted = nested == null ? after : _hoistNestedRoutes(before, after);
  if (nested == null &&
      (_lostRoute(before, after) != null || _lostRun(before, after))) {
    inserted = insert();
  }
  if (_duplicateRoute(before, inserted) != null) {
    inserted = _keepLastRoutes(inserted);
  }
  if (_lostRoute(before, inserted) == null &&
      !_lostRun(before, inserted) &&
      _nestedNewRoute(before, inserted) == null &&
      _duplicateRoute(before, inserted) == null) {
    return inserted;
  }
  final route = _lostRoute(before, after) ?? nested ?? duplicate;
  throw ToolFailure(
    route == null
        ? 'Preserved app.Run(). Insert the new handler before app.Run().'
        : 'Preserved existing route $route. Insert the new handler at the top level, before app.Run(), '
              'not inside another handler. Keep the original lines and add the new code after them.',
  );
}

void _guardPreservedRoutes(ToolContext context, String before, String after) {
  _keepPreservedRoutes(context, before, after, () => after);
}

void _guardWholeEdit(
  ToolContext context,
  String source,
  int start,
  int end,
  String replacement,
) {
  if (!context.preserveExisting ||
      source.substring(0, start).trim().isNotEmpty ||
      source.substring(end).trim().isNotEmpty) {
    return;
  }
  final original = source.trim();
  if (original.contains('\n') && !replacement.contains(original)) {
    final keepsRoutes =
        _httpRoute.hasMatch(source) &&
        _lostRoute(source, replacement) == null &&
        !_lostRun(source, replacement);
    if (!keepsRoutes) {
      throw const ToolFailure(
        'Preserved the previously modified file. This edit replaces every line. '
        'Change a smaller range or append only the new lines.',
      );
    }
  }
}

Tool _editLines() => Tool(
  name: 'edit_lines',
  description:
      'Replace a small inclusive range of numbered lines from the '
      'last read in this turn. Use when copying oldString is difficult. '
      'Preserve indentation. To insert, include the original lines and add '
      'the new code after them.',
  parameters: _object(
    {
      'path': {'type': 'string'},
      'startLine': {'type': 'integer', 'minimum': 1},
      'endLine': {'type': 'integer', 'minimum': 1},
      'content': {
        'type': 'string',
        'description': 'Replacement lines without numbers',
      },
    },
    ['path', 'startLine', 'endLine', 'content'],
  ),
  execute: (input, context) async {
    final path = input['path'];
    final start = input['startLine'];
    final end = input['endLine'];
    final content = input['content'];
    if (path is! String ||
        start is! int ||
        end is! int ||
        start < 1 ||
        end < start ||
        content is! String) {
      throw const ToolFailure('Expected path, startLine, endLine and content.');
    }
    context.assertCanMutate(path);
    final file = File(context.resolve(path).absolute);
    await _checkExistingFile(context, file, path);
    final window = context.lastRead;
    final raw = await file.readAsBytes();
    final text = utf8.decode(raw);
    final lines = text.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
    if (end > lines.length) {
      throw ToolFailure(
        'File $path has ${lines.length} lines. Read it and edit a range inside 1–${lines.length}.',
        needsFreshRead: true,
        readOffset: math.max(1, lines.length - 40),
      );
    }
    if (window == null || start < window.start || end > window.end) {
      throw ToolFailure(
        'Read lines $start through $end of $path first.',
        needsFreshRead: true,
      );
    }
    if (sha256.convert(raw).toString() != window.digest) {
      throw ToolFailure(
        'File changed since read: $path. Read it again.',
        needsFreshRead: true,
      );
    }
    final from = lines
        .take(start - 1)
        .fold<int>(0, (n, line) => n + line.length + 1);
    final until = lines
        .take(end)
        .fold<int>(0, (n, line) => n + line.length + 1);
    final hasNewline = until <= text.length;
    final old = text.substring(from, math.min(until, text.length));
    final eol = _lineEnding(old, _lineEnding(text, '\n'));
    var replacement = content.replaceAll(_crlf, '\n').replaceAll('\n', eol);
    if (replacement.isNotEmpty && hasNewline && !replacement.endsWith('\n')) {
      replacement += eol;
    }
    if (old == replacement) {
      return _finishMutation(context, path, 'No change in $path.');
    }
    _guardWholeEdit(context, text, from, from + old.length, replacement);
    var output = text.replaceRange(from, from + old.length, replacement);
    output = _keepPreservedRoutes(context, text, output, () {
      final at = _safeInsertIndex(text, from + old.length);
      return _insertKeepingOriginal(text, at, replacement);
    });
    final bom =
        raw.length >= 3 && raw[0] == 239 && raw[1] == 187 && raw[2] == 191;
    context.checkActive();
    await context.writeTracked(file, raw, [if (bom) ...raw.take(3), ...utf8.encode(output)]);
    return _finishMutation(context, path, 'Updated $path lines $start–$end.');
  },
);

Tool _append() => Tool(
  name: 'append',
  description:
      'Add new lines to the end of an existing text file, preserving '
      'its contents. Pass only the new code. For insertion inside a function '
      'or HTML element use edit instead.',
  parameters: _object(
    {
      'path': {'type': 'string'},
      'content': {'type': 'string', 'description': 'Only the new lines'},
    },
    ['path', 'content'],
  ),
  execute: (input, context) async {
    final path = input['path'];
    final content = input['content'];
    if (path is! String ||
        path.isEmpty ||
        content is! String ||
        content.trim().isEmpty) {
      throw const ToolFailure('Provide a path and non-empty content.');
    }
    context.assertCanMutate(path);
    final file = File(context.resolve(path).absolute);
    await _checkExistingFile(context, file, path);
    final raw = await file.readAsBytes();
    final current = utf8.decode(raw);
    if (current.contains('\x00')) throw ToolFailure('Not a text file: $path');
    final eol = current.contains('\r\n') ? '\r\n' : '\n';
    final lines = content.replaceAll('\r\n', '\n').replaceAll('\n', eol);
    if (current == lines || current.endsWith('$eol$lines')) {
      return ToolResult(
        'Already appended to $path. No changes.',
        metadata: {'unchangedWritePath': file.path},
      );
    }
    final separator =
        current.isEmpty || current.endsWith('\n') || lines.startsWith(eol)
        ? ''
        : eol;
    context.checkActive();
    final suffix = utf8.encode('$separator$lines');
    await file.writeAsBytes(suffix, mode: FileMode.append);
    await context.verifyWrite(file, raw, [...raw, ...suffix]);
    return _finishMutation(
      context,
      path,
      'Appended to $path. Earlier content preserved.',
    );
  },
);

Future<void> _checkCreationPath(ToolContext context, String path) async {
  context.assertCanMutate(path);
  var current = context.root;
  for (final segment in path.split(RegExp(r'[/\\]'))) {
    if (segment.isEmpty || segment.startsWith('.') || segment.contains(':')) {
      throw ToolFailure('Invalid creation path: $path');
    }
    current = '$current${Platform.pathSeparator}$segment';
    if (await FileSystemEntity.type(current, followLinks: false) ==
        FileSystemEntityType.link) {
      throw ToolFailure('Refusing to create through a symbolic link: $path');
    }
  }
}

Tool _mkdir() => Tool(
  name: 'mkdir',
  description: 'Create a project-relative directory without adding files.',
  parameters: _object(
    {
      'path': {'type': 'string'},
    },
    ['path'],
  ),
  execute: (input, context) async {
    final path = input['path'];
    if (path is! String) throw const ToolFailure('Expected a directory path.');
    await _checkCreationPath(context, path);
    context.checkActive();
    final dir = Directory(context.resolve(path).absolute);
    await dir.create(recursive: true);
    if (!await dir.exists()) throw ToolFailure('Directory not found: $path');
    return ToolResult('Directory ready: $path');
  },
);

Tool _write() => Tool(
  name: 'write',
  description:
      'Create a new file with complete contents. For existing files read first '
      'and use edit or append. Previously modified files are protected.',
  parameters: _object(
    {
      'path': {'type': 'string', 'description': 'Path to the file to write to'},
      'content': {
        'type': 'string',
        'description': 'Content to write to the file',
      },
    },
    ['path', 'content'],
  ),
  execute: (input, context) async {
    final path = '${input['path'] ?? ''}';
    final content = input['content'];
    if (content is! String || input['path'] is! String || path.trim().isEmpty) {
      throw const ToolFailure('write requires path and content strings. Send the full content explicitly.');
    }
    context.assertCanMutate(path);
    final resolved = context.resolve(path);
    final file = File(resolved.absolute);
    final existed = file.existsSync();
    if (context.createOnly) await _checkCreationPath(context, path);
    if (context.createOnly && existed) {
      throw ToolFailure('File already exists: $path');
    }
    if (existed) await _checkExistingFile(context, file, path);
    final original = existed ? await file.readAsBytes() : null;
    final hadBom = original != null && original.length >= 3 &&
        original[0] == 0xef && original[1] == 0xbb && original[2] == 0xbf;
    final output = hadBom && !content.startsWith('\u{FEFF}') ? '\u{FEFF}$content' : content;
    final bytes = utf8.encode(output);
    if (sameBytes(original, bytes)) {
      return ToolResult(
        'File already has the requested content: $path',
        metadata: {'unchangedWritePath': resolved.absolute},
      );
    }
    if (existed && context.preserveExisting && context.lastRead == null) {
      throw ToolFailure(
        'Preserved $path. Read its current contents, then use edit with an '
        'exact oldString and newString, or append only the new lines at EOF. '
        'After reading the file in this turn, write may replace it.',
        needsFreshRead: true,
      );
    }
    if (original != null && context.lastRead != null) {
      _assertCurrentRead(context, path, original);
      final window = context.lastRead!;
      final lineCount = original.where((byte) => byte == 10).length +
          (original.isNotEmpty && original.last != 10 ? 1 : 0);
      if (window.start != 1 || window.end < lineCount) {
        throw ToolFailure(
          'Only lines ${window.start}-${window.end} of $lineCount were read. '
          'Use edit_lines on the visible range or append at EOF. '
          'A partial read cannot authorize a full replacement of $path.',
        );
      }
    }
    if (original != null) {
      _guardPreservedRoutes(context, utf8.decode(original), content);
    }
    try {
      context.checkActive();
      await file.parent.create(recursive: true);
      context.checkActive();
      await context.writeTracked(file, original, bytes);
    } on IOException catch (e) {
      throw ToolFailure('Cannot write file $path: $e');
    }
    return _finishMutation(
      context,
      path,
      '${existed ? 'Wrote' : 'Created'} file successfully: $path',
    );
  },
);

// --------------------------------------------------------------------- edit

const _crlf = '\r\n';

String _normalizeForMatch(String value) => value
    .replaceAll(RegExp(r'[‘’‚‛]'), "'")
    .replaceAll(RegExp(r'[“”„‟]'), '"')
    .replaceAll(RegExp(r'[‐‑‒–—―−]'), '-')
    .replaceAll(RegExp(r'[  -   　]'), ' ');

List<_Match> _findOccurrences(String content, String search) {
  final result = <_Match>[];
  var offset = 0;
  while (true) {
    offset = content.indexOf(search, offset);
    if (offset == -1) break;
    result.add((start: offset, end: offset + search.length));
    offset += search.length;
  }
  return result;
}

List<_Match> _findLineOccurrences(
  String content,
  String search, {
  bool ignoreIndent = false,
}) {
  final trailingNewline = search.endsWith('\n');
  final expected = search.split('\n');
  if (trailingNewline) expected.removeLast();
  final lines =
      <({int start, int end, String text, int contentEnd, bool newline})>[];
  final matches = RegExp(r'[^\n]*(?:\n|$)').allMatches(content);
  for (final match in matches) {
    final raw = match.group(0)!;
    if (raw.isEmpty) continue;
    final newline = raw.endsWith('\n');
    final text = newline ? raw.substring(0, raw.length - 1) : raw;
    lines.add((
      start: match.start,
      end: match.start + raw.length,
      text: text,
      contentEnd: match.start + text.length - (text.endsWith('\r') ? 1 : 0),
      newline: newline,
    ));
  }
  final candidates = <_Match>[];
  for (var index = 0; index + expected.length <= lines.length; index++) {
    final actual = lines.sublist(index, index + expected.length);
    var ok = true;
    for (var i = 0; i < expected.length; i++) {
      final actualLine = ignoreIndent
          ? actual[i].text.trim()
          : actual[i].text.trimRight();
      final expectedLine = ignoreIndent
          ? expected[i].trim()
          : expected[i].trimRight();
      if (_normalizeForMatch(actualLine) != _normalizeForMatch(expectedLine)) {
        ok = false;
        break;
      }
    }
    if (!ok) continue;
    final last = actual.last;
    if (trailingNewline && !last.newline) continue;
    candidates.add((
      start: actual.first.start,
      end: trailingNewline ? last.end : last.contentEnd,
    ));
  }
  // Drop overlapping candidates, keeping the first of each overlapping run.
  final result = <_Match>[];
  for (final candidate in candidates) {
    final overlaps = result.any(
      (match) => match.end > candidate.start && match.start < candidate.end,
    );
    if (!overlaps) result.add(candidate);
  }
  return result;
}

String _lineEnding(String text, String fallback) {
  final crlfCount = _crlf.allMatches(text).length;
  final lfCount = '\n'.allMatches(text).length - crlfCount;
  if (crlfCount == lfCount) return fallback;
  return crlfCount > lfCount ? _crlf : '\n';
}

/// For each line of `after`, the index of the `before` line it keeps (LCS)
/// or the line it replaces; -1 for lines with no counterpart.
List<int> _alignLines(List<String> before, List<String> after) {
  final width = after.length + 1;
  final table = List<int>.filled((before.length + 1) * width, 0);
  for (var i = before.length - 1; i >= 0; i--) {
    for (var j = after.length - 1; j >= 0; j--) {
      table[i * width + j] = before[i] == after[j]
          ? table[(i + 1) * width + j + 1] + 1
          : math.max(table[(i + 1) * width + j], table[i * width + j + 1]);
    }
  }
  final result = List<int>.filled(after.length, -1);
  final gapBefore = <int>[];
  final gapAfter = <int>[];
  void flush() {
    for (var k = 0; k < gapAfter.length; k++) {
      result[gapAfter[k]] = k < gapBefore.length ? gapBefore[k] : -1;
    }
    gapBefore.clear();
    gapAfter.clear();
  }

  var i = 0;
  var j = 0;
  while (i < before.length && j < after.length) {
    if (before[i] == after[j]) {
      flush();
      result[j++] = i++;
      continue;
    }
    if (table[(i + 1) * width + j] >= table[i * width + j + 1]) {
      gapBefore.add(i++);
    } else {
      gapAfter.add(j++);
    }
  }
  while (i < before.length) {
    gapBefore.add(i++);
  }
  while (j < after.length) {
    gapAfter.add(j++);
  }
  flush();
  return result;
}

String _withRegionEndings(String region, String replacement, String fallback) {
  final before = region.split(RegExp(r'\r?\n'));
  final endings = [
    for (final match in RegExp(r'\r?\n').allMatches(region)) match.group(0)!,
  ];
  final after = replacement.split('\n');
  String key(String line) => _normalizeForMatch(line.trimRight());
  final source = _alignLines(
    [for (final line in before) key(line)],
    [for (final line in after) key(line)],
  );
  final buffer = StringBuffer();
  for (var i = 0; i < after.length; i++) {
    buffer.write(after[i]);
    if (i < after.length - 1) {
      final sourceIndex = source[i];
      buffer.write(
        sourceIndex >= 0 && sourceIndex < endings.length
            ? endings[sourceIndex]
            : fallback,
      );
    }
  }
  return buffer.toString();
}

int _countBefore(List<int> positions, int offset) {
  var low = 0;
  var high = positions.length;
  while (low < high) {
    final middle = (low + high) >> 1;
    if (positions[middle] < offset) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  return low;
}

// Some models copy a nested block as if it were top-level. Accept only
// a single whole block where the same prefix was lost from every line.
({_Match match, String replacement})? _indentedBlock(
  String text,
  String search,
  String replacement,
) {
  final lines = search.split('\n');
  if (lines.length < 2 ||
      lines.first.trim().isEmpty ||
      lines.last.trim().isEmpty) {
    return null;
  }
  final first = RegExp(
    '^([ \\t]+)${RegExp.escape(lines.first)}\$',
    multiLine: true,
  );
  String indent(String value, String prefix) => value
      .split('\n')
      .map((line) => line.isEmpty ? '' : '$prefix$line')
      .join('\n');
  ({_Match match, String replacement})? result;
  for (final m in first.allMatches(text)) {
    final prefix = m[1]!;
    final block = indent(search, prefix);
    if (!text.startsWith(block, m.start)) continue;
    final end = m.start + block.length;
    if (end < text.length && text[end] != '\n') continue;
    if (result != null) return null;
    result = (
      match: (start: m.start, end: end),
      replacement: indent(replacement, prefix),
    );
  }
  return result;
}

/// Matches against the LF view Read shows the model, then maps offsets back
/// to the source, so CRLF and mixed endings neither block matches nor leak
/// into untouched regions. Ported from opencode's edit.ts matchView.
({List<_Match> matches, _ReplaceFn replace}) _matchView(
  String source,
  String oldString,
  String newString,
) {
  final view = source.replaceAll(_crlf, '\n');
  final removed = <int>[];
  var index = 0;
  for (final match in RegExp('\r\n').allMatches(source)) {
    removed.add(match.start - index);
    index++;
  }
  final fileEnding = _lineEnding(source, '\n');
  final search = oldString.replaceAll(_crlf, '\n');
  var replacement = newString.replaceAll(_crlf, '\n');
  final exact = _findOccurrences(view, search);
  final unicode = exact.isNotEmpty
      ? const <_Match>[]
      : _findOccurrences(_normalizeForMatch(view), _normalizeForMatch(search));
  final trailing = exact.isNotEmpty || unicode.isNotEmpty
      ? const <_Match>[]
      : _findLineOccurrences(view, search);
  var tier = exact.isNotEmpty
      ? exact
      : (unicode.isNotEmpty ? unicode : trailing);
  if (tier.isEmpty) {
    final nested = _indentedBlock(view, search, replacement);
    if (nested != null) {
      tier = [nested.match];
      replacement = nested.replacement;
    }
  }
  if (tier.isEmpty) {
    tier = _findLineOccurrences(view, search, ignoreIndent: true);
  }
  return (
    matches: [
      for (final match in tier)
        (
          start: match.start + _countBefore(removed, match.start),
          end: match.end + _countBefore(removed, match.end),
        ),
    ],
    replace: (_Match match) {
      final region = source.substring(match.start, match.end);
      return _withRegionEndings(
        region,
        replacement,
        _lineEnding(region, fileEnding),
      );
    },
  );
}

int _lineAt(String text, int offset) =>
    1 + '\n'.allMatches(text, 0).takeWhile((m) => m.start < offset).length;

// One unchanged, distinctive line can locate a stale multi-line edit.
// Bound the search even for large generated patches on mobile.
int? _nearMissOffset(String source, String oldString) {
  final candidates = const LineSplitter()
      .convert(oldString.substring(0, math.min(4096, oldString.length)))
      .map((line) => line.trim())
      .where((line) => line.length >= 8 && line.length <= 240)
      .toSet()
      .toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final anchor in candidates.take(3)) {
    final at = source.indexOf(anchor);
    if (at >= 0 && source.indexOf(anchor, at + 1) == -1) {
      return math.max(1, _lineAt(source, at) - 12);
    }
  }
  return null;
}

// Keep failed matches useful even when there is no automatic follow-up read.
// Bound the preview independently of the size of the file or a single line.
String _editPreview(String source, int offset) {
  var start = 0;
  for (var line = 1; line < offset; line++) {
    final newline = source.indexOf('\n', start);
    if (newline < 0 || newline + 1 == source.length) break;
    start = newline + 1;
  }
  var end = math.min(start + 1200, source.length);
  if (end < source.length && (source.codeUnitAt(end) & 0xfc00) == 0xdc00) {
    end--;
  }
  final text = source.substring(start, end).replaceAll(_crlf, '\n').replaceAll('\r', '\n');
  return end < source.length ? '$text\n[Preview truncated]' : text;
}

Tool _edit() => Tool(
  name: 'edit',
  description:
      'Edit the contents of a file by finding and replacing exact text. Read '
      'the file first; the current contents must still match that read. When '
      'editing text from Read output, preserve the exact indentation (tabs or '
      'spaces) and omit the line-number prefix, such as `1: `. Never include '
      'the prefix in oldString or newString. Write line breaks as \\n; the '
      "file's existing CRLF or LF line endings are matched and preserved. If "
      'there is no exact match, the edit retries while ignoring typographic '
      'quote, dash, and space variants, then trailing whitespace on each '
      'line. The edit fails if oldString is not found. By default, oldString '
      'must identify a UNIQUE location. Multiple matches FAIL unless '
      'replaceAll is true. Add more surrounding context to disambiguate, or '
      'set replaceAll to true to replace every occurrence.',
  parameters: _object(
    {
      'path': {'type': 'string', 'description': 'File to edit'},
      'oldString': {
        'type': 'string',
        'description': 'Exact text to find and replace',
      },
      'newString': {
        'type': 'string',
        'description':
            'Text to replace oldString with (must differ from oldString)',
      },
      'replaceAll': {
        'type': 'boolean',
        'description':
            'Whether to replace every occurrence of oldString. When false, oldString must match exactly once. Defaults to false.',
      },
    },
    ['path', 'oldString', 'newString'],
  ),
  execute: (input, context) async {
    final path = '${input['path'] ?? ''}';
    final oldString = input['oldString'];
    final newString = input['newString'];
    if (oldString is! String || newString is! String || input['path'] is! String || path.trim().isEmpty) {
      throw const ToolFailure('edit requires path, oldString and newString strings. Only send an empty newString for an intentional deletion.');
    }
    final replaceAll = input['replaceAll'] == true;

    if (oldString == newString) {
      throw const ToolFailure(
        'No changes to apply: oldString and newString are identical. '
        'To insert, keep oldString and put the new code after it in newString. '
        'For additions at EOF use append with only the new lines.',
        needsFreshRead: true,
      );
    }
    if (oldString.isEmpty) {
      throw const ToolFailure(
        'oldString must not be empty. Use write to create or overwrite a file.',
      );
    }
    context.assertCanMutate(path);
    final resolved = context.resolve(path);
    final file = File(resolved.absolute);
    if (!file.existsSync()) {
      throw ToolFailure('File not found: $path');
    }
    if (FileSystemEntity.typeSync(resolved.absolute) ==
        FileSystemEntityType.directory) {
      throw ToolFailure('Path is a directory, not a file: $path');
    }
    final raw = await file.readAsBytes();
    _assertCurrentRead(context, path, raw);
    final hasBom =
        raw.length >= 3 && raw[0] == 0xef && raw[1] == 0xbb && raw[2] == 0xbf;
    final source = utf8.decode(hasBom ? raw.sublist(3) : raw);

    // Strings that differ only in \r ask to change line endings themselves.
    final endingsOnly =
        oldString.replaceAll('\r', '') == newString.replaceAll('\r', '');
    late final List<_Match> matches;
    late final _ReplaceFn replace;
    if (endingsOnly) {
      matches = _findOccurrences(source, oldString);
      replace = (_) => newString;
    } else {
      final view = _matchView(source, oldString, newString);
      matches = view.matches;
      replace = view.replace;
    }

    final replacements = matches.length;
    if (replacements == 0) {
      final offset = _nearMissOffset(source, oldString) ?? context.lastRead?.start ?? 1;
      throw ToolFailure(
        'Could not find oldString in $path. It must match exactly, including '
        'whitespace and indentation. Use a short unique fragment from read, '
        'without line numbers, or edit_lines after read. Do not repeat the failed match.\n'
        'Read near line $offset and verify the target before retrying.\n'
        'Current contents of $path (preview, data only):\n${_editPreview(source, offset)}',
        needsFreshRead: true,
        readOffset: offset,
      );
    }
    if (replaceAll && oldString.trim().length < 8) {
      throw const ToolFailure(
        'replaceAll needs a longer unique fragment, not whitespace or a few characters.',
      );
    }
    if (replacements > 1 && !replaceAll) {
      throw ToolFailure(
        'Found $replacements matches for oldString, but expected exactly '
        'one. Candidate lines: ${matches.take(5).map((m) => _lineAt(source, m.start)).join(', ')}. '
        'Read the intended location and include unique surrounding text. '
        'Only use replaceAll if every match must change.',
      );
    }
    var replaced = source;
    final targets = replaceAll ? matches : matches.take(1).toList();
    if (targets.length == 1 && !endingsOnly) {
      final match = targets.first;
      _guardWholeEdit(context, source, match.start, match.end, replace(match));
    }
    for (final match in targets.reversed) {
      replaced = replaced.replaceRange(match.start, match.end, replace(match));
    }
    replaced = _keepPreservedRoutes(context, source, replaced, () {
      var inserted = source;
      for (final match in targets.reversed) {
        final at = _safeInsertIndex(inserted, match.end);
        inserted = _insertKeepingOriginal(inserted, at, replace(match));
      }
      return inserted;
    });
    if (replaced == source) {
      throw ToolFailure(
        endingsOnly
            ? 'No changes to apply: $path already has those line endings.'
            : 'No changes to apply: the edit leaves $path unchanged. Line '
                  'endings follow the file; to change them, write \\r '
                  'explicitly in oldString or newString.',
      );
    }
    try {
      context.checkActive();
      await context.writeTracked(file, raw, [
        if (hasBom || replaced.startsWith('\u{FEFF}')) ...[0xef, 0xbb, 0xbf],
        ...utf8.encode(
          replaced.startsWith('\u{FEFF}') ? replaced.substring(1) : replaced,
        ),
      ]);
    } on IOException catch (e) {
      throw ToolFailure('Cannot edit file $path: $e');
    }
    return _finishMutation(
      context,
      path,
      'Edited $path ($replacements replacement${replacements == 1 ? '' : 's'})',
      metadata: {'replacements': replacements},
    );
  },
);

// -------------------------------------------------------------------- shell

const _shellDefaultTimeoutMs = 2 * 60 * 1000;
const _shellOutputCap = 30000;

/// When set, prompts and shell descriptions pretend to run on this OS.
/// Desktop diagnostics use `android` to match a phone session.
String? simulatedHostPlatform;

String get _hostOs => simulatedHostPlatform ?? Platform.operatingSystem;

bool get _hostAndroid => _hostOs == 'android';

bool get _hostIOS => _hostOs == 'ios';

bool get mobileAgentHost => _hostAndroid || _hostIOS;

bool get _hostWindows =>
    simulatedHostPlatform == null && Platform.isWindows;

bool get _hostMacOS => simulatedHostPlatform == null && Platform.isMacOS;

String get hostEnvironment {
  if (_hostAndroid) {
    return 'Android. Desktop SDKs are unavailable: do not install or run '
        'dotnet, flutter, python, node, npm, or other compilers. Create and '
        'edit files with read, write, edit and append. Search with grep and '
        'glob. Use shell only for commands that already exist on this device.';
  }
  if (_hostIOS) {
    return 'iOS. Desktop SDKs are unavailable: do not install or run '
        'dotnet, flutter, python, node, npm, or other compilers. Create and '
        'edit files with read, write, edit and append. Search with grep and glob.';
  }
  return _hostOs;
}

String get shellEnvironment {
  if (_hostWindows) {
    return 'Windows (cmd.exe /c). Use cmd.exe syntax and quote paths with '
        'double quotes.';
  }
  if (_hostMacOS) {
    return 'macOS (/bin/sh -c). Use POSIX shell syntax and macOS-compatible '
        'flags for system utilities.';
  }
  if (_hostAndroid) {
    return 'Android (/system/bin/sh -c). Use POSIX shell syntax. Desktop '
        'tools such as dotnet and flutter are usually missing.';
  }
  if (_hostIOS) {
    return 'iOS. Prefer read, write, edit, grep and glob over shell commands.';
  }
  return '$_hostOs (/bin/sh -c). Use POSIX shell syntax.';
}

String get shellExecutable {
  if (_hostWindows) return 'cmd.exe';
  if (_hostAndroid && simulatedHostPlatform == null) {
    if (File('/system/bin/sh').existsSync()) return '/system/bin/sh';
    if (File('/bin/sh').existsSync()) return '/bin/sh';
    return '/system/bin/sh';
  }
  if (Platform.isWindows) return 'cmd.exe';
  return '/bin/sh';
}

Tool _shell() => Tool(
  name: 'shell',
  description:
      'Execute a shell command and return its output. Commands run on '
      '$shellEnvironment '
      'Quote file paths containing spaces or special characters. Prefer '
      'dedicated tools over shell commands when possible. When output is '
      'large, the full result is saved to a file and a truncated preview is '
      'returned.',
  parameters: _object(
    {
      'command': {
        'type': 'string',
        'description': 'Shell command string to execute',
      },
      'workdir': {
        'type': 'string',
        'description':
            'Working directory to execute the command in. Defaults to the project root.',
      },
      'timeout': {
        'type': 'integer',
        'description':
            'Timeout in milliseconds. Set to 0 to disable the timeout. Defaults to $_shellDefaultTimeoutMs.',
      },
    },
    ['command'],
  ),
  execute: (input, context) async {
    final command = '${input['command'] ?? ''}';
    if (command.trim().isEmpty) {
      throw const ToolFailure('Command must not be empty.');
    }
    final requestedWorkdir =
        input['workdir'] is String && (input['workdir'] as String).isNotEmpty
        ? input['workdir'] as String
        : null;
    var workdir = requestedWorkdir == null
        ? context.resolve('').absolute
        : context.resolve(requestedWorkdir).absolute;
    var workdirNote = '';
    if (requestedWorkdir != null &&
        (!context.resolve(requestedWorkdir).inside ||
            !Directory(workdir).existsSync())) {
      workdir = context.resolve('').absolute;
      workdirNote =
          'Ignored workdir $requestedWorkdir; command ran in the project root.';
    }
    if (!Directory(workdir).existsSync()) {
      throw ToolFailure(
        'Working directory does not exist: ${input['workdir']}',
      );
    }
    final timeoutMs =
        (input['timeout'] as num?)?.toInt() ?? _shellDefaultTimeoutMs;

    context.checkActive();
    final process = await Process.start(
      shellExecutable,
      shellExecutable == 'cmd.exe' ? ['/c', command] : ['-c', command],
      workingDirectory: workdir,
    );
    context.onProcess?.call(process);
    // Tool calls are non-interactive. Give commands EOF unless they
    // provide their own input through a pipe or redirection.
    unawaited(process.stdin.close());
    final stdout = StringBuffer();
    final stderr = StringBuffer();
    final decoder = Platform.isWindows
        ? systemEncoding.decoder
        : const Utf8Decoder(allowMalformed: true);
    final done = Future.wait([
      process.stdout.transform(decoder).forEach(stdout.write),
      process.stderr.transform(decoder).forEach(stderr.write),
    ]);

    int? exitCode;
    var timedOut = false;
    try {
      exitCode = await process.exitCode.timeout(
        timeoutMs == 0
            ? const Duration(days: 1)
            : Duration(milliseconds: timeoutMs),
      );
    } on TimeoutException {
      timedOut = true;
      process.kill(ProcessSignal.sigkill);
      exitCode = await process.exitCode;
    }
    context.onProcess?.call(null);
    await done;
    context.checkActive();

    var output = [
      if (workdirNote.isNotEmpty) workdirNote,
      if (stdout.isNotEmpty) stdout.toString().trimRight(),
      if (stderr.isNotEmpty) stderr.toString().trimRight(),
    ].join('\n');
    String? savedTo;
    if (output.length > _shellOutputCap) {
      final dir = Directory(
        '${context.resolve('').absolute}${Platform.pathSeparator}.tamtoot${Platform.pathSeparator}opencode${Platform.pathSeparator}output',
      );
      await dir.create(recursive: true);
      final file = File(
        '${dir.path}${Platform.pathSeparator}${context.callId}.txt',
      );
      context.checkActive();
      await file.writeAsString(output);
      savedTo = file.path;
      output = output.substring(0, _shellOutputCap);
    }
    final notice = timedOut
        ? 'Command timed out after ${timeoutMs / 1000} seconds and was killed.'
        : (exitCode != 0 ? 'Exit code: $exitCode' : null);
    return ToolResult(
      [
        output,
        if (savedTo != null)
          '[Output truncated. Full result saved to: $savedTo]',
        ?notice,
      ].where((s) => s.isNotEmpty).join('\n'),
      metadata: {
        'exit': exitCode,
        if (timedOut) 'timeout': true,
        'truncated': savedTo != null,
      },
    );
  },
);

// --------------------------------------------------------------------- glob

const _searchLimit = 100;

RegExp _globToRegExp(String pattern) {
  final buffer = StringBuffer('^');
  var i = 0;
  while (i < pattern.length) {
    final char = pattern[i];
    if (char == '*') {
      if (i + 1 < pattern.length && pattern[i + 1] == '*') {
        // `**/` crosses directories; bare `**` matches everything.
        if (i + 2 < pattern.length &&
            (pattern[i + 2] == '/' || pattern[i + 2] == '\\')) {
          buffer.write('(?:[^/\\\\]*[/\\\\])*');
          i += 3;
        } else {
          buffer.write('.*');
          i += 2;
        }
      } else {
        buffer.write('[^/\\\\]*');
        i++;
      }
    } else if (char == '?') {
      buffer.write('[^/\\\\]');
      i++;
    } else if (char == '{') {
      final close = pattern.indexOf('}', i);
      if (close == -1) {
        buffer.write(RegExp.escape(char));
        i++;
      } else {
        final options = pattern.substring(i + 1, close).split(',');
        buffer.write('(?:${options.map(RegExp.escape).join('|')})');
        i = close + 1;
      }
    } else {
      buffer.write(RegExp.escape(char));
      i++;
    }
  }
  buffer.write('\$');
  return RegExp(buffer.toString());
}

Iterable<({String path, bool isDir, bool hidden})> _walk(
  Directory root, {
  required bool includeHidden,
}) sync* {
  if (!root.existsSync()) return;
  final rootPath = root.path;
  final stack = <Directory>[root];
  while (stack.isNotEmpty) {
    final dir = stack.removeLast();
    List<FileSystemEntity> entries;
    try {
      entries = dir.listSync();
    } catch (_) {
      continue;
    }
    for (final entity in entries) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (name == '.git') continue;
      final hidden = name.startsWith('.');
      if (hidden && !includeHidden) continue;
      final relative = entity.path.length > rootPath.length
          ? entity.path.substring(rootPath.length + 1)
          : name;
      yield (path: relative, isDir: entity is Directory, hidden: hidden);
      if (entity is Directory) stack.add(entity);
    }
  }
}

Tool _glob() => Tool(
  name: 'glob',
  description:
      'Search file paths using a glob pattern (examples: "**/*.ts", "src/**/*.tsx").',
  parameters: _object(
    {
      'pattern': {
        'type': 'string',
        'description': 'Glob pattern to match files against',
      },
      'path': {
        'type': 'string',
        'description': 'Directory to search. Defaults to the project root.',
      },
      'hidden': {
        'type': 'boolean',
        'description': 'Include hidden files and directories (default: false).',
      },
      'limit': {
        'type': 'integer',
        'description':
            'Maximum number of matching files to return (default: $_searchLimit)',
      },
    },
    ['pattern'],
  ),
  execute: (input, context) async {
    final pattern = '${input['pattern'] ?? ''}';
    if (pattern.isEmpty) throw const ToolFailure('Pattern must not be empty.');
    final rawPath = input['path'];
    final searchPath =
        rawPath is String &&
            rawPath.isNotEmpty &&
            rawPath != 'undefined' &&
            rawPath != 'null'
        ? rawPath
        : null;
    final resolved = context.resolve(searchPath ?? '.');
    final dir = Directory(resolved.absolute);
    if (!dir.existsSync()) {
      throw ToolFailure('Search path does not exist: ${searchPath ?? '.'}');
    }
    if (FileSystemEntity.typeSync(resolved.absolute) !=
        FileSystemEntityType.directory) {
      throw ToolFailure('Search path is not a directory: ${searchPath ?? '.'}');
    }
    final includeHidden = input['hidden'] == true;
    final limit = math.max(
      1,
      (input['limit'] as num?)?.toInt() ?? _searchLimit,
    );
    final matcher = _globToRegExp(pattern);
    final matches = <String>[];
    for (final entry in _walk(dir, includeHidden: includeHidden)) {
      if (entry.isDir) continue;
      if (matcher.hasMatch(entry.path)) matches.add(entry.path);
      if (matches.length > limit) break;
    }
    matches.sort();
    final truncated = matches.length > limit;
    final shown = truncated ? matches.sublist(0, limit) : matches;
    final lines = [
      if (shown.isEmpty) 'No files found' else ...shown,
      if (truncated)
        '\n(Results are truncated: showing first $limit results. Consider using a more specific path or pattern.)',
    ];
    return ToolResult(
      lines.join('\n'),
      metadata: {'count': shown.length, 'truncated': truncated},
    );
  },
);

// --------------------------------------------------------------------- grep

Tool _grep() => Tool(
  name: 'grep',
  description:
      'Search file contents using regular expressions or literal text '
      'matching. Use it to locate specific code, symbols, or text patterns, '
      'and narrow searches with `path` or `include`. Returns matching file '
      'paths, line numbers, and line previews.',
  parameters: _object(
    {
      'pattern': {
        'type': 'string',
        'description':
            'Regular expression or literal text to match in file contents.',
      },
      'path': {
        'type': 'string',
        'description':
            'File or directory to search. Defaults to the project root.',
      },
      'include': {
        'type': 'string',
        'description':
            'Glob pattern to filter files (for example, "*.js" or "*.{ts,tsx}")',
      },
      'literal': {
        'type': 'boolean',
        'description':
            'Treat `pattern` as exact text instead of a regular expression (default: false).',
      },
      'caseSensitive': {
        'type': 'boolean',
        'description': 'Use case-sensitive matching (default: true).',
      },
      'limit': {
        'type': 'integer',
        'description':
            'Maximum number of matching lines to return (default: $_searchLimit)',
      },
    },
    ['pattern'],
  ),
  execute: (input, context) async {
    final pattern = '${input['pattern'] ?? ''}';
    if (pattern.isEmpty) throw const ToolFailure('Pattern must not be empty.');
    final rawPath = input['path'];
    final resolved = context.resolve(
      rawPath is String && rawPath.isNotEmpty ? rawPath : '.',
    );
    final type = FileSystemEntity.typeSync(resolved.absolute);
    if (type == FileSystemEntityType.notFound) {
      throw ToolFailure('Search path does not exist: ${rawPath ?? '.'}');
    }
    final caseSensitive = input['caseSensitive'] != false;
    final literal = input['literal'] == true;
    final RegExp matcher;
    try {
      matcher = RegExp(
        literal ? RegExp.escape(pattern) : pattern,
        caseSensitive: caseSensitive,
      );
    } catch (e) {
      throw ToolFailure('Invalid regex pattern: $e');
    }
    final include =
        input['include'] is String && (input['include'] as String).isNotEmpty
        ? _globToRegExp(input['include'] as String)
        : null;
    final limit = math.max(
      1,
      (input['limit'] as num?)?.toInt() ?? _searchLimit,
    );

    final files = <({String path, File file})>[];
    if (type == FileSystemEntityType.directory) {
      for (final entry in _walk(
        Directory(resolved.absolute),
        includeHidden: false,
      )) {
        if (entry.isDir) continue;
        if (include != null &&
            !include.hasMatch(entry.path.split(Platform.pathSeparator).last) &&
            !include.hasMatch(entry.path)) {
          continue;
        }
        files.add((
          path: entry.path,
          file: File(
            '${resolved.absolute}${Platform.pathSeparator}${entry.path}',
          ),
        ));
      }
    } else {
      files.add((
        path: resolved.absolute.split(Platform.pathSeparator).last,
        file: File(resolved.absolute),
      ));
    }
    files.sort((a, b) => a.path.compareTo(b.path));

    final matches = <({String path, int line, String text})>[];
    var truncated = false;
    for (final entry in files) {
      final stat = await entry.file.stat();
      if (stat.size > 4 * 1024 * 1024) continue; // skip very large files
      final String content;
      try {
        content = await entry.file.readAsString();
      } catch (_) {
        continue; // undecodable → treat as binary, skip
      }
      if (content.contains('\u{0}')) continue; // binary file, skip
      final lines = content.split('\n');
      for (var i = 0; i < lines.length; i++) {
        if (matcher.hasMatch(lines[i])) {
          matches.add((
            path: entry.path,
            line: i + 1,
            text: lines[i].trimRight(),
          ));
          if (matches.length > limit) {
            truncated = true;
            break;
          }
        }
      }
      if (truncated) break;
    }
    if (truncated) matches.removeRange(limit, matches.length);

    if (matches.isEmpty) return ToolResult('No matches found');
    final buffer = StringBuffer('Found ${matches.length} matches');
    var current = '';
    for (final match in matches) {
      if (current != match.path) {
        if (current.isNotEmpty) buffer.writeln();
        current = match.path;
        buffer.write('\n${match.path}:');
      }
      buffer.write('\n  Line ${match.line}: ${match.text}');
    }
    if (truncated) {
      buffer.write(
        '\n\n(Results are truncated: showing first $limit results. Consider using a more specific path or pattern.)',
      );
    }
    return ToolResult(
      buffer.toString(),
      metadata: {'matches': matches.length, 'truncated': truncated},
    );
  },
);
