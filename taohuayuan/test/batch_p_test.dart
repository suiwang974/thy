import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/home_sections.dart';
import 'package:taohuayuan/services/official_player_layout.dart';
import 'package:taohuayuan/services/recommend.dart';
import 'package:taohuayuan/services/search_service.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/home_screen.dart';
import 'package:taohuayuan/ui/profile_screen.dart';

import 'support/fake_webview.dart';

/// 批 P：首页分区不再空、3D区不再混真人片（用户 2026-11-29 真机截图）。
void main() {
  VideoItem item(
    String source,
    int i, {
    List<String> keywords = const [],
  }) => VideoItem(
    id: '$source-$i',
    title: '$source 第 $i 条',
    source: source,
    pageUrl: 'https://example.test/$source/$i',
    keywords: keywords,
  );

  group('P-1 首页一次拼 96 条，分区不再饿死', () {
    test('96 条合成信息流：推荐、3D区、国产区、外国区全非空，每区 ≤12 条', () {
      final feed = <VideoItem>[
        ...List.generate(20, (i) => item('kfan2', i)),
        ...List.generate(20, (i) => item('91hub', i)),
        ...List.generate(10, (i) => item('tikporn', i)),
        ...List.generate(5, (i) => item('swag', i)),
        ...List.generate(5, (i) => item('shorties', i)),
        ...List.generate(7, (i) => item('iwara', i)),
        ...List.generate(7, (i) => item('eporner', i)),
        ...List.generate(7, (i) => item('pornhub', i)),
        ...List.generate(7, (i) => item('xvideos', i)),
        ...List.generate(4, (i) => item('xhamster', i)),
        ...List.generate(4, (i) => item('spankbang', i)),
      ];
      expect(feed.length, 96);
      final sections = homeDisplaySections(feed, const [], <String>{});
      for (final name in ['推荐', '3D区', '国产区', '外国区']) {
        expect(
          sections[name],
          isNotEmpty,
          reason: '$name 在 96 条池子里不该空',
        );
        expect(sections[name]!.length, lessThanOrEqualTo(12));
      }
      // 同一条不许两个区重复出现。
      final all = sections.values.expand((l) => l).map((v) => v.id).toList();
      expect(all.toSet().length, all.length);
    });

    test('回归锚点：30 条旧池子下，外国区确实会被吃空、国产区只剩 5 条', () {
      // 外国池子只有 eporner/pornhub 各 3 条且排在前面，推荐 12 条里
      // 就把它们吃完了，外国区空。P-2 已把 91Hub 踢出 3D区，
      // 所以国产区还剩 91Hub 的 5 条（原来是 0 条）；但池子只有 22 条，
      // 国产区也只有 5 条、3D区只有 5 条——池子太小仍是问题，P-1 的 96 条才彻底解决。
      final feed = <VideoItem>[
        ...List.generate(3, (i) => item('eporner', i)),
        ...List.generate(3, (i) => item('pornhub', i)),
        ...List.generate(8, (i) => item('kfan2', i)),
        ...List.generate(8, (i) => item('91hub', i)),
      ];
      final sections = homeDisplaySections(feed, const [], <String>{});
      expect(sections['推荐']!.length, 12);
      expect(sections['3D区']!.length, 5);
      expect(sections['国产区']!.length, 5);
      expect(sections['外国区'], isEmpty);
    });

    test('首页拼单常量是 96', () {
      expect(SearchService.homeFeedPageSize, 96);
    });
  });

  group('P-2 看番首页按分区打标签', () {
    test('3D 精选打“动漫”、国产精选打“国产”、顶部轮播不打标签', () {
      const html = '''
<a href="/v/hero000001"><img src="https://mediacms.pyvtsq.cn/img/w360/x.jpg" alt="轮播精选"/></a>
<h2>3D 精选</h2>
<a href="/v/aaa0000001"><img src="https://mediacms.pyvtsq.cn/img/w1080/a.jpg" alt="3D片一"/></a>
<a href="/v/aaa0000002"><img src="https://mediacms.pyvtsq.cn/img/w720/b.jpg" alt="3D片二"/></a>
<h2>国产精选</h2>
<a href="/v/bbb0000001"><img src="https://mediacms.pyvtsq.cn/img/w360/c.jpg" alt="国产片一"/></a>
<a href="/v/bbb0000002"><img src="https://mediacms.pyvtsq.cn/img/w360/d.jpg" alt="国产片二"/></a>
''';
      final items = Kfan2Source.parse(html);
      expect(items.length, 5);
      // id 是 'kfan2-/v/<码>'（parseHtml 的 videoKey 就是 href 本身），按标题查。
      final byTitle = {for (final v in items) v.title: v};
      expect(byTitle['轮播精选']!.keywords, isEmpty);
      expect(byTitle['3D片一']!.keywords, contains('动漫'));
      expect(byTitle['3D片二']!.keywords, contains('动漫'));
      expect(byTitle['国产片一']!.keywords, contains('国产'));
      expect(byTitle['国产片二']!.keywords, contains('国产'));
      // O-1 的小图改写还在：w1080/w720 照样变 w360。
      expect(byTitle['3D片一']!.poster, contains('/img/w360/'));
      expect(byTitle['3D片二']!.poster, contains('/img/w360/'));
    });

    test('搜索页没有分区标题，一条标签都不打', () {
      const html = '''
<a href="/v/04aa262891"><img src="https://mediacms.pyvtsq.cn/img/w360/a.jpg" alt="搜到的片"/></a>
''';
      final items = Kfan2Source.parse(html);
      expect(items.length, 1);
      expect(items.single.keywords, isEmpty);
    });
  });

  group('P-2 分区按标签分流', () {
    test('标“国产”的看番条目进不了 3D区、能进国产区', () {
      final real = item('kfan2', 1, keywords: ['国产']);
      expect(homeSectionItems('3D区', [real], <String>{}), isEmpty);
      expect(homeSectionItems('国产区', [real], <String>{}).length, 1);
    });

    test('标“动漫”的看番条目进 3D区、进不了国产区', () {
      final anime = item('kfan2', 2, keywords: ['动漫']);
      expect(homeSectionItems('3D区', [anime], <String>{}).length, 1);
      expect(homeSectionItems('国产区', [anime], <String>{}), isEmpty);
    });

    test('没打标签的看番条目两个区都能进（搜索结果、顶部轮播）', () {
      final plain = item('kfan2', 3);
      expect(homeSectionItems('3D区', [plain], <String>{}).length, 1);
      expect(homeSectionItems('国产区', [plain], <String>{}).length, 1);
    });

    test('91Hub 不在 3D区名单里，只在国产区', () {
      expect(homeSectionSources['3D区'], isNot(contains('91hub')));
      expect(homeSectionSources['国产区'], contains('91hub'));
      final hub = item('91hub', 1);
      expect(homeSectionItems('3D区', [hub], <String>{}), isEmpty);
      expect(homeSectionItems('国产区', [hub], <String>{}).length, 1);
    });
  });

  group('P-3 推荐多源混合交错推', () {
    test('interleaveBySource：三源轮询，同源不相邻、源内顺序保持', () {
      final mixed = interleaveBySource(
        [
          ...List.generate(3, (i) => item('a', i)),
          ...List.generate(3, (i) => item('b', i)),
          ...List.generate(3, (i) => item('c', i)),
        ],
        (v) => v.source,
      );
      expect(
        mixed.map((v) => v.id).toList(),
        ['a-0', 'b-0', 'c-0', 'a-1', 'b-1', 'c-1', 'a-2', 'b-2', 'c-2'],
      );
    });

    test('interleaveBySource：单源/空输入原样返回', () {
      final single = List.generate(3, (i) => item('a', i));
      expect(
        interleaveBySource(single, (v) => v.source).map((v) => v.id).toList(),
        ['a-0', 'a-1', 'a-2'],
      );
      expect(
        interleaveBySource(const <VideoItem>[], (v) => v.source),
        isEmpty,
      );
    });

    test('rankRecommendations：多源同分输入不再成段', () {
      const profile = TasteProfile(tags: {'footjob'});
      final ranked = rankRecommendations([
        for (final s in ['kfan2', '91hub', 'eporner'])
          for (var i = 0; i < 3; i++)
            VideoItem(
              id: '$s-$i',
              title: 'footjob $s $i',
              source: s,
              keywords: const ['footjob'],
            ),
      ], profile);
      expect(
        ranked.map((e) => e.item.source).toList(),
        [
          'kfan2', '91hub', 'eporner',
          'kfan2', '91hub', 'eporner',
          'kfan2', '91hub', 'eporner',
        ],
      );
      for (final s in ['kfan2', '91hub', 'eporner']) {
        final ids = ranked
            .where((e) => e.item.source == s)
            .map((e) => e.item.id)
            .toList();
        expect(ids, ['$s-0', '$s-1', '$s-2']);
      }
    });

    test('composeQuotaPage：不重排，混排只发生在 rankRecommendations', () {
      // 批 P-3 修正：composeQuotaPage 的输出顺序是短视频流的约定
      //（完成顺序 + firstSourceId 置顶，见 search_service_test），
      // 交错只做在 rankRecommendations（展示层）——首页、短视频都走它，
      // 缓存读出来也要先 _rank 一遍才显示，顺序由展示层定。
      final page = SearchService.composeQuotaPage(
        bySource: {
          'niacg': List.generate(50, (i) => item('niacg', i)),
          'rule34videos': List.generate(50, (i) => item('rule34videos', i)),
          'eporner': List.generate(50, (i) => item('eporner', i)),
        },
        sources: allSources(),
        pageSize: 30,
        domesticPercent: 70,
        foreignPercent: 30,
        rule34ForeignSharePercent: 40,
      );
      expect(page, hasLength(30));
      expect(
        page.where((v) => v.source == 'niacg').length,
        greaterThanOrEqualTo(21),
      );
      expect(page.where((v) => v.source == 'rule34videos').length, 4);
      // 仍是拼接顺序：国产 21 条在前，rule34 4 条、外国 5 条在后。
      expect(page.take(21).every((v) => v.source == 'niacg'), isTrue);
      expect(
        page.skip(21).take(4).every((v) => v.source == 'rule34videos'),
        isTrue,
      );
      expect(
        page.skip(25).every((v) => v.source == 'eporner'),
        isTrue,
      );
    });
  });

  group('P-4 推送占比能调，不再锁死 70/30', () {
    test('composeQuotaPage：国产 0% 时全是外国，不崩', () {
      final page = SearchService.composeQuotaPage(
        bySource: {
          'niacg': List.generate(20, (i) => item('niacg', i)),
          'eporner': List.generate(50, (i) => item('eporner', i)),
        },
        sources: allSources(),
        pageSize: 30,
        domesticPercent: 0,
        foreignPercent: 100,
        rule34ForeignSharePercent: 40,
      );
      expect(page, isNotEmpty);
      expect(page.every((v) => v.source == 'eporner'), isTrue);
    });

    test('composeQuotaPage：国产 100% 时全是国产', () {
      final page = SearchService.composeQuotaPage(
        bySource: {
          'niacg': List.generate(50, (i) => item('niacg', i)),
          'eporner': List.generate(20, (i) => item('eporner', i)),
        },
        sources: allSources(),
        pageSize: 30,
        domesticPercent: 100,
        foreignPercent: 0,
        rule34ForeignSharePercent: 40,
      );
      expect(page, isNotEmpty);
      expect(page.every((v) => v.source == 'niacg'), isTrue);
    });

    test('短视频分支：国产 30% 不再夹回 70', () {
      final page = SearchService.composeQuotaPage(
        bySource: {
          'niacg': List.generate(30, (i) => item('niacg', i)),
          'swag': List.generate(20, (i) => item('swag', i)),
          'shorties': List.generate(20, (i) => item('shorties', i)),
          'redgifs': List.generate(20, (i) => item('redgifs', i)),
        },
        sources: allSources(),
        pageSize: 30,
        domesticPercent: 30,
        foreignPercent: 70,
        rule34ForeignSharePercent: 40,
      );
      expect(page, hasLength(30));
      final domesticCount = page.where((v) => v.source == 'niacg').length;
      // 30% 国产：9 条；锁死 70 时会是 21 条。
      expect(domesticCount, 9);
    });

    testWidgets('「我的」页拉国产滑块：国产+国外永远加满 100%，不是摆设', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(() {
        tester.view.resetDevicePixelRatio();
        tester.view.resetPhysicalSize();
      });
      SharedPreferences.setMockInitialValues({});
      final store = await Store.load();
      expect(store.domesticQuotaPercent, 70);
      expect(store.foreignQuotaPercent, 30);
      await tester.pumpWidget(
        MaterialApp(
          home: ProfileScreen(store: store, onAuthorTap: (_) {}),
        ),
      );
      await tester.pump();
      // 滑到「国产源占比」那一行（在「浏览器与下载」卡里）。
      await tester.scrollUntilVisible(
        find.textContaining('国产源占比'),
        200,
      );
      await tester.pump();
      final slider = find.descendant(
        of: find.ancestor(
          of: find.textContaining('国产源占比'),
          matching: find.byType(ListTile),
        ),
        matching: find.byType(Slider),
      );
      expect(slider, findsOneWidget);
      // 往右拖：国产占比上去，国外跟着下来，两数之和仍是 100。
      await tester.drag(slider, const Offset(100, 0));
      await tester.pump();
      expect(store.domesticQuotaPercent, isNot(70));
      expect(store.domesticQuotaPercent + store.foreignQuotaPercent, 100);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('P-5 打开 App 就换一批', () {
    testWidgets('冷启动轮换 +1：退出重进不再是同一批', (tester) async {
      // HomeScreen 的 initState 就建 WebViewController：先挂假平台。
      WebViewPlatform.instance = FakeWebViewPlatform();
      SharedPreferences.setMockInitialValues({});
      final store = await Store.load();
      expect(store.feedRotation, 0);
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(store: store, autoLoad: true, onAuthorTap: (_) {}),
        ),
      );
      await tester.pump();
      // _load 在 initState 里发起真实网络：假时间区里回不来，runAsync 里等它。
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 2)),
      );
      await tester.pump();
      expect(store.feedRotation, 1);
      expect(tester.takeException(), isNull);
      // 后台取流的超时/重试定时器还在假时间里挂着：往前推够久让它们跑完，
      // 否则测试结束时「仍有 Timer 挂起」。
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 10));
      }
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('P-6 官方播放器全屏要有按键', () {
    test('布局 JS：全屏时给 video 强制加 controls，退出还回去', () {
      expect(officialPlayerLayoutJs, contains('fullscreenchange'));
      expect(officialPlayerLayoutJs, contains('data-thy-fs-controls'));
      // K-5/I-6 的硬约束仍在：不点播、不改静音。
      expect(officialPlayerLayoutJs, isNot(contains('.play()')));
      expect(officialPlayerLayoutJs, isNot(contains('.muted =')));
    });
  });
}
