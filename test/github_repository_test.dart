import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import '../lib/core/opencode/tools.dart';

void main() {
  const root = 'https://github.com/example/demo';
  const file = '$root/blob/feature/docs/lib/a.dart#L2';
  final context = ToolContext(root:'.',sessionId:'test',callId:'1');
  final commit = 'a' * 40, tree = 'b' * 40, blob = 'c' * 40, folder = 'd' * 40;
  final calls = <Uri>[];
  late Tool tool;
  setUp(() {
    calls.clear();
    tool = GitHubResources([root,file],(uri) async {
      calls.add(uri);
      expect(uri.host,'api.github.com');
      if (uri.path.endsWith('/commits')) {
        return jsonEncode([{'sha':commit,'commit':{'tree':{'sha':tree}}}]);
      }
      if (uri.path.endsWith('/blobs/$blob')) {
        return jsonEncode({'sha':blob,'encoding':'base64',
          'content':base64.encode(utf8.encode('first\nsecond\nthird'))});
      }
      final recursive = uri.queryParameters['recursive'] == '1';
      final directory = uri.path.endsWith('/trees/$folder');
      return jsonEncode({'truncated':false,'tree':[
        if (!directory) {'path':'lib','sha':folder,'mode':'040000'},
        if (directory || recursive)
          {'path':recursive ? 'lib/a.dart' : 'a.dart','sha':blob,'mode':'100644','size':18},
        {'path':'shortcut','sha':blob,'mode':'120000'},
      ]});
    }).tool;
  });

  test('search pins the revision and reuses tree and file on subsequent reads',() async {
    final search = await tool.execute({'url':root,'operation':'search','query':'LIB dart'},context);
    expect(search.content,contains('lib/a.dart'));
    expect(search.content,isNot(contains('shortcut')));
    final read = {'url':root,'operation':'read','path':'lib/a.dart'};
    final result = await tool.execute(read,context);
    expect(result.content,contains('$root/blob/$commit/lib/a.dart#L1'));
    expect(result.content,contains('2: second'));
    await tool.execute({...read,'startLine':3},context);
    expect(calls.length,3);
    await expectLater(tool.execute({...read,'path':'shortcut'},context),
        throwsA(isA<ToolFailure>()));
  });

  test('branch with slash and blob anchor',() async {
    final result = await tool.execute({'url':file,'operation':'read','ref':'feature/docs'},context);
    expect(calls.first.queryParameters['sha'],'feature/docs');
    expect(result.content,contains('2: second'));
    expect(result.content,isNot(contains('1: first')));
    final listing = await tool.execute({'url':root,'operation':'list'},context);
    expect(listing.content,contains('lib/'));
  });

  test('rejects invented URL and path traversal before networking',() async {
    for (final url in [root,'https://github.com/example/other']) {
      await expectLater(tool.execute({'url':url,'operation':'read',
        'path':url == root ? '../a.dart' : 'a.dart'},context),throwsA(isA<ToolFailure>()));
    }
    expect(calls,isEmpty);
  });
}
