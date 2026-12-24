import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/core/opencode/config.dart';
import 'package:tamtoot/features/dialogs.dart';

import 'support.dart';

void main() {
  for (final width in [460.0, 1100.0]) {
    testWidgets('Agents scrolls to the bottom at width $width', (tester) async {
      final session = await testSession();
      final previous = OpencodeConfig.settingsDirectory;
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('settings-scroll-'),
      ))!;
      addTearDown(() async {
        OpencodeConfig.settingsDirectory = previous;
        await root.delete(recursive: true);
        await tester.binding.setSurfaceSize(null);
      });
      OpencodeConfig.settingsDirectory = () async => root;
      session.workspaceRoot = root.uri;
      await tester.runAsync(() async {
        await OpencodeConfig(selectedModel: 'litellm/test').saveGlobal();
      });
      await tester.binding.setSurfaceSize(Size(width, 480));
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            home: SettingsDialog(session: session, initialSection: 'agents'),
          ),
        );
        final ready = find.textContaining('Saved to your global settings');
        final timeout = Stopwatch()..start();
        while (ready.evaluate().isEmpty && timeout.elapsed.inSeconds < 5) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
        expect(ready, findsOneWidget);
      });
      await tester.pumpAndSettle();
      final pane = find.byKey(const ValueKey('settings-content-agents'));
      final scroll = tester.widget<SingleChildScrollView>(
        find
            .descendant(of: pane, matching: find.byType(SingleChildScrollView))
            .first,
      );
      final position = scroll.controller!.position;
      expect(position.maxScrollExtent, greaterThan(0));
      await tester.drag(pane, const Offset(0, -1200));
      await tester.pumpAndSettle();
      expect(position.pixels, closeTo(position.maxScrollExtent, 1));
      expect(
        find.textContaining('Saved to your global settings').hitTestable(),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(session.dispose);
    });
  }
}
