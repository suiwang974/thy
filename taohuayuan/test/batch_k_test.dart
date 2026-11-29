import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:taohuayuan/data/gallery_sources.dart';
import 'package:taohuayuan/models/gallery_item.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/official_player_layout.dart';
import 'package:taohuayuan/services/shorts_preload.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/gallery_screen.dart';
import 'package:taohuayuan/ui/official_player_page.dart';
import 'package:taohuayuan/ui/player_screen.dart';
import 'package:taohuayuan/ui/shorts_screen.dart';
import 'package:taohuayuan/ui/web_source_browser.dart';
import 'package:taohuayuan/ui/widgets.dart';

import 'support/fake_video_player.dart';
import 'support/fake_webview.dart';

void _phone(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(() {
    tester.view.resetDevicePixelRatio();
    tester.view.resetPhysicalSize();
  });
}

Future<Store> _store() async {
  SharedPreferences.setMockInitialValues({});
  final store = await Store.load();
  await store.setTranslateEnabled(false);
  return store;
}

Future<void> _openOfficial(WidgetTester tester, Store store) async {
  await tester.pumpWidget(
    MaterialApp(
      home: PlayerScreen(
        item: const VideoItem(
          id: 'official-layout',
          title: '详情标题',
          source: 'fixture',
          pageUrl: 'https://example.test/watch/1',
        ),
        store: store,
        autoplay: false,
      ),
    ),
  );
  final button = find.text('没画面？用官方播放器');
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pump();
}

/// 批 K-2 的假源：fast 立刻回、slow 2 秒后回——验逐源增量上屏。
class _K2Fixture extends GallerySource {
  _K2Fixture({required this.name, required this.delay, required this.id});
  @override
  final String name;
  final Duration delay;
  @override
  final String id;
  @override
  GalleryCategory get category => GalleryCategory.photo;
  @override
  String get homepage => 'https://example.test/';
  @override
  Future<GalleryResult> home({int page = 1}) async {
    await Future.delayed(delay);
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: [
        GalleryItem(id: '$id-item', title: '画廊 $name', source: id),
      ],
      page: page,
      totalPages: 1,
      hasNext: false,
    );
  }

  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      home(page: page);
  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async =>
      const [
        GalleryPage(url: 'https://example.test/original.jpg'),
      ];
  @override
  Future<GalleryDetail> detail(String id) async => GalleryDetail(
    item: GalleryItem(id: id, title: '画廊 $name', source: this.id),
  );
}

