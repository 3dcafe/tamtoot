part of 'tools.dart';

typedef _RpcMap = Map<String,dynamic>;

/// LSP stdio is byte-framed JSON-RPC, unlike newline-delimited MCP.
class _LspClient {
  _LspClient(this.root, this.lifecycle, this.settings);
  final String root;
  final SendPort lifecycle;
  final _RpcMap settings;
  final _pending = <int,Completer<dynamic>>{};
  final _buffer = <int>[];
  int _serial = 0;
  int? _length;
  Process? _process;
  bool _closed = false;
  final documents = <String,({int version,String text})>{};
  int _syncKind = 1;
  int? get processId => _process?.pid;
  Future<void> flush() => _process!.stdin.flush().timeout(const Duration(seconds: 30));
  final _analysisRequests = <int>{};
  late final folder = {
    'uri': Directory(root).absolute.uri.toString(),
    'name': Directory(root).absolute.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? 'project',
  };

  Future<_RpcMap> start(_RpcMap config) async {
    final command = config['command'] as String;
    if (!File(command).isAbsolute) throw const FormatException('Absolute LSP command required');
    final p = await Process.start(command, List<String>.from(config['args'] ?? []),
        workingDirectory: root, runInShell: false);
    if (_closed) {
      p.kill();
      throw const ToolFailure('LSP cancelled');
    }
    _process = p;
    lifecycle.send(('lsp-start',p.pid));
    unawaited(p.exitCode.then((_) {
      lifecycle.send(('lsp-end',p.pid));
      close();
    }));
    unawaited(p.stderr.drain<void>().catchError((_) {}));
    unawaited(p.stdin.done.then<void>((_) {}, onError: (Object _) => close()));
    p.stdout.listen(_read, onError: (Object _) => close(), onDone: close);
    final result = await request('initialize', {
      'processId': pid, 'rootUri': folder['uri'], 'workspaceFolders': [folder],
      'clientInfo': {'name':'Tamtoot'},
      'capabilities': {
        'general': {'positionEncodings':['utf-16']},
        'workspace': {'configuration':true,'workspaceFolders':true},
        'textDocument': {
          'definition': {'linkSupport': true},
          'hover': {'contentFormat':['plaintext','markdown']},
        },
      },
      if (config.containsKey('initializationOptions'))
        'initializationOptions': config['initializationOptions'],
    });
    final caps = result['capabilities'] as _RpcMap;
    final sync = caps['textDocumentSync'];
    _syncKind = (sync is Map ? sync['change'] : sync) as int? ?? 1;
    if ((caps['positionEncoding'] ?? 'utf-16') != 'utf-16') {
      throw const ToolFailure('Unsupported LSP position encoding');
    }
    notify('initialized', {});
    if (settings.isNotEmpty) notify('workspace/didChangeConfiguration', {'settings':settings});
    return caps;
  }

  void _send(_RpcMap message) {
    if (_closed) throw const ToolFailure('LSP disconnected');
    final bytes = utf8.encode(jsonEncode({'jsonrpc':'2.0',...message}));
    _process!.stdin
      ..add(ascii.encode('Content-Length: ${bytes.length}\r\n\r\n'))
      ..add(bytes);
  }

  void notify(String method, _RpcMap params) => _send({'method':method,'params':params});

  void closeDocument(String uri) {
    if (documents.remove(uri) == null || _closed) return;
    notify('textDocument/didClose', {'textDocument': {'uri':uri}});
  }

  void syncDocument(String uri, String language, String text) {
    final previous = documents[uri];
    if (previous?.text == text) return;
    final version = (previous?.version ?? 0) + 1;
    final doc = {'uri':uri, 'version':version};
    if (previous == null || _syncKind == 0) {
      closeDocument(uri);
      notify('textDocument/didOpen', {'textDocument':{
        ...doc, 'languageId':language, 'text':text,
      }});
    } else {
      notify('textDocument/didChange', {
        'textDocument':doc,
        'contentChanges':[_syncKind == 2 ? _lspEdit(previous.text,text) : {'text':text}],
      });
    }
    documents[uri] = (version:version,text:text);
  }

  Future<dynamic> request(String method, dynamic params) async {
    final id = ++_serial;
    if (method.startsWith('textDocument/')) _analysisRequests.add(id);
    final reply = _pending[id] = Completer<dynamic>();
    try {
      _send({'id':id,'method':method,'params':params});
      return await reply.future.timeout(Duration(seconds: method == 'initialize' ? 60 : 15));
    } on TimeoutException {
      if (!_closed) notify(r'$/cancelRequest',{'id':id});
      rethrow;
    } finally {
      _analysisRequests.remove(id);
      _pending.remove(id);
    }
  }

