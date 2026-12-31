part of 'tools.dart';

class _CacheMetrics {
  static const _window = 32;
  final samples = <String,List<int>>{
    for (final name in ['restore','replay','delta','full','compact']) name: [],
  };
  int readPressure = 0, writePressure = 0;
  int pending = 0, saveErrors = 0, compactFailures = 0;

  // A slow restore takes precedence over reducing write amplification.
  int get percent => 100 + 10 * (readPressure > 0 ? -readPressure : writePressure);
  int scale(int value) => (value * percent + 99) ~/ 100;

  // Start adjusting on the second consecutive observation outside the band.
  int _adjust(int level, List<int> values, int low, int high) {
    if (values.length < 2) return level;
    final previous = values[values.length - 2];
    if (previous >= high && values.last >= high) return math.min(3,level+1);
    if (previous <= low && values.last <= low) return math.max(0,level-1);
    return level;
  }

  void record(String name, int micros) {
    final values = samples[name]!;
    if (values.length == _window) values.removeAt(0);
    values.add(micros);
    if (name == 'replay') {
      readPressure = _adjust(readPressure,values,20000,50000);
    } else if (name == 'compact') {
      writePressure = _adjust(writePressure,values,60000,150000);
    }
    pending++;
  }

  _RpcMap get report => {
    'percent':percent, 'readPressure':readPressure, 'writePressure':writePressure,
    'profileSaveErrorsThisSession':saveErrors,
    'compactFailuresThisSession':compactFailures,
    'windowUs': {for (final e in samples.entries) e.key: _stats(e.value)},
  };

  _RpcMap _stats(List<int> values) {
    if (values.isEmpty) return {'n':0};
    final sorted = values.toList()..sort();
    return {'n':values.length,'last':values.last,
      'p50':sorted[(sorted.length-1) ~/ 2],
      'p95':sorted[(sorted.length*95-1) ~/ 100]};
  }

  List<int> encode() => utf8.encode(jsonEncode({
    'version':1,'read':readPressure,'write':writePressure,'samples':samples,
  }));

  static _CacheMetrics load(Directory directory, File file) {
    try {
      if (FileSystemEntity.typeSync(directory.path,followLinks:false) !=
          FileSystemEntityType.directory) {
        return _CacheMetrics();
      }
      if (FileSystemEntity.typeSync(file.path,followLinks:false) !=
          FileSystemEntityType.file || file.lengthSync() > 8192) {
        return _CacheMetrics();
      }
      final data = jsonDecode(file.readAsStringSync()) as _RpcMap;
      final result = _CacheMetrics();
      if (data['version'] != 1) throw const FormatException();
      int pressure(String key) {
        final value = data[key] as int;
        if (value < 0 || value > 3) throw const FormatException();
        return value;
      }
      result.readPressure = pressure('read');
      result.writePressure = pressure('write');
      for (final e in result.samples.entries) {
        final values = (data['samples'] as _RpcMap)[e.key] as List;
        if (values.length > _window) throw const FormatException();
        for (final value in values) {
          if (value is! int || value < 0) throw const FormatException();
          e.value.add(value);
        }
      }
      return result;
    } catch (_) {
      // The profile is optional and never controls cache validity.
      return _CacheMetrics();
    }
  }
}