void main() {
  group('K-1 gallery two columns', () {
    test('galleryColumns is 2 on phones and scales on tablets', () {
      expect(ContentCardLayout.galleryColumns(390), 2);
      expect(ContentCardLayout.galleryColumns(699), 2);
      expect(ContentCardLayout.galleryColumns(800), 5);
      // 两列宽：390 屏 = (390 - 20 - 6) / 2 = 182。
      expect(ContentCardLayout.galleryWidth(390), 182);
    });

    testWidgets('galleryHeight uses the two-column width', (tester) async {
      late double height;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              height = ContentCardLayout.galleryHeight(
                context,
                ContentCardLayout.galleryWidth(390),
              );
              return const SizedBox();
            },
          ),
        ),
      );
      // 182 / 0.8 + 86 = 313.5（图占大头，标题在图下）。
      expect(height, closeTo(313.5, .01));
    });

    testWidgets('section grid is two columns', (tester) async {
      _phone(tester);
      final store = await _store();
      await tester.pumpWidget(
        MaterialApp(
          home: GallerySectionScreen(
            title: '最新COS',
            category: GalleryCategory.photo,
            sources: [
              _K2Fixture(name: '快源', delay: Duration.zero, id: 'fast'),
            ],
            store: store,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final grid = tester.widget<SliverGrid>(find.byType(SliverGrid));
      final delegate =
          grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
      expect(delegate.crossAxisCount, 2);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('K-2 gallery incremental loading', () {
    testWidgets('fast source shows before the slow source returns', (
      tester,
    ) async {
      _phone(tester);
      final store = await _store();
      await tester.pumpWidget(
        MaterialApp(
          home: GallerySectionScreen(
            title: '最新COS',
            category: GalleryCategory.photo,
            sources: [
              _K2Fixture(name: '快源', delay: Duration.zero, id: 'fast'),
              _K2Fixture(
                name: '慢源',
                delay: const Duration(seconds: 2),
                id: 'slow',
              ),
            ],
            store: store,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      // 快源已回、慢源还在等：卡片已经上屏，不用等最慢的源。
      expect(find.byType(GalleryCard), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(find.byType(GalleryCard), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  });

  group('K-3 browser viewport', () {
    test('viewport js only sets device-width, never hides site content', () {
      expect(browserViewportJs, contains('width=device-width'));
      expect(browserViewportJs, contains('initial-scale=1'));
      expect(browserViewportJs, isNot(contains('display')));
      expect(browserViewportJs, isNot(contains('visibility')));
      expect(browserViewportJs, isNot(contains('remove')));
    });
  });

  group('K-4 shorts', () {
    testWidgets('long author is capped at two lines and landscape shows the pill', (
      tester,
    ) async {
      _phone(tester);
      WebViewPlatform.instance = FakeWebViewPlatform();
      ShortsPlaybackGate.setPlayerActive(false);
      final native = FakeVideoPlayerPlatform();
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = native;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      final store = await _store();
      final author = List.generate(25, (i) => '作者$i').join('、');
      await tester.pumpWidget(
        MaterialApp(
          home: ShortsScreen(
            store: store,
            searchQuery: 'k',
            searchItems: const [],
            // 搜索流的第 1 页是空的，第 2 页经 loader 回来（和 I-7 那
            // 个测试同一个走法）：searchItems 走 _load 里
            // networkAllowedSources 的过滤，测试里不开代理时
            // rule34videos 会被滤掉，loader 那条路不走这个过滤。
            searchPageLoader: (query, page) async {
              if (page != 2) return [];
              return [
                VideoItem(
                  id: 'k4',
                  title: '横片标题',
                  source: 'rule34videos',
                  author: author,
                  durationSec: 30,
                  coverAspect: 16 / 9,
                  // 自带直链：直接走原生播放器（不带直链会在测试里因解析
                  // 失败走官方播放器，药丸就出不来；源必须是短视频源
                  // （isVerticalShort 只认 7 个短源），且 rule34videos
                  // 不绕开自带直链（redgifs 会去调 RedGifs API）。
                  streamUrl: 'https://cdn.example.test/k4.mp4',
                ),
              ];
            },
          ),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      await tester.pump(const Duration(seconds: 1));
      // 假播放器 1920x1080 = 16:9 横片，药丸要出现。
      expect(find.text('横屏看'), findsOneWidget);
      // 作者行以“👤 ”开头（信息栏那一行），最多 2 行截断。
      final authorFinder = find.byWidgetPredicate(
        (w) => w is Text && (w.data ?? '').startsWith('👤 作者0'),
      );
      expect(authorFinder, findsOneWidget);
      final authorText = tester.widget<Text>(authorFinder);
      expect(authorText.maxLines, 2);
      expect(authorText.overflow, TextOverflow.ellipsis);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('K-5 official player', () {
    test('layout js polls 45 times and exposes hasPlayer', () {
      expect(officialPlayerLayoutJs, contains('attempts >= 45'));
      expect(officialPlayerLayoutJs, contains('hasPlayer'));
      expect(officialPlayerLayoutJs, isNot(contains('.muted =')));
      expect(officialPlayerLayoutJs, isNot(contains('.play()')));
    });

    testWidgets('sniffed stream switches the official player to native', (
      tester,
    ) async {
      _phone(tester);
      final web = FakeWebViewPlatform();
      WebViewPlatform.instance = web;
      final native = FakeVideoPlayerPlatform();
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = native;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      final store = await _store();
      await _openOfficial(tester, store);
      final controller = web.controllers.single;
      // 嗅探的两段 JS：trigger 段回 playing:1（只等 1 秒），
      // collect 段回一段带 1920x1080 元数据的 mp4 直链。
      controller.evaluate = (js) {
        if (js.contains('videos:[]')) {
          return jsonEncode({
            'videos': [
              {
                'src': 'https://cdn.example.test/main.mp4',
                'paused': false,
                'currentTime': 5,
                'duration': 600,
                'videoWidth': 1920,
                'videoHeight': 1080,
              },
            ],
            'resources': [],
            'links': [],
            'html': '',
            'title': '',
            'author': '',
            'poster': '',
            'ogVideo': '',
            'ogVideoSecure': '',
            'ogVideoWidth': 0,
            'ogVideoHeight': 0,
            'ogVideoDuration': 0,
            'videoObjects': [],
            'iframes': 0,
            'crossOrigin': 0,
            'iframeSrcs': [],
            'error': '',
          });
        }
        return jsonEncode({
          'videos': 0,
          'playing': 1,
          'triggered': 0,
          'iframes': 0,
          'crossOrigin': 0,
          'iframeSrcs': [],
          'error': '',
        });
      };
      controller.delegate!.finished!(controller.url!);
      await tester.pump();
      // onPageFinished 后轮询 3 秒一次：第一轮就嗅到直链、切回原生。
      // 断言要趁早：原生看门狗 5 秒后查进度，假播放器的进度永远是 0，
      // 拖久了会被看门狗当成卡死又切回官方页（真机上进度会走，不会误切）。
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.byType(OfficialPlayerPage), findsNothing);
      expect(find.byKey(const ValueKey('player-video')), findsOneWidget);
      expect(controller.url, 'about:blank');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 25));
      expect(tester.takeException(), isNull);
    });
  });

  group('K-8 lines', () {
    testWidgets('sniffed streams list as lines and tapping a line switches', (
      tester,
    ) async {
      _phone(tester);
      final web = FakeWebViewPlatform();
      WebViewPlatform.instance = web;
      final native = FakeVideoPlayerPlatform();
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = native;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      final store = await _store();
      await _openOfficial(tester, store);
      final controller = web.controllers.single;
      // collect 段回两段直链（同一部片的两份：1920x1080 + 1280x720），
      // trigger 段回 playing:1（只等 1 秒）。
      controller.evaluate = (js) {
        if (js.contains('videos:[]')) {
          return jsonEncode({
            'videos': [
              {
                'src': 'https://cdn.example.test/main.mp4',
                'paused': false,
                'currentTime': 5,
                'duration': 600,
                'videoWidth': 1920,
                'videoHeight': 1080,
              },
              {
                'src': 'https://cdn.example.test/second.mp4',
                'paused': false,
                'currentTime': 5,
                'duration': 600,
                'videoWidth': 1280,
                'videoHeight': 720,
              },
            ],
            'resources': [],
            'links': [],
            'html': '',
            'title': '',
            'author': '',
            'poster': '',
            'ogVideo': '',
            'ogVideoSecure': '',
            'ogVideoWidth': 0,
            'ogVideoHeight': 0,
            'ogVideoDuration': 0,
            'videoObjects': [],
            'iframes': 0,
            'crossOrigin': 0,
            'iframeSrcs': [],
            'error': '',
          });
        }
        return jsonEncode({
          'videos': 0,
          'playing': 1,
          'triggered': 0,
          'iframes': 0,
          'crossOrigin': 0,
          'iframeSrcs': [],
          'error': '',
        });
      };
      controller.delegate!.finished!(controller.url!);
      await tester.pump();
      // 第一轮轮询就嗅到两条线、切回原生（当前是线路1）。
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.byType(OfficialPlayerPage), findsNothing);
      expect(find.text('线路1'), findsOneWidget);
      // 点开菜单：两条线都在，当前那条标 ✓。
      // 底部弹出菜单有滑入动画，等它落到位再点，不然点到屏外。
      await tester.tap(find.text('线路1'));
      await tester.pumpAndSettle();
      expect(find.text('线路1 ✓ · 1920x1080'), findsOneWidget);
      expect(find.text('线路2 · 1280x720'), findsOneWidget);
      // 点线路2：不断流重进，假播放器多建一条流，按钮变成线路2。
      // 按 key 点菜单项（PopupMenuItem 的泛型类型让 find.byType 认
      // 不出它；按菜单项里的 Text 点在测试里点不中，菜单还开着）。
      await tester.tap(find.byKey(const ValueKey('player-line-1')));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(native.streams.length, 2);
      expect(find.text('线路2'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 25));
      expect(tester.takeException(), isNull);
    });
  });
}
