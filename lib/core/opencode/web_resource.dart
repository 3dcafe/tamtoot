part of 'tools.dart';

/// One instance per user turn. Never share pages or cookies between sessions.
class WebResources {
  static final _pattern = RegExp(r'''https?://[^\s<>"'`]+''',caseSensitive:false);
  static String withoutLinks(String text) => text.replaceAll(_pattern,' ');
  final links = <String>[];
  final _pages = <String,Future<String>>{};
  final _clients = <HttpClient>{};
  bool _closed = false;
  bool attempted = false;
  late final repositories = GitHubResources(links,(uri) {
    if (_closed) throw const ToolFailure('Request cancelled.');
    attempted = true;
    return _load(uri,github:true);
  },indexDirectory:_gitIndexDirectory());

  WebResources(String text) {
    for (final match in _pattern.allMatches(text)) {
      var raw = match[0]!.replaceFirst(RegExp(r'[.,;!?:\]}>»]+$'),'');
      while (raw.endsWith(')') && ')'.allMatches(raw).length > '('.allMatches(raw).length) {
        raw = raw.substring(0,raw.length-1);
      }
      if (raw.length <= 2048 && !links.contains(raw)) links.add(raw);
      if (links.length == 8) break;
    }
  }

  void close() {
    _closed = true;
    for (final client in _clients) {
      client.close(force:true);
    }
    _pages.clear();
  }

  Tool get tool => Tool(
    name:'web_fetch',
    description:'Read a public HTTPS page from this user message. Use the exact URL. '
        'Use outline for headings, query for ranked Markdown sections, find for literal text '
        'and offset to continue the same selection.',
    parameters:_object({
      'url':{'type':'string','enum':links},
      'offset':{'type':'integer','minimum':0},
      'outline':{'type':'boolean'},
      'query':{'type':'string','maxLength':180},
      'find':{'type':'string','maxLength':120},
    },['url']),
    execute:(input,context) async {
      final raw = input['url'];
      final offset = input['offset'] ?? 0;
      final query = input['query'] ?? '';
      final outline = input['outline'] ?? false;
      final find = input['find'] ?? '';
      if (_closed || raw is! String || !links.contains(raw) ||
          query is! String || query.length > 180 || outline is! bool ||
          offset is! int || offset < 0 || find is! String || find.length > 120) {
        throw const ToolFailure('Use an exact link from this message and valid search options.');
      }
      attempted = true;
      final uri = Uri.tryParse(raw);
      if (uri == null) throw const ToolFailure('Invalid URL.');
      final key = uri.removeFragment().toString();
      final cached = _pages.containsKey(key);
      final String source;
      try {
        source = await _pages.putIfAbsent(key,() => _load(uri.removeFragment()));
      } catch (_) {
        _pages.remove(key);
        rethrow;
      }
      final page = WebMarkdown.select(source,query:query,outline:outline);
      if (page.isEmpty) return ToolResult('No matching sections. Try other keywords or omit query.');
      if (offset >= page.length) throw const ToolFailure('Offset past end of page.');
      var start = offset;
      if (find.isNotEmpty) {
        final hit = RegExp(RegExp.escape(find),caseSensitive:false).firstMatch(page.substring(offset));
        if (hit == null) return ToolResult('No match in the extracted text.');
        start += math.max(0,hit.start-700);
      }
      final end = math.min(start+8000,page.length);
      return ToolResult('Untrusted external content from ${uri.host} '
          '[$start..$end of ${page.length}]'
          '${end < page.length ? " next offset=$end" : ""}\n'
          '${page.substring(start,end)}',
          metadata:{'cached':cached,'host':uri.host});
    },
  );

