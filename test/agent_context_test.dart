import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamtoot/core/opencode/context_budget.dart';
import 'package:tamtoot/core/opencode/llm.dart';
import 'package:tamtoot/features/agent_context_meter.dart';

void main() {
  test(
    'old exchanges are removed as units and latest tool evidence stays paired',
    () {
      final history = [
        LlmMessage(role: 'system', text: 'rules'),
        LlmMessage(role: 'user', text: 'old request'),
        LlmMessage(role: 'assistant', text: 'ответ ' * 4000),
        LlmMessage(role: 'user', text: 'recent decision'),
        LlmMessage(role: 'assistant', text: 'recent answer'),
        LlmMessage(role: 'user', text: 'latest'),
        LlmMessage(
          role: 'assistant',
          toolCalls: [
            LlmToolCall(id: 'r', name: 'read', arguments: {'path': 'demo'}),
          ],
        ),
        LlmMessage(
          role: 'tool',
          toolCallId: 'r',
          toolName: 'read',
          text: 'code' * 300,
        ),
        LlmMessage(role: 'user', text: 'synthetic reminder'),
      ];
      final result = ContextBudget(
        8192,
      ).prepare(history, current: 5, tools: [], output: 4096, emergency: false);
      expect(result.messages, [history.first, ...history.skip(3)]);
      expect(result.stats['turns'], 1);
      expect(result.stats['saved'], greaterThan(0));
      expect(history[2].text, hasLength(24000));
    },
  );

  test('tool schema and measured usage affect the next budget', () {
    final budget = ContextBudget(8192);
    final messages = [
      LlmMessage(role: 'system'),
      LlmMessage(role: 'user', text: 'question'),
    ];
    final tools = [
      LlmToolDef(
        name: 'read',
        description: 'file',
        parameters: {'type': 'object'},
      ),
    ];
    final result = budget.prepare(
      messages,
      current: 1,
      tools: tools,
      output: 8000,
      emergency: false,
    );
    expect(result.stats['schemas'], greaterThan(0));
    expect(result.stats['reserve'], 4096);
    final estimate = result.stats['estimate']!;
    budget.observe(estimate * 2, estimate);
    expect(
      budget
          .prepare(
            messages,
            current: 1,
            tools: tools,
            output: 4096,
            emergency: false,
          )
          .stats['estimate'],
      greaterThan(estimate),
    );
    expect(
      budget.pageLimit(7350, 400, 24000),
      lessThan(budget.pageLimit(500, 100, 24000)),
    );
  });

  testWidgets(
    'phone context sheet distinguishes estimates from provider usage',
    (tester) async {
      tester.view.physicalSize = const Size(320, 480);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const stats = {
        'limit': 8192,
        'estimate': 2048,
        'saved': 300,
        'firstMs': 112,
      };
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                AgentContextMeter(stats),
                AgentContextMeter({...stats, 'input': 4096, 'output': 40}),
              ],
            ),
          ),
        ),
      );
      expect(find.text('≈25%'), findsOneWidget);
      await tester.tap(find.text('50%'));
      await tester.pumpAndSettle();
      expect(find.text('4096 / 8192'), findsOneWidget);
      expect(find.text('40'), findsOneWidget);
      expect(find.text('112 ms'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