  void cancelAnalysis() {
    if (_closed) return;
    for (final id in _analysisRequests.toList()) {
      final pending = _pending.remove(id);
      if (pending == null) continue;
      notify(r'$/cancelRequest', {'id':id});
      pending.completeError(_ObsoleteLspWork());
    }
  }

  void _read(List<int> bytes) {
    if (_closed) return;
    try {
      _buffer.addAll(bytes);
      while (true) {
        if (_length == null) {
          var end = 0;
          while (end + 3 < _buffer.length && !(_buffer[end] == 13 &&
              _buffer[end+1] == 10 && _buffer[end+2] == 13 && _buffer[end+3] == 10)) {
            end++;
          }
          if (end > 8192) throw const FormatException();
          if (end + 3 >= _buffer.length) return;
          final header = ascii.decode(_buffer.sublist(0,end));
          final match = RegExp(r'^Content-Length:\s*(\d+)\s*$',caseSensitive:false,
              multiLine:true).firstMatch(header);
          _length = int.parse(match![1]!);
          if (_length! > 16*1024*1024) throw const FormatException();
          _buffer.removeRange(0,end+4);
        }
        final size = _length!;
        if (_buffer.length < size) return;
        final message = jsonDecode(utf8.decode(_buffer.sublist(0,size))) as _RpcMap;
        _buffer.removeRange(0,size);
        _length = null;
        _dispatch(message);
      }
    } catch (_) {
      close();
    }
  }

  dynamic _section(dynamic section) {
    dynamic value = settings;
    if (section is String && section.isNotEmpty) {
      for (final part in section.split('.')) {
        value = value is Map ? value[part] : null;
      }
    }
    return value;
  }

  void _dispatch(_RpcMap message) {
    final id = message['id'];
    if (id == null) return;
    if (message.containsKey('method')) {
      switch (message['method']) {
        case 'workspace/configuration':
          final items = message['params']['items'] as List;
          _send({'id':id,'result':[for (final item in items) _section(item['section'])]});
          return;
        case 'workspace/workspaceFolders':
          _send({'id':id,'result':[folder]});
          return;
        case 'client/registerCapability':
        case 'client/unregisterCapability':
        case 'window/workDoneProgress/create':
        case 'workspace/semanticTokens/refresh':
          _send({'id':id,'result':null});
          return;
        default:
          _send({'id':id,'error':{'code':-32601,'message':'Unsupported client request'}});
          return;
      }
    }
    final reply = _pending.remove(id);
    if (message['error'] != null) {
      reply?.completeError(const ToolFailure('LSP request rejected'));
    } else {
      reply?.complete(message['result']);
    }
  }

  Future<void> stop() async {
    if (_closed) return;
    if (_process == null) {
      close();
      return;
    }
    try {
      cancelAnalysis();
      for (final uri in documents.keys.toList()) {
        closeDocument(uri);
      }
      await request('shutdown',null).timeout(const Duration(seconds: 1));
      _send({'method':'exit'});
      await _process!.exitCode.timeout(const Duration(seconds: 1));
    } catch (_) {
      // Unresponsive servers are terminated below.
    } finally {
      close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _process?.kill();
    for (final reply in _pending.values) {
      reply.completeError(const ToolFailure('LSP disconnected'));
    }
    _pending.clear();
  }
}

// Use a single replacement bounded by whole lines. This keeps both UTF-16
// surrogate pairs and CRLF terminators intact at the edit boundaries.
_RpcMap _lspEdit(String before, String after) {
  var start = 0, line = 0;
  final common = math.min(before.length,after.length);
  for (var i = 0; i < common && before.codeUnitAt(i) == after.codeUnitAt(i); i++) {
    if (before.codeUnitAt(i) == 10) {
      start = i+1;
      line++;
    }
  }
  var end = before.length, replacementEnd = after.length;
  for (var i = 1; i <= common-start; i++) {
    final a = before.length-i, b = after.length-i;
    if (before.codeUnitAt(a) != after.codeUnitAt(b)) break;
    if (before.codeUnitAt(a) == 10) {
      end = a+1;
      replacementEnd = b+1;
    }
  }
  var lastLine = line, lastStart = start;
  for (var i = start; i < end; i++) {
    if (before.codeUnitAt(i) == 10) {
      lastLine++;
      lastStart = i+1;
    }
  }
  return {
    'range':{
      'start':{'line':line,'character':0},
      'end':{'line':lastLine,'character':end-lastStart},
    },
    'text':after.substring(start,replacementEnd),
  };
}
