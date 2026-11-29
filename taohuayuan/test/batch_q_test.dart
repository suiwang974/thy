import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/adblock_service.dart';
import 'package:taohuayuan/services/browser_page_translator.dart';
import 'package:taohuayuan/services/home_sections.dart';
import 'package:taohuayuan/services/official_player_layout.dart';
import 'package:taohuayuan/services/page_translator.dart';
import 'package:taohuayuan/services/search_service.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/services/web_search.dart';
import 'package:taohuayuan/ui/official_player_page.dart';
import 'package:taohuayuan/ui/profile_screen.dart';

import 'batch_i_player_test.dart' as harness;
import 'support/fake_webview.dart';

class _StubWebSearch implements WebSearchHandler {
  @override
  Future<SourceResult> search(
    Source source,
    String query, {
    int page = 1,
  }) async => SourceResult(sourceId: source.id, sourceName: source.name);
}

void main() {
  late FakeWebViewPlatform web;
  setUp(() {
    web = FakeWebViewPlatform();
    WebViewPlatform.instance = web;
    PageTranslator.resetProviderHealthForTesting();
  });
  tearDown(() {
    AdblockService.instance.setSwitchesForTesting(
      globalEnabled: true,
      disabledVideoSources: {},
    );
    PageTranslator.resetProviderHealthForTesting();
  });

  List<double> topBarOpacities(WidgetTester tester) => tester
      .widgetList<AnimatedOpacity>(
        find.descendant(
          of: find.byType(OfficialPlayerPage),
          matching: find.byType(AnimatedOpacity),
        ),
      )
      .map((w) => w.opacity)
      .toList();

  testWidgets('Q-1 顶栏 3 秒无操作自藏，点屏任意处再出现', (tester) async {
    harness.phone(tester);
    await harness.openOfficial(tester, await harness.store());
    expect(topBarOpacities(tester), [1.0]);
    await tester.pump(const Duration(seconds: 3));
    expect(topBarOpacities(tester), [0.0]);
    await tester.tapAt(const Offset(20, 100));
    await tester.pump();
    expect(topBarOpacities(tester), [1.0]);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    // onPageFinished 排了 20 秒 hasPlayer 检查 + 4 秒二次嗅探（Future.delayed），
    // dispose 拦不住它们，测完要把假时间推过去，别留挂起的 Timer（批 I 同款）。
    await tester.pump(const Duration(seconds: 25));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Q-2 黑屏加载盖先盖住，hasPlayer 报真后揭盖', (tester) async {
    harness.phone(tester);
    await harness.openOfficial(tester, await harness.store());
    expect(find.textContaining('正在打开播放器'), findsOneWidget);
    web.controllers.single.evaluate =
        (js) => js.contains('hasPlayer') ? 'true' : '{}';
    final controller = web.controllers.single;
    controller.delegate!.finished!(controller.url!);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.textContaining('正在打开播放器'), findsNothing);
    expect(
      find.text('没找到视频播放器，正在显示原站页面'),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    // onPageFinished 排了 20 秒 hasPlayer 检查 + 4 秒二次嗅探（Future.delayed），
    // dispose 拦不住它们，测完要把假时间推过去，别留挂起的 Timer（批 I 同款）。
    await tester.pump(const Duration(seconds: 25));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Q-2 10 秒兜底必揭盖，没找到播放器就立横幅', (tester) async {
    harness.phone(tester);
    await harness.openOfficial(tester, await harness.store());
    expect(find.textContaining('正在打开播放器'), findsOneWidget);
    final controller = web.controllers.single;
    controller.delegate!.finished!(controller.url!);
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    await tester.pump();
    expect(find.textContaining('正在打开播放器'), findsNothing);
    expect(
      find.text('没找到视频播放器，正在显示原站页面'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    // onPageFinished 排了 20 秒 hasPlayer 检查 + 4 秒二次嗅探（Future.delayed），
    // dispose 拦不住它们，测完要把假时间推过去，别留挂起的 Timer（批 I 同款）。
    await tester.pump(const Duration(seconds: 25));
    expect(tester.takeException(), isNull);
  });

  test('Q-3 布局脚本只在横屏拉满，含 setLandscape，不改静音/点播', () {
    expect(officialPlayerLayoutJs, contains('data-thy-landscape'));
    expect(officialPlayerLayoutJs, contains('setLandscape'));
    expect(officialPlayerLayoutJs, contains('min-height:100vh'));
    expect(officialPlayerLayoutJs, contains('hasPlayer'));
    expect(officialPlayerLayoutJs, isNot(contains('.muted =')));
    expect(officialPlayerLayoutJs, isNot(contains('.play()')));
  });

  testWidgets('Q-4 摸到 video 才出我们的底栏，位置/时长对得上', (tester) async {
    harness.phone(tester);
    await harness.openOfficial(tester, await harness.store());
    web.controllers.single.evaluate = (js) {
      if (js.contains('hasPlayer')) return 'true';
      if (js.contains('shadowRoot')) {
        return '{"found":true,"duration":120,"currentTime":30,"paused":false}';
      }
      return '{}';
    };
    final controller = web.controllers.single;
    controller.delegate!.finished!(controller.url!);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.byKey(const ValueKey('official-bottom-bar')), findsOneWidget);
    expect(find.text('0:30 / 2:00'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    // onPageFinished 排了 20 秒 hasPlayer 检查 + 4 秒二次嗅探（Future.delayed），
    // dispose 拦不住它们，测完要把假时间推过去，别留挂起的 Timer（批 I 同款）。
    await tester.pump(const Duration(seconds: 25));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Q-4 没 video 就不出底栏，不做假条', (tester) async {
    harness.phone(tester);
    await harness.openOfficial(tester, await harness.store());
    web.controllers.single.evaluate =
        (js) => js.contains('hasPlayer') ? 'true' : '{}';
    final controller = web.controllers.single;
    controller.delegate!.finished!(controller.url!);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.byKey(const ValueKey('official-bottom-bar')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    // onPageFinished 排了 20 秒 hasPlayer 检查 + 4 秒二次嗅探（Future.delayed），
    // dispose 拦不住它们，测完要把假时间推过去，别留挂起的 Timer（批 I 同款）。
    await tester.pump(const Duration(seconds: 25));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Q-4 点播放键跑切换 JS，拖 Slider 跑 seek JS', (tester) async {
    harness.phone(tester);
    await harness.openOfficial(tester, await harness.store());
    // runJavaScriptReturningResult 不进 fake 的 scripts 列表，
    // 用 evaluated 另外记下所有求值过的 JS 再断言。
    final evaluated = <String>[];
    web.controllers.single.evaluate = (js) {
      evaluated.add(js);
      if (js.contains('hasPlayer')) return 'true';
      if (js.contains('shadowRoot')) {
        return '{"found":true,"duration":120,"currentTime":30,"paused":false}';
      }
      return '{}';
    };
    final controller = web.controllers.single;
    controller.delegate!.finished!(controller.url!);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('official-web-play-pause')));
    await tester.pump();
    expect(
      evaluated.any((s) => s.contains('v.pause()')),
      isTrue,
    );
    await tester.drag(
      find.byKey(const ValueKey('official-web-seek')),
      const Offset(100, 0),
    );
    await tester.pump();
    expect(
      controller.scripts.any((s) => s.contains('currentTime =')),
      isTrue,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    // onPageFinished 排了 20 秒 hasPlayer 检查 + 4 秒二次嗅探（Future.delayed），
    // dispose 拦不住它们，测完要把假时间推过去，别留挂起的 Timer（批 I 同款）。
    await tester.pump(const Duration(seconds: 25));
    expect(tester.takeException(), isNull);
  });

  test('Q-5 直链覆盖只记源 id，重复播不重复记', () async {
    SharedPreferences.setMockInitialValues({});
    final store = await Store.load();
    await store.recordDirectLinkPlayed('hentaihaven');
    await store.recordDirectLinkPlayed('eporner');
    await store.recordDirectLinkPlayed('hentaihaven');
    expect(store.directLinkSources, {'hentaihaven', 'eporner'});
  });

  testWidgets('Q-5 我的页显示直链覆盖 X / 20 + 名单', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await Store.load();
    await store.recordDirectLinkPlayed('hentaihaven');
    await store.recordDirectLinkPlayed('eporner');
    await tester.pumpWidget(
      MaterialApp(home: ProfileScreen(store: store, onAuthorTap: (_) {})),
    );
    await tester.pump();
    expect(find.text('已拿到 2 / 20 个源'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('Q-6 搜索源按自然顺序，Niacg/Lianzu11/Hanime 不再埋在行尾', () {
    final svc = SearchService(webSearch: _StubWebSearch());
    final ids = svc.sources.map((s) => s.id).toList();
    expect(ids[2], 'niacg');
    expect(ids[3], 'lianzu11');
    expect(ids[4], 'hanimeone');
    expect(ids, isNot(contains('hanime1')));
  });

  test('Q-6 homeSectionItems 只留选中的源', () {
    const kfan2 = VideoItem(
      id: 'k1',
      title: 'kfan2 片',
      source: 'kfan2',
      pageUrl: 'https://kfan2.test/v/1',
    );
    const hub = VideoItem(
      id: 'h1',
      title: '91hub 片',
      source: '91hub',
      pageUrl: 'https://91hub.test/v/1',
    );
    final kept = homeSectionItems(
      '国产区',
      [kfan2, hub],
      const {},
      onlySources: {'kfan2'},
    );
    expect(kept.map((i) => i.id), ['k1']);
    final all = homeSectionItems('国产区', [kfan2, hub], const {});
    expect(all.map((i) => i.id), ['k1', 'h1']);
  });

  test('Q-7 translateOne 逐源记日志，全失败仍报老文案', () async {
    final mock = MockClient(
      (request) async => http.Response('fail', 500),
    );
    final log = <TranslationAttempt>[];
    await expectLater(
      PageTranslator.translateOne('Hello', client: mock, attemptLog: log),
      throwsA(
        isA<PageTranslationException>().having(
          (e) => e.message,
          'message',
          '全部翻译接口都失败了',
        ),
      ),
    );
    expect(log, hasLength(6));
    expect(log.map((a) => a.provider), PageTranslator.providerOrder);
    expect(log.every((a) => !a.ok && (a.reason?.isNotEmpty ?? false)), isTrue);
  });

  test('Q-7 onlyProvider 只试指定源，成功/失败都只记它', () async {
    final mock = MockClient((request) async {
      if (request.url.host == 'index-translate.bilibili.com') {
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {'role': 'assistant', 'content': '视频标题'},
              },
            ],
          }),
          200,
          headers: const {'content-type': 'application/json'},
        );
      }
      return http.Response('blocked', 403);
    });
    final okLog = <TranslationAttempt>[];
    final text = await PageTranslator.translateOne(
      'Hello',
      client: mock,
      onlyProvider: 'bilibili',
      attemptLog: okLog,
    );
    expect(text, '视频标题');
    expect(okLog.map((a) => a.provider), ['bilibili']);
    expect(okLog.single.ok, isTrue);

    final failLog = <TranslationAttempt>[];
    await expectLater(
      PageTranslator.translateOne(
        'Hello',
        client: mock,
        onlyProvider: 'mymemory',
        attemptLog: failLog,
      ),
      throwsA(
        isA<PageTranslationException>().having(
          (e) => e.message,
          'message',
          startsWith('mymemory 翻译失败'),
        ),
      ),
    );
    expect(failLog.map((a) => a.provider), ['mymemory']);
  });

  test('Q-7 translatePage 失败提示带逐源原因', () async {
    final mock = MockClient(
      (request) async => http.Response('fail', 500),
    );
    final translator = BrowserPageTranslator(
      runJs: (js) async => jsonEncode([
        {'id': 'pt-1-0', 'text': 'Video title'},
      ]),
      applyJs: (js) async {},
      client: mock,
    );
    await expectLater(
      translator.translatePage(),
      throwsA(
        isA<BrowserTranslationFailure>().having(
          (e) => e.message,
          'message',
          allOf(contains('Bilibili'), contains('爱词霸'), contains('Yandex')),
        ),
      ),
    );
  });

  test('Q-8 总开关关了什么都不拦', () {
    final svc = AdblockService.instance;
    svc.loadFromParsed(
      hosts: {'ads.example.com'},
      hotHosts: {'ads.example.com'},
      allowHosts: {},
      cosmetic: [],
    );
    svc.setSwitchesForTesting(globalEnabled: false);
    expect(svc.isBlockedUrl('https://ads.example.com/x'), isFalse);
    svc.setSwitchesForTesting(globalEnabled: true);
    expect(svc.isBlockedUrl('https://ads.example.com/x'), isTrue);
  });

  test('Q-8 某源关了只放行该源，别的源照拦', () {
    final svc = AdblockService.instance;
    svc.loadFromParsed(
      hosts: {'ads.example.com'},
      hotHosts: {'ads.example.com'},
      allowHosts: {},
      cosmetic: [],
    );
    svc.setSwitchesForTesting(
      globalEnabled: true,
      disabledVideoSources: {'91hub'},
    );
    expect(
      svc.isBlockedUrl('https://ads.example.com/x', sourceId: '91hub'),
      isFalse,
    );
    expect(
      svc.isBlockedUrl('https://ads.example.com/x', sourceId: 'kfan2'),
      isTrue,
    );
    expect(svc.isBlockedUrl('https://ads.example.com/x'), isTrue);
  });
}
