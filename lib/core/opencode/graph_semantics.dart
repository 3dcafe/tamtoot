part of 'tools.dart';

String? _sdkDirectory() {
  final env = Platform.environment;
  final executable = File(Platform.resolvedExecutable);
  for (final path in [
    env['TAMTOOT_DART_SDK'], env['DART_SDK'],
    if (env['FLUTTER_ROOT'] != null) '${env["FLUTTER_ROOT"]}/bin/cache/dart-sdk',
    executable.parent.parent.path,
    for (final bin in (env['PATH'] ?? '').split(Platform.isWindows ? ';' : ':'))
      if (Directory(bin).isAbsolute) ...[
        Directory(bin).parent.path, '$bin/cache/dart-sdk',
      ],
  ]) {
    if (path == null || !Directory(path).isAbsolute) continue;
    if (File('$path/lib/core/core.dart').existsSync() &&
        File('$path/version').existsSync()) {
      return Directory(path).absolute.path;
    }
  }
  return null;
}

class _DartSemantics {
  AnalysisContextCollection? contexts;
  final resolved = <String,_SemanticFile>{};
  final digests = <String,String>{};
  String? config;
  String? environment;
  _SemanticCache? cache;
  Map<String,Set<String>> dependencies = {};
  String _status = 'Structural graph.';
  String get status => _status.startsWith('Dart Analyzer:')
      ? '$_status ${cache?.summary ?? ""}.' : _status;
  int unresolved = 0;

  bool configChanged(String root) {
    final signature = StringBuffer();
    for (final name in ['analysis_options.yaml', 'pubspec.yaml', '.dart_tool/package_config.json']) {
      final file = File('$root/$name');
      try {
        if (FileSystemEntity.typeSync(file.path, followLinks: false) == FileSystemEntityType.file &&
            file.lengthSync() <= 2 * 1024 * 1024) {
          signature.write(sha256.convert(file.readAsBytesSync()));
        }
      } on FileSystemException {
        signature.write('unavailable');
      }
    }
    final next = signature.toString();
    if (config == next) return false;
    config = next;
    return true;
  }

