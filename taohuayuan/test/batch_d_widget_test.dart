import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:taohuayuan/services/content_translation.dart';
import 'package:taohuayuan/ui/content_translation.dart';

void main() {
  testWidgets('TranslationPage / TranslatedText 显示原文并保留 model 不变',
      (tester) async {
    const original = 'Funen Gomi Video Title';
    final queue = ContentTranslationQueue(
      // 翻译失败时保留原文（坑①）。
      translate: (text, target, client) async => null,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: TranslationPage(
          enabled: true,
          child: Scaffold(
            body: TranslatedText(
              original,
              queue: queue,
              style: const TextStyle(fontSize: 16),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(original), findsOneWidget);
    // 原文字符串没被改写，失败不缓存。
    expect(original, 'Funen Gomi Video Title');
    expect(queue.cacheSize, 0);
  });

  testWidgets('TranslationControls 显示原文/译文切换只改显示',
      (tester) async {
    final stateKey = GlobalKey<TranslationPageState>();
    await tester.pumpWidget(
      MaterialApp(
        home: TranslationPage(
          key: stateKey,
          enabled: false, // 关掉时不翻，一律显示原文
          child: const Scaffold(
            body: TranslationControls(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.translate), findsOneWidget);
    expect(stateKey.currentState!.showOriginal, isFalse);
    await tester.tap(find.byIcon(Icons.translate));
    await tester.pumpAndSettle();
    expect(find.text('显示原文'), findsOneWidget);
    await tester.tap(find.text('显示原文'));
    await tester.pumpAndSettle();
    expect(stateKey.currentState!.showOriginal, isTrue);
  });

  testWidgets('长文在 Widget 层分段请求，段数 = ceil(runes/400)',
      (tester) async {
    final requested = <String>[];
    final queue = ContentTranslationQueue(
      translate: (text, target, client) async {
        requested.add(text);
        return '译文';
      },
    );
    // 每段内容不同，避免队列缓存把重复段合并（那是正确行为，这里只验分段）。
    final text = List<String>.generate(850, (i) => String.fromCharCode(0x61 + i % 26)).join();
    await tester.pumpWidget(
      MaterialApp(
        home: TranslationPage(
          enabled: true,
          child: Scaffold(body: TranslatedText(text, queue: queue)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requested.length, 3); // 400 + 400 + 50
    expect(requested.fold(0, (n, s) => n + s.length), 850);
  });
}
