import 'package:flutter/material.dart';

import '../app/ide_session.dart';
import '../core/opencode/config.dart';
import '../core/opencode/engine.dart';
import '../core/opencode/llm.dart';

/// Global model settings for the built-in agent engine.
class ModelProfilesSettings extends StatefulWidget {
  const ModelProfilesSettings({super.key, required this.session});

  final IdeSession session;

  @override
  State<ModelProfilesSettings> createState() => _ModelProfilesSettingsState();
}

class _ModelProfilesSettingsState extends State<ModelProfilesSettings> {
  final _url = TextEditingController();
  final _compatibleUrl = TextEditingController();
  final _apiKey = TextEditingController();
  final _compatibleModel = TextEditingController();
  var _providerId = 'ollama';
  List<String> _compatibleModels = const [];
  final _timeout = TextEditingController();
  final _temperature = TextEditingController();
  List<String> _models = const [];
  String? _selectedModel;
  final _automatic = <String, bool>{};
  bool get _autoTune => _automatic[_providerId] ?? true;
  var _think = false;
  var _nativeTools = false;
  var _suggestNext = false;
  var _contextTokens = ProviderConfig.defaultContextTokens;
  var _outputTokens = ProviderConfig.defaultOutputTokens;
  String? _error;
  String? _notice;
  var _loading = true;
  var _refreshing = false;

  OpencodeEngine? get _engine {
    final root = widget.session.workspaceRoot;
    if (root == null) return null;
    try {
      return OpencodeEngine.forProject(root.toFilePath());
    } catch (_) {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _url.dispose();
    _compatibleUrl.dispose();
    _apiKey.dispose();
    _compatibleModel.dispose();
    _timeout.dispose();
    _temperature.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final engine = _engine;
      if (engine == null) {
        throw const OpencodeException('Open a project folder first.');
      }
      final config = await OpencodeConfig.loadGlobal();
      if (!mounted) return;
      final ollama = config.providers['ollama'];
      _url.text = ollama?.baseURL ?? 'http://127.0.0.1:11434';
      _automatic['ollama'] = ollama?.autoTune ?? true;
      _automatic['litellm'] = config.providers['litellm']?.autoTune ?? true;
      _think = ollama?.think ?? false;
      _contextTokens =
          ollama?.contextTokens ?? ProviderConfig.defaultContextTokens;
      _outputTokens =
          ollama?.outputTokens ?? ProviderConfig.defaultOutputTokens;
      _timeout.text =
          '${ollama?.timeoutSeconds ?? ProviderConfig.defaultTimeoutSeconds}';
      _temperature.text = ollama?.temperature?.toString() ?? '';
      _nativeTools = config.nativeTools;
      _suggestNext = config.suggestNext;
      final selected = config.selectedModel;
      if (selected != null && selected.startsWith('ollama/')) {
        _selectedModel = selected.substring('ollama/'.length);
      }
      final compatible = config.providers['litellm'];
      _compatibleUrl.text = compatible?.baseURL ?? '';
      _apiKey.text = compatible?.apiKey ?? '';
      _compatibleModel.text = compatible?.models.firstOrNull ?? '';
      if (selected != null && selected.startsWith('litellm/')) {
        _providerId = 'litellm';
        _compatibleModel.text = selected.substring('litellm/'.length);
      } else {
        await _refreshModels(silent: true);
      }
    } on OpencodeException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// Fetch the model list from the URL currently in the field, so the user
  /// can type a server address and pick from its models before saving.
  Future<void> _refreshModels({bool silent = false}) async {
    if (!silent) setState(() => _refreshing = true);
    final discovered = await OpencodeConfig.discoverOllamaModels(
      ProviderConfig(id: 'ollama', type: 'ollama', baseURL: _url.text.trim()),
    );
    if (!mounted) return;
    setState(() {
      _refreshing = false;
      _models = [
        if (_selectedModel != null && !discovered.contains(_selectedModel))
          _selectedModel!,
        ...discovered,
      ];
      if (_selectedModel == null && discovered.isNotEmpty) {
        _selectedModel = discovered.first;
      }
      _notice = discovered.isEmpty && !silent
          ? 'No models found at ${_url.text.trim()}. Is Ollama running there?'
          : null;
    });
  }

  ProviderConfig? _compatibleProvider() {
    final url = _compatibleUrl.text.trim();
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      setState(
        () => _notice = 'Enter a valid Base URL, including /v1 if required.',
      );
      return null;
    }
    final key = _apiKey.text.trim();
    if (key.isEmpty || RegExp(r'\s').hasMatch(key)) {
      setState(() => _notice = 'Enter an API key without spaces.');
      return null;
    }
    final model = _compatibleModel.text.trim();
    return ProviderConfig(
      id: 'litellm',
      autoTune: _autoTune,
      type: 'openai-compatible',
      baseURL: url,
      apiKey: key,
      models: [if (model.isNotEmpty) model],
    );
  }

