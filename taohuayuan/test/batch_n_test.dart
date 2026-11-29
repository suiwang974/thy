import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:taohuayuan/data/gallery_sources.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/cover_disk_cache.dart';
import 'package:taohuayuan/services/home_sections.dart';
import 'package:taohuayuan/services/official_player_layout.dart';
import 'package:taohuayuan/services/shorts_preload.dart';
import 'package:taohuayuan/services/sniffer.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/shorts_screen.dart';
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

/// 批 N 的短视频泵法：沿用 K-4——搜索流第 2 页经 loader 回来，条目自带直链、
/// 16:9 横片，走原生播放器（假播放器 1920x1080）。
Future<void> _pumpShorts(
  WidgetTester tester,
  Store store,
  List<VideoItem> Function() items,
) async {
  _phone(tester);
  WebViewPlatform.instance = FakeWebViewPlatform();
  ShortsPlaybackGate.setPlayerActive(false);
  final native = FakeVideoPlayerPlatform();
  final previous = VideoPlayerPlatform.instance;
  VideoPlayerPlatform.instance = native;
  addTearDown(() => VideoPlayerPlatform.instance = previous);
  await tester.pumpWidget(
    MaterialApp(
      home: ShortsScreen(
        store: store,
        searchQuery: 'k',
        searchItems: const [],
        searchPageLoader: (query, page) async {
          if (page != 2) return [];
          return items();
        },
      ),
    ),
  );
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  group('N-1 yandere 阅读器用原图', () {
    test('有 file_url 时用原图，不用预览图', () {
      final item = YandereGallerySource.parsePost({
        'id': 123456,
        'tags': '1girl',
        'preview_url': 'https://files.yande.re/preview/abc.jpg',
        'file_url': 'https://files.yande.re/image/abc.jpg',
      });
      expect(item.originalUrl, 'https://files.yande.re/image/abc.jpg');
      expect(
        YandereGallerySource.chapterImageUrl(item),
        'https://files.yande.re/image/abc.jpg',
      );
    });

    test('没有 file_url 时回落封面', () {
      final item = YandereGallerySource.parsePost({
        'id': 123457,
        'tags': '1girl',
        'preview_url': 'https://files.yande.re/preview/abd.jpg',
        'file_url': '',
      });
      expect(
        YandereGallerySource.chapterImageUrl(item),
        'https://files.yande.re/preview/abd.jpg',
      );
    });
  });

  group('N-2 磁盘缓存跟随重定向', () {
    test('301/302/303/307/308 + Location → 目标地址', () {
      final current = Uri.parse('https://example.test/a.jpg');
      for (final code in [301, 302, 303, 307, 308]) {
        expect(
          CoverDiskCache.redirectTarget(
            code,
            'https://cdn.test/b.jpg',
            current,
          ),
          Uri.parse('https://cdn.test/b.jpg'),
        );
      }
    });

    test('相对 Location 按当前地址解析', () {
      expect(
        CoverDiskCache.redirectTarget(
          302,
          '/img/b.jpg',
          Uri.parse('https://example.test/a/b.jpg'),
        ),
        Uri.parse('https://example.test/img/b.jpg'),
      );
    });

    test('无 Location / 非重定向状态码 → null', () {
      final current = Uri.parse('https://example.test/a.jpg');
      expect(CoverDiskCache.redirectTarget(302, null, current), isNull);
      expect(CoverDiskCache.redirectTarget(302, '', current), isNull);
      expect(CoverDiskCache.redirectTarget(200, '/b.jpg', current), isNull);
      expect(CoverDiskCache.redirectTarget(404, '/b.jpg', current), isNull);
    });
  });

  group('N-3 缓存下不到时回落 NetworkImage', () {
    testWidgets('缓存 3 次重试耗尽后走网络，网络也失败才露重试', (tester) async {
      final cacheDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('cover-n3-'),
      ))!;
      addTearDown(() async {
        CoverDiskCache.directoryOverride = null;
        debugNetworkImageHttpClientProvider = null;
        PaintingBinding.instance.imageCache.clear();
        await tester.runAsync(() => cacheDir.delete(recursive: true));
      });
      CoverDiskCache.directoryOverride = () => cacheDir;
      // 假图床恒 503：缓存下载和 NetworkImage 走的都是它。
      final client = _N3ImageClient()..status = 503;
      debugNetworkImageHttpClientProvider = () => client;
      // _load 在 initState 里发起真实文件 I/O：必须在 runAsync 里 pump，
      // 不然那次 I/O 在假时间区里永远回不来（M-1 已实测）。
      await tester.runAsync(() async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 112,
                height: 63,
                child: QualityImage(url: 'https://example.test/n3.jpg'),
              ),
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      // 缓存轮：3 次退避重试（1s、2s、4s）都失败。
      for (final wait in [1, 2, 4]) {
        await tester.pump(Duration(seconds: wait));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        await tester.pump();
      }
      // 耗尽后不露重试按钮，改走 NetworkImage（Image 出现）。
      expect(find.byKey(const ValueKey('quality-image-retry')), findsNothing);
      expect(find.byType(Image), findsOneWidget);
      // 网络轮：3 次退避重试也失败后，才露重试按钮。
      for (final wait in [1, 2, 4]) {
        await tester.pump(Duration(seconds: wait));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        await tester.pump();
      }
      expect(find.byKey(const ValueKey('quality-image-retry')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      // 批 J-2 同款：debug 变量必须在测试体结束前清掉，tearDown 里清赶不上
      // 测试框架的 _verifyInvariants 检查。
      debugNetworkImageHttpClientProvider = null;
    });
  });

  group('N-4 短视频放大镜是切换', () {
    test('toggleShortsZoom 在 1.0 和 2.0 之间切换', () {
      expect(toggleShortsZoom(1.0), 2.0);
      expect(toggleShortsZoom(2.0), 1.0);
      expect(toggleShortsZoom(1.5), 1.0);
      expect(toggleShortsZoom(3.0), 1.0);
    });

    testWidgets('放大镜点一下放大、再点一下还原', (tester) async {
      final store = await _store();
      await _pumpShorts(tester, store, () => const [
        VideoItem(
          id: 'n4',
          title: '横片标题',
          source: 'rule34videos',
          durationSec: 30,
          coverAspect: 16 / 9,
          streamUrl: 'https://cdn.example.test/n4.mp4',
        ),
      ]);
      expect(find.text('横屏看'), findsOneWidget);
      final zoomButton = find.byIcon(Icons.zoom_in);
      expect(zoomButton, findsOneWidget);
      await tester.tap(zoomButton);
      await tester.pump();
      expect(_hasZoomedTransform(tester), isTrue);
      expect(
        find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == '还原原尺寸',
        ),
        findsOneWidget,
      );
      await tester.tap(zoomButton);
      await tester.pump();
      expect(_hasZoomedTransform(tester), isFalse);
      expect(
        find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == '去黑边（2倍）',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('N-5 短视频横屏刷', () {
    testWidgets('横屏看进横屏刷，滑到下一条仍在横屏，退出回竖屏', (tester) async {
      // 录下 SystemChrome 的调用：断言真的锁了横屏 / 回了竖屏。
      final platformCalls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            platformCalls.add(call);
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding
            .instance
            .defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final store = await _store();
      await _pumpShorts(tester, store, () => const [
        VideoItem(
          id: 'n5a',
          title: '横片一',
          source: 'rule34videos',
          durationSec: 30,
          coverAspect: 16 / 9,
          streamUrl: 'https://cdn.example.test/n5a.mp4',
        ),
        VideoItem(
          id: 'n5b',
          title: '横片二',
          source: 'rule34videos',
          durationSec: 30,
          coverAspect: 16 / 9,
          streamUrl: 'https://cdn.example.test/n5b.mp4',
        ),
      ]);
      expect(find.text('横屏看'), findsWidgets);
      await tester.tap(find.text('横屏看').first);
      await tester.pump();
      await tester.pump();
      // 进了横屏刷：退出按钮出现、药丸消失、方向锁了横屏。
      expect(find.byKey(const ValueKey('feed-landscape-exit')), findsOneWidget);
      expect(find.text('横屏看'), findsNothing);
      expect(
        platformCalls.any(
          (c) =>
              c.method == 'SystemChrome.setPreferredOrientations' &&
              c.arguments.toString().contains('landscapeLeft'),
        ),
        isTrue,
      );
      // 滑到下一条：仍在横屏刷（退出按钮还在、药丸不重现）。
      await tester.fling(find.byType(PageView), const Offset(0, -500), 800);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(find.byKey(const ValueKey('feed-landscape-exit')), findsOneWidget);
      expect(find.text('横屏看'), findsNothing);
      // 点退出：回竖屏，药丸重现。
      await tester.tap(find.byKey(const ValueKey('feed-landscape-exit')));
      await tester.pump();
      await tester.pump();
      expect(find.text('横屏看'), findsWidgets);
      expect(find.byKey(const ValueKey('feed-landscape-exit')), findsNothing);
      expect(
        platformCalls.any(
          (c) =>
              c.method == 'SystemChrome.setPreferredOrientations' &&
              c.arguments.toString().contains('portraitUp'),
        ),
        isTrue,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('N-6a 官方播放器布局 JS 不藏站内播放按钮', () {
    test('root 永不取裸 video：取父容器', () {
      // 旧代码 `closest(playerSelectors) || media` 在自绘播放器上 root 就是
      // 裸 video，随后 walk-up 把 video 的兄弟（播放键、控制条）全藏掉。
      expect(
        officialPlayerLayoutJs,
        contains('media.parentElement !== document.body'),
      );
      expect(
        officialPlayerLayoutJs,
        isNot(contains('closest(playerSelectors) || media;')),
      );
    });

    test('自绘播放器能被找到：class/id 含 player 的兜底选择器', () {
      expect(officialPlayerLayoutJs, contains('[class*="player"'));
      expect(officialPlayerLayoutJs, contains('[id*="player"'));
    });

    test('绝不替用户点播：K-5/I-6 的规矩，JS 里不许出现 .play()', () {
      // 2026-11-29 修正：之前写的 playTried 一次性点播跟“不改静音/自动播放”
      // 的旧规矩打架，全量测试 K-5/I-6 因此挂了 2 条，已删。kfan2 黑屏靠
      // root 不取裸 video 修（播放键露出来用户自己点），不靠自动播。
      expect(officialPlayerLayoutJs, isNot(contains('.play()')));
      expect(officialPlayerLayoutJs, isNot(contains('playTried')));
    });
  });

  group('N-6b 自动切线只切直接文件', () {
    const page = 'https://www.kfan2.com/v/8cacbb947d';
    SniffedMedia media(String kind, [String url = 'https://cdn.example.com/v.mp4']) =>
        SniffedMedia(url: url, kind: kind);

    test('mp4 新地址可以切', () {
      expect(
        SniffedMedia.shouldAutoSwitch(media('mp4'), pageUrl: page),
        isTrue,
      );
    });

    test('webm 新地址可以切', () {
      expect(
        SniffedMedia.shouldAutoSwitch(
          media('webm', 'https://cdn.example.com/v.webm'),
          pageUrl: page,
        ),
        isTrue,
      );
    });

    test('m3u8 不自动切（原生常播不了，切过去就闪回）', () {
      expect(
        SniffedMedia.shouldAutoSwitch(
          media('m3u8', 'https://cdn.example.com/v.m3u8'),
          pageUrl: page,
        ),
        isFalse,
      );
    });

    test('ts / blob 不自动切', () {
      expect(
        SniffedMedia.shouldAutoSwitch(
          media('ts', 'https://cdn.example.com/v.ts'),
          pageUrl: page,
        ),
        isFalse,
      );
      expect(
        SniffedMedia.shouldAutoSwitch(
          media('blob', 'blob:https://www.kfan2.com/abc'),
          pageUrl: page,
        ),
        isFalse,
      );
    });

    test('空 / 已是当前流 / 已切过的 URL 不切', () {
      expect(SniffedMedia.shouldAutoSwitch(null, pageUrl: page), isFalse);
      expect(
        SniffedMedia.shouldAutoSwitch(
          media('mp4'),
          currentStreamUrl: 'https://cdn.example.com/v.mp4',
          pageUrl: page,
        ),
        isFalse,
      );
      expect(
        SniffedMedia.shouldAutoSwitch(
          media('mp4'),
          switchedUrl: 'https://cdn.example.com/v.mp4',
          pageUrl: page,
        ),
        isFalse,
      );
    });

    test('同一页只自动切一次：_play 重置 URL 守卫也防不住循环', () {
      expect(
        SniffedMedia.shouldAutoSwitch(
          media('mp4', 'https://cdn.example.com/other.mp4'),
          switchedPage: page,
          pageUrl: page,
        ),
        isFalse,
      );
      expect(
        SniffedMedia.shouldAutoSwitch(
          media('mp4', 'https://cdn.example.com/other.mp4'),
          switchedPage: 'https://91hubw.com/video/281701/',
          pageUrl: page,
        ),
        isTrue,
      );
    });
  });

  group('N-7 推荐每源上限 + 名单只留真实源', () {
    List<VideoItem> items(String source, int count) => List.generate(
      count,
      (i) => VideoItem(
        id: '$source-$i',
        title: '$source $i',
        source: source,
        pageUrl: 'https://example.com/$source/$i',
      ),
    );

    test('推荐每源最多 3 条', () {
      final all = [
        ...items('kfan2', 5),
        ...items('91hub', 5),
        ...items('eporner', 5),
      ];
      final rec = homeSectionItems(
        '推荐',
        all,
        {},
        perSourceCap: 3,
      );
      expect(rec.length, 9);
      for (final source in ['kfan2', '91hub', 'eporner']) {
        expect(rec.where((v) => v.source == source).length, 3);
      }
    });

    test('被推荐截掉的条仍能进 3D 区', () {
      final ranked = [
        ...items('kfan2', 5),
        ...items('91hub', 5),
        ...items('eporner', 5),
      ];
      final sections = homeDisplaySections(ranked, const [], {});
      final recIds = sections['推荐']!.map((v) => v.id).toSet();
      final d3 = sections['3D区']!;
      // kfan2 第 4、5 条没进推荐，进了 3D 区；推荐里 kfan2 仍是 3 条。
      expect(sections['推荐']!.where((v) => v.source == 'kfan2').length, 3);
      expect(d3.where((v) => v.source == 'kfan2').length, 2);
      expect(d3.map((v) => v.id).toSet().intersection(recIds), isEmpty);
    });

    test('名单里不再有 App 没接的源', () {
      // 批 G-1：iwara 已接（IwaraSource + 3D 区），不再是幻影，从名单里拿掉。
      // 批 G-2：hentaihaven 已接，同理拿掉。
      for (final phantom in [
        'gamcore',
        'porn91',
        'drama91',
        'cool18',
        'cosplaytele',
        'chub',
        'jable',
        'missav',
        'supjav',
        'av123',
        'ixxx',
        'thumbzilla',
        'tubesafari',
      ]) {
        expect(
          homeSectionSources.values.any((s) => s.contains(phantom)),
          isFalse,
          reason: '$phantom 在 App 里没有对应的 Source 类',
        );
      }
      expect(homeSectionSources['3D区'], contains('kfan2'));
      // 批 P-2：91Hub 踢出 3D 区——它首页没有任何 3D 分区，全是真人分类，
      // 之前按源名硬划进来，真人片就混进了 3D区（2026-11-29 用户真机截图）。
      expect(homeSectionSources['3D区'], isNot(contains('91hub')));
      expect(homeSectionSources['国产区'], contains('91hub'));
      expect(homeSectionSources['3D区'], contains('rule34videos'));
      expect(homeSectionSources['外国区'], contains('tikporn'));
    });
  });

  group('N-8 主页两列大图 + 收紧留白（他 17:08 主页截图亲口定）', () {
    test('手机上视频卡片 2 列，卡宽 182、封面高 228', () {
      expect(ContentCardLayout.columns(390), 2);
      expect(ContentCardLayout.columns(320), 2);
      expect(ContentCardLayout.columns(480), 2);
      // 宽屏不动，仍按 160 一列排。
      expect(ContentCardLayout.columns(800), 5);
      final width = ContentCardLayout.width(390);
      expect(width, closeTo(182, 0.01));
      // 封面 0.8 竖版：182 / 0.8 = 227.5，比三列时的 150 高一大截。
      expect(width / 0.8, closeTo(227.5, 0.01));
    });
  });
}

/// 树里有没有处在 2 倍缩放的 Transform（N-4：放大镜是不是真放大了）。
bool _hasZoomedTransform(WidgetTester tester) =>
    tester
        .widgetList<Transform>(find.byType(Transform))
        .any((t) => t.transform.getMaxScaleOnAxis() == 2.0);

/// 批 N-3 用的假图床：沿用 J-2 的 ImageClient 写法，恒回指定状态码。
class _N3ImageClient implements HttpClient {
  final requests = <Uri>[];
  int status = 503;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requests.add(url);
    return _N3ImageRequest(this);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _N3ImageRequest implements HttpClientRequest {
  _N3ImageRequest(this.client);
  final _N3ImageClient client;
  @override
  final HttpHeaders headers = _N3ImageHeaders();
  @override
  Future<HttpClientResponse> close() async => _N3ImageResponse(client.status);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _N3ImageHeaders implements HttpHeaders {
  final values = <String, Object>{};
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name] = value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _N3ImageResponse extends Stream<List<int>> implements HttpClientResponse {
  _N3ImageResponse(this.statusCode);
  static final bytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
  );
  @override
  final int statusCode;
  @override
  int get contentLength => bytes.length;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(bytes).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

