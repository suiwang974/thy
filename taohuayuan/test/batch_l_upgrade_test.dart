import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/ui/official_player_page.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'batch_i_player_test.dart' show openOfficial, phone, store;
import 'support/fake_video_player.dart';
import 'support/fake_webview.dart';

/// 批 L-3 播中升级 widget 测试：官方播放器在播 m3u8（N-6b 不自动切），
/// Dart 嗅探看到媒体 → 跑一轮原生桥 → 抓到 mp4 候选 → 试播验过 →
/// 切原生；官方 WebView 暂停留下，之后点「没画面？用官方播放器」
/// 直接复用它，不重嵌。

const _snifferChannel = MethodChannel('taohuayuan/sniffer');

/// 官方页里 video 元素的假数据：m3u8 在播、30 秒处、120 秒全片、
/// 1920×1080（带分辨率元数据，linesOf 才把它当线路）。
String _collectJson() => jsonEncode({
      'title': '测试',
      'videos': [
        {
          'src': 'https://example.test/stream.m3u8',
          'paused': false,
          'currentTime': 30,
          'duration': 120,
          'videoWidth': 1920,
          'videoHeight': 1080,
        },
      ],
      'resources': [],
      'links': [],
      'html': '',
      'iframes': 0,
      'crossOrigin': 0,
      'iframeSrcs': [],
      'videoObjects': [],
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeWebViewPlatform web;
  var candidatesReply = <Map<String, Object?>>[];

  setUp(() {
    web = FakeWebViewPlatform();
    WebViewPlatform.instance = web;
    final previousVideo = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = FakeVideoPlayerPlatform();
    addTearDown(() => VideoPlayerPlatform.instance = previousVideo);
    candidatesReply = <Map<String, Object?>>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_snifferChannel, (MethodCall call) async {
      if (call.method == 'getCandidates') return candidatesReply;
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_snifferChannel, null);
  });

  /// 官方页就绪：进官方页、触发 onPageFinished、挂好 JS 求值钩子。
  Future<FakeWebViewController> openOfficialWithSniff(
    WidgetTester tester,
  ) async {
    phone(tester);
    await openOfficial(tester, await store());
    final controller = web.controllers.single;
    controller.evaluate = (js) {
      if (js.contains('Math.floor(v.currentTime)')) return 30;
      if (js.contains('setResourceTimingBufferSize')) {
        return '{"playing":1}';
      }
      if (js.contains('ogVideo')) return _collectJson();
      if (js.contains('__thyOfficialLayout')) return 'true';
      return '{}';
    };
    controller.delegate!.finished!(controller.url!);
    await tester.pump();
    return controller;
  }

  /// 推进到第一次 _pollEmbed 轮询跑完（3 秒 tick + 嗅探 1 秒等待）。
  Future<void> pumpFirstPoll(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 2));
  }

  testWidgets('L-3 官方播 m3u8 时原生桥抓到 mp4，试播验过切原生', (tester) async {
    candidatesReply = [
      {
        'url': 'https://example.test/video.mp4',
        'headers': <String, String>{},
        'referer': 'https://example.test/',
        'mime': 'video/mp4',
        'confidence': 0.9,
        'source': 'network',
        'expiresAt': null,
      },
    ];
    final controller = await openOfficialWithSniff(tester);
    expect(find.byType(OfficialPlayerPage), findsOneWidget);
    await pumpFirstPoll(tester);
    // 试播 2 秒验证窗。
    await tester.pump(const Duration(seconds: 3));
    // 切过去了：原生播放区出现，官方页没了，官方页视频先被暂停。
    expect(find.byKey(const ValueKey('player-video')), findsOneWidget);
    expect(find.byType(OfficialPlayerPage), findsNothing);
    expect(
      controller.scripts.any((s) => s.contains('v.pause()')),
      isTrue,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 25));
    expect(tester.takeException(), isNull);
  });

  testWidgets('L-3 切原生后点官方按钮，复用已暂停的官方页不重嵌', (tester) async {
    candidatesReply = [
      {
        'url': 'https://example.test/video.mp4',
        'headers': <String, String>{},
        'referer': 'https://example.test/',
        'mime': 'video/mp4',
        'confidence': 0.9,
        'source': 'network',
        'expiresAt': null,
      },
    ];
    await openOfficialWithSniff(tester);
    await pumpFirstPoll(tester);
    await tester.pump(const Duration(seconds: 3));
    expect(find.byKey(const ValueKey('player-video')), findsOneWidget);
    expect(web.controllers.length, 1);
    await tester.tap(find.text('没画面？用官方播放器'));
    await tester.pump();
    // 回官方了，但没新建 WebViewController——复用的是升级时留下的那页。
    expect(find.byType(OfficialPlayerPage), findsOneWidget);
    expect(web.controllers.length, 1);
    expect(web.controllers.single.url, 'https://example.test/watch/1');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 25));
    expect(tester.takeException(), isNull);
  });

  testWidgets('L-3 原生桥抓不到候选，锁官方、继续留在官方页', (tester) async {
    candidatesReply = [];
    await openOfficialWithSniff(tester);
    await pumpFirstPoll(tester);
    // 一轮 10 秒预算跑完（每秒轮询一次，抓不到就锁官方）。
    await tester.pump(const Duration(seconds: 11));
    expect(find.byType(OfficialPlayerPage), findsOneWidget);
    expect(find.byKey(const ValueKey('player-video')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 25));
    expect(tester.takeException(), isNull);
  });
}