  Future<void> refresh(_ProjectIndex index, bool force) async {
    final sdk = _sdkDirectory();
    final root = Directory(index.root).absolute;
    final String canonicalRoot;
    try {
      canonicalRoot = root.resolveSymbolicLinksSync();
    } on FileSystemException {
      resolved.clear();
      _status = 'Structural graph: project unavailable.';
      return;
    }
    final paths = <String,String>{
      for (final u in index.units.values)
        if (u.path.endsWith('.dart') && !u.path.startsWith('package:'))
          File('$canonicalRoot/${u.path}').absolute.uri.normalizePath().toFilePath(): u.path,
      for (final entry in index.externalPaths.entries) entry.value: entry.key,
    };
    final local = paths.keys.where((p) => !paths[p]!.startsWith('package:')).toList();
    unresolved = 0;
    if (sdk == null || local.isEmpty) {
      resolved.clear();
      _status = sdk == null ? 'Structural graph: Dart SDK unavailable.' : 'No local Dart files.';
      return;
    }
    try {
      final disk = cache ??= _SemanticCache(index.cache,'dart');
      final libs = _Libraries(index.units,index.package,index.packageAliases);
      final signature = _fingerprint(['analyzer-13.0.0-invocation-lines',config,canonicalRoot,
        sdk,File('$sdk/version').readAsStringSync(),_duplicateNames(libs,(p)=>p.endsWith('.dart')),
        for (final k in (index.packageAliases.keys.toList()..sort())) [k,index.packageAliases[k]],
      ]);
      final inputs = {for (final p in paths.values) p:index.units[p]!.digest};
      final reverse = <String,Set<String>>{};
      for (final e in libs.links.entries) {
        for (final (directive,target) in e.value) {
          (reverse[target] ??= {}).add(e.key);
          if (directive.kind == 'part') (reverse[e.key] ??= {}).add(target);
        }
      }
      final initial = environment == null;
      final reset = force || signature != environment;
      final rebuild = reset || inputs.length != digests.length || !digests.keys.every(inputs.containsKey);
      final changed = <String>{
        for (final p in {...digests.keys,...inputs.keys})
          if (digests[p] != inputs[p]) p,
      };
      final affected = <String>{};
      if (reset) {
        resolved.clear();
        if (initial && !force) {
          final restored = await disk.restore(signature,inputs,reverse,_decodeDart);
          if (disk.reader.cancelled) return;
          resolved.addAll(restored);
          if (restored.isNotEmpty) index._partialLinked = false;
          disk.reused = resolved.length;
        }
      } else {
        final combined = <String,Set<String>>{
          for (final e in reverse.entries) e.key: {...e.value},
        };
        for (final e in dependencies.entries) {
          (combined[e.key] ??= {}).addAll(e.value);
        }
        affected.addAll(_affectedFiles(changed,combined));
        resolved.removeWhere((path,_) => !inputs.containsKey(path));
      }
      if (rebuild) {
        await contexts?.dispose();
        contexts = null;
      } else if (contexts != null && changed.isNotEmpty) {
        for (final context in contexts!.contexts) {
          for (final e in paths.entries) {
            if (changed.contains(e.value)) context.changeFile(e.key);
          }
          for (final path in await context.applyPendingFileChanges()) {
            final relative = paths[path];
            if (relative != null) affected.add(relative);
          }
        }
      }
      dependencies = reverse;
      environment = signature;
      digests..clear()..addAll(inputs);
      var refreshed = 0;
      for (final path in local) {
        final relative = paths[path]!;
        if (!affected.contains(relative) && resolved.containsKey(relative)) continue;
        resolved.remove(relative);
        contexts ??= AnalysisContextCollection(includedPaths:[canonicalRoot],sdkPath:sdk);
        try {
          final session = contexts!.contextFor(path).currentSession;
          final result = await session.getResolvedUnit(path);
          if (result is! ResolvedUnitResult) continue;
          final file = _SemanticFile();
          result.unit.accept(_SemanticVisitor(file, result, relative, paths, libs));
          resolved[relative] = file;
          refreshed++;
        } on Exception {
          // Excluded or disappearing files retain the structural graph.
        }
      }
      for (final entry in resolved.entries) {
        for (final source in entry.value.references) {
          (reverse[source] ??= {}).add(entry.key);
        }
      }
      if (force || disk.needsPrune || refreshed > 0 || (!initial && (changed.isNotEmpty || reset))) {
        disk.save(signature,inputs,reverse,resolved,_encodeDart,compact:force);
      }
      var diagnostics = 0;
      for (final f in resolved.values) {
        unresolved += f.unknown;
        diagnostics += f.diagnostics;
      }
      _status = 'Dart Analyzer: ${resolved.length}/${local.length} files, '
          '$refreshed refreshed, $diagnostics diagnostics, $unresolved unresolved calls. '
          'Remaining Dart files: structural.';
    } catch (error) {
      resolved.clear();
      digests.clear();
      _status = 'Structural graph: Analyzer unavailable (${error.runtimeType}).';
      final old = contexts;
      contexts = null;
      try {
        await old?.dispose();
      } catch (_) {
        // The context may already be disposed.
      }
    }
  }

  String describe(String symbol) {
    final lines = <String>{};
    for (final file in resolved.values) {
      for (final item in file.details) {
        if (item.names.contains(symbol)) lines.add(item.text);
        if (lines.length >= 60) break;
      }
      if (lines.length >= 60) break;
    }
    if (lines.isEmpty) return 'No resolved Dart type information for $symbol.';
    final text = lines.join('\n');
    return text.length > 12000 ? '${text.substring(0,12000)}\n[truncated]' : text;
  }
}

class _SemanticFile {
  final targets = <(String,int),String>{};
  final references = <String>{};
  final edges = <_Edge>{};
  final details = <({Set<String> names, String text})>[];
  int unknown = 0;
  int diagnostics = 0;
}

