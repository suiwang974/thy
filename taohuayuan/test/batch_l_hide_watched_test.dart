import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/home_sections.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/home_screen.dart';

import 'support/fake_webview.dart';

/// 批 L-6：首页“不重复”开关——默认关，点开后观看历史里的条目
/// 哪个区都不再推（推荐/3D区/国产区/外国区/短视频区 + 查看更多）。
/// 用户正在测试、大多只看几秒，先关着；正经想看时再手动开。
void main() {
  VideoItem item(String source, int i) => VideoItem(
    id: '$source-$i',
    title: '$source 第 $i 条',
    source: source,
    pageUrl: 'https://example.test/$source/$i',
  );

  group('L-6 Store：开关默认关，历史 id 轻量取', () {
    test('hideWatched 默认 false，set 后持久化', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await Store.load();
      expect(store.hideWatched, isFalse);
      await store.setHideWatched(true);
      expect(store.hideWatched, isTrue);
      final reloaded = await Store.load();
      expect(reloaded.hideWatched, isTrue);
      await reloaded.setHideWatched(false);
      expect((await Store.load()).hideWatched, isFalse);
    });

    test('historyIds 返回看过的 id，不解析整条 JSON', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await Store.load();
      expect(store.historyIds(), isEmpty);
      await store.addHistory(item('kfan2', 1));
      await store.addHistory(item('91hub', 2));
      expect(store.historyIds(), {'kfan2-1', '91hub-2'});
    });
  });

  group('L-6 分区：excludeIds 哪个区都不进', () {
    test('homeSectionItems：看过的 推荐/3D区 都不进，没看过的照进', () {
      final watched = item('kfan2', 1);
      final fresh = item('kfan2', 2);
      expect(
        homeSectionItems(
          '推荐',
          [watched, fresh],
          <String>{},
          excludeIds: {'kfan2-1'},
        ).map((v) => v.id).toList(),
        ['kfan2-2'],
      );
      expect(
        homeSectionItems(
          '3D区',
          [watched, fresh],
          <String>{},
          excludeIds: {'kfan2-1'},
        ).map((v) => v.id).toList(),
        ['kfan2-2'],
      );
      // 不传 excludeIds：看过的照样进（开关关着的行为）。
      expect(
        homeSectionItems('推荐', [watched, fresh], <String>{}).length,
        2,
      );
    });

    test('homeDisplaySections：看过的五个区全都不出', () {
      final feed = <VideoItem>[
        item('kfan2', 1),
        item('kfan2', 2),
        item('91hub', 1),
        item('eporner', 1),
      ];
      final sections = homeDisplaySections(
        feed,
        const [],
        <String>{},
        excludeIds: {'kfan2-1', '91hub-1', 'eporner-1'},
      );
      final all = sections.values.expand((l) => l).map((v) => v.id).toList();
      expect(all, isNot(contains('kfan2-1')));
      expect(all, isNot(contains('91hub-1')));
      expect(all, isNot(contains('eporner-1')));
      expect(all, contains('kfan2-2'));
    });
  });

  group('L-6 首页：标题栏有“不重复”按钮，点一下开/关', () {
    testWidgets('按钮在，点击切换 Store 开关', (tester) async {
      WebViewPlatform.instance = FakeWebViewPlatform();
      SharedPreferences.setMockInitialValues({});
      final store = await Store.load();
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(store: store, autoLoad: false, onAuthorTap: (_) {}),
        ),
      );
      await tester.pump();
      expect(find.text('不重复'), findsOneWidget);
      expect(store.hideWatched, isFalse);

      await tester.tap(find.text('不重复'));
      await tester.pump();
      expect(store.hideWatched, isTrue);

      await tester.tap(find.text('不重复'));
      await tester.pump();
      expect(store.hideWatched, isFalse);
      expect(tester.takeException(), isNull);
    });
  });
}
