import 'dart:convert';
import 'dart:io';

import 'package:tamtoot/core/opencode/tools.dart';

/// Read-only stdio server for the current working directory.
Future<void> main() async {
  try {
    await serve();
  } finally {
    closeCodeGraph(Directory.current.path);
  }
}

Future<void> serve() async {
  final graph = codeGraphTool();
  var initialized = false;
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    Object? id;
    void send(Map<String, dynamic> body) =>
        stdout.writeln(jsonEncode({'jsonrpc': '2.0', 'id': id, ...body}));
    try {
      final request = jsonDecode(line) as Map<String, dynamic>;
      id = request['id'];
      final method = request['method'];
      if (id == null) {
        if (method == 'notifications/initialized') initialized = true;
        continue;
      }
      switch (method) {
        case 'initialize':
          send({'result': {
            'protocolVersion': '2025-06-18',
            'capabilities': {'tools': <String, dynamic>{}},
            'serverInfo': {'name': 'Tamtoot Graph', 'version': '1.0'},
          }});
          break;
        case 'ping':
          send({'result': <String, dynamic>{}});
          break;
        case 'tools/list' when initialized:
          send({'result': {'tools': [
            {'name': graph.name, 'description': graph.description,
             'inputSchema': graph.parameters},
          ]}});
          break;
        case 'tools/call' when initialized:
          final params = request['params'] as Map<String, dynamic>;
          if (params['name'] != graph.name) {
            send({'error': {'code': -32602, 'message': 'Unknown tool'}});
            continue;
          }
          final result = await graph.execute(
            params['arguments'] as Map<String, dynamic>,
            ToolContext(root: Directory.current.path, sessionId: 'stdio', callId: '$id'),
          );
          send({'result': {'content': [{'type': 'text', 'text': result.content}]}});
          break;
        default:
          send({'error': {'code': -32601, 'message': 'Method unavailable'}});
      }
    } on ToolFailure catch (e) {
      send({'result': {'isError': true, 'content': [{'type': 'text', 'text': e.message}]}});
    } catch (_) {
      send({'error': {'code': -32602, 'message': 'Invalid request'}});
    }
  }
}
