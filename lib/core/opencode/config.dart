import 'dart:convert';
import 'dart:io';

import 'llm.dart';

/// Engine configuration, ported from opencode's provider resolution
/// (packages/core/src/config + provider registry). Persisted per project in
/// `.tamtoot/opencode.json`:
///
/// ```json
/// {
///   "model": "ollama/qwen3:14b",
///   "providers": {
///     "ollama": {"type": "ollama", "baseURL": "http://127.0.0.1:11434", "think": false},
///     "corp": {"type": "openai-compatible", "baseURL": "https://…/v1",
///              "apiKey": "…", "models": ["qwen3-coder"]}
///   }
/// }
/// ```
///
/// `think` defaults to `false` for Ollama — the configuration validated with
/// Qwen3 coding sessions (native tools, no reasoning field). Set it to `true`
/// to enable reasoning manually.

class OpencodeConfig {
  OpencodeConfig({
    this.selectedModel,
    Map<String, ProviderConfig>? providers,
    this.nativeTools = false,
    this.suggestNext = false,
  }) : providers = providers ?? _defaultProviders();

  /// `providerID/modelID`, e.g. `ollama/qwen3:14b`.
  String? selectedModel;
  final Map<String, ProviderConfig> providers;

  /// Codex-style loop: native tool calls only, compacted tool history.
  bool nativeTools;
  bool suggestNext;

  static Map<String, ProviderConfig> _defaultProviders() => {
    'ollama': ProviderConfig(
      id: 'ollama',
      type: 'ollama',
      baseURL: 'http://127.0.0.1:11434',
      think: false,
      autoTune: true,
    ),
  };

  static File _file(String root) => File(
    '$root${Platform.pathSeparator}.tamtoot${Platform.pathSeparator}opencode.json',
  );

  /// User-global config, the port of opencode's global
  /// `~/.config/opencode/opencode.json`. The project file overrides it.
  static Future<Directory> Function()? settingsDirectory;

  static Future<File> _globalFile() async {
    final resolve = settingsDirectory;
    final home = resolve == null
        ? Platform.environment['HOME'] ?? Platform.environment['USERPROFILE']
        : (await resolve()).path;
    if (home == null || !Directory(home).isAbsolute) {
      throw const FileSystemException(
        'No writable settings directory configured',
      );
    }
    return _file(home);
  }

  static OpencodeConfig? _parse(Map<dynamic, dynamic> data) {
    final providers = <String, ProviderConfig>{};
    final rawProviders = data['providers'];
    if (rawProviders is Map) {
      for (final entry in rawProviders.entries) {
        if (entry.value is Map) {
          providers['${entry.key}'] = ProviderConfig.fromJson(
            '${entry.key}',
            Map<String, dynamic>.from(entry.value as Map),
          );
        }
      }
    }
    return OpencodeConfig(
      selectedModel: data['model'] as String?,
      providers: providers,
      suggestNext: data['suggestNext'] == true,
      nativeTools: data['nativeTools'] == true,
    );
  }

  static Future<OpencodeConfig?> _loadFile(File file) async {
    if (!file.existsSync()) return null;
    try {
      final data = jsonDecode(await file.readAsString());
      if (data is! Map) return null;
      return _parse(data);
    } catch (_) {
      return null;
    }
  }

  static Future<bool?> _nativeToolsFlag(File file) async {
    if (!file.existsSync()) return null;
    try {
      final data = jsonDecode(await file.readAsString());
      if (data is Map && data.containsKey('nativeTools')) {
        return data['nativeTools'] == true;
      }
    } catch (_) {}
    return null;
  }

  static Future<OpencodeConfig> loadGlobal() async =>
      await _loadFile(await _globalFile()) ?? OpencodeConfig();

