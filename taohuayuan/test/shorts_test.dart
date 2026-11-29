import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/search_service.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/shorts_screen.dart';

void main() {
  test('H-2 短源限三分钟，短源时长未知保留', () {
    VideoItem item(int sec) =>
        VideoItem(id: 'v$sec', title: 't', source: 'redgifs', durationSec: sec);
    expect(isShortForShorts(item(0)), isTrue); // 时长未知，保留
    expect(isShortForShorts(item(60)), isTrue);
    expect(isShortForShorts(item(180)), isTrue); // 正好半小时，留
    expect(isShortForShorts(item(181)), isFalse);
    expect(isShortForShorts(item(3600)), isFalse);
  });

  VideoItem item(
    String id, {
    int publishedAtMs = 0,
    int views = 0,
    String source = 'redgifs',
    String author = '',
  }) => VideoItem(
    id: id,
    title: 't',
    source: source,
    author: author,
    publishedAtMs: publishedAtMs,
    views: views,
  );

  test('第 48 条：最新按发布时间倒序，没有发布时间的放后面', () {
    final items = [
      item('a'), // 没发布时间
      item('b', publishedAtMs: 100),
      item('c', publishedAtMs: 300),
      item('d', publishedAtMs: 200),
    ];
    final sorted = sortShortsByNewest(items);
    expect(sorted.map((v) => v.id).toList(), ['c', 'd', 'b', 'a']);
  });

  test('第 48 条：最热门按播放量倒序，没有播放量的放后面', () {
    final items = [
      item('a', views: 50),
      item('b'), // 没播放量
      item('c', views: 900),
      item('d', views: 100),
    ];
    final sorted = sortShortsByHottest(items);
    expect(sorted.map((v) => v.id).toList(), ['c', 'd', 'a', 'b']);
  });

  test('第 49 条 vs 第 46 条：已在短视频栏再点才刷新，从别的栏切过来不刷新', () {
    // 已在短视频栏（index 1）再点短视频栏 → 刷新，换一批新的。
    expect(
      shouldRefreshShortsOnTabTap(
        tappedIndex: 1,
        currentIndex: 1,
        shortsIndex: 1,
      ),
      isTrue,
    );
    // 从推荐（0）切到短视频（1）→ 只导航，不刷新——46 条的续播位置要看得到。
    expect(
      shouldRefreshShortsOnTabTap(
        tappedIndex: 1,
        currentIndex: 0,
        shortsIndex: 1,
      ),
      isFalse,
    );
    // 从浏览器（2）切到短视频（1）→ 同样不刷新。
    expect(
      shouldRefreshShortsOnTabTap(
        tappedIndex: 1,
        currentIndex: 2,
        shortsIndex: 1,
      ),
      isFalse,
    );
    // 点别的栏 → 当然不刷新短视频。
    expect(
      shouldRefreshShortsOnTabTap(
        tappedIndex: 0,
        currentIndex: 1,
        shortsIndex: 1,
      ),
      isFalse,
    );
    expect(
      shouldRefreshShortsOnTabTap(
        tappedIndex: 2,
        currentIndex: 2,
        shortsIndex: 1,
      ),
      isFalse,
    );
  });

  test('第 64 条：滑回来接着播——只有看过 3 秒以上、且没看到尾才恢复进度', () {
    expect(resumeSeekSeconds(0, 180), isNull); // 没看过
    expect(resumeSeekSeconds(2, 180), isNull); // 刚点开 2 秒，从头播
    expect(resumeSeekSeconds(3, 180), isNull); // 正好 3 秒，也不恢复
    expect(resumeSeekSeconds(90, 180), 90); // 看了一半，接着播
    expect(resumeSeekSeconds(175, 180), isNull); // 只剩 5 秒，算看完了，从头播
    expect(resumeSeekSeconds(178, 180), isNull); // 只剩 2 秒，从头播
    expect(resumeSeekSeconds(90, 0), isNull); // 不知道总时长，不恢复
  });

  test('代理关闭时仅允许国内直连源，开启后允许全部源', () {
    final sources = allSources();
    final withoutProxy = SearchService.networkAllowedSources(
      sources,
      proxyEnabled: false,
    );
    expect(withoutProxy.map((s) => s.id), [
      'niacg',
      'lianzu11',
      'kfan2',
      '91hub',
    ]);
    expect(withoutProxy.every((s) => s.isDomestic && !s.requiresProxy), isTrue);
    expect(
      SearchService.networkAllowedSources(sources, proxyEnabled: true),
      sources,
    );
    expect(
      allSources().singleWhere((s) => s.id == 'hanimeone').requiresProxy,
      isTrue,
    );
    expect(
      allSources()
          .where(
            (s) =>
                s.requiresProxy &&
                !const {
                  'redgifs',
                  // 批 G-1：iwara 和 redgifs 一样，是国外 API 源、需代理。
                  'iwara',
                  // 批 G-2：hentaihaven 同理，国外 API 源、需代理。
                  'hentaihaven',
                  // 批 G-3：xvideos 在国内直连打不开，requiresProxy=true。
                  'xvideos',
                  // 批 G-4：pornhub 同理，requiresProxy=true。
                  'pornhub',
                  // 批 G-5：spankbang 同理，requiresProxy=true。
                  'spankbang',
                  'swag',
                  'shorties',
                  'popkontv',
                  'soop',
                  'tikporn',
                }.contains(s.id),
          )
          .every((s) => s.isDomestic),
      isTrue,
    );
  });

  test('默认配额按页组装：国产至少70%，国外不超过30%，rule34占国外40%', () {
    final sources = allSources();
    VideoItem make(String source, int n) => item('$source-$n', source: source);
    final page = SearchService.composeQuotaPage(
      bySource: {
        'niacg': List.generate(50, (i) => make('niacg', i)),
        'rule34videos': List.generate(50, (i) => make('rule34videos', i)),
        'eporner': List.generate(50, (i) => make('eporner', i)),
      },
      sources: sources,
      pageSize: 30,
      domesticPercent: 70,
      foreignPercent: 30,
      rule34ForeignSharePercent: 40,
    );
    final domesticCount = page
        .where((v) => sources.singleWhere((s) => s.id == v.source).isDomestic)
        .length;
    final foreignCount = page.length - domesticCount;
    final rule34Count = page.where((v) => v.source == 'rule34videos').length;
    expect(page, hasLength(30));
    expect(domesticCount, greaterThanOrEqualTo(21));
    expect(foreignCount, lessThanOrEqualTo(9));
    expect(rule34Count, 4);

    final scarceDomestic = SearchService.composeQuotaPage(
      bySource: {
        'niacg': List.generate(10, (i) => make('niacg', i)),
        'rule34videos': List.generate(20, (i) => make('rule34videos', i)),
        'eporner': List.generate(20, (i) => make('eporner', i)),
      },
      sources: sources,
      pageSize: 30,
      domesticPercent: 70,
      foreignPercent: 30,
      rule34ForeignSharePercent: 40,
    );
    final scarceDomesticCount = scarceDomestic
        .where((v) => sources.singleWhere((s) => s.id == v.source).isDomestic)
        .length;
    expect(scarceDomestic, hasLength(14));
    expect(
      scarceDomesticCount / scarceDomestic.length,
      greaterThanOrEqualTo(0.7),
    );
  });

  test('短视频源内容继续按口味排序', () async {
    SharedPreferences.setMockInitialValues({});
    final store = await Store.load();
    await store.addLikedTag('cosplay');
    final ranked = rankShortsForTaste([
      item('random', source: 'redgifs'),
      const VideoItem(id: 'taste', title: 'cosplay', source: 'redgifs'),
    ], store);
    expect(ranked.map((v) => v.id), ['taste', 'random']);
  });

  test('短视频口味画像会给关注作者加权', () async {
    SharedPreferences.setMockInitialValues({});
    final store = await Store.load();
    await store.toggleFollow('creator');
    final ranked = rankShortsForTaste([
      item('unfollowed'),
      item('followed', author: 'creator'),
    ], store);
    expect(ranked.map((video) => video.id), ['followed', 'unfollowed']);
  });

  test('缩放在1x和2x切换，并限制在1x到3x', () {
    expect(toggleShortsZoom(1.0), 2.0);
    expect(toggleShortsZoom(2.0), 1.0);
    expect(clampShortsZoom(0.5), 1.0);
    expect(clampShortsZoom(2.4), 2.4);
    expect(clampShortsZoom(4.0), 3.0);
  });
}
