import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/official_player_layout.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/official_player_page.dart';
import 'package:taohuayuan/ui/player_screen.dart';
import 'package:taohuayuan/ui/widgets.dart';

import 'support/fake_webview.dart';

void phone(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(() {
    tester.view.resetDevicePixelRatio();
    tester.view.resetPhysicalSize();
  });
}

Future<Store> store() async {
  SharedPreferences.setMockInitialValues({});
  final store = await Store.load();
  await store.setTranslateEnabled(false);
  return store;
}

Future<void> openOfficial(WidgetTester tester, Store store) async {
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

void main() {
  late FakeWebViewPlatform web;
  setUp(() {
    web = FakeWebViewPlatform();
    WebViewPlatform.instance = web;
  });

  testWidgets(
    'J-4/J-5 official page fills the phone with a floating bar and a rotate button',
    (tester) async {
      phone(tester);
      await openOfficial(tester, await store());
      expect(find.byType(OfficialPlayerPage), findsOneWidget);
      expect(find.byKey(const ValueKey('player-video')), findsNothing);
      expect(find.text('相关影片'), findsNothing);
      // 批 J-4：没有 AppBar 压着，WebView 从屏幕顶一直铺到底。
      expect(find.byType(AppBar), findsNothing);
      final rect = tester.getRect(find.byKey(const ValueKey('fake-web-view')));
      expect(rect.width, 390);
      expect(rect.height, greaterThan(800));
      // 批 O-2：顶栏 4 颗 IconButton（返回 / 静音 / 刷新 / 旋转），原来 3 颗。
      expect(
        find.descendant(
          of: find.byType(OfficialPlayerPage),
          matching: find.byType(IconButton),
        ),
        findsNWidgets(4),
      );
      // v33：“重试直链” TextButton 已拿掉（官方播放器是唯一正路，
      // 不再拿重试直链当兜底），顶栏只剩 4 颗 IconButton。
      expect(
        find.descendant(
          of: find.byType(OfficialPlayerPage),
          matching: find.byType(TextButton),
        ),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('official-player-rotate')),
        findsOneWidget,
      );
      expect(web.controllers.single.url, 'https://example.test/watch/1');
      await tester.tap(find.byKey(const ValueKey('official-player-back')));
      await tester.pump();
      expect(find.byType(OfficialPlayerPage), findsNothing);
      expect(find.text('详情标题'), findsWidgets);
      expect(web.controllers.single.url, 'about:blank');
      expect(
        web.controllers.single.scripts.any((s) => s.contains('v.pause()')),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 25));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'I-6 official completion injects player focus without forcing mute or autoplay',
    (tester) async {
      phone(tester);
      await openOfficial(tester, await store());
      final controller = web.controllers.single;
      controller.delegate!.finished!(controller.url!);
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(controller.scripts, contains(officialPlayerLayoutJs));
      expect(officialPlayerLayoutJs, isNot(contains('.muted =')));
      expect(officialPlayerLayoutJs, isNot(contains('.play()')));
      expect(officialPlayerLayoutJs, contains('allowfullscreen'));
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byType(OfficialPlayerPage), findsNothing);
      expect(find.byKey(const ValueKey('player-video')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 25));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'I-6 official timeout exposes refresh and retry; refresh has a fresh deadline',
    (tester) async {
      phone(tester);
      await openOfficial(tester, await store());
      await tester.pump(const Duration(seconds: 15));
      expect(find.text('官方播放器网络加载超时'), findsOneWidget);
      // v33：顶栏“重试直链”已拿掉；超时后重试走报错卡片里的
      // “重试官方播放器”（唯一正路）。
      expect(
        find.byKey(const ValueKey('official-web-retry')),
        findsOneWidget,
      );
      // 批 Q-1：顶栏 3 秒无操作自藏——先点一下屏幕唤出控制条，再点刷新。
      // 点左上角空白处（别点到居中的报错卡片上的“重试官方播放器”按钮）。
      await tester.tapAt(const Offset(20, 100));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('official-player-reload')));
      await tester.pump();
      expect(web.controllers.length, 2);
      expect(web.controllers.first.url, 'about:blank');
      expect(find.text('官方播放器网络加载超时'), findsNothing);
      await tester.pump(const Duration(seconds: 14));
      expect(find.text('官方播放器网络加载超时'), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('官方播放器网络加载超时'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 25));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'J-2 failed image retries itself three times before showing the retry button',
    (tester) async {
      phone(tester);
      final client = ImageClient();
      debugNetworkImageHttpClientProvider = () => client;
      addTearDown(() {
        debugNetworkImageHttpClientProvider = null;
        PaintingBinding.instance.imageCache.clear();
      });
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 112,
              height: 63,
              child: PosterThumb(
                item: VideoItem(
                  id: 'related-image',
                  title: '相关影片',
                  source: 'fixture',
                  poster: 'https://example.test/related.jpg',
                  pageUrl: 'https://example.test/watch/1',
                ),
                width: 112,
                height: 63,
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      // 批 M-1：_load 多一帧才建出 NetworkImage，第一次请求的失败要再等
      // 一轮 pump 才进 errorBuilder、把退避计时器排上。
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      // 第一次失败不立刻露重试按钮，先自己重试（1s、2s、4s 退避）。
      expect(find.byKey(const ValueKey('quality-image-retry')), findsNothing);
      expect(client.requests, hasLength(1));
      for (final wait in [1, 2, 4]) {
        await tester.pump(Duration(seconds: wait));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        // 批 M-1：_load 多一帧才建出图，这次请求的失败要再等一帧才进
        // errorBuilder、把下一次退避排上；少了这一帧，整条重试链每轮
        // 都慢一拍、3 轮只跑出 2 次请求。
        await tester.pump();
      }
      expect(client.requests, hasLength(4));
      expect(find.byKey(const ValueKey('quality-image-retry')), findsOneWidget);
      expect(
        client.requests
            .map((r) => r.headers.values['Referer'])
            .toSet(),
        {'https://example.test/watch/1'},
      );
      client.status = 200;
      await tester.tap(find.byKey(const ValueKey('quality-image-retry')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      await tester.pump();
      expect(client.requests, hasLength(5));
      expect(find.byKey(const ValueKey('quality-image-retry')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      debugNetworkImageHttpClientProvider = null;
    },
  );

  testWidgets('J-2 hung image retries itself, then reaches retry instead of spinning forever', (
    tester,
  ) async {
    phone(tester);
    final client = ImageClient()..hang = true;
    debugNetworkImageHttpClientProvider = () => client;
    addTearDown(() {
      debugNetworkImageHttpClientProvider = null;
      PaintingBinding.instance.imageCache.clear();
    });
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 112,
            height: 63,
            child: QualityImage(url: 'https://example.test/stall.jpg'),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 12));
    // 12 秒没出图先自己重试，不是一上来就挂重试按钮。
    expect(find.byKey(const ValueKey('quality-image-retry')), findsNothing);
    // 三次重试各等一个 12 秒期限（1s、2s、4s 退避夹在中间），
    // 第四次期限到才露出手动重试。
    // 批 M-1：一次 pump 到底时 _load 的平台通道回包赶不上计时器，
    // 必须一段一段 pump、每段给 runAsync 留真时间让 _load 跑完。
    for (final wait in [1, 12, 2, 12, 4, 12]) {
      await tester.pump(Duration(seconds: wait));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    expect(find.byKey(const ValueKey('quality-image-retry')), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox());
    client.pending.complete(ImageResponse(503));
    await tester.pump();
    debugNetworkImageHttpClientProvider = null;
  });
}

class ImageClient implements HttpClient {
  final requests = <ImageRequest>[];
  final pending = Completer<HttpClientResponse>();
  int status = 503;
  bool hang = false;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final request = ImageRequest(this);
    requests.add(request);
    return request;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ImageRequest implements HttpClientRequest {
  ImageRequest(this.client);
  final ImageClient client;
  @override
  final ImageHeaders headers = ImageHeaders();
  @override
  Future<HttpClientResponse> close() async =>
      client.hang ? client.pending.future : ImageResponse(client.status);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ImageHeaders implements HttpHeaders {
  final values = <String, Object>{};
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name] = value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ImageResponse extends Stream<List<int>> implements HttpClientResponse {
  ImageResponse(this.statusCode);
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
