import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/core/opencode/tools.dart';

void main() {
  final base = Uri.parse('https://example.org/docs/start');
  test('keeps fenced code and inline code, resolves links and removes noise', () {
    final result = WebMarkdown.convert('''
      <main><nav>Menu</nav><h2>Setup</h2>
      <p>See <a href="../api#use">API</a> and <code>init()</code>.</p>
      <pre><code class="language-dart">if (a &lt; b) {
  print('```');
}</code></pre><script>noise</script></main>''',base);
    expect(result,contains('## Setup'));
    expect(result,contains('[API](https://example.org/api#use) and `init()`.'));
    expect(result,contains("````dart\nif (a < b) {\n  print('```');\n}\n````"));
    expect(result,isNot(contains('Menu')));
    expect(result,isNot(contains('noise')));
  });

  test('deduplicates prose locally and keeps table rows and escaped pipes', () {
    final result = WebMarkdown.convert('''
      <h2>First</h2><p>Same text</p><p>Same   text</p>
      <table><tr><th>A</th><th>B</th></tr>
      <tr><td>x|y</td><td>1</td></tr><tr><td>x|y</td><td>1</td></tr></table>
      <h2>Second</h2><p>Same text</p>''',base);
    expect('Same text'.allMatches(result).length,2);
    expect(result,contains('|A|B|\n|---|---|'));
    expect(r'|x\|y|1|'.allMatches(result).length,2);
  });

  test('ranks headings above body hits and ignores headings inside code', () {
    const page = '# Обзор\nНастройка\n## Настройка\n```sh\n# example\n```\n## Логи\nlog';
    expect(WebMarkdown.select(page,outline:true),'# Обзор\n## Настройка\n## Логи');
    final selected = WebMarkdown.select(page,query:'НАСТРОЙКА');
    expect(selected,startsWith('## Настройка'));
    expect(selected,contains('# example'));
    expect(selected,isNot(contains('## Логи')));
    expect(WebMarkdown.select(page,query:'missing'),isEmpty);
  });

  test('deduplicates user links and preserves balanced parentheses', () {
    final resources = WebResources(
        'Сравни [A](https://example.org/a(b)) и https://example.org/a(b). '
        'https://example.org/b?q=1#intro');
    expect(resources.links, ['https://example.org/a(b)','https://example.org/b?q=1#intro']);
  });

  test('rejects local, mapped, reserved and private addresses', () {
    for (final ip in ['127.0.0.1','10.0.0.1','100.64.1.1','169.254.169.254',
        '192.168.1.1','172.31.0.1','::1','::ffff:127.0.0.1','fc00::1','fe80::1']) {
      expect(WebResources.publicAddress(InternetAddress(ip)),isFalse,reason:ip);
    }
    expect(WebResources.publicAddress(InternetAddress('1.1.1.1')),isTrue);
  });

  test('rejects invented URLs, credentials and insecure schemes before download', () async {
    final r = WebResources('http://example.org https://u:p@example.org https://example.org:8080');
    final context = ToolContext(root:'.',sessionId:'test',callId:'1');
    for (final link in [...r.links,'https://other.example.org']) {
      await expectLater(r.tool.execute({'url':link},context),throwsA(isA<ToolFailure>()));
    }
    r.close();
  });
}
