import 'dart:convert';
import 'dart:io';

import 'package:tamtoot/core/opencode/tools.dart';

void check(bool value, String message) {
  if (!value) throw StateError(message);
}

Future<void> main() async {
  final dir = await Directory.systemTemp.createTemp('tamtoot_graph_');
  ToolContext context(String root) =>
      ToolContext(root: root, sessionId: 'test', callId: 'graph');
  final ctx = context(dir.path);
  final tool = defaultTools().singleWhere((t) => t.name == 'code_graph');
  Future<ToolResult> readyResult(Map<String,dynamic> input,ToolContext target) async {
    final timer = Stopwatch()..start();
    while (true) {
      final result = await tool.execute(input,target);
      if (!result.content.startsWith('Restoring ')) return result;
      check(timer.elapsed < const Duration(minutes:3),result.content);
      await Future<void>.delayed(const Duration(milliseconds:100));
    }
  }
  const local = {'symbol': 'solve'};
  try {
    final source = File('${dir.path}/main.dart');
    await source.writeAsString('void solve() {}\nvoid solver() {}');
    await File('${dir.path}/main_test.dart').writeAsString('void main() => solve();');
    await File('${dir.path}/.secret.dart').writeAsString('solve();');
    final first = (await readyResult(local, ctx)).content;
    check(first.contains('main.dart') && first.contains('main_test.dart'), first);
    check(!first.contains('solver') && !first.contains('secret'), first);
    await source.writeAsString('void solver() {}');
    final next = (await tool.execute(local, ctx)).content;
    check(!next.contains('main.dart'), next);
    final empty = await tool.execute({'symbol': 'missing'}, ctx);
    check(empty.content.contains('No matches'), empty.content);

    await source.writeAsString(
      'void solve() {}\nvoid middle() => solve();\nvoid top() { middle(); }',
    );
    Future<String> inspect(String op, String symbol) async =>
        (await readyResult({'operation': op, 'symbol': symbol}, ctx)).content;
    final impact = await inspect('impact', 'solve');
    check(impact.contains('1: middle -> solve') &&
        impact.contains('2: top -> middle'), impact);
    final direct = await inspect('callers', 'solve');
    check(!direct.contains('top -> middle'), direct);
    final functions = await editorCallers(dir.path,'main.dart');
    check(functions[0]?.any((c) => c.caller == 'middle' && c.path == 'main.dart' &&
        c.line == 1 && c.target == 'solve') == true,functions.toString());
    final outbound = await inspect('callees', 'top');
    check(outbound.contains('top -> middle'), outbound);
    try {
      await inspect('invalid', 'solve');
      throw StateError('Accepted unknown operation');
    } on ToolFailure {
      // Expected.
    }
    final service = File('${dir.path}/service.dart');
    await service.writeAsString('''
abstract class Store { void save(); }
class Disk implements Store { void save() {} }
class Cloud { void save() {} }
class Base { final Disk disk = Disk(); }
class Editor extends Base {
  void commit() { disk.save(); }
  void publish(Cloud cloud) => cloud.save();
}
''');
    await source.writeAsString('''
import 'service.dart';
void run() { final editor = Editor(); editor.commit(); }
''');
    final disk = await inspect('callers', 'Disk.save');
    check(disk.contains('Editor.commit -> Disk.save') &&
        !disk.contains('Editor.publish'), disk);
    final cloud = await inspect('callers', 'Cloud.save');
    final methods = await editorCallers(dir.path,'service.dart');
    final declaration = await editorLocations(dir.path,'service.dart','save',
        5,'  void commit() { disk.'.length,usages:false);
    check(declaration.length == 1 && declaration.single.label == 'Disk.save' &&
        declaration.single.line == 1,declaration.toString());
    final usages = await editorLocations(dir.path,'service.dart','save',
        1,'class Disk implements Store { void '.length,usages:true);
    check(usages.any((r) => r.line == 5 && r.path == 'service.dart') &&
        !usages.any((r) => r.line == 6 && r.path == 'service.dart'),usages.toString());
    check(methods[1]?.single.caller == 'Editor.commit' &&
        methods[1]?.single.line == 5 && methods[2]?.single.caller == 'Editor.publish',
        methods.toString());
    check(cloud.contains('Editor.publish -> Cloud.save') &&
        !cloud.contains('Editor.commit'), cloud);
    final contract = await inspect('dependents', 'Store.save');
    check(contract.contains('Disk.save -> Store.save (implements'), contract);
    final chain = await inspect('impact', 'Disk.save');
    check(chain.contains('2: run -> Editor.commit'), chain);
    Future<String> indexInfo(String operation) async =>
        (await readyResult({'operation': operation}, ctx)).content;
    Future<String> settledStatus() async {
      final timer = Stopwatch()..start();
      while (true) {
        final metrics = jsonDecode(await indexInfo('metrics')) as Map;
        check(metrics['reindex'] != 'failed',metrics.toString());
        final stores = metrics.values.whereType<Map>();
        if (metrics['restore'] == 'idle' && metrics['reindex'] != 'running' &&
            stores.every((s) => s['writePending'] != true &&
                s['background'] == 'idle' && s['cleanupJobs'] == 0)) {
          return indexInfo('status');
        }
        check(timer.elapsed < const Duration(minutes: 3),metrics.toString());
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    final before = await settledStatus();
    check(await indexInfo('status') == before, 'Unexpected index rebuild');
    await service.writeAsString((await service.readAsString())
        .replaceFirst('disk.save()', 'Cloud().save()'));
    final changed = await inspect('callers', 'Disk.save');
    check(!changed.contains('Editor.commit'), changed);
    final info = await settledStatus();
    check(info.contains('parsed 1,'), info);
    if (info.contains('Cache: saved')) {
      final delta = RegExp(
        r'Cache: saved, reused at startup: \d+\. last write: 1 rows, 0 removed, \d+ bytes, (\d+) segments',
      ).firstMatch(info);
      check(delta != null && int.parse(delta[1]!) > 1, info);
      closeCodeGraph(dir.path);
      final replay = await indexInfo('status');
      check(replay.contains('Cache: restored') && replay.contains('parsed 0,'), replay);
      final afterRestart = await inspect('callers','Disk.save');
      check(!afterRestart.contains('Editor.commit'), afterRestart);
    }
    final moved = await service.rename('${dir.path}/moved.dart');
    final locations = await inspect('query', 'Cloud.save');
    check(locations.contains('moved.dart:') && !locations.contains('service.dart:'), locations);
    await moved.delete();
    final deleted = await inspect('query', 'Cloud.save');
    check(deleted.contains('No matches'), deleted);
    final queued = await indexInfo('reindex');
    check(queued.contains('Reindex queued'),queued);
    final full = await settledStatus();
    check(full.contains('Reindex: complete'),full);
    check(full.contains('parsed 2,'), full);
    if (full.contains('Dart Analyzer:')) {
      await source.writeAsString('''
class Invoice { int total() => 5; }
class Unrelated { String total() => 'unused'; }
extension InvoiceLabel on Invoice { String label() => 'paid'; }
T identity<T>(T value) => value;
void inspectInvoice(Object input, dynamic opaque) {
  final invoice = identity(Invoice());
  invoice.total();
  invoice.label();
  if (input is Invoice) input.total();
  opaque.total();
}
''');
      final facts = await inspect('types', 'inspectInvoice');
      check(facts.contains('invoice : Invoice') &&
          facts.contains('receiver Invoice, result int') &&
          facts.contains('InvoiceLabel.label') &&
          facts.contains('unresolved'), facts);
      final targets = await inspect('callees', 'inspectInvoice');
      check(targets.contains('Invoice.total') && !targets.contains('Unrelated.total'), targets);
      if ((await settledStatus()).contains('cache saved')) {
        closeCodeGraph(dir.path);
        final warm = await inspect('types', 'inspectInvoice');
        check(warm.contains('cache restored') && warm.contains('0 refreshed') &&
            warm.contains('invoice : Invoice') && warm.contains('InvoiceLabel.label'), warm);
        final calls = await inspect('callees', 'inspectInvoice');
        check(calls.contains('Invoice.total') && !calls.contains('Unrelated.total'), calls);
      }
    }
    final lib = await Directory('${dir.path}/lib').create();
    await File('${dir.path}/pubspec.yaml').writeAsString('name: demo\n');
    final packageConfig = File('${dir.path}/.dart_tool/package_config.json');
    await packageConfig.parent.create();
    await packageConfig.writeAsString(
      '{"configVersion":2,"packages":[{"name":"demo","rootUri":"../",'
      '"packageUri":"lib/","languageVersion":"3.12"}]}',
    );
    for (final name in ['a', 'b']) {
      await File('${lib.path}/$name.dart').writeAsString('class Store { void save() {} }');
    }
    final barrel = File('${lib.path}/api.dart');
    await barrel.writeAsString("export 'a.dart' show Store;");
    await source.writeAsString('''
import 'package:demo/api.dart' as api;
import 'lib/b.dart' hide Store;
void run() { final db = api.Store(); db.save(); }
void blocked() { Store().save(); }
''');
    final viaImport = await inspect('callees', 'run');
    check(viaImport.contains('lib/a.dart::Store.save') &&
        !viaImport.contains('lib/b.dart::Store.save'), viaImport);
    final hidden = await inspect('callees', 'blocked');
    check(!hidden.contains('Store.save'), hidden);
    await settledStatus();
    closeCodeGraph(dir.path);
    final restored = await indexInfo('status');
    if (!restored.contains('memory only')) {
      check(restored.contains('parsed 0,') &&
          restored.contains('reused at startup: 5'), restored);
    }
    closeCodeGraph(dir.path);
    await barrel.writeAsString("export 'b.dart' show Store;");
    final redirected = await inspect('callees', 'run');
    check(redirected.contains('lib/b.dart::Store.save') &&
        !redirected.contains('lib/a.dart::Store.save'), redirected);
    Future<void> put(String path, String content) async {
      final file = File('${dir.path}/$path');
      await file.parent.create(recursive: true);
      await file.writeAsString(content);
    }
    await put('storage/index.ts', "export { Store as Backend } from './disk';");
    await put('storage/disk.ts', 'export class Store { save() {} }');
    await put('other.ts', 'export class Store { save() {} }');
    await put('client.ts', '''
import { Backend as Repo } from './storage';
export function writeTs() { const db = new Repo(); db.save(); }
''');
    await put('Disk.java', 'package disk; public class Store { public void save() {} }');
    await put('Remote.java', 'package remote; public class Store { public void save() {} }');
    await put('Client.kt', '''
import disk.Store as DiskStore
class Client { fun writeKt(db: DiskStore) { db.save() } }
''');
    await put('Local.cs', 'namespace Local { class Store { public void Save() {} } }');
    await put('Bridge.cs', '''
using Repo = Local.Store;
class Bridge { void Write(Repo db) { db.Save(); } }
''');
    await put('dep/lib/service.dart', 'class Store { void save() {} }');
    await put('.dart_tool/package_config.json', '''
{"configVersion":2,"packages":[{"name":"dep","rootUri":"../dep/","packageUri":"lib/"}]}
''');
    await put('client.dart', '''
import 'package:dep/service.dart' as dep;
void writeDart(dep.Store db) => db.save();
''');
    for (final entry in {
      'writeTs': 'storage/disk.ts::Store.save',
      'Client.writeKt': 'Disk.java::Store.save',
      'Bridge.Write': 'Local.cs::Store.Save',
      'writeDart': 'dep/lib/service.dart::Store.save',
    }.entries) {
      final result = await inspect('callees', entry.key);
      check(result.contains(entry.value), result);
    }
    final self = await readyResult(
      {'symbol': 'defaultTools'},
      context(Directory('lib/core/opencode').absolute.path),
    );
    check(self.content.contains('runner.dart') && self.content.contains('tools.dart'),
        self.content);
    stdout.writeln('Code graph checks passed.\n${self.content}');
  } finally {
    closeCodeGraph(dir.path);
    closeCodeGraph(Directory('lib/core/opencode').absolute.path);
    await dir.delete(recursive: true);
  }
}