  static Future<List<String>> discoverCompatibleModels(
    ProviderConfig provider,
  ) async {
    const timeout = Duration(seconds: 5);
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client
          .getUrl(provider.compatibleEndpoint('models'))
          .timeout(timeout);
      request.followRedirects = false;
      final key = provider.apiKey;
      if (key != null && key.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      }
      final response = await request.close().timeout(timeout);
      if (response.statusCode != 200) return const [];
      final body = await utf8.decoder
          .bind(response.timeout(timeout))
          .join()
          .timeout(timeout);
      final data = jsonDecode(body);
      final models = data is Map ? data['data'] : null;
      if (models is! List) return const [];
      return {
        for (final model in models)
          if (model is Map &&
              model['id'] is String &&
              (model['id'] as String).isNotEmpty)
            model['id'] as String,
      }.toList();
    } catch (_) {
      return const [];
    } finally {
      client.close(force: true);
    }
  }

  /// Load the global config, then overlay the project config on top:
  /// project providers replace global ones per key, a project `model` wins.
  /// Ported from opencode's global + project config layering.
  static Future<OpencodeConfig> load(String root) async {
    final globalFile = await _globalFile();
    final projectFile = _file(root);
    final global = await _loadFile(globalFile);
    final project = await _loadFile(projectFile);
    final providers = <String, ProviderConfig>{
      ...?global?.providers,
      ...?project?.providers,
    };
    // The local Ollama provider always exists, mirroring opencode's
    // "Ollama works out of the box" behaviour.
    providers.putIfAbsent('ollama', () => _defaultProviders()['ollama']!);
    return OpencodeConfig(
      selectedModel: project?.selectedModel ?? global?.selectedModel,
      providers: providers,
      suggestNext: global?.suggestNext ?? false,
      nativeTools:
          await _nativeToolsFlag(projectFile) ??
          await _nativeToolsFlag(globalFile) ??
          false,
    );
  }

  Future<void> save(String root) => _write(_file(root));

  Future<void> saveGlobal() async => _write(await _globalFile());

  Future<void> _write(File file) async {
    await file.parent.create(recursive: true);
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        if (selectedModel != null) 'model': selectedModel,
        'nativeTools': nativeTools,
        'suggestNext': suggestNext,
        'providers': {
          for (final entry in providers.entries)
            entry.key: {
              'type': entry.value.type,
              'autoTune': entry.value.autoTune,
              'baseURL': entry.value.baseURL,
              if (entry.value.apiKey != null) 'apiKey': entry.value.apiKey,
              if (entry.value.think != null) 'think': entry.value.think,
              if (entry.value.type == 'ollama') ...{
                'num_ctx': entry.value.contextTokens,
                'num_predict': entry.value.outputTokens,
                'timeoutSeconds': entry.value.timeoutSeconds,
                if (entry.value.temperature != null)
                  'temperature': entry.value.temperature,
              },
              if (entry.value.models.isNotEmpty) 'models': entry.value.models,
            },
        },
      }),
    );
  }

  /// Resolve the model to run: the configured selection, or the first
  /// discovered Ollama model, mirroring opencode's default-model fallback.
  Future<({ProviderConfig provider, String model})?> resolveModel() async {
    final selected = selectedModel;
    if (selected != null && selected.contains('/')) {
      final slash = selected.indexOf('/');
      final provider = providers[selected.substring(0, slash)];
      if (provider != null) {
        return (provider: provider, model: selected.substring(slash + 1));
      }
    }
    final discovered = await discoverOllamaModels(providers['ollama']);
    if (discovered.isNotEmpty) {
      return (provider: providers['ollama']!, model: discovered.first);
    }
    for (final provider in providers.values) {
      if (provider.models.isNotEmpty) {
        return (provider: provider, model: provider.models.first);
      }
    }
    return null;
  }

  /// Live model discovery for Ollama (`GET /api/tags`), ported from
  /// opencode's provider model listing.
  static Future<List<String>> discoverOllamaModels(
    ProviderConfig? provider,
  ) async {
    if (provider == null) return const [];
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final base = Uri.parse(provider.baseURL);
      final request = await client
          .getUrl(base.resolve('/api/tags'))
          .timeout(const Duration(seconds: 3));
      final response = await request.close().timeout(
        const Duration(seconds: 3),
      );
      if (response.statusCode != 200) return const [];
      final data = jsonDecode(await utf8.decoder.bind(response).join());
      final models = data is Map ? data['models'] : null;
      if (models is! List) return const [];
      return [
        for (final model in models)
          if (model is Map && model['name'] is String) model['name'] as String,
      ];
    } catch (_) {
      return const [];
    } finally {
      client.close(force: true);
    }
  }
}