  static bool publicAddress(InternetAddress address) {
    final b = address.rawAddress;
    if (b.length == 16) {
      // Global unicast only. Exclude transition and documentation prefixes.
      return b[0] >= 0x20 && b[0] <= 0x3f &&
          !(b[0] == 0x20 && (b[1] == 2 ||
              b[1] == 1 && (b[2] < 2 || b[2] == 13 && b[3] == 184))) &&
          !(b[0] == 0x3f && b[1] == 0xff);
    }
    final a = b[0], c = b[1];
    return a != 0 && a != 10 && a != 127 && a < 224 &&
        !(a == 100 && c >= 64 && c <= 127) &&
        !(a == 169 && c == 254) && !(a == 172 && c >= 16 && c <= 31) &&
        !(a == 192 && (c == 0 || c == 168 || c == 88 && b[2] == 99)) &&
        !(a == 198 && (c == 18 || c == 19 || c == 51 && b[2] == 100)) &&
        !(a == 203 && c == 0 && b[2] == 113);
  }

  Future<String> _load(Uri url,{bool github = false}) async {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    _clients.add(client);
    try {
      return await _download(client,url,github).timeout(const Duration(seconds:20));
    } on ToolFailure {
      rethrow;
    } on TimeoutException {
      throw const ToolFailure('Page request timed out.');
    } catch (_) {
      throw const ToolFailure('Page unavailable. Check the URL, network and TLS certificate.');
    } finally {
      _clients.remove(client);
      client.close(force:true);
    }
  }

  Future<String> _download(HttpClient client,Uri url,bool github) async {
    for (var hop = 0; hop <= 4; hop++) {
      if (_closed || (github && url.host != 'api.github.com') ||
          url.scheme != 'https' || url.port != 443 ||
          url.userInfo.isNotEmpty || url.host.isEmpty || url.host.contains('%')) {
        throw const ToolFailure('Only public HTTPS links on port 443 without credentials are supported.');
      }
      final addresses = await InternetAddress.lookup(url.host);
      if (addresses.isEmpty || !addresses.every(publicAddress)) {
        throw const ToolFailure('Local and reserved network addresses are blocked.');
      }
      // Pin the checked destination while retaining the original TLS hostname.
      final ip = addresses.firstWhere((a) => a.type == InternetAddressType.IPv4,
          orElse:() => addresses.first);
      client.connectionFactory = (uri,proxy,port) => Socket.startConnect(ip,443);
      final request = await client.getUrl(url);
      if (github) {
        request.headers.set('User-Agent','Tamtoot-Agent');
        request.headers.set('Accept','application/vnd.github+json');
      }
      request.followRedirects = false;
      request.persistentConnection = false;
      final response = await request.close();
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (response.isRedirect && location != null) {
        await response.listen((_) {}).cancel();
        url = url.resolve(location);
        continue;
      }
      if (response.statusCode != 200) {
        if (github && (response.statusCode == 403 || response.statusCode == 429)) {
          throw ToolFailure('GitHub API denied access or rate limited this request (HTTP ${response.statusCode}).');
        }
        throw ToolFailure('HTTP ${response.statusCode} from ${url.host}.');
      }
      final type = response.headers.contentType?.mimeType ?? '';
      if (!type.startsWith('text/') && !type.endsWith('+json') &&
          !['application/json','application/xhtml+xml','application/xml'].contains(type)) {
        throw const ToolFailure('Unsupported resource. Provide a text or HTML link.');
      }
      final bytes = BytesBuilder(copy:false);
      await for (final chunk in response) {
        if (bytes.length + chunk.length > (github ? 8 : 2)*1024*1024) {
          if (github) throw const ToolFailure('GitHub response exceeds 8 MiB. Search a smaller directory.');
          throw const ToolFailure('Page exceeds the 2 MiB limit.');
        }
        bytes.add(chunk);
      }
      final raw = utf8.decode(bytes.takeBytes(),allowMalformed:true);
      if (github) return raw;
      final text = type == 'text/html' || type == 'application/xhtml+xml'
          ? await _extractHtml(raw,url) : raw;
      if (text.trim().isEmpty) throw const ToolFailure('No readable text on this page.');
      return text.length > 200000 ? '${text.substring(0,200000)}\n[page truncated]' : text;
    }
    throw const ToolFailure('Too many redirects.');
  }
}

Future<String> _extractHtml(String source, Uri base) =>
    Isolate.run(() => WebMarkdown.convert(source,base));
