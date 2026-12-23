import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:path_provider/path_provider.dart';
import '../core/opencode/tools.dart' show configureGraphStorage;
import '../core/opencode/config.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../core/themes/ide_theme.dart';
import '../languages/language_registry.dart';
import '../languages/package_service.dart';
import '../platform/git_service.dart';
import '../platform/platform_services.dart';
import '../workspace/documents/document_service.dart';
import 'ide_session.dart';

Future<IdeSession> bootstrap() async {
  if (!kIsWeb && const {TargetPlatform.android,TargetPlatform.iOS}.contains(defaultTargetPlatform)) {
    if (defaultTargetPlatform == TargetPlatform.android) {
      OpencodeConfig.settingsDirectory = getApplicationSupportDirectory;
    }
    try {
      configureGraphStorage((await getApplicationCacheDirectory()).path);
    } catch (_) {
      // The app can still start with memory-only indexing.
    }
  }
  final files = PlatformFiles();
  final session = IdeSession(
    store: PreferenceStore(await SharedPreferences.getInstance()),
    documents: DocumentService(files, files),
    git: createGitService(),
  );
  for (final id in ['night', 'day']) {
    final theme = IdeTheme.parse(
      await rootBundle.loadString('assets/themes/$id.json'),
    );
    session.themes[theme.id] = theme;
  }
  for (final id in bundledLanguageIds) {
    try {
      final base = 'assets/languages/$id';
      session.languages.register(
        LanguagePackageLoader().load(
          await rootBundle.loadString('$base/language.json'),
          await rootBundle.loadString('$base/syntax.json'),
          snippets: await rootBundle.loadString('$base/snippets.json'),
        ),
      );
    } catch (e) {
      session.log('Language $id: $e', error: true);
    }
  }
  await PackageService(
    session.store,
    session.languages,
  ).restore((error) => session.log('Package restore: $error', error: true));
  await session.restore();
  return session;
}
