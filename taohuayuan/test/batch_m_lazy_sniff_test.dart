import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/search_service.dart';
import 'package:taohuayuan/services/sniffer.dart';
import 'package:taohuayuan/services/stream_resolver.dart';
import 'package:taohuayuan/services/web_search.dart';

/// 批 M-3 · 懒嗅探：
/// ① 首页刷新不再对 webViewOnly 源（niacg/lianzu11/hanime）全量嗅探——
///    每次刷新都在隐藏 WebView 里整页下一遍，是 2.12GB 的大头之一；
///    首页只取 HTTP 源，用户点进分区列表页（查看更多）时再嗅。
/// ② 嗅到的直链按 pageUrl 缓存到内存：播放页 hidden 阶段和短视频 hidden
///    阶段直接调 resolveViaHidden，绕过了 _resolveBounded 的 _cache[item.id]，
///    同一条片反复打开会反复整页嗅探；按 pageUrl 缓存后同一会话只嗅一次。

class _CountingHandler implements WebSearchHandler {
  int searchCalls = 0;

  @override
  Future<SourceResult> search(
    Source source,
    String query, {
    int page = 1,
  }) async {
    searchCalls++;
    return SourceResult(sourceId: source.id, sourceName: source.name);
  }
}

class _FeedSource extends Source {
  @override
  String get id => 'local-test';
  @override
  String get name => id;
  @override
  Future<SourceResult> home({int page = 1}) async => SourceResult(
    sourceId: id,
    sourceName: name,
    items: [VideoItem(id: 'local-1', title: 'test', source: id)],
  );
  @override
  Future<SourceResult> search(String query) => home();
}

class _CountingSession implements HiddenMediaWebView {
  int sniffs = 0;

  @override
  Future<void> load(Uri url) async {}

  @override
  Future<Object?> evaluate(String javaScript) async {
    if (javaScript == kVisibleTextJs) return jsonEncode('test video page');
    return jsonEncode('<html><body>test</body></html>');
  }

  @override
  Future<SniffResult> sniff(String pageUrl) async {
    sniffs++;
    return const SniffResult(
      [SniffedMedia(url: 'https://media.example/video.mp4', kind: 'mp4')],
      'test',
      '',
      SniffDiagnosis(),
    );
  }
}

void main() {
  test('首页刷新跳过 webViewOnly 源：不调隐藏浏览器', () async {
    final web = _CountingHandler();
    final service = SearchService(
      sources: [_FeedSource(), NiacgSource()],
      webSearch: web,
    );
    final feed = await service.homeFeed(includeWebViewSources: false);
    expect(web.searchCalls, 0);
    expect(feed.map((v) => v.source).toSet(), {'local-test'});
  });

  test('默认仍嗅 webViewOnly 源（对照：列表页/搜索走这条）', () async {
    final web = _CountingHandler();
    final service = SearchService(
      sources: [_FeedSource(), NiacgSource()],
      webSearch: web,
    );
    final feed = await service.homeFeed();
    expect(web.searchCalls, 1);
    expect(feed.map((v) => v.source).toSet(), {'local-test'});
  });

  test('同一 pageUrl 第二次打开不重嗅（不同 id 也一样）', () async {
    final session = _CountingSession();
    final runner = WebSearchRunner.withSessions(() => session);
    StreamResolver.attachHiddenRunner(runner);
    addTearDown(() {
      StreamResolver.detachHiddenRunner(runner);
      runner.close();
      StreamResolver.resumeHiddenRunners();
      StreamResolver.clearSniffCacheForPage(
        'https://www.xpicvid.org/showinfo-21-1-0.html',
      );
    });
    const page = 'https://www.xpicvid.org/showinfo-21-1-0.html';
    final first = await StreamResolver.resolveViaHidden(
      const VideoItem(
        id: 'niacg-1',
        title: 't',
        source: 'niacg',
        pageUrl: page,
      ),
    );
    final second = await StreamResolver.resolveViaHidden(
      const VideoItem(
        id: 'niacg-1b',
        title: 't',
        source: 'niacg',
        pageUrl: page,
      ),
    );
    expect(first?.url, 'https://media.example/video.mp4');
    expect(second?.url, 'https://media.example/video.mp4');
    expect(session.sniffs, 1);
  });

  test('不同 pageUrl 重新嗅；清缓存后重嗅', () async {
    final session = _CountingSession();
    final runner = WebSearchRunner.withSessions(() => session);
    StreamResolver.attachHiddenRunner(runner);
    const pageA = 'https://www.xpicvid.org/showinfo-21-2-0.html';
    const pageB = 'https://www.xpicvid.org/showinfo-21-3-0.html';
    addTearDown(() {
      StreamResolver.detachHiddenRunner(runner);
      runner.close();
      StreamResolver.resumeHiddenRunners();
      StreamResolver.clearSniffCacheForPage(pageA);
      StreamResolver.clearSniffCacheForPage(pageB);
    });
    final a = await StreamResolver.resolveViaHidden(
      const VideoItem(
        id: 'niacg-2',
        title: 't',
        source: 'niacg',
        pageUrl: pageA,
      ),
    );
    final b = await StreamResolver.resolveViaHidden(
      const VideoItem(
        id: 'niacg-3',
        title: 't',
        source: 'niacg',
        pageUrl: pageB,
      ),
    );
    expect(a?.url, 'https://media.example/video.mp4');
    expect(b?.url, 'https://media.example/video.mp4');
    expect(session.sniffs, 2);
    StreamResolver.clearSniffCacheForPage(pageA);
    final a2 = await StreamResolver.resolveViaHidden(
      const VideoItem(
        id: 'niacg-2',
        title: 't',
        source: 'niacg',
        pageUrl: pageA,
      ),
    );
    expect(a2?.url, 'https://media.example/video.mp4');
    expect(session.sniffs, 3);
  });
}