class _SemanticVisitor extends RecursiveAstVisitor<void> {
  _SemanticVisitor(this.file, this.result, this.path, this.paths, this.libs) {
    file.diagnostics = result.diagnostics.length;
  }
  final _SemanticFile file;
  final ResolvedUnitResult result;
  final String path;
  final Map<String,String> paths;
  final _Libraries libs;
  String? owner;

  String location(ast.AstNode node) {
    final pos = result.lineInfo.getLocation(node.offset);
    return '$path:${pos.lineNumber}:${pos.columnNumber}';
  }

  String? key(el.Element? raw) {
    if (raw == null) return null;
    final element = raw.baseElement;
    final source = element.firstFragment.libraryFragment?.source;
    if (source == null) return null;
    final parent = element.enclosingElement;
    var name = element.displayName;
    if (element is el.ConstructorElement) {
      name = element.name == 'new' || element.name == null
          ? element.enclosingElement.displayName
          : '${element.enclosingElement.displayName}.${element.name}';
    } else if (parent is el.InstanceElement) {
      name = '${parent.displayName}.$name';
    }
    if (name.isEmpty) return null;
    final target = paths[source.fullName];
    if (target != null && target != path) file.references.add(target);
    if (target != null) return libs.key(target,name);
    if (source.uri.scheme == 'dart') return '${source.uri}::$name';
    return null;
  }

  String display(types.DartType? type) => type?.getDisplayString() ?? '?';

  void detail(ast.AstNode node, String text, [String? extra]) {
    final names = <String>{};
    for (final name in [owner,extra]) {
      if (name == null) continue;
      names.add(_bare(name));
      names.addAll(_bare(name).split('.'));
    }
    file.details.add((names: names, text: '${location(node)} $text'));
  }

  void edge(ast.AstNode node, String? target, String kind) {
    final from = owner;
    if (from == null || target == null) return;
    file.edges.add((from: from, to: target, kind: kind,
        location: '$path:${result.lineInfo.getLocation(node.offset).lineNumber}'));
  }

  void typeEdge(ast.AstNode node, types.DartType? type, String kind) {
    if (type is types.InterfaceType) {
      edge(node,key(type.element),kind);
      for (final arg in type.typeArguments) {
        typeEdge(node,arg,'uses');
      }
    }
  }

  void scoped(el.Element? element, ast.AstNode node, void Function() body) {
    final saved = owner;
    owner = key(element) ?? saved;
    if (element is el.ExecutableElement) {
      detail(node,'$owner : ${display(element.type)}');
      typeEdge(node,element.returnType,'returns');
      for (final param in element.formalParameters) {
        typeEdge(node,param.type,'uses');
      }
    }
    body();
    owner = saved;
  }

  @override
  void visitClassDeclaration(ast.ClassDeclaration node) {
    final element = node.declaredFragment?.element;
    scoped(element,node,() {
      if (element != null) {
        detail(node,'$owner : ${display(element.thisType)}');
        typeEdge(node,element.supertype,'extends');
        for (final type in element.interfaces) {
          typeEdge(node,type,'implements');
        }
        for (final type in element.mixins) {
          typeEdge(node,type,'with');
        }
      }
      super.visitClassDeclaration(node);
    });
  }

  @override
  void visitExtensionDeclaration(ast.ExtensionDeclaration node) =>
      scoped(node.declaredFragment?.element,node,() => super.visitExtensionDeclaration(node));

  @override
  void visitMixinDeclaration(ast.MixinDeclaration node) =>
      scoped(node.declaredFragment?.element,node,() => super.visitMixinDeclaration(node));

  @override
  void visitEnumDeclaration(ast.EnumDeclaration node) =>
      scoped(node.declaredFragment?.element,node,() => super.visitEnumDeclaration(node));

