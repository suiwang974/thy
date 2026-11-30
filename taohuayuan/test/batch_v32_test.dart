import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/page_translator.dart';
import 'package:taohuayuan/services/recommend.dart';
import 'package:taohuayuan/services/shorts_preload.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/home_screen.dart';
import 'package:taohuayuan/ui/official_player_page.dart';

import 'support/fake_webview.dart';

VideoItem _video(String id, {String source = 'redgifs'}) =>
    VideoItem(id: id, title: '测试视频$id', source: source, durationSec: 60);

Future<Store> _store() async {
  SharedPreferences.setMockInitialValues({});
  final store = await Store.load();
  await store.setTranslateEnabled(false);
  return store;
}

void _phone(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void main() {
  setUp(() {
    WebViewPlatform.instance = FakeWebViewPlatform();
    PageTranslator.resetProviderHealthForTesting();
    ShortsPlaybackGate.setPlayerActive(false);
  });

  testWidgets('V32 home section titles have no source picker button', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    await store.saveFeedCache([
      _video('3d', source: 'kfan2'),
      _video('foreign', source: 'eporner'),
      _video('short'),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(store: store, autoLoad: false, onAuthorTap: (_) {}),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home-more-3D区')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const ValueKey('home-more-3D区')), findsOneWidget);
    // v32：首页分区标题旁只留“查看更多…”，“选源”入口挪进了列表页。
    expect(find.text('选源'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('V32 list page shows the picker and respects stored selection', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    await store.setSectionSources('3D区', {'kfan2'});
    await tester.pumpWidget(
      MaterialApp(
        home: HomeCategoryScreen(
          title: '3D区',
          fetchPages: false,
          items: [
            ScoredItem(_video('a', source: 'kfan2'), 1, '测试'),
            ScoredItem(_video('b', source: 'iwara'), 1, '测试'),
            ScoredItem(_video('c', source: 'redgifs'), 1, '测试'),
          ],
          store: store,
          onOpen: (_, {playlist}) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('category-pick-sources')),
      findsOneWidget,
    );
    expect(find.text('选源 1'), findsOneWidget);
    expect(find.text('测试视频a'), findsOneWidget);
    expect(find.text('测试视频b'), findsNothing);
    expect(find.text('测试视频c'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('V32 picking sources inside the list filters the grid', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    await tester.pumpWidget(
      MaterialApp(
        home: HomeCategoryScreen(
          title: '3D区',
          fetchPages: false,
          items: [
            ScoredItem(_video('a', source: 'kfan2'), 1, '测试'),
            ScoredItem(_video('b', source: 'iwara'), 1, '测试'),
            ScoredItem(_video('c', source: 'redgifs'), 1, '测试'),
          ],
          store: store,
          onOpen: (_, {playlist}) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('测试视频a'), findsOneWidget);
    expect(find.text('测试视频b'), findsOneWidget);
    expect(find.text('测试视频c'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('category-pick-sources')));
    await tester.pumpAndSettle();
    expect(find.text('3D区 · 选择源'), findsOneWidget);
    // 取消勾选 Iwara：当页立刻只剩看番和 RedGifs，且选择存进 Store。
    await tester.tap(find.text('Iwara'));
    await tester.pumpAndSettle();
    expect(find.text('测试视频a'), findsOneWidget);
    expect(find.text('测试视频b'), findsNothing);
    expect(find.text('测试视频c'), findsOneWidget);
    expect(
      store.sectionSourcesFor('3D区'),
      {'rule34videos', 'redgifs', 'kfan2', 'niacg', 'hentaihaven'},
    );
    // 点“全部”恢复不过滤。
    await tester.tap(find.widgetWithText(TextButton, '全部'));
    await tester.pumpAndSettle();
    expect(find.text('测试视频b'), findsOneWidget);
    expect(store.sectionSourcesFor('3D区'), isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('V32 More opens the list with the picker inside', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    await store.saveFeedCache([
      _video('3d', source: 'kfan2'),
      _video('foreign', source: 'eporner'),
      _video('short'),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(store: store, autoLoad: false, onAuthorTap: (_) {}),
      ),
    );
    await tester.pump();
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home-more-3D区')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const ValueKey('home-more-3D区')));
    await tester.pumpAndSettle();
    expect(find.byType(HomeCategoryScreen), findsOneWidget);
    expect(
      find.byKey(const ValueKey('category-pick-sources')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('V32 rotate stays visible and tappable when the bar is hidden', (
    tester,
  ) async {
    var rotated = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: OfficialPlayerPage(
          onBack: () {},
          onReload: () {},
          onToggleRotate: () => rotated++,
          onToggleMute: () {},
          isMuted: false,
          isLandscape: false,
          // 顶栏已自藏（播起来 3 秒没操作）：转屏键必须还在、点得到，
          // 之前整条顶栏一起淡出 + IgnorePointer，第一下点只够唤出顶栏。
          controlsVisible: false,
          onPointerDown: () {},
          child: const SizedBox.expand(),
        ),
      ),
    );
    expect(
      find.byKey(const ValueKey('official-player-rotate')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('official-player-rotate')));
    expect(rotated, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

}
