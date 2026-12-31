part of '../load_code_graph.dart';

Future<void> _child() async {
  final options = jsonDecode(Platform.environment['TAMTOOT_LOAD']!) as _Json;
  final suite = _LoadSuite(options);
  try {
    await suite.run();
  } catch (error,stack) {
    suite.event('FAIL',{'code':suite.failureCode,'error':error.toString(),'stack':stack.toString(),
      'status':suite.status,'metrics':suite.metrics});
    stderr.writeln('FAIL ${suite.phase} / ${suite.step}: $error\n$stack');
    exitCode = 1;
  } finally {
    closeCodeGraph(suite.root);
  }
}

class _LoadSuite {
  _LoadSuite(this.options);
  final _Json options;
  late final String phase = options['phase'] as String;
  late final profile = _profiles[options['profile']]!;
  late final providers = (options['providers'] as List).cast<String>();
  late final stores = ['structural','dart',...providers];
  late final root = Directory('${options["box"]}/project').absolute.path;
  late final log = File('${options["report"]}/$phase.jsonl');
  late final context = ToolContext(root:root,sessionId:'load',callId:phase);
  final graph = codeGraphTool();
  final clock = Stopwatch()..start();
  final samples = <String,List<int>>{};
  String step = 'START', status = '', failureCode = 'EXCEPTION';
  _Json metrics = {};