  Future<void> _refreshCompatibleModels() async {
    final provider = _compatibleProvider();
    if (provider == null) return;
    setState(() => _refreshing = true);
    final models = await OpencodeConfig.discoverCompatibleModels(provider);
    if (!mounted) return;
    setState(() {
      _refreshing = false;
      if (_compatibleUrl.text.trim() != provider.baseURL ||
          _apiKey.text.trim() != provider.apiKey) {
        return;
      }
      _compatibleModels = models;
      if (_compatibleModel.text.trim().isEmpty && models.isNotEmpty) {
        _compatibleModel.text = models.first;
      }
      _notice = models.isEmpty
          ? 'Could not list models. Check the URL and key or enter a model ID manually.'
          : null;
    });
  }

  Future<void> _save() async {
    final engine = _engine;
    if (engine == null) return;
    if (_providerId == 'litellm') {
      final provider = _compatibleProvider();
      if (provider == null) return;
      final model = provider.models.firstOrNull;
      if (model == null) {
        setState(() => _notice = 'Fetch models or enter a model ID.');
        return;
      }
      final config = await OpencodeConfig.loadGlobal();
      config.providers[provider.id] = provider;
      config.selectedModel = '${provider.id}/$model';
      config.nativeTools = _nativeTools;
      config.suggestNext = _suggestNext;
      try {
        await engine.saveConfig(config, global: true);
        widget.session.notifyAgentCatalogChanged();
        if (mounted) setState(() => _notice = 'Saved globally for LiteLLM.');
      } catch (_) {
        if (mounted) setState(() => _notice = 'Could not save settings.');
      }
      return;
    }
    final timeout = int.tryParse(_timeout.text.trim());
    if (timeout == null || timeout < 1 || timeout > 3600) {
      setState(() => _notice = 'Enter a timeout from 1 to 3600 seconds.');
      return;
    }
    final temperatureText = _temperature.text.trim().replaceAll(',', '.');
    final temperature = double.tryParse(temperatureText);
    if (temperatureText.isNotEmpty &&
        (temperature == null ||
            !temperature.isFinite ||
            temperature < 0 ||
            temperature > 2)) {
      setState(
        () => _notice = 'Enter a temperature from 0 to 2 or leave it blank.',
      );
      return;
    }
    final config = await OpencodeConfig.loadGlobal();
    config.providers['ollama'] = ProviderConfig(
      id: 'ollama',
      type: 'ollama',
      baseURL: _url.text.trim(),
      think: _think,
      autoTune: _autoTune,
      contextTokens: _contextTokens,
      outputTokens: _outputTokens,
      timeoutSeconds: timeout,
      temperature: temperature,
    );
    final model = _selectedModel;
    config.selectedModel = model == null ? null : 'ollama/$model';
    config.nativeTools = _nativeTools;
    config.suggestNext = _suggestNext;
    try {
      await engine.saveConfig(config, global: true);
      widget.session.notifyAgentCatalogChanged();
    } catch (error) {
      if (mounted) setState(() => _notice = 'Could not save settings. $error');
      return;
    }
    if (!mounted) return;
    setState(
      () => _notice = model == null
          ? 'Saved globally. No model selected — pick one above.'
          : 'Saved globally for ollama/$model.',
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(_error!),
            const SizedBox(height: 12),
            TextButton(onPressed: _load, child: const Text('Retry')),
          ],
        ),
      );
    }
    return ListView(
      primary: false,
      physics: const NeverScrollableScrollPhysics(),
      shrinkWrap: true,
      padding: const EdgeInsets.all(12),
      children: [
        DropdownButtonFormField<String>(
          isExpanded: true,
          initialValue: _providerId,
          decoration: const InputDecoration(labelText: 'Agent provider'),
          items: const [
            DropdownMenuItem(value: 'ollama', child: Text('Ollama')),
            DropdownMenuItem(
              value: 'litellm',
              child: Text('LiteLLM / OpenAI-compatible'),
            ),
          ],
          onChanged: _refreshing
              ? null
              : (value) => setState(() {
                  _providerId = value!;
                  _notice = null;
                }),
        ),
        const SizedBox(height: 12),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('Automatic model settings'),
          subtitle: const Text(
            'Detect tool support, context and reasoning. Use saved settings if metadata is unavailable.',
          ),
          value: _autoTune,
          onChanged: (v) => setState(() => _automatic[_providerId] = v),
        ),
        if (_providerId == 'litellm') ...[
          TextField(
            controller: _compatibleUrl,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'Base URL',
              hintText: 'https://gateway.example/v1',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _apiKey,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(labelText: 'API key'),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _compatibleModel,
            decoration: const InputDecoration(labelText: 'Model ID'),
          ),
          if (_compatibleModels.isNotEmpty)
            DropdownButton<String>(
              hint: const Text('Choose a discovered model'),
              isExpanded: true,
              items: [
                for (final model in _compatibleModels)
                  DropdownMenuItem(value: model, child: Text(model)),
              ],
              onChanged: (value) => _compatibleModel.text = value!,
            ),
          TextButton(
            onPressed: _refreshing ? null : _refreshCompatibleModels,
            child: Text(_refreshing ? 'Fetching models…' : 'Fetch models'),
          ),
        ] else ...[
          TextField(
            controller: _url,
            decoration: InputDecoration(
              labelText: 'Ollama server URL',
              hintText: 'http://192.168.0.84:11434',
              isDense: true,
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                tooltip: 'Fetch models from this server',
                onPressed: _refreshing ? null : _refreshModels,
                icon: _refreshing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh, size: 18),
              ),
            ),
            onSubmitted: (_) => _refreshModels(),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            key: ValueKey('ollama-model-${_models.join('|')}-$_selectedModel'),
            isExpanded: true,
            initialValue: _models.contains(_selectedModel)
                ? _selectedModel
                : null,
            decoration: const InputDecoration(
              labelText: 'Model',
              isDense: true,
              border: OutlineInputBorder(),
            ),
            items: [
              for (final model in _models)
                DropdownMenuItem(value: model, child: Text(model)),
            ],
            onChanged: (value) => setState(() => _selectedModel = value),
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(
              _autoTune ? 'Fallback reasoning (think)' : 'Reasoning (think)',
            ),
            subtitle: const Text(
              'Turn off reasoning on models that support this switch.',
            ),
            value: _think,
            onChanged: (value) => setState(() => _think = value),
          ),
          DropdownButtonFormField<int>(
            initialValue: _contextTokens,
            decoration: InputDecoration(
              labelText: _autoTune
                  ? 'Maximum context window'
                  : 'Context window',
            ),
            items: [
              for (final tokens in ProviderConfig.contextChoices)
                DropdownMenuItem(
                  value: tokens,
                  child: Text('${tokens ~/ 1024}K'),
                ),
            ],
            onChanged: (value) => setState(() => _contextTokens = value!),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<int>(
            initialValue: _outputTokens,
            decoration: const InputDecoration(
              labelText: 'Maximum output tokens',
            ),
            items: [
              for (final tokens in ProviderConfig.outputChoices)
                DropdownMenuItem(value: tokens, child: Text('$tokens')),
            ],
            onChanged: (value) => setState(() => _outputTokens = value!),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _timeout,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: 'Response timeout (seconds)',
              helperText: 'Time to first response or between stream chunks.',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _temperature,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: 'Temperature',
              hintText: 'Model default',
            ),
          ),
          const SizedBox(height: 8),
        ],
        CheckboxListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text(Localizations.localeOf(context).languageCode == 'ru'
              ? 'Предлагать следующий шаг'
              : 'Suggest a next step'),
          subtitle: Text(Localizations.localeOf(context).languageCode == 'ru'
              ? 'После выполнения задачи отправить модели один дополнительный запрос. Предложение можно отредактировать.'
              : 'One extra model request after a successful task. Review the suggestion before sending.'),
          value: _suggestNext,
          onChanged: (value) => setState(() => _suggestNext = value ?? false),
        ),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('Codex-style native tools'),
          subtitle: const Text(
            'Native tool calls and compacted history. Leave off if the model prints tool JSON as text.',
          ),
          value: _nativeTools,
          onChanged: (value) => setState(() => _nativeTools = value),
        ),
        Row(
          children: [
            FilledButton.icon(
              onPressed: _save,
              icon: const Icon(Icons.save_outlined, size: 18),
              label: const Text('Save'),
            ),
            const SizedBox(width: 12),
            if (_notice != null)
              Expanded(
                child: Text(
                  _notice!,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ],
        ),
        const Divider(height: 32),
        Text(
          'Saved to your global settings and '
          'applies to every project. A .tamtoot/opencode.json inside a '
          'project overrides it. API keys are stored in the global settings file.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}
