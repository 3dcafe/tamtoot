import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/core/opencode/tools.dart';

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

  test('concept search links a caller and graph reuses the same commit',() async {
    final files = {
      'store.dart': 'class Store {\n  void save() {}\n}',
      'editor.dart': "import 'store.dart';\nclass Editor {\n"
          "  void commit(Store store) {\n    store.save();\n  }\n}",
      for (var i = 0; i < 7; i++) 'item$i.dart':'class Item$i {}',
    };
    final paths = files.keys.toList();
    String id(int i) => (i+1).toString().padLeft(40,'0');
    final remote = GitHubResources([root],(uri) async {
      calls.add(uri);
      if (uri.path.endsWith('/commits')) {
        return jsonEncode([{'sha':commit,'commit':{'tree':{'sha':tree}}}]);
      }
      if (uri.path.endsWith('/trees/$tree')) {
        return jsonEncode({'tree':[
          for (var i = 0; i < paths.length; i++)
            {'path':paths[i],'sha':id(i),'mode':'100644','size':files[paths[i]]!.length},
          {'path':'big.dart','sha':blob,'mode':'100644','size':200000},
          {'path':'link.dart','sha':blob,'mode':'120000'},
        ]});
      }
      final sha = uri.pathSegments.last;
      final code = files[paths[int.parse(sha)-1]]!;
      return jsonEncode({'sha':sha,'encoding':'base64','content':base64.encode(utf8.encode(code))});
    }).tool;
    final request = {'url':root,'operation':'semantic','query':'сохранение данных'};
    final hits = await remote.execute(request,context);
    expect(hits.content,contains('$root/blob/$commit/store.dart#L2'));
    expect(hits.content,contains('Editor.commit -> Store.save'));
    expect(hits.content,contains('Next offset=8'));
    expect(hits.content,contains('8/10 supported files'));
    expect(calls.length,10);
    final graph = await remote.execute({'url':root,'operation':'graph',
        'symbol':'Store.save','relation':'callers'},context);
    expect(graph.content,contains('Editor.commit -> Store.save (calls, editor.dart:4)'));
    expect(calls.length,10);
    final next = await remote.execute({...request,'offset':8},context);
    expect(next.content,contains('9/10 supported files'));
    expect(calls.length,11);
  });

  test('disk index reuses unchanged and moved blobs across revisions',() async {
    final dir = await Directory.systemTemp.createTemp('remote-index-');
    addTearDown(() => dir.delete(recursive:true));
    var changed = false;
    final replacement = 'e' * 40;
    final old = 'f' * 40;
    final fetched = <String>[];
    Future<String> get(Uri uri) async {
      if (uri.path.endsWith('/commits')) {
        return jsonEncode([{'sha':changed ? replacement : commit,
          'commit':{'tree':{'sha':changed ? folder : tree}}}]);
      }
      if (uri.path.contains('/trees/')) {
        return jsonEncode({'tree':[
          {'path':changed ? 'new.dart' : 'old.dart','sha':blob,'mode':'100644'},
          {'path':'store.dart','sha':changed ? replacement : old,'mode':'100644'},
          if (!changed) {'path':'removed.dart','sha':tree,'mode':'100644'},
        ]});
      }
      final sha = uri.pathSegments.last;
      fetched.add(sha);
      final text = sha == blob
          ? "import 'store.dart';\nclass Editor { void commit(Store s) { s.save(); } }"
          : sha == tree ? 'class Removed {}'
          : 'class Store { void save() { ${changed ? "return;" : ""} } }';
      return jsonEncode({'sha':sha,'encoding':'base64','content':base64.encode(utf8.encode(text))});
    }
    Future<String> reopen() async {
      final remote = GitHubResources([root],get,indexDirectory:dir.path);
      return (await remote.tool.execute({'url':root,'operation':'graph',
          'relation':'callers','symbol':'Store.save'},context)).content;
    }
    expect(await reopen(),contains('old.dart:2'));
    expect(fetched.length,3);
    fetched.clear();
    expect(await reopen(),contains('Disk hits=3, parsed=0'));
    expect(fetched,isEmpty);
    changed = true;
    final result = await reopen();
    expect(result,contains('new.dart:2'));
    expect(result,contains('2/2 supported files'));
    expect(result,isNot(contains('old.dart')));
    expect(fetched,[replacement]);
    fetched.clear();
    for (final entry in dir.listSync().whereType<File>()) {
      entry.writeAsStringSync('broken');
    }
    expect(await reopen(),contains('Disk hits=0, parsed=2'));
    expect(fetched.length,2);
  });

  test('invalid remote queries do not access the network',() async {
    for (final args in [
      {'operation':'semantic','query':' '},
      {'operation':'graph','symbol':'Store','relation':'reindex'},
      {'operation':'graph','symbol':''},
    ]) {
      await expectLater(tool.execute({'url':root,...args},context),throwsA(isA<ToolFailure>()));
    }
    expect(calls,isEmpty);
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
