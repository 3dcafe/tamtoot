part of 'tools.dart';

class WebMarkdown {
  WebMarkdown._(this.base);
  final Uri base;
  final _seen = <String>{};
  final _blocks = <String>[];
  static final _space = RegExp(r'\s+');

  static String convert(String source,Uri url) {
    final doc = html.parse(source);
    final href = doc.querySelector('base[href]')?.attributes['href'];
    final base = href == null ? url : url.resolveUri(Uri.tryParse(href) ?? url);
    final renderer = WebMarkdown._(base.isScheme('https') ? base : url);
    for (final el in doc.querySelectorAll(
        'script,style,noscript,svg,iframe,nav,footer,template,[hidden],[aria-hidden="true"]')) {
      el.remove();
    }
    final root = doc.querySelector('main') ?? doc.querySelector('article') ?? doc.body;
    if (root == null) return '';
    renderer._walk(root,0);
    return renderer._blocks.join('\n\n');
  }

  static String _ticks(String code,int min) {
    var length = min;
    for (final run in RegExp(r'`+').allMatches(code)) {
      length = math.max(length,run.end-run.start+1);
    }
    return '`' * length;
  }

  String _inline(dom.Node node,int depth) {
    if (node is dom.Text) return node.data.replaceAll(_space,' ');
    if (node is! dom.Element || depth > 80) return '';
    final tag = node.localName;
    if (tag == 'br') return '  \n';
    if (tag == 'img') return node.attributes['alt'] ?? '';
    if (tag == 'code' || tag == 'kbd') {
      final code = node.text.replaceAll('\n',' ');
      final fence = _ticks(code,1);
      final pad = code.startsWith('`') || code.endsWith('`') ? ' ' : '';
      return '$fence$pad$code$pad$fence';
    }
    final label = node.nodes.map((n) => _inline(n,depth+1)).join();
    if (tag != 'a') return label;
    final href = node.attributes['href']?.trim();
    if (href == null || href.isEmpty) return label;
    final ref = Uri.tryParse(href);
    if (ref == null) return label;
    final url = base.resolveUri(ref);
    if (!['https','http'].contains(url.scheme) || url.host.isEmpty ||
        url.userInfo.isNotEmpty) {
      return label;
    }
    final target = url.toString().replaceAll('(','%28').replaceAll(')','%29');
    if (label.trim().isEmpty || label == target) return '<$target>';
    return '[${label.trim().replaceAll("]",r"\]")}]($target)';
  }

  void _walk(dom.Element root,int depth) {
    if (depth > 80) return;
    final prose = StringBuffer();
    void flush() {
      final text = prose.toString().trim();
      prose.clear();
      // Keep duplicate code, list items and table rows intact.
      if (text.isNotEmpty && (text.contains('`') || _seen.add(text))) _blocks.add(text);
    }
    for (final node in root.nodes) {
      final tag = node is dom.Element ? node.localName ?? '' : '';
      if (node is! dom.Element) {
        prose.write(_inline(node,depth));
      } else if (RegExp(r'^h[1-6]$').hasMatch(tag)) {
        flush();
        _seen.clear();
        _blocks.add('${"#" * int.parse(tag[1])} ${_inline(node,depth).trim()}');
      } else if (tag == 'pre') {
        flush();
        final code = node.text;
        final fence = _ticks(code,3);
        final classes = '${node.className} ${node.querySelector("code")?.className ?? ""}';
        final lang = RegExp(r'(?:language|lang)-([\w+#.-]+)').firstMatch(classes)?[1] ?? '';
        _blocks.add('$fence$lang\n$code${code.endsWith("\n") ? "" : "\n"}$fence');
      } else if (tag == 'table') {
        flush();
        _table(node,depth);
      } else if (tag == 'ul' || tag == 'ol') {
        flush();
        var i = int.tryParse(node.attributes['start'] ?? '') ?? 1;
        final lines = <String>[];
        for (final item in node.children.where((e) => e.localName == 'li')) {
          final prefix = tag == 'ol' ? '${i++}.' : '-';
          final nested = WebMarkdown._(base).._walk(item,depth+1);
          lines.add('$prefix ${nested._blocks.join("\n").replaceAll("\n","\n  ")}');
        }
        _blocks.add(lines.join('\n'));
      } else if (const {'div','section','article','p','header','blockquote',
          'figure','figcaption','aside','details','summary','dl','dt','dd','main'}.contains(tag)) {
        flush();
        _walk(node,depth+1);
      } else {
        prose.write(_inline(node,depth));
      }
    }
    flush();
  }

  void _table(dom.Element table,int depth) {
    final rows = <List<String>>[];
    var header = false;
    var width = 0;
    for (final tr in table.querySelectorAll('tr')) {
      final cells = tr.children.where((c) => c.localName == 'th' || c.localName == 'td');
      if (cells.isEmpty) continue;
      if (rows.isEmpty) header = cells.any((c) => c.localName == 'th');
      rows.add([for (final cell in cells)
        _inline(cell,depth+1).trim().replaceAll('|',r'\|').replaceAll('\n','<br>')]);
      width = math.max(width,rows.last.length);
    }
    if (width == 0) return;
    final caption = table.querySelector('caption');
    if (caption != null) _blocks.add(_inline(caption,depth));
    final title = header ? rows.removeAt(0) : <String>[];
    String row(List<String> cells) => '|${cells.join("|")}${"|" * (width-cells.length)}|';
    final out = StringBuffer()..writeln(row(title))..writeln(row(List.filled(width,'---')));
    for (final cells in rows) {
      if (out.length > 200000) break;
      out.writeln(row(cells));
    }
    _blocks.add(out.toString().trim());
  }

  static String select(String page,{String query = '',bool outline = false}) {
    if (query.trim().isEmpty && !outline) return page;
    final terms = RegExp(r'[\p{L}\p{N}_]+',unicode:true)
        .allMatches(query.toLowerCase()).map((m) => m[0]!).toSet();
    final sections = <({int score,int order,String content})>[];
    final heading = RegExp(r'^#{1,6}\s+(.+)$');
    final marker = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
    var title = '', fence = '';
    final body = StringBuffer();
    void finish() {
      final text = body.toString().trim();
      body.clear();
      if (text.isEmpty || (outline && title.isEmpty)) return;
      final lower = text.toLowerCase();
      final name = title.toLowerCase();
      var score = 0;
      for (final term in terms) {
        if (name.contains(term)) {
          score += 5;
        } else if (lower.contains(term)) {
          score++;
        }
      }
      if (score > 0 || terms.isEmpty) {
        sections.add((score:score,order:sections.length,content:outline ? title : text));
      }
    }
    for (final line in const LineSplitter().convert(page)) {
      final match = marker.firstMatch(line);
      if (match != null) {
        final run = match[1]!;
        if (fence.isEmpty) {
          fence = run;
        } else if (run.startsWith(fence) && match[2]!.trim().isEmpty) {
          fence = '';
        }
      } else if (fence.isEmpty && heading.hasMatch(line)) {
        finish();
        title = line;
      }
      body.writeln(line);
    }
    finish();
    if (terms.isNotEmpty) {
      sections.sort((a,b) => a.score == b.score ? a.order.compareTo(b.order) : b.score.compareTo(a.score));
    }
    return sections.map((s) => s.content).join(outline ? '\n' : '\n\n');
  }
}
