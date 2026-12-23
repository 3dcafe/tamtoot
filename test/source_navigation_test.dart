import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/core/filesystem/filesystem.dart';
import 'support.dart';

void main() {
  test('navigation restores positions and a new jump clears forward history',() async {
    final files = MemoryFileSystem();
    final root = Directory.systemTemp.uri.resolve('navigation/');
    final a = root.resolve('source.dart');
    final b = root.resolve('target.dart');
    files.files[a] = 'first\nsecond';
    files.files[b] = 'void target() {}';
    final session = await testSession(files:files);
    addTearDown(session.dispose);
    session.workspaceRoot = root;
    final start = await session.documents.open(FileEntry(a,'source.dart'));
    session.observe(start);
    start.editor.select(8,8);
    await session.jumpToSource(b,0,5);
    expect(session.documents.active?.uri,b);
    expect(session.canGoBack,isTrue);
    await session.goHistory(forward:false);
    expect(session.documents.active?.uri,a);
    expect(start.editor.selection.extent,8);
    await session.goHistory(forward:true);
    expect(session.documents.active?.editor.selection.extent,5);
    await session.goHistory(forward:false);
    await session.jumpToSource(a,0,1);
    expect(session.canGoForward,isFalse);
    expect(session.documents.documents.length,2);
    await session.goHistory(forward:false);
    expect(start.editor.selection.extent,8);
  });
}
