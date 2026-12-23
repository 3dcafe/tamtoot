import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/app/project_rename.dart';
import 'package:tamtoot/core/opencode/tools.dart';
import 'package:tamtoot/workspace/documents/document_service.dart';
import 'package:tamtoot/core/filesystem/filesystem.dart';
import 'support.dart';

void main() {
  late Directory root;
  late File store,client;
  late DocumentService docs;
  const declaration = 'class Store {\r\n  void save() {}\r\n  void clear() {}\r\n}\r\n';
  const code = "import 'store.dart';\n"
      "class Other { void save() {} }\n"
      "void run(Store s, Other o) { s.save(); s.save(); o.save(); }\n"
      "// save()\nconst label = 'save';\n";

  setUp(() async {
    root = await Directory.systemTemp.createTemp('rename-test-');
    store = File('${root.path}/store.dart');
    client = File('${root.path}/client.dart');
    await store.writeAsString('\uFEFF$declaration');
    await client.writeAsString(code);
    docs = DocumentService(MemoryFileSystem(),FakeDialogs());
    docs.create('store.dart',declaration,uri:store.uri,savedText:declaration);
  });
  tearDown(() async {
    closeCodeGraph(root.path);
    await root.delete(recursive:true);
  });

  Future<RenamePlan> preview([String next = 'persist']) =>
      RenamePlan.preview(root.path,'store.dart','save',1,7,next);

  test('preview does not write, apply and undo span tabs and unopened files',() async {
    final original = await store.readAsBytes();
    final plan = await preview();
    expect(plan.files.length,2);
    expect(plan.count,3);
    expect(await store.readAsBytes(),original);
    expect(await client.readAsString(),code);
    await plan.write(docs,undo:false,active:() => true);
    expect(await client.readAsString(),code.replaceAll('s.save()', 's.persist()'));
    expect(docs.active!.editor.text,contains('void persist()'));
    expect(docs.active!.dirty,isFalse);
    expect((await store.readAsBytes()).take(3),[239,187,191]);
    expect(await store.readAsString(),contains('\r\n'));
    await plan.write(docs,undo:true,active:() => true);
    expect(await store.readAsBytes(),original);
    expect(await client.readAsString(),code);
    expect(docs.active!.editor.text,contains('void save()'));
  });

  test('invalid names and a collision are rejected before writes',() async {
    for (final name in ['class','clear','save','9bad','two words']) {
      await expectLater(preview(name),throwsA(isA<ToolFailure>()));
    }
    expect(await client.readAsString(),code);
  });

  test('unsaved edits and stale preview stop the whole operation',() async {
    final plan = await preview();
    docs.active!.editor.replaceSelection('// unsaved\n');
    await expectLater(plan.write(docs,undo:false,active:() => true),throwsStateError);
    docs.active!.editor.undo();
    await client.writeAsString('$code// changed\n');
    await expectLater(plan.write(docs,undo:false,active:() => true),throwsStateError);
    expect(await store.readAsString(),declaration);
    expect(await client.readAsString(),'$code// changed\n');
  });

  test('undo refuses to overwrite a subsequent external edit',() async {
    final plan = await preview();
    await plan.write(docs,undo:false,active:() => true);
    await client.writeAsString('// external\n');
    await expectLater(plan.write(docs,undo:true,active:() => true),throwsStateError);
    expect(await client.readAsString(),'// external\n');
    expect(await store.readAsString(),contains('persist'));
  });
}
