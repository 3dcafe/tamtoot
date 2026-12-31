import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import '../core/opencode/tools.dart' show renameMatches, RenameSource;
import '../workspace/documents/document_service.dart';

typedef RenameLine = ({int number,String before,String after});

class RenameFile {
  RenameFile._(this._source,this.file,this._before,this._after,this.lines);
  final RenameSource _source;
  String get path => _source.path;
  final File file;
  final String _before, _after;
  final List<RenameLine> lines;
  int get count => _source.sites.length;

  bool _matches(RenameSource? current) {
    if (current == null || current.digest != _source.digest ||
        current.sites.length != count) {
      return false;
    }
    for (var i = 0; i < count; i++) {
      if (current.sites[i] != _source.sites[i]) return false;
    }
    return true;
  }
}

String _editorText(String raw) =>
    (raw.startsWith('\uFEFF') ? raw.substring(1) : raw).replaceAll('\r\n','\n');

Future<String> _read(File file) async {
  final bytes = await file.readAsBytes();
  final bom = bytes.length >= 3 && bytes[0] == 239 && bytes[1] == 187 && bytes[2] == 191;
  return (bom ? '\uFEFF' : '') + utf8.decode(bytes);
}

Future<void> _checkPath(File file,String base) async {
  final type = await FileSystemEntity.type(file.path,followLinks:false);
  if (type != FileSystemEntityType.file ||
      !File(await file.resolveSymbolicLinks()).uri.toString().startsWith(base)) {
    throw StateError('Not a regular workspace file: ${file.path}');
  }
}

class RenamePlan {
  RenamePlan._(this.root,this.name,this.next,this.files,this.skipped,this._origin);
  final (String,int,int) _origin;
  final String root,name,next;
  final List<RenameFile> files;
  final List<String> skipped;
  final _history = <OpenDocument,void Function()>{};
  int get count => files.fold(0,(n,f) => n+f.count);

  static Future<RenamePlan> preview(String root,String path,String name,
      int line,int column,String next) async {
    final matches = await renameMatches(root,path,name,line,column,next);
    final base = Directory(await Directory(root).resolveSymbolicLinks()).uri.toString();
    final files = <RenameFile>[];
    for (final source in matches.sources) {
      final file = File.fromUri(Uri.directory(root).resolveUri(
          Uri(pathSegments:source.path.split('/'))));
      await _checkPath(file,base);
      final raw = await _read(file);
      final bom = raw.startsWith('\uFEFF') ? '\uFEFF' : '';
      final text = raw.substring(bom.length);
      if (sha256.convert(utf8.encode(text)).toString() != source.digest) {
        throw StateError('Source changed: ${source.path}. Preview again.');
      }
      final rows = text.split('\n');
      final edits = <int,List<int>>{};
      for (final site in source.sites) {
        (edits[site.line] ??= []).add(site.column);
      }
      final changes = <RenameLine>[];
      for (final e in edits.entries) {
        final before = rows[e.key];
        final out = StringBuffer();
        var cursor = 0;
        for (final col in e.value) {
          if (col < cursor || !before.startsWith(name,col)) {
            throw StateError('Stale location: ${source.path}:${e.key+1}');
          }
          out..write(before.substring(cursor,col))..write(next);
          cursor = col+name.length;
        }
        out.write(before.substring(cursor));
        rows[e.key] = out.toString();
        changes.add((number:e.key+1,before:before.trimRight(),after:rows[e.key].trimRight()));
      }
      files.add(RenameFile._(source,file,raw,bom+rows.join('\n'),changes));
    }
    return RenamePlan._(root,name,next,files,matches.skipped,(path,line,column));
  }

  bool includes(Uri? uri) => files.any((f) => f.file.uri == uri);

  void _checkBuffers(DocumentService docs,bool undo) {
    for (final doc in docs.documents) {
      final f = files.where((f) => f.file.uri == doc.uri).firstOrNull;
      if (f == null) continue;
      if (doc.dirty || doc.editor.readOnly ||
          doc.editor.text != _editorText(undo ? f._after : f._before)) {
        throw StateError('Save or reload ${f.path} and try again.');
      }
    }
  }

  // Check all inputs before the first replacement. Publish each file from
  // its own filesystem and roll back prior replacements on a later failure.
  Future<void> write(DocumentService docs,{required bool undo,
      required bool Function() active}) async {
    final base = Directory(await Directory(root).resolveSymbolicLinks()).uri.toString();
    String from(RenameFile f) => undo ? f._after : f._before;
    String to(RenameFile f) => undo ? f._before : f._after;
    final staged = <RenameFile,File>{};
    final temps = <Directory>[];
    final published = <RenameFile>[];
    void check() {
      if (!active()) throw StateError('Workspace changed.');
      _checkBuffers(docs,undo);
    }
    Future<void> verify(RenameFile f,String expected) async {
      await _checkPath(f.file,base);
      if (await _read(f.file) != expected) throw StateError('File changed: ${f.path}');
    }
    Future<File> stage(RenameFile f,String text) async {
      final temp = await f.file.parent.createTemp('.tamtoot-rename-');
      temps.add(temp);
      final copy = await f.file.copy('${temp.path}/source');
      await copy.writeAsBytes(utf8.encode(text),flush:true);
      return copy;
    }
    try {
      check();
      if (!undo) {
        final (path,line,column) = _origin;
        final latest = await renameMatches(root,path,name,line,column,next);
        final indexed = {for (final entry in latest.sources) entry.path:entry};
        if (indexed.length != files.length || files.any((f) => !f._matches(indexed[f.path]))) {
          throw StateError('Project changed. Preview the rename again.');
        }
      }
      for (final f in files) {
        await verify(f,from(f));
        staged[f] = await stage(f,to(f));
      }
      for (final f in files) {
        await verify(f,from(f));
        check();
        await staged[f]!.rename(f.file.path);
        published.add(f);
      }
      check();
    } catch (error) {
      final failures = <String>[];
      for (final f in published.reversed) {
        try {
          await verify(f,to(f));
          final copy = await stage(f,from(f));
          await verify(f,to(f));
          await copy.rename(f.file.path);
        } catch (_) {
          failures.add(f.path);
        }
      }
      if (failures.isNotEmpty) {
        throw StateError('$error. Could not roll back ${failures.join(", ")}. Check these files.');
      }
      rethrow;
    } finally {
      for (final dir in temps) {
        try {
          await dir.delete(recursive: true);
        } on FileSystemException {
          // Cleanup must not hide a rename or rollback failure.
        }
      }
    }
    for (final f in files) {
      final text = _editorText(to(f));
      for (final doc in docs.documents.where((d) => d.uri == f.file.uri)) {
        if (doc.dirty || doc.editor.text != _editorText(from(f))) continue;
        final selection = doc.editor.selection;
        if (!undo) _history[doc] = doc.editor.captureHistory();
        doc.savedText = text;
        doc.editor.reloadFromDisk(text);
        final restore = undo ? _history[doc] : null;
        if (restore != null) {
          restore();
        } else {
          doc.editor.select(selection.anchor,selection.extent);
        }
      }
      docs.onSaved?.call(f.file.uri);
    }
  }
}