  @override
  void visitMethodDeclaration(ast.MethodDeclaration node) {
    final method = node.declaredFragment?.element;
    scoped(method,node,() {
      final parent = method?.enclosingElement;
      if (method is el.MethodElement && !method.isStatic && parent is el.InterfaceElement) {
        final bases = <el.InterfaceElement>{};
        var base = parent.supertype?.element;
        while (base != null && bases.add(base)) {
          base = base.supertype?.element;
        }
        for (final type in parent.allSupertypes) {
          for (final inherited in type.element.methods) {
            if (inherited.isStatic || inherited.name != method.name ||
                (inherited.isPrivate && inherited.library != method.library)) {
              continue;
            }
            edge(node,key(inherited),bases.contains(type.element) ? 'overrides' : 'implements');
          }
        }
      }
      super.visitMethodDeclaration(node);
    });
  }

  @override
  void visitConstructorDeclaration(ast.ConstructorDeclaration node) =>
      scoped(node.declaredFragment?.element,node,() => super.visitConstructorDeclaration(node));

  @override
  void visitFunctionDeclaration(ast.FunctionDeclaration node) =>
      scoped(node.declaredFragment?.element,node,() => super.visitFunctionDeclaration(node));

  @override
  void visitVariableDeclaration(ast.VariableDeclaration node) {
    final element = node.declaredFragment?.element;
    if (element != null) {
      detail(node,'${element.displayName} : ${display(element.type)}',element.displayName);
      typeEdge(node,element.type,'uses');
    }
    super.visitVariableDeclaration(node);
  }

  void call(ast.Expression node, el.Element? element, types.DartType? receiver) {
    final target = element is el.ExecutableElement ? key(element) : null;
    if (target == null) file.unknown++;
    // A chained invocation may start several lines above its method name.
    edge(node is ast.MethodInvocation ? node.methodName : node, target, 'calls');
    detail(node,'$owner -> ${target ?? "unresolved"} '
        '[receiver ${display(receiver)}, result ${display(node.staticType)}]',target);
  }

  @override
  void visitNamedType(ast.NamedType node) {
    final type = node.type;
    if (type is types.InterfaceType && type.element.displayName == node.name.lexeme) {
      final target = key(type.element);
      if (target != null) {
        final pos = result.lineInfo.getLocation(node.name.offset);
        file.targets[('$path:${pos.lineNumber}',pos.columnNumber-1)] = target;
      }
    }
    super.visitNamedType(node);
  }

  @override
  void visitSimpleIdentifier(ast.SimpleIdentifier node) {
    final element = node.element;
    if (element is el.ExecutableElement || element is el.InterfaceElement) {
      final target = key(element);
      if (target != null) {
        final pos = result.lineInfo.getLocation(node.offset);
        file.targets[('$path:${pos.lineNumber}',pos.columnNumber-1)] = target;
      }
    }
    if (owner != null && element is el.PropertyAccessorElement) {
      final target = key(element);
      if (target != null && owner != target) {
        edge(node,target,element is el.SetterElement ? 'writes' : 'reads');
        detail(node,'$owner -> $target : ${display(node.staticType)}',target);
      }
    }
    super.visitSimpleIdentifier(node);
  }

  @override
  void visitBinaryExpression(ast.BinaryExpression node) {
    if (node.element != null) call(node,node.element,node.leftOperand.staticType);
    super.visitBinaryExpression(node);
  }

  @override
  void visitIndexExpression(ast.IndexExpression node) {
    if (node.element != null) call(node,node.element,node.realTarget.staticType);
    super.visitIndexExpression(node);
  }

  @override
  void visitMethodInvocation(ast.MethodInvocation node) {
    call(node,node.methodName.element,node.realTarget?.staticType);
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(ast.InstanceCreationExpression node) {
    call(node,node.constructorName.element,node.staticType);
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitFunctionExpressionInvocation(ast.FunctionExpressionInvocation node) {
    call(node,node.element,node.function.staticType);
    super.visitFunctionExpressionInvocation(node);
  }
}
