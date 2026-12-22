import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'tools.dart';

typedef _Json = Map<String, dynamic>;

/// One set of connections per agent turn or status probe.
class McpConnections {
  McpConnections(this.root);
  final String root;
  final status = <String, dynamic>{};
  final tools = <Tool>[];
  final _clients = <_Client>[];
  bool _closed = false;

  Future<void> connect() async {
    try {
      final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
      if (home == null) return;
      final file = File('$home/.tamtoot/mcp.json');
      if (!await file.exists()) return;
      final data = jsonDecode(await file.readAsString()) as _Json;
      final servers = data['mcpServers'] as _Json;
      await Future.wait(servers.entries.map((entry) async {
        final name = entry.key;
        _Client? client;
        try {
          final config = entry.value as _Json;
          if (config['disabled'] == true) {
            status[name] = {'status': 'disabled'};
            return;
          }
          if (!RegExp(r'^[\w-]{1,24}$').hasMatch(name)) {
            throw const ToolFailure('Invalid server name');
          }
          if (_closed) return;
          client = _Client(config, root);
          _clients.add(client);
          final found = await client.discover(name);
          if (_closed) return;
          if (found.any((t) => tools.any((other) => other.name == t.name))) {
            throw const ToolFailure('Conflicting tool name');
          }
          tools.addAll(found);
          status[name] = {'status': 'connected', 'tools': found.map((t) => t.name).toList()};
        } catch (e) {
          client?.close();
          status[name] = {'status': 'failed', 'error': e is ToolFailure
              ? e.message : e is TimeoutException ? 'Timeout' : 'Connection or configuration error'};
        }
      }));
      tools.sort((a, b) => a.name.compareTo(b.name));
    } catch (_) {
      status['mcp.json'] = {'status': 'failed', 'error': 'Invalid MCP configuration'};
    }
  }

  void close() {
    _closed = true;
    for (final client in _clients) {
      client.close();
    }
  }
}

class _Client {
  _Client(this.config, this.root);
  final _Json config;
  final String root;
  final _http = HttpClient();
  Process? _process;
  Uri? _url;
  String? _session;
  String? _version;
  int _id = 0;
  bool _closed = false;
  final _pending = <int, Completer<_Json>>{};
  late final _timeout = Duration(seconds: ((config['timeoutSeconds'] ?? 30) as int).clamp(1, 600).toInt());

