// Opt-in integration workload. See docs/mcp-test-plan.md, section 26.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:tamtoot/core/opencode/tools.dart';

part 'graph_load/worker.dart';

typedef _Json = Map<String,dynamic>;
const _profiles = {
  'smoke': (files:64, padding:128, rounds:4, clients:2),
  'large': (files:2000, padding:4096, rounds:24, clients:4),
  'limit': (files:6000, padding:5000, rounds:24, clients:8),
  'soak': (files:2000, padding:4096, rounds:32, clients:8),
};

String _api(bool text) {
  final read = text ? 'String readA() => "ok";' : 'int readA() => 1;';
  return 'class LoadApi {\n$read\nint readB() => 2;\n}\n';
}
String _client(String method) => "import 'api.dart';\n"
    'class LoadClient {\n  Object fetch(LoadApi api) => api.$method();\n}\n';

void _generate(Directory project, _Json options) {
  final profile = _profiles[options['profile']]!;
  final providers = (options['providers'] as List).cast<String>();
  final padding = 'x' * profile.padding;
  void put(String path, String data) {
    final file = File('${project.path}/$path');
    file.parent.createSync(recursive:true);
    file.writeAsStringSync(data);
  }
  put('api.dart',_api(false));
  put('client.dart',_client('readA'));
  put('entry.dart',"""import 'api.dart';
import 'client.dart';
class LoadEntry {
  Object run(LoadClient client, LoadApi api) => client.fetch(api);
}
""");
  final group = profile.files ~/ (providers.length + 1);
  final dartCount = profile.files - group * providers.length;
  options['dartCount'] = dartCount;
  options['group'] = group;
  for (var i = 3; i < dartCount; i++) {
    put('lib/m${i ~/ 100}/unit$i.dart','// $padding\nclass Node$i {\n'
        '  int leaf$i() => $i;\n  int run$i() => leaf$i();\n}\n');
  }
  for (final name in providers) {
    final cs = name == 'csharp';
    if (cs) {
      put('Directory.Build.props','<Project><PropertyGroup>'
          '<BaseIntermediateOutputPath>build/obj/</BaseIntermediateOutputPath>'
          '<BaseOutputPath>build/bin/</BaseOutputPath></PropertyGroup></Project>');
      put('Load.csproj','<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup>'
          '<TargetFramework>net8.0</TargetFramework></PropertyGroup></Project>');
    } else {
      put('tsconfig.json','{"compilerOptions":{"allowJs":true,"checkJs":true,'
          '"noEmit":true},"include":["scripts/**/*"]}');
    }
    for (var i = 0; i < group; i++) {
      final path = cs ? 'managed/Managed$i.cs' : 'scripts/Script$i.${i.isEven ? "ts" : "js"}';
      put(path,'// $padding\n${_foreign(cs,i,false)}');
    }
  }
}

String _foreign(bool cs,int i,bool edited) {
  final method = edited ? 'alternate' : 'value';
  return cs
      ? 'public class Managed$i {\n public int value() { return 1; }\n'
        ' public int alternate() { return 2; }\n public int use() { return this.$method(); }\n}\n'
      : 'export class Script$i {\n value() { return 1; }\n'
        ' alternate() { return 2; }\n use() { return this.$method(); }\n}\n';
}

Future<void> main(List<String> args) async {
  if (args.length == 1 && args.single == '--child') {
    await _child();
    return;
  }
  final options = <String,dynamic>{'profile':'smoke','minutes':30};
  _Json servers = {};
  for (final arg in args) {
    final split = arg.indexOf('=');
    if (!arg.startsWith('--') || split < 3) throw ArgumentError(arg);
    final key = arg.substring(2,split);
    final value = arg.substring(split+1);
    if (key == 'profile' && _profiles.containsKey(value)) {
      options[key] = value;
    } else if (['p95-ms','rss-mib','minutes'].contains(key) && (int.tryParse(value) ?? 0) > 0) {
      options[key] = int.parse(value);
    } else if (key == 'servers') {
      servers = jsonDecode(File(value).readAsStringSync()) as _Json;
      if (servers.isEmpty || servers.entries.any((e) =>
          !['typescript','csharp'].contains(e.key) || e.value is! Map ||
          e.value['command'] is! String || e.value['disabled'] == true)) {
        throw ArgumentError('Expected enabled typescript and/or csharp server options');
      }
    } else {
      throw ArgumentError('Unknown option or invalid value: $arg');
    }
  }
  options['providers'] = servers.keys.toList();
  final run = Directory('build/graph-load').absolute..createSync(recursive:true);
  final report = run.createTempSync('run-');
  final box = Directory.systemTemp.createTempSync('tamtoot-load-').absolute;
  final project = Directory('${box.path}/project')..createSync();
  final home = Directory('${box.path}/home')..createSync();
  stdout.writeln('Report: ${report.path}\nSandbox: ${box.path}');
  _generate(project,options);
  if (servers.isNotEmpty) {
    final config = File('${home.path}/.tamtoot/lsp.json');
    config.parent.createSync(recursive:true);
    config.writeAsStringSync(jsonEncode({'projects':{project.path:servers}}));
  }
  File('${report.path}/run.json').writeAsStringSync(jsonEncode({
    ...options,'sdk':Platform.version,'os':Platform.operatingSystem,
    'cores':Platform.numberOfProcessors,'sandbox':box.path,
  }));
  for (final phase in ['cold','warm','replay','restart','recover','reopen']) {
    final process = await Process.start(Platform.resolvedExecutable,
        [Platform.script.toFilePath(),'--child'],environment:{
      'HOME':home.path,'USERPROFILE':home.path,
      'TAMTOOT_LOAD':jsonEncode({...options,'phase':phase,'report':report.path,'box':box.path}),
    });
    final streams = Future.wait([
      process.stdout.forEach(stdout.add),
      process.stderr.forEach(stderr.add),
    ]);
    final code = await process.exitCode.timeout(Duration(minutes:options['minutes'] as int),
        onTimeout:() {
      stderr.writeln('TIMEOUT $phase, pid=${process.pid}. Inspect the last JSONL event.');
      process.kill();
      return 124;
    });
    await streams;
    if (code != 0) {
      File('${report.path}/failure.json').writeAsStringSync(jsonEncode({
        'phase':phase,'exitCode':code,'pid':process.pid,'minutes':options['minutes'],
      }));
      stderr.writeln('FAIL $phase ($code). Preserved ${box.path} and ${report.path}');
      exitCode = code;
      return;
    }
  }
  box.deleteSync(recursive:true);
  File('${report.path}/PASS').writeAsStringSync('All six processes exited successfully.\n');
  stdout.writeln('PASS ${report.path}');
}