  void event(String name,[_Json fields = const {}]) {
    log.writeAsStringSync('${jsonEncode({
      'phase':phase,'step':step,'event':name,'ms':clock.elapsedMilliseconds,
      'rssBytes':ProcessInfo.currentRss,...fields,
    })}\n',mode:FileMode.append,flush:true);
  }

  void begin(String id) {
    step = id;
    event('begin');
    stdout.writeln('$phase / $id');
  }

  void require(bool ok,String id,Object detail) {
    if (ok) return;
    failureCode = id;
    throw StateError('$id: $detail');
  }

  Future<String> call(String op,[String? symbol]) async {
    try {
      final result = await graph.execute({'operation':op,'symbol':?symbol},context);
      return result.content;
    } catch (_) {
      failureCode = 'REQUEST';
      event('requestError',{'operation':op,'symbol':symbol});
      rethrow;
    }
  }

  Future<void> settle() async {
    final timer = Stopwatch()..start();
    var nextLog = 0;
    while (true) {
      metrics = jsonDecode(await call('metrics')) as _Json;
      if (timer.elapsedMilliseconds >= nextLog) {
        event('poll',{'metrics':metrics});
        nextLog = timer.elapsedMilliseconds + 5000;
      }
      require(metrics['reindex'] != 'failed','REINDEX',metrics);
      if (metrics['restore'] == 'idle' && metrics['reindex'] != 'running') {
        status = await call('status');
        require(!status.contains('partial/failed') && !status.contains('disconnected'),
            'LSP_READY',status);
        var ready = !status.contains(' indexing pid=') && !status.startsWith('Restoring ');
        for (final name in stores) {
          final m = metrics[name];
          require(m is Map,name == 'dart' ? 'DART_READY' : 'STORE','$name missing, $status');
          require(m['writeConflict'] != true && m['writeRetriesExhausted'] != true &&
              m['compactFailuresThisSession'] == 0 && m['profileSaveErrorsThisSession'] == 0,
              'WRITE','$name $m');
          if (m['writePending'] == true || m['background'] != 'idle' ||
              m['cleanupJobs'] != 0) {
            ready = false;
          }
        }
        if (ready) {
          // A poll may have raced the final checkpoint of an LSP session.
          metrics = jsonDecode(await call('metrics')) as _Json;
          for (final name in stores) {
            final m = metrics[name];
            require(m['writePending'] == true || m['segments'] > 0,'STORE','$name $status');
          }
          if (stores.every((name) {
            final m = metrics[name];
            return m['writePending'] == false && m['background'] == 'idle' &&
                m['cleanupJobs'] == 0 && m['segments'] > 0;
          })) {
            event('settled',{'waitMs':timer.elapsedMilliseconds,'metrics':metrics,'status':status});
            return;
          }
        }
      }
      await Future<void>.delayed(const Duration(milliseconds:150));
    }
  }

  void coverage({required bool warm}) {
    final n = options['dartCount'];
    require(status.contains(', ${profile.files} files,') && status.contains(', 0 skipped.') &&
        !status.contains('Partial scan.'),'COVERAGE',status);
    require(status.contains('Dart Analyzer: $n/$n files,') &&
        status.contains(', 0 diagnostics,'),'DART_READY',status);
    for (final name in providers) {
      final part = status.split('$name ready pid=');
      require(part.length == 2,'LSP_READY',status);
      final line = part.last.split(';').first;
      final group = options['group'];
      require(line.contains('$group/$group files, pending 0') &&
          line.contains(' 0 errors,'),'LSP_READY',line);
      if (warm) {
        require(line.startsWith('- ') &&
          line.contains('cache restored, reused at startup: $group,'),'LSP_REUSE',line);
      }
    }
    if (warm) {
      require(status.contains('parsed 0, removed 0') &&
          status.contains('Cache: restored, reused at startup: ${profile.files}.'),'REUSE',status);
      require(status.contains('$n/$n files, 0 refreshed') &&
          status.contains('cache restored, reused at startup: $n,'),'DART_REUSE',status);
      require(metrics['startupRereads'] == 0 && metrics['startupDecoded'] == 0,
          'BUFFER',metrics);
    }
    require(metrics['startupBufferBytes'] is int && metrics['startupBufferBytes'] > 0 &&
        metrics['startupBufferBytes'] <= 1024*1024,'BUFFER',metrics);
  }

  Future<void> edges(String method,String type) async {
    final target = 'LoadApi.$method';
    final callers = await call('callers',target);
    require(callers.contains('LoadClient.fetch -> $target'),'EDGE',callers);
    final impact = await call('impact',target);
    require(impact.contains('2: LoadEntry.run -> LoadClient.fetch'),'IMPACT',impact);
    final types = await call('types','LoadClient.fetch');
    require(types.contains('LoadClient.fetch -> $target [receiver LoadApi, result $type]'),
        'TYPE',types);
    final old = await call('callers',method == 'readA' ? 'LoadApi.readB' : 'LoadApi.readA');
    require(!old.contains('LoadClient.fetch ->'),'STALE',old);
  }

  Future<void> foreignEdges(bool edited) async {
    for (final name in providers) {
      final cs = name == 'csharp';
      for (final i in cs ? [0] : [0,1]) {
        final owner = cs ? 'Managed$i' : 'Script$i';
        final expected = edited && i == 0 ? 'alternate' : 'value';
        final calls = await call('callees','$owner.use');
        require(calls.contains('$owner.use -> $owner.$expected') && calls.contains('[LSP]'),
            'LSP_EDGE',calls);
      }
    }
  }

  Future<void> batch(String method) async {
    const ops = ['callers','callees','impact','types'];
    for (var round = 0; round < profile.rounds; round++) {
      await Future.wait(List.generate(profile.clients,(client) async {
        final op = ops[(client+round)%ops.length];
        final index = 3 + ((round*profile.clients+client)*997 %
            ((options['dartCount'] as int)-3));
        final distributed = (round+client*2).isOdd;
        final from = distributed ? 'Node$index.run$index' : 'LoadClient.fetch';
        final to = distributed ? 'Node$index.leaf$index' : 'LoadApi.$method';
        final watch = Stopwatch()..start();
        final result = await call(op,op == 'types' || op == 'callees' ? from : to);
        final us = watch.elapsedMicroseconds;
        (samples[op] ??= []).add(us);
        require(result.contains('$from -> $to'),'CONCURRENT',
            'round=$round client=$client op=$op expected=$from -> $to actual=$result');
      }));
    }
  }

  void edit(String file,String source) {
    File('$root/$file').writeAsStringSync(source,flush:true);
  }

  Future<void> mutate() async {
    begin('INVALIDATE');
    edit('api.dart',_api(true));
    await settle();
    await edges('readA','String');
    final refreshed = RegExp(r'Dart Analyzer: \d+/\d+ files, (\d+) refreshed').firstMatch(status);
    final count = int.tryParse(refreshed?.group(1) ?? '') ?? 0;
    require(count >= 2 && count <= 3,'FANOUT',status);
    for (final name in ['structural','dart']) {
      final m = metrics[name];
      require(m['segments'] == 2 && m['deltaBytes'] > 0 &&
          m['deltaBytes'] < m['baseBytes'],'DELTA','$name $m');
    }
    for (final name in providers) {
      final cs = name == 'csharp';
      edit(cs ? 'managed/Managed0.cs' : 'scripts/Script0.ts',_foreign(cs,0,true));
    }
    if (providers.isNotEmpty) {
      await settle();
      await foreignEdges(true);
      for (final name in providers) {
        require(metrics[name]['deltaBytes'] > 0,'LSP_DELTA',metrics[name]);
      }
    }
  }

  Future<void> churn() async {
    begin('CHURN');
    final soak = options['profile'] == 'soak';
    final count = soak ? 136 : 6;
    final initial = metrics;
    for (var i = 0; i < count; i++) {
      final method = i.isEven ? 'readB' : 'readA';
      edit('client.dart','${_client(method)}// revision $i ${"x" * (i%2)}\n');
      final replies = await Future.wait([
        call('callees','LoadClient.fetch'),
        call('callers','Node3.leaf3'),
      ]);
      final calls = replies.first;
      require(calls.contains('LoadClient.fetch -> LoadApi.$method'),'CHURN','edit=$i $calls');
      require(replies.last.contains('Node3.run3 -> Node3.leaf3'),'CHURN','edit=$i ${replies.last}');
      if (soak) await settle();
    }
    edit('client.dart',_client('readB'));
    await settle();
    await edges('readB','int');
    if (soak) {
      for (final name in ['structural','dart']) {
        final m = metrics[name];
        require(m['compactions'] > initial[name]['compactions'] &&
            m['windowUs']['compact']['n'] > 0 && m['percent'] >= 70 &&
            m['percent'] <= 130,'COMPACT','$name $m');
      }
    }
    begin('RENAME');
    await File('$root/lib/m0/unit3.dart').rename('$root/lib/m0/moved.dart');
    await settle();
    await location(true);
  }

  Future<void> location(bool moved) async {
    final actual = await call('callees','Node3.run3');
    final expected = moved ? 'moved.dart:' : 'unit3.dart:';
    final forbidden = moved ? 'unit3.dart:' : 'moved.dart:';
    require(actual.contains('lib/m0/$expected') && !actual.contains('lib/m0/$forbidden'),
        'RENAME',actual);
  }

  Future<void> rebuild() async {
    begin('REINDEX');
    final generation = metrics['generation'];
    final reply = await call('reindex');
    require(reply.contains('queued'),'REINDEX',reply);
    final during = await call('callers','LoadApi.readB');
    require(during.contains('LoadClient.fetch -> LoadApi.readB'),'SNAPSHOT',during);
    event('reader',{'snapshot':during.startsWith('Reindex running')});
    await settle();
    require(metrics['reindex'] == 'complete' && metrics['generation'] > generation,
        'REINDEX',metrics);
    for (final name in stores) {
      require(metrics[name]['segments'] == 1 && metrics[name]['deltaBytes'] == 0,
          'FULL','$name ${metrics[name]}');
    }
    await edges('readB','int');
    await foreignEdges(true);
  }

  File head(String name) {
    final key = sha256.convert(utf8.encode(root));
    final suffix = name == 'structural' ? '' : '.$name';
    return File('${options["box"]}/home/.tamtoot/code-index/$key$suffix.json.gz');
  }

  _Json decode(List<int> data) => jsonDecode(utf8.decode(gzip.decode(data))) as _Json;

  File segment(File pointer,String id) {
    require(RegExp(r'^[0-9a-f]{64}$').hasMatch(id),'CHAIN',id);
    final dir = Directory('${pointer.path}.parts');
    final file = File('${dir.path}/$id.gz');
    require(FileSystemEntity.typeSync(dir.path,followLinks:false) == FileSystemEntityType.directory &&
        FileSystemEntity.typeSync(file.path,followLinks:false) == FileSystemEntityType.file,
        'CHAIN',file.path);
    return file;
  }

  void verifyChain(String name) {
    begin('CHAIN/$name');
    final pointer = head(name);
    final data = decode(pointer.readAsBytesSync());
    final m = metrics[name];
    String? id = data['tip'] as String;
    final seen = <String>{};
    var base = 0, deltas = 0;
    while (id != null) {
      require(seen.add(id),'CHAIN','cycle $id');
      final bytes = segment(pointer,id).readAsBytesSync();
      require(sha256.convert(bytes).toString() == id,'HASH',id);
      id = decode(bytes)['parent'] as String?;
      if (id == null) {
        base = bytes.length;
      } else {
        deltas += bytes.length;
      }
    }
    require(base > 0 && m['segments'] == seen.length && m['baseBytes'] == base &&
        m['deltaBytes'] == deltas && data['compactions'] == m['compactions'],
        'CHAIN','disk=${seen.length}/$base/$deltas metrics=$m');
    final orphans = Directory('${pointer.path}.parts').listSync(followLinks:false)
        .whereType<File>().map((f) => f.uri.pathSegments.last)
        .where((f) => f.endsWith('.gz') && !seen.contains(f.split('.').first)).toList();
    require(orphans.isEmpty && m['cleanupPending'] == false,'CLEANUP',orphans);
    event('verified',{'segments':seen.length,'baseBytes':base,'deltaBytes':deltas});
  }

  void corruptFixture() {
    begin('INJECT');
    final pointer = head('dart');
    final id = decode(pointer.readAsBytesSync())['tip'] as String;
    final target = segment(pointer,id);
    final bytes = target.readAsBytesSync();
    require(sha256.convert(bytes).toString() == id,'HASH',id);
    bytes[bytes.length ~/ 2] ^= 1;
    target.writeAsBytesSync(bytes,flush:true);
    event('corrupted',{'id':id});
  }

  void budgets() {
    begin('BUDGET');
    final peak = ProcessInfo.maxRss;
    final stats = <String,_Json>{};
    for (final e in samples.entries) {
      final sorted = e.value..sort();
      int rank(int percent) => sorted[(sorted.length*percent-1) ~/ 100];
      stats[e.key] = {'n':sorted.length,'p50Us':rank(50),'p95Us':rank(95),
        'p99Us':rank(99),'maxUs':sorted.last};
    }
    event('summary',{'peakRssBytes':peak,'latency':stats,'metrics':metrics});
    stdout.writeln('$phase peak RSS ${(peak/1048576).toStringAsFixed(1)} MiB, $stats');
    final budget = options['p95-ms'] as int?;
    if (budget != null) {
      for (final e in stats.entries) {
        require(e.value['p95Us'] <= budget*1000,'P95','${e.key} ${e.value} limit=$budget ms');
      }
    }
    final rss = options['rss-mib'] as int?;
    if (rss != null) require(peak <= rss*1048576,'RSS','$peak bytes exceeds $rss MiB');
  }

  Future<void> run() async {
    final home = Directory('${options["box"]}/home').absolute.path;
    require(Platform.environment['HOME'] == home &&
        Platform.environment['USERPROFILE'] == home,'HOME',home);
    if (phase == 'recover') corruptFixture();
    begin('OPEN');
    await settle();
    final warm = phase != 'cold' && phase != 'recover';
    coverage(warm:warm);
    if (phase == 'recover') {
      final count = options['dartCount'];
      require(status.contains('Cache: restored') && status.contains('parsed 0,') &&
          status.contains('$count/$count files, $count refreshed') &&
          status.contains('cache saved, reused at startup: 0,'),'RECOVER',status);
    }
    if (phase == 'replay') {
      for (final name in stores) {
        final m = metrics[name];
        require(m['segments'] > 1 && m['windowUs']['replay']['n'] > 0,'REPLAY','$name $m');
      }
    }
    begin('ORACLE');
    final method = ['restart','recover','reopen'].contains(phase) ? 'readB' : 'readA';
    await edges(method,phase == 'replay' ? 'String' : 'int');
    await location(method == 'readB');
    await foreignEdges(phase != 'cold' && phase != 'warm');
    begin('READERS');
    await batch(method);
    if (phase == 'warm') await mutate();
    if (phase == 'replay') await churn();
    if (phase == 'restart') await rebuild();
    await settle();
    budgets();
    for (final name in stores) {
      verifyChain(name);
    }
    event('PASS');
  }
}