  Future<List<Tool>> discover(String server) async {
    switch (config['type'] ?? 'stdio') {
      case 'stdio':
        final command = config['command'] as String;
        if (!File(command).isAbsolute) throw const ToolFailure('Absolute command path required');
        final p = await Process.start(command, List<String>.from(config['args'] ?? []),
            workingDirectory: root, environment: Map<String, String>.from(config['env'] ?? {}));
        if (_closed) {
          p.kill();
          throw const ToolFailure('Cancelled');
        }
        _process = p;
        unawaited(p.stderr.drain<void>().catchError((_) {}));
        p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
          try {
            final message = jsonDecode(line) as _Json;
            if (message.containsKey('method')) {
              if (message.containsKey('id')) {
                p.stdin.writeln(jsonEncode({'jsonrpc': '2.0', 'id': message['id'],
                  if (message['method'] == 'ping') 'result': {}
                  else 'error': {'code': -32601, 'message': 'Unsupported method'}}));
              }
              return;
            }
            _pending.remove(message['id'])?.complete(message);
          } catch (_) {
            close();
          }
        }, onError: (Object _) => close(), onDone: close);
        unawaited(p.stdin.done.then<void>((_) {}, onError: (Object _) => close()));
        break;
      case 'streamableHttp':
        final uri = Uri.parse(config['url'] as String);
        if (uri.host.isEmpty || uri.userInfo.isNotEmpty ||
            !(uri.scheme == 'https' || (uri.scheme == 'http' &&
                const ['localhost','127.0.0.1','::1'].contains(uri.host)))) {
          throw const ToolFailure('Use HTTPS or loopback HTTP');
        }
        _url = uri;
        break;
      default:
        throw const ToolFailure('Unknown transport');
    }
    final init = await _request('initialize', {
      'protocolVersion': '2025-06-18', 'capabilities': <String, dynamic>{},
      'clientInfo': {'name': 'Tamtoot', 'version': '1.0'},
    });
    _version = init['protocolVersion'] as String;
    if (!const ['2025-06-18','2025-03-26','2024-11-05'].contains(_version)) {
      throw const ToolFailure('Unsupported MCP version');
    }
    await _request('notifications/initialized', {}, notify: true);
    final found = <Tool>[];
    String? cursor;
    final seen = <String>{};
    do {
      final page = await _request('tools/list', {if (cursor != null) 'cursor': cursor});
      for (final item in page['tools'] as List) {
        final original = item['name'] as String;
        final safe = original.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
        final prefix = 'mcp_${server}_';
        var name = '$prefix$safe';
        if (name.length > 64 || found.any((t) => t.name == name)) {
          final suffix = '_${found.length}';
          name = '${name.substring(0, name.length.clamp(0, 64 - suffix.length).toInt())}$suffix';
          if (found.any((t) => t.name == name)) {
            throw const ToolFailure('Duplicate tool name');
          }
        }
        final schema = item['inputSchema'] as _Json;
        found.add(Tool(name: name, description: item['description'] as String? ?? original,
          parameters: schema, execute: (args, _) async {
            try {
              final result = await _request('tools/call', {'name': original, 'arguments': args});
              final body = jsonEncode(result['structuredContent'] ?? result['content']);
              final text = body.length > 16000 ? '${body.substring(0, 16000)} [truncated]' : body;
              if (result['isError'] == true) throw ToolFailure(text);
              return ToolResult(text);
            } on ToolFailure {
              rethrow;
            } catch (_) {
              throw ToolFailure('MCP request failed: $name');
            }
          }));
      }
      cursor = page['nextCursor'] as String?;
      if (cursor != null && (!seen.add(cursor) || seen.length > 32)) {
        throw const ToolFailure('Invalid pagination');
      }
    } while (cursor != null);
    return found;
  }

  Future<_Json> _request(String method, _Json params, {bool notify = false}) async {
    if (_closed) throw const ToolFailure('MCP disconnected');
    final id = ++_id;
    final body = jsonEncode({'jsonrpc':'2.0', if (!notify) 'id': id,
      'method': method, 'params': params});
    try {
      final _Json response;
      if (_url != null) {
        response = await _post(body, notify ? null : id).timeout(_timeout);
      } else {
        _process!.stdin.writeln(body);
        if (notify) return {};
        final pending = _pending[id] = Completer<_Json>();
        response = await pending.future.timeout(_timeout);
      }
      if (notify) return {};
      if (response['jsonrpc'] != '2.0' || response['id'] != id || response['result'] is! _Json) {
        throw ToolFailure('MCP $method failed');
      }
      return response['result'] as _Json;
    } on TimeoutException {
      close();
      rethrow;
    } finally {
      _pending.remove(id);
    }
  }

  Future<_Json> _post(String body, int? id) async {
    final request = await _http.postUrl(_url!);
    request.followRedirects = false;
    Map<String, String>.from(config['headers'] ?? {}).forEach((k,v) => request.headers.set(k,v));
    request.headers.contentType = ContentType.json;
    request.headers.set('Accept', 'application/json, text/event-stream');
    if (_session != null) request.headers.set('Mcp-Session-Id', _session!);
    if (_version != null) request.headers.set('MCP-Protocol-Version', _version!);
    request.add(utf8.encode(body));
    final response = await request.close();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.drain<void>();
      throw ToolFailure('HTTP ${response.statusCode}');
    }
    _session ??= response.headers.value('Mcp-Session-Id');
    if (id == null) {
      await response.drain<void>();
      return {};
    }
    final stream = response.transform(utf8.decoder);
    if (response.headers.contentType?.mimeType != 'text/event-stream') {
      return jsonDecode(await stream.join()) as _Json;
    }
    final data = <String>[];
    await for (final line in stream.transform(const LineSplitter())) {
      if (line.startsWith('data:')) data.add(line.substring(5).trimLeft());
      if (line.isEmpty && data.isNotEmpty) {
        final message = jsonDecode(data.join('\n')) as _Json;
        data.clear();
        if (message['id'] == id && !message.containsKey('method')) return message;
      }
    }
    throw const ToolFailure('Incomplete MCP response');
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _http.close(force: true);
    _process?.kill();
    for (final pending in _pending.values) {
      pending.completeError(const ToolFailure('MCP disconnected'));
    }
    _pending.clear();
  }
}
