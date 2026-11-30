import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/fullscreen_controls.dart';
import 'package:taohuayuan/services/official_player_layout.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/services/traffic_stats.dart';
import 'package:taohuayuan/ui/official_player_page.dart';
import 'package:taohuayuan/ui/player_screen.dart';

import 'support/fake_video_player.dart';
import 'support/fake_webview.dart';

void main() {
  group('V33 官方播放器黑屏：竖屏满宽 + 裸 video 也算播放器', () {
    test('竖屏 root/video 宽 100%（满宽自然高），100vh 只在横屏', () {
      // v32 把“自然尺寸”理解错了：他要的是别拉 100vh，不是连满宽都不要。
      expect(
        officialPlayerLayoutJs,
        contains('[data-thy-player="root"]{width:100%!important'),
      );
      expect(
        officialPlayerLayoutJs,
        contains('html[data-thy-landscape="1"] [data-thy-player="root"]'),
      );
      expect(officialPlayerLayoutJs, contains('min-height:100vh'));
      // 100vh 只出现两次，且都在横屏选择器那两行里（root + video）。
      expect('100vh'.allMatches(officialPlayerLayoutJs).length, 2);
      expect('100dvh'.allMatches(officialPlayerLayoutJs).length, 2);
    });

    test('hasPlayer 认裸 video：尺寸没到 120x60 也算有播放器', () {
      // rule34 的 Plyr 是 CDN 异步加载的，包层出来之前页里只有一个裸
      // video，元数据没回来尺寸可能还很小；按旧阈值报 false，Q-2 黑盖
      // 就一直不揭，用户等不及点返回，留下“官方播放器已关闭”。
      expect(officialPlayerLayoutJs, contains("el.tagName === 'VIDEO'"));
      expect(officialPlayerLayoutJs, contains('hasPlayer'));
    });

    test('布局脚本先停后播：用户没碰页面之前 video 一律 pause + 不预加载', () {
      expect(officialPlayerLayoutJs, contains('pauseAutoplay'));
      expect(officialPlayerLayoutJs, contains('__thyUserTouched'));
      expect(officialPlayerLayoutJs, contains("preload = 'none'"));
      // 仍不许替用户点播、不改静音（K-5/I-6 的红线）。
      expect(officialPlayerLayoutJs, isNot(contains('.muted =')));
      expect(officialPlayerLayoutJs, isNot(contains('.play()')));
      expect(officialPlayerLayoutJs, isNot(contains('playTried')));
    });

    test('Q-4 标记的跳过判断已去掉：裸 video 一律补 controls', () {
      // Q-4 已拆，没有任何代码再给 video 打 data-thy-had-controls；
      // 布局脚本里 hasAttribute 的判断跟着去掉，O-2 的裸 video 补 controls 照旧。
      expect(
        officialPlayerLayoutJs,
        isNot(contains("hasAttribute('data-thy-had-controls')")),
      );
      expect(officialPlayerLayoutJs, contains("setAttribute('controls'"));
    });
  });

  group('V33 顶栏底栏自藏：点一下切换', () {
    test('FullscreenControls.toggle：在就藏，不在就出现并重新计时', () {
      final controls = FullscreenControls(
        hideAfter: const Duration(seconds: 3),
      );
      expect(controls.visible, isTrue);
      controls.toggle(isPlaying: true);
      expect(controls.visible, isFalse);
      controls.toggle(isPlaying: true);
      expect(controls.visible, isTrue);
      // 暂停时出现后不计时（poke(isPlaying: false) 的老规矩）。
      controls.hide();
      controls.toggle(isPlaying: false);
      expect(controls.visible, isTrue);
    });

    testWidgets('转屏键在 Listener 外面：点它只转屏，不唤出顶栏', (tester) async {
      var rotated = 0;
      var poked = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: OfficialPlayerPage(
            onBack: () {},
            onReload: () {},
            onToggleRotate: () => rotated++,
            onToggleMute: () {},
            isMuted: false,
            isLandscape: false,
            // 顶栏已自藏：悬浮键在外面，点它不能触发 Listener 的唤出。
            controlsVisible: false,
            onPointerDown: () => poked++,
            child: const SizedBox.expand(),
          ),
        ),
      );
      expect(
        find.byKey(const ValueKey('official-player-rotate')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('official-player-rotate')));
      await tester.pump();
      expect(rotated, 1);
      // v32 的 bug：点转屏键会先触发祖先 Listener 的 poke（顶栏回来、
      // 第一下还被吃掉）。v33 挪出去以后，点键不唤出。
      expect(poked, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('原生竖屏：播起来 3 秒后顶栏底栏都藏，点视频区再出现', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(() {
        tester.view.resetDevicePixelRatio();
        tester.view.resetPhysicalSize();
      });
      WebViewPlatform.instance = FakeWebViewPlatform();
      final native = FakeVideoPlayerPlatform();
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = native;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      SharedPreferences.setMockInitialValues({});
      final store = await Store.load();
      await store.setTranslateEnabled(false);
      await tester.pumpWidget(
        MaterialApp(
          home: PlayerScreen(
            item: const VideoItem(
              id: 'v33-native',
              title: '原生自藏',
              source: 'eporner',
              pageUrl: 'https://example.test/watch/1',
              durationSec: 120,
              streamUrl: 'https://cdn.example.test/v33.mp4',
            ),
            store: store,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(seconds: 1));
      // 原生播出来了：顶栏浮层和底栏都在。
      expect(
        find.byKey(const ValueKey('native-player-back')),
        findsOneWidget,
      );
      List<double> barOpacities() => tester
          .widgetList<AnimatedOpacity>(find.byType(AnimatedOpacity))
          .map((w) => w.opacity)
          .toList();
      expect(barOpacities(), [1.0, 1.0]);
      // 播起来 3 秒无操作：两条栏都藏了（v33 之前竖屏是常显的，等于没改）。
      // 多 pump 1 秒：原生初始化完成才 poke 起计时，晚一点也别误判。
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(barOpacities(), [0.0, 0.0]);
      // 点视频区（16:9 框中间、顶栏底栏之间）再出现。
      await tester.tapAt(const Offset(195, 110));
      await tester.pump(const Duration(milliseconds: 400));
      expect(barOpacities(), [1.0, 1.0]);
      // 再点一下立刻又藏了，不用等 3 秒。
      await tester.tapAt(const Offset(195, 110));
      await tester.pump(const Duration(milliseconds: 400));
      expect(barOpacities(), [0.0, 0.0]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 25));
      expect(tester.takeException(), isNull);
    });
  });

  group('V33 流量统计', () {
    test('记数 + 格式化 + 清零', () async {
      SharedPreferences.setMockInitialValues({});
      final stats = TrafficStats.instance;
      stats.resetForTesting();
      await stats.load();
      stats.addHomeBytes(270452);
      stats.countOfficialOpen();
      stats.countOfficialOpen();
      stats.countHiddenSniff();
      expect(stats.homeBytes, 270452);
      expect(TrafficStats.formatBytes(270452), '264.1 KB');
      expect(TrafficStats.formatBytes(2048), '2.0 KB');
      expect(TrafficStats.formatBytes(3 * 1024 * 1024), '3.0 MB');
      expect(stats.officialOpens, 2);
      expect(stats.hiddenSniffs, 1);
      await stats.reset();
      expect(stats.homeBytes, 0);
      expect(stats.officialOpens, 0);
      expect(stats.hiddenSniffs, 0);
      stats.resetForTesting();
    });
  });
}
