import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'package:taohuayuan/data/gallery_sources.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/main.dart';
import 'package:taohuayuan/models/gallery_item.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/content_translation.dart';
import 'package:taohuayuan/services/gallery_preview.dart';
import 'package:taohuayuan/services/home_sections.dart';
import 'package:taohuayuan/services/page_translator.dart';
import 'package:taohuayuan/services/playback_fallback.dart';
import 'package:taohuayuan/services/recommend.dart';
import 'package:taohuayuan/services/shorts_feed.dart';
import 'package:taohuayuan/services/shorts_preload.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/services/stream_resolver.dart';
import 'package:taohuayuan/services/web_search.dart';
import 'package:taohuayuan/ui/content_translation.dart';
import 'package:taohuayuan/ui/gallery_screen.dart';
import 'package:taohuayuan/ui/home_screen.dart';
import 'package:taohuayuan/ui/player_screen.dart';
import 'package:taohuayuan/ui/shorts_screen.dart';
import 'package:taohuayuan/ui/web_source_browser.dart';
import 'package:taohuayuan/ui/widgets.dart';

import 'support/fake_webview.dart';
import 'support/fake_video_player.dart';

VideoItem _video(String id, {String source = 'redgifs', int seconds = 60}) =>
    VideoItem(id: id, title: '测试视频$id', source: source, durationSec: seconds);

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
  late FakeWebViewPlatform web;
  setUp(() {
    web = FakeWebViewPlatform();
    WebViewPlatform.instance = web;
    PageTranslator.resetProviderHealthForTesting();
    ShortsPlaybackGate.setPlayerActive(false);
  });

  testWidgets('H-1/H-3 WebSourceBrowser controller precedes selection menu', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    await tester.pumpWidget(
      MaterialApp(
        home: WebSourceBrowser(
          title: '测试源',
          url: NiacgSource().webHomeUrl,
          sourceId: 'niacg',
          store: store,
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(web.controllers.single.url, 'https://www.xpicvid.org/');
    expect(find.byKey(const ValueKey('fake-web-view')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  test('H-1 audit late WebView/selection controller assignment order', () {
    final browser = File('lib/ui/web_source_browser.dart').readAsStringSync();
    expect(
      browser.indexOf('_controller = WebViewController()'),
      lessThan(browser.indexOf('_selectionMenu = WebSelectionMenu(')),
    );
    for (final file
        in Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))) {
      final source = file.readAsStringSync();
      for (final controller in RegExp(
        r'late final (?:WebViewController|VideoPlayerController) (\w+);',
      ).allMatches(source)) {
        final name = controller.group(1)!;
        final reads = source.indexOf('WebSelectionMenu($name');
        if (reads >= 0) {
          expect(
            source.indexOf('$name ='),
            inInclusiveRange(0, reads - 1),
            reason: file.path,
          );
        }
      }
    }
  });

  testWidgets(
    'H-1/H-2 startup deadline includes a hung initializer and revokes late lease',
    (tester) async {
      _phone(tester);
      final flow = PlaybackFallback();
      final never = Completer<bool>();
      PlaybackLease? firstLease;
      var official = 0;
      final result = flow.run(
        direct: (_, lease) {
          firstLease ??= lease;
          return never.future;
        },
        hidden: (_) => never.future,
        onStage: (_) {},
        official: (_) => official++,
      );
      await tester.pump(const Duration(seconds: 20));
      expect(await result, PlaybackStage.official);
      expect(official, 1);
      expect(firstLease!.isActive, isFalse);
      never.complete(true);
      await tester.pump();
      expect(flow.stage, PlaybackStage.official);
    },
  );

  testWidgets(
    'H-2 native -> fresh token -> hidden -> official -> actionable error',
    (tester) async {
      _phone(tester);
      final stages = <PlaybackStage>[];
      final refreshes = <bool>[];
      final flow = PlaybackFallback();
      final result = flow.run(
        direct: (refresh, _) async {
          refreshes.add(refresh);
          return false;
        },
        hidden: (_) async => false,
        onStage: stages.add,
        official: (_) {},
      );
      await tester.pump();
      expect(await result, PlaybackStage.official);
      expect(refreshes, [false, true]);
      expect(stages, [
        PlaybackStage.direct,
        PlaybackStage.refresh,
        PlaybackStage.hidden,
        PlaybackStage.official,
      ]);
      flow.failOfficial('网络失败');
      expect(stages.last, PlaybackStage.error);
      expect(
        flow.hiddenTimeout,
        lessThanOrEqualTo(const Duration(seconds: 25)),
      );
      expect(
        flow.pictureTimeout,
        lessThanOrEqualTo(const Duration(seconds: 20)),
      );
    },
  );

  test(
    'H-2 refresh refetches the page instead of reusing the item token',
    () async {
      const item = VideoItem(
        id: 'fresh-token-test',
        source: 'xvideos',
        title: 'Token refresh',
        streamUrl: 'https://example.test/expired.mp4',
        pageUrl: 'https://www.xvideos.com/video.token-test',
      );
      final requested = <Uri>[];
      await http.runWithClient(
        () async {
          final original = await StreamResolver.resolve(
            item,
            includeHiddenCapture: false,
          );
          expect(original!.url, item.streamUrl);
          final refreshed = await StreamResolver.resolve(
            item,
            includeHiddenCapture: false,
            forceRefresh: true,
          );
          expect(requested, [Uri.parse(item.pageUrl!)]);
          expect(
            refreshed!.url,
            'https://example.test/refreshed.mp4?token=new',
          );
        },
        () => MockClient((request) async {
          requested.add(request.url);
          return http.Response(
            "html5player.setVideoUrlHigh('https://example.test/refreshed.mp4?token=new');",
            200,
          );
        }),
      );
      StreamResolver.clearCacheFor(item.id);
    },
  );

  testWidgets(
    'H-1 startup cancellation disposes a hung native initializer immediately',
    (tester) async {
      final native = FakeVideoPlayerPlatform(stallInitialization: true);
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = native;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      final flow = PlaybackFallback();
      var openedOfficial = false;
      final result = flow.run(
        direct: (_, lease) async =>
            await ShortsPreloader.buildStream(
              const ResolvedStream('https://example.test/video.mp4'),
              lease: lease,
            ) !=
            null,
        hidden: (_) async => false,
        onStage: (_) {},
        official: (_) => openedOfficial = true,
      );
      await tester.pump();
      expect(native.streams, hasLength(1));
      await tester.pump(const Duration(seconds: 8));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(native.disposed, contains(0));
      expect(native.streams, hasLength(2));
      await tester.pump(const Duration(seconds: 4));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(await result, PlaybackStage.official);
      expect(openedOfficial, isTrue);
      expect(native.disposed, containsAll([0, 1]));
      // Let the bounded wrappers settle; a late initializer cannot reattach.
      await tester.pump(const Duration(seconds: 15));
      expect(native.playing, isEmpty);
      expect(flow.stage, PlaybackStage.official);
    },
  );

  testWidgets(
    'H-1 stalled native playback switches to an official page with time to load',
    (tester) async {
      _phone(tester);
      final store = await _store();
      final native = FakeVideoPlayerPlatform();
      // 批 L-3：fake 现在会模拟位置推进（播着位置就往前走）；H-1 要的
      // 是卡住的原生播放（只出声、位置不动），必须显式打开 stallPositions，
      // 不然看门狗看位置在走、不会切官方。
      native.stallPositions = true;
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = native;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      await tester.pumpWidget(
        MaterialApp(
          home: PlayerScreen(
            item: const VideoItem(
              id: 'startup-buffering',
              source: 'fixture',
              title: '缓冲测试',
              streamUrl: 'https://example.test/video.mp4',
              pageUrl: 'https://example.test/watch/1',
            ),
            store: store,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(web.controllers.last.url, 'https://example.test/watch/1');
      expect(native.disposed, contains(0));
      expect(find.text('官方播放器网络加载超时'), findsNothing);
      web.controllers.last.delegate!.finished!('https://example.test/watch/1');
      await tester.pump();
      expect(find.byKey(const ValueKey('fake-web-view')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 25));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'H-1 native and official startup both stalled reach an error card by twenty seconds',
    (tester) async {
      _phone(tester);
      final store = await _store();
      final native = FakeVideoPlayerPlatform(stallInitialization: true);
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = native;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      await tester.pumpWidget(
        MaterialApp(
          home: PlayerScreen(
            item: const VideoItem(
              id: 'startup-deadline',
              source: 'fixture',
              title: '准备超时测试',
              streamUrl: 'https://example.test/video.mp4',
              pageUrl: 'https://example.test/watch/timeout',
            ),
            store: store,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 8));
      await tester.pump(const Duration(seconds: 4));
      expect(web.controllers.last.url, 'https://example.test/watch/timeout');
      expect(find.text('官方播放器网络加载超时'), findsNothing);
      await tester.pump(const Duration(seconds: 8));
      expect(find.text('官方播放器网络加载超时'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('official-player-reload')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 20));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(native.playing, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('H-1 taking a pending preload keeps its cancellation ownership', (
    tester,
  ) async {
    final native = FakeVideoPlayerPlatform(stallInitialization: true);
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = native;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    const item = VideoItem(
      id: 'pending-preload',
      source: 'fixture',
      title: '测试',
      streamUrl: 'https://example.test/preload.mp4',
    );
    final pool = ShortsPreloader();
    pool.precache([_video('current'), item], 0);
    await tester.pump();
    final lease = PlaybackLease();
    final taking = pool.take(item, lease: lease);
    lease.cancel();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(native.disposed, contains(0));
    await tester.pump(const Duration(seconds: 15));
    expect(await taking, isNull);
    expect(pool.readyCount, 0);
    pool.dispose();
  });

  testWidgets('H-1 a late hidden capture cannot pause resumed feed sessions', (
    tester,
  ) async {
    final runner = WebSearchRunner(WebViewController());
    web.controllers.last.evaluate = (script) => script == kOuterHtmlJs
        ? jsonEncode(
            '<a href="/showinfo-20-18262-0.html" title="Example title"><img src="/large.jpg"></a>',
          )
        : script == kVisibleTextJs
        ? jsonEncode('Example title')
        : '{}';
    StreamResolver.attachHiddenRunner(runner);
    addTearDown(() {
      StreamResolver.detachHiddenRunner(runner);
      runner.close();
      StreamResolver.resumeHiddenRunners();
    });
    final capture = StreamResolver.resolveViaHidden(
      const VideoItem(
        id: 'hidden-generation',
        title: '测试',
        source: 'niacg',
        pageUrl: 'https://www.xpicvid.org/showinfo-20-18262-0.html',
      ),
    );
    await tester.pump();
    StreamResolver.pauseHiddenRunners();
    StreamResolver.resumeHiddenRunners();
    web.controllers.last.delegate!.finished!(
      'https://www.xpicvid.org/showinfo-20-18262-0.html',
    );
    await tester.pump();
    expect(await capture, isNull);
    var completed = false;
    final feed = runner.fetchFeed(NiacgSource()).then((_) => completed = true);
    await tester.pump();
    expect(
      completed,
      isFalse,
      reason: 'A resumed feed must navigate, not return paused',
    );
    expect(web.controllers.last.url, 'https://www.xpicvid.org/');
    web.controllers.last.delegate!.finished!('https://www.xpicvid.org/');
    await tester.pump();
    await feed;
  });

  test(
    'H-1 preload pool is suspended while a foreground decoder owns resources',
    () async {
      var calls = 0;
      final pool = ShortsPreloader(
        builder: (_) async {
          calls++;
          return null;
        },
      );
      pool.suspend();
      pool.precache([_video('a'), _video('b'), _video('c')], 0);
      expect(await pool.take(_video('a')), isNull);
      expect(calls, 0);
      pool.resume();
      await pool.take(_video('a'));
      expect(calls, 1);
      pool.dispose();
    },
  );

  test('H-2 long-form sources and >180s never enter the short stream', () {
    for (final source in [
      'kfan2',
      '91hub',
      'niacg',
      'lianzu11',
      'hanimeone',
      'eporner',
    ]) {
      expect(
        isShortForShorts(_video(source, source: source, seconds: 20)),
        isFalse,
      );
      expect(
        isShortForShorts(_video(source, source: source, seconds: 0)),
        isFalse,
      );
    }
    expect(
      shortVideoSources().every(
        (source) => shortStreamSourceIds.contains(source.id),
      ),
      isTrue,
    );
    expect(
      isShortForShorts(
        _video('r34-short', source: 'rule34videos', seconds: 20),
      ),
      isTrue,
    );
    expect(
      isShortForShorts(
        _video('r34-unknown', source: 'rule34videos', seconds: 0),
      ),
      isFalse,
    );
    expect(isShortForShorts(_video('boundary', seconds: 180)), isTrue);
    expect(isShortForShorts(_video('long', seconds: 181)), isFalse);
    expect(isShortForShorts(_video('unknown', seconds: 0)), isTrue);
    for (final file
        in Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))) {
      expect(
        RegExp(r'第[^\n]* / [^\n]*段').hasMatch(file.readAsStringSync()),
        isFalse,
        reason: file.path,
      );
    }
  });

  test('H-3 every registered source has a valid HTTPS browser entry', () {
    for (final source in allSources()) {
      final uri = Uri.parse(source.webHomeUrl);
      expect(uri.scheme, 'https', reason: source.id);
      expect(uri.host, isNotEmpty, reason: source.id);
    }
  });

  testWidgets(
    'H-4 redirected main-frame completion releases the navigation waiter',
    (tester) async {
      _phone(tester);
      final controller = WebViewController();
      final session = WebViewControllerWebView(controller);
      var completed = false;
      final loading = session
          .load(Uri.parse('https://example.test/search?q=test'))
          .then((_) => completed = true);
      await tester.pump();
      expect(completed, isFalse);
      web.controllers.last.delegate!.finished!(
        'https://example.test/results/1',
      );
      await loading;
      expect(completed, isTrue);
      expect(isCompletedMainFrameUrl('about:blank'), isFalse);
    },
  );

  test('H-4 generic anchors recover other classes and reject external/navigation links', () {
    // Synthetic regression HTML for the generic fallback, not captured real pages.
    const html =
        '<a href="/showinfo-20-18262-0.html" title="Example title"><img data-src="/large.jpg"></a>'
        '<a href="https://ad.example/video/99">Advertisement</a><a href="/category/">Category</a>';
    final items = parseGenericWebSearchAnchors(NiacgSource(), html);
    expect(items, hasLength(1));
    expect(
      items.single.pageUrl,
      'https://www.xpicvid.org/showinfo-20-18262-0.html',
    );
    expect(items.single.poster, 'https://www.xpicvid.org/large.jpg');
    expect(
      NiacgSource().webSearchUrl('x'),
      startsWith('https://www.xpicvid.org/'),
    );
    final rule = File('assets/rules/niacg.json').readAsStringSync();
    expect(rule, contains('"entryUrl": "https://www.xpicvid.org/"'));
  });

  test(
    'H-4 source failures persist reason and timestamp and clear on success',
    () async {
      final store = await _store();
      await store.recordSourceFailure('niacg', '网络失败');
      final failure = (await Store.load()).sourceFailure('niacg');
      expect(failure, contains('网络失败'));
      expect(
        DateTime.tryParse(
          (await Store.load()).sourceFailures['niacg']!['time'].toString(),
        ),
        isNotNull,
      );
      await store.clearSourceFailure('niacg');
      expect(store.sourceFailure('niacg'), isNull);
    },
  );

  test(
    'H-5 five ordered shelves, shared sources and disabled-source exclusion',
    () {
      expect(homeSectionSources.keys, ['推荐', '3D区', '国产区', '外国区', '短视频区']);
      final domestic3d = _video('dual', source: 'kfan2');
      expect(homeSectionItems('3D区', [domestic3d], {}), [domestic3d]);
      expect(homeSectionItems('国产区', [domestic3d], {}), [domestic3d]);
      for (final section in homeSectionSources.keys) {
        expect(homeSectionItems(section, [domestic3d], {'kfan2'}), isEmpty);
      }
      expect(
        homeSectionItems('短视频区', [
          domestic3d,
          _video('short'),
        ], {}).map((item) => item.id),
        ['short'],
      );
    },
  );

  testWidgets(
    'H-5 home shelves scroll both ways and More opens matching filters',
    (tester) async {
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
      final scrolling = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home-more-3D区')),
        250,
        scrollable: scrolling,
      );
      await tester.tap(find.byKey(const ValueKey('home-more-3D区')));
      await tester.pumpAndSettle();
      expect(find.byType(HomeCategoryScreen), findsOneWidget);
      expect(find.text('类别'), findsOneWidget);
      expect(find.text('排序'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home-more-短视频区')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('短视频区'), findsOneWidget);
      await tester.drag(find.byType(ListView).first, const Offset(0, 3000));
      await tester.pumpAndSettle();
      expect(find.text('桃花源'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('H-5 category changes and sorting keep disabled rows excluded', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    await store.setSourceEnabled('kfan2', false);
    final items = [
      ScoredItem(_video('off', source: 'kfan2'), 1, '测试'),
      ScoredItem(_video('on'), 1, '测试'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: HomeCategoryScreen(
          title: '3D区',
          fetchPages: false,
          items: items,
          store: store,
          onOpen: (_, {playlist}) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('category-filter')), findsOneWidget);
    expect(find.byKey(const ValueKey('sort-filter')), findsOneWidget);
    expect(find.text('测试视频off'), findsNothing);
    expect(find.text('测试视频on'), findsOneWidget);
  });

  test('H-6 original URL and natural dimensions are retained', () async {
    const item = GalleryItem(
      id: 'preview',
      title: '高清图',
      source: 'fake',
      cover: 'https://example.test/tiny.jpg',
    );
    final source = _GalleryFixture();
    final result = await GalleryPreview.load(source, item);
    expect(result.originalUrl, 'https://example.test/original.jpg');
    expect(result.width, 2400);
    expect(result.height, 3200);
    expect(result.originalUrl, isNot(item.cover));
  });

  test(
    'H-6 internal environment notes are absent from user-facing strings',
    () {
      final files = [
        ...Directory('lib/ui').listSync(recursive: true).whereType<File>(),
        File('lib/data/gallery_sources.dart'),
      ];
      for (final file in files.where((file) => file.path.endsWith('.dart'))) {
        final noCommentLines = file
            .readAsLinesSync()
            .where((line) => !line.trimLeft().startsWith('//'))
            .join('\n');
        for (final forbidden in ['VM 下', '待手机验', '实测', '待隐藏 WebView']) {
          expect(noCommentLines, isNot(contains(forbidden)), reason: file.path);
        }
      }
    },
  );

  testWidgets(
    'H-6 gallery has four shelves and More opens mobile grid with filters',
    (tester) async {
      _phone(tester);
      final store = await _store();
      final source = _GalleryFixture();
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryHomeScreen(store: store, sources: [source]),
        ),
      );
      await tester.pumpAndSettle();
      expect(gallerySections.map((section) => section.$1), [
        '最新COS',
        '最新套图',
        '本本推荐',
        '最新CG',
      ]);
      await tester.tap(find.byKey(const ValueKey('gallery-more-最新COS')));
      await tester.pumpAndSettle();
      expect(find.byType(GallerySectionScreen), findsOneWidget);
      expect(
        find.byKey(const ValueKey('gallery-source-filter')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('gallery-sort-filter')), findsOneWidget);
      final grid = tester.widget<SliverGrid>(find.byType(SliverGrid));
      final delegate =
          grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
      // 批 K-1：图库改两列大图（他 13:14 发的参考截图：两列、图片占大头）。
      expect(delegate.crossAxisCount, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('H-6 tapping a card opens the original viewer in one action', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryHomeScreen(store: store, sources: [_GalleryFixture()]),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tapAt(
      tester.getTopLeft(find.byType(GalleryCard).first) + const Offset(4, 4),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(GalleryViewerScreen), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.byType(GalleryDetailScreen), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'H-7 bottom navigation has five items and shorts remains index one',
    (tester) async {
      _phone(tester);
      final store = await _store();
      await tester.pumpWidget(
        MaterialApp(
          home: HomeShell(
            store: store,
            checkForUpdates: false,
            pages: const [
              Text('推荐页'),
              Text('短视频页'),
              Text('图库页'),
              Text('浏览器页'),
              Text('我的页'),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final bar = tester.widget<BottomNavigationBar>(
        find.byType(BottomNavigationBar),
      );
      expect(bar.items.map((item) => item.label), [
        '推荐',
        '短视频',
        '图库',
        '浏览器',
        '我的',
      ]);
      await tester.tap(find.text('图库'));
      await tester.pumpAndSettle();
      expect(tester.widget<IndexedStack>(find.byType(IndexedStack)).index, 2);
      expect(
        shouldRefreshShortsOnTabTap(
          tappedIndex: 1,
          currentIndex: 1,
          shortsIndex: 1,
        ),
        isTrue,
      );
    },
  );

  testWidgets('H-8 translation visibly loads, succeeds and retries a failure', (
    tester,
  ) async {
    _phone(tester);
    final pending = Completer<String?>();
    var calls = 0;
    final queue = ContentTranslationQueue(
      translate: (_, _, _) {
        calls++;
        return calls == 1 ? pending.future : Future.value('翻译成功');
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: TranslationPage(
          child: Scaffold(body: TranslatedText('Example title', queue: queue)),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('翻译中…'), findsOneWidget);
    pending.complete(null);
    await tester.pumpAndSettle();
    expect(find.text('翻译失败，点一下重试'), findsOneWidget);
    await tester.tap(find.text('翻译失败，点一下重试'));
    await tester.pumpAndSettle();
    expect(find.text('翻译成功'), findsOneWidget);
    expect(find.text('翻译中…'), findsNothing);
    queue.dispose();
  });

  test('H-8 provider order, phone endpoint, MyMemory fallback and four-second budget', () async {
    expect(PageTranslator.providerTimeout, const Duration(seconds: 4));
    // 批 L-8：6 个接口，Bilibili 首选（国内直连通）、MyMemory 垫底。
    expect(PageTranslator.providerOrder, hasLength(6));
    expect(PageTranslator.providerOrder.first, 'bilibili');
    final requests = <Uri>[];
    final client = MockClient((request) async {
      requests.add(request.url);
      return request.url.host == 'api.mymemory.translated.net'
          ? http.Response(
              '{"responseStatus":200,"responseData":{"translatedText":"中文"}}',
              200,
              headers: {'content-type': 'application/json'},
            )
          : http.Response('blocked', 503);
    });
    expect(await PageTranslator.translateOne('Example', client: client), '中文');
    expect(requests.first.host, 'index-translate.bilibili.com');
    expect(requests.last.host, 'api.mymemory.translated.net');
    expect(requests.length, 6);
  });

  testWidgets('H-8 queued translation expires within twenty seconds', (
    tester,
  ) async {
    _phone(tester);
    final never = Completer<String?>();
    final queue = ContentTranslationQueue(translate: (_, _, _) => never.future);
    final result = queue.request('Example timeout', 'zh-CN');
    await tester.pump(const Duration(seconds: 20));
    expect(await result, isNull);
    never.complete(null);
    await tester.pump();
    queue.dispose();
  });

  testWidgets(
    'H-9 video and gallery titles are below images; badges stay in corners',
    (tester) async {
      _phone(tester);
      final store = await _store();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(
                  width: 180,
                  height: 290,
                  child: VideoCard(
                    item: const VideoItem(
                      id: 'card',
                      title: '视频标题',
                      source: 'niacg',
                      resolution: '1080p',
                    ),
                    store: store,
                    onTap: () {},
                  ),
                ),
                SizedBox(
                  width: 180,
                  height: 290,
                  child: GalleryCard(
                    item: const GalleryItem(
                      id: 'card',
                      title: '图集标题',
                      source: 'fake',
                      pageCount: 62,
                    ),
                    store: store,
                    onTap: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final video = tester.getRect(
        find.byKey(const ValueKey('video-card-image')),
      );
      final gallery = tester.getRect(
        find.byKey(const ValueKey('gallery-card-image')),
      );
      expect(
        tester.getRect(find.byKey(const ValueKey('video-card-title'))).top,
        greaterThanOrEqualTo(video.bottom),
      );
      expect(
        tester.getRect(find.byKey(const ValueKey('gallery-card-title'))).top,
        greaterThanOrEqualTo(gallery.bottom),
      );
      expect(find.text('[1080p]'), findsOneWidget);
      expect(find.text('[62页]'), findsOneWidget);
      expect(find.byKey(const ValueKey('video-card-favorite')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('gallery-card-favorite')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'H-10 detail layout order, local favorite, comment switch and scroll',
    (tester) async {
      _phone(tester);
      final store = await _store();
      final related = List.generate(
        12,
        (index) => _video('related$index', source: 'kfan2'),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: PlayerScreen(
            item: _video('main', source: 'kfan2'),
            store: store,
            autoplay: false,
            initialExtras: DetailExtras(related: related),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final keys = [
        'player-video',
        'player-info',
        'player-related-row',
        'player-related-tabs',
        'player-related-grid',
      ];
      final positions = keys
          .map((key) => tester.getTopLeft(find.byKey(ValueKey(key))).dy)
          .toList();
      for (var index = 1; index < positions.length; index++) {
        expect(positions[index], greaterThan(positions[index - 1]));
      }
      await tester.ensureVisible(find.byKey(const ValueKey('player-favorite')));
      // v33：原生顶栏改成浮层（09:51 新规矩，播时自藏），ensureVisible
      // 会把按钮顶到屏幕最上方、正好被浮层盖住点不到；往下拖一点再点。
      await tester.drag(
        find.byKey(const PageStorageKey('player-page-scroll')),
        const Offset(0, 120),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('player-favorite')));
      await tester.pumpAndSettle();
      expect((await Store.load()).likedIds, contains('main'));
      await tester.drag(
        find.byKey(const PageStorageKey('player-page-scroll')),
        const Offset(0, 5000),
      );
      await tester.pumpAndSettle();
      final originalTop = tester
          .getTopLeft(find.byKey(const ValueKey('player-video')))
          .dy;
      await tester.drag(
        find.byKey(const PageStorageKey('player-page-scroll')),
        const Offset(0, -350),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('player-video'))).dy,
        lessThan(originalTop),
      );
      await tester.ensureVisible(find.text('评论'));
      // v33：同上，浮层顶栏会盖住顶到最上方的“评论”页签，往下拖一点再点。
      await tester.drag(
        find.byKey(const PageStorageKey('player-page-scroll')),
        const Offset(0, 120),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('评论'));
      await tester.pumpAndSettle();
      expect(find.text('暂无评论'), findsOneWidget);
      await tester.drag(
        find.byKey(const PageStorageKey('player-page-scroll')),
        const Offset(0, 3000),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('player-video'))).dy,
        closeTo(originalTop, 1),
      );
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    },
  );
  test('H-4 cached legacy niacg pages and referers migrate to xpicvid', () {
    final item = VideoItem.fromJson({
      'id': 'old',
      'title': '旧缓存',
      'source': 'niacg',
      'pageUrl': 'https://www.niacg.com/showinfo-20-9-0.html',
      'referer': 'https://niacg.com/',
    });
    expect(item.pageUrl, 'https://www.xpicvid.org/showinfo-20-9-0.html');
    expect(item.referer, 'https://www.xpicvid.org/');
    expect(item.embedUrl, item.pageUrl);
  });

  testWidgets('H-5 category pagination requests the next source page', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    for (final source in allSources()) {
      await store.setSourceEnabled(source.id, source.id == 'niacg');
    }
    final feed = _CategoryFeed();
    await tester.pumpWidget(
      MaterialApp(
        home: HomeCategoryScreen(
          title: '3D区',
          items: const [],
          store: store,
          webSearch: feed,
          onOpen: (_, {playlist}) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(feed.pages, [1]);
    await tester.tap(find.text('下一页'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('下一页'));
    await tester.pumpAndSettle();
    expect(feed.pages, [1, 2]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('H-6/J-7 known gallery totals enable a real last-page request; picking a source reloads from it', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    final source = _GalleryFixture();
    await tester.pumpWidget(
      MaterialApp(
        home: GallerySectionScreen(
          title: '最新套图',
          category: GalleryCategory.photo,
          sources: [source],
          initialItems: [(source, source.item)],
          initialLastPage: 3,
          store: store,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.ensureVisible(find.text('尾页'));
    await tester.tap(find.text('尾页'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(source.loadedPages, [3]);
    await tester.tap(find.byKey(const ValueKey('gallery-source-filter')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('测试画廊').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(source.loadedPages, [3, 1]);
    final tail = tester.widget<TextButton>(
      find.ancestor(of: find.text('尾页'), matching: find.byType(TextButton)),
    );
    expect(tail.onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'H-2 shorts can swipe forward and back without creating hidden decoders',
    (tester) async {
      _phone(tester);
      final store = await _store();
      await store.setProxyEnabled(true);
      await tester.pumpWidget(
        MaterialApp(
          home: ShortsScreen(
            store: store,
            visible: false,
            searchItems: List.generate(10, (index) => _video('scroll$index')),
            searchQuery: '',
          ),
        ),
      );
      await tester.pump();
      final view = find.byType(PageView);
      await tester.drag(view, const Offset(0, -700));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.widget<PageView>(view).controller!.page, closeTo(1, 0.05));
      await tester.drag(view, const Offset(0, 700));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.widget<PageView>(view).controller!.page, closeTo(0, 0.05));
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    },
  );
}

class _GalleryFixture extends GallerySource {
  final loadedPages = <int>[];
  @override
  String get id => 'fake';
  @override
  String get name => '测试画廊';
  @override
  GalleryCategory get category => GalleryCategory.photo;
  @override
  String get homepage => 'https://example.test/';
  GalleryItem get item =>
      const GalleryItem(id: 'gallery', title: '画廊测试', source: 'fake');
  @override
  Future<GalleryResult> home({int page = 1}) async {
    loadedPages.add(page);
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: [item],
      page: page,
      totalPages: 3,
      hasNext: page < 3,
    );
  }

  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      home(page: page);
  @override
  Future<GalleryDetail> detail(String id) async => GalleryDetail(
    item: item,
    chapters: const [GalleryChapter(id: '_', title: '原图')],
  );
  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async =>
      const [
        GalleryPage(
          url: 'https://example.test/original.jpg',
          width: 2400,
          height: 3200,
        ),
      ];
}

class _CategoryFeed implements WebSearchHandler {
  final pages = <int>[];
  @override
  Future<SourceResult> search(
    Source source,
    String query, {
    int page = 1,
  }) async {
    pages.add(page);
    return SourceResult(
      sourceId: source.id,
      sourceName: source.name,
      items: List.generate(
        13,
        (index) => VideoItem(
          id: 'page$page-$index',
          title: '第$page页视频$index',
          source: source.id,
          keywords: const ['测试分类'],
        ),
      ),
    );
  }
}
