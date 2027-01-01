part of 'tools.dart';

class _ReadDigest implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// Retain only complete lines in the response budget. The digest still covers
/// the entire file, including bytes after the page, for stale edit detection.
Future<ToolResult> _readPage(
  File file,
  String path,
  int offset,
  int limit,
  ToolContext context,
) async {
  final digest = _ReadDigest();
  final hash = sha256.startChunkedConversion(digest);
  final page = StringBuffer();
  final pending = StringBuffer();
  var line = 1;
  var next = offset;
  var more = false;
  var openLine = false;
  final budget = context.outputLimit - path.length - 160;

  void finishLine() {
    if (line >= offset) {
      final text = pending.toString();
      final value = text.endsWith('\r')
          ? text.substring(0, text.length - 1)
          : text;
      page.write('\n$line: $value');
      pending.clear();
      next++;
    }
    line++;
  }

  final bytes = file.openRead().map((chunk) {
    context.checkActive();
    if (chunk.contains(0)) {
      throw ToolFailure('Cannot read $path: it appears to be a binary file.');
    }
    hash.add(chunk);
    return chunk;
  });
  try {
    await for (final chunk in utf8.decoder.bind(bytes)) {
      var start = 0;
      while (!more && start < chunk.length) {
        if (next - offset >= limit) {
          more = true;
          break;
        }
        final newline = chunk.indexOf('\n', start);
        final end = newline == -1 ? chunk.length : newline;
        if (line >= offset) {
          final size =
              page.length +
              pending.length +
              end -
              start +
              3 +
              line.toString().length;
          if (size > budget) {
            if (next == offset) {
              throw ToolFailure(
                'Line $line in $path exceeds the output limit. Use grep or read from offset ${line + 1}.',
              );
            }
            more = true;
            break;
          }
          pending.write(chunk.substring(start, end));
        }
        openLine = newline == -1;
        if (openLine) break;
        finishLine();
        start = newline + 1;
      }
    }
  } on FormatException {
    throw ToolFailure('Cannot read $path as UTF-8 text.');
  } finally {
    hash.close();
  }
  context.checkActive();
  if (!more && openLine) finishLine();
  if (line > 1 && line <= offset && next == offset) {
    throw ToolFailure(
      'Offset $offset is out of range: $path has ${line - 1} lines.',
    );
  }
  final empty = next == offset;
  final header = empty
      ? 'Read file $path, 0 lines'
      : 'Read file $path, lines $offset-${next - 1}';
  if (more) {
    page.write('\n[Output truncated. Continue reading with offset: $next]');
  }
  return ToolResult(
    '$header$page',
    metadata: {
      'readWindow': (
        digest: digest.value.toString(),
        start: empty ? 1 : offset,
        end: empty ? 1 : next - 1,
      ),
    },
  );
}
