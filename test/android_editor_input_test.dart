import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/editor/rendering/code_painter.dart';
import 'package:tamtoot/editor/widgets/code_editor.dart';

import 'support.dart';

void main() {
  testWidgets(
    'Android editor hides idle bars and respects keyboard dismissal',
    (tester) async {
      addTearDown(tester.view.resetViewInsets);
      final session = await testSession();
      final doc = session.documents.create(
        'demo.dart',
        'void main() {\n  print(1);\n}',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CodeEditor(controller: doc.editor, session: session),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final editor = find.byType(CodeEditor);
      final bar = find.byTooltip('Скрыть клавиатуру');
      CodePainter painter() => tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((w) => w.painter)
          .whereType<CodePainter>()
          .single;
      expect(painter().highlightLine, isFalse);
      final scrollbars = tester.widgetList<Scrollbar>(
        find.descendant(of: editor, matching: find.byType(Scrollbar)),
      );
      expect(scrollbars, hasLength(2));
      expect(scrollbars.every((s) => s.thumbVisibility == false), isTrue);
      await tester.tapAt(tester.getTopLeft(editor) + const Offset(20, 10));
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.tap(editor);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isTrue);
      expect(bar, findsNothing);
      tester.view.viewInsets = const FakeViewPadding(bottom: 360);
      await tester.pumpAndSettle();
      expect(bar, findsOneWidget);
      expect(painter().highlightLine, isTrue);
      tester.view.resetViewInsets();
      tester.testTextInput.log.clear();
      tester.testTextInput.closeConnection();
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(painter().highlightLine, isFalse);
      expect(
        tester.testTextInput.log.any((m) => m.method == 'TextInput.show'),
        isFalse,
      );
      await tester.tap(editor);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(
        tester.testTextInput.log.any((m) => m.method == 'TextInput.show'),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(session.dispose);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
