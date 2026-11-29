import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/services/web_search.dart';
import 'package:taohuayuan/services/search_service.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/sniffer.dart';

/// 批次 E · 隐藏 WebView 供片管线单测：HTML 结构 fixture + 假浏览器会话。
/// 结构样例不冒充线上抓取；VM 没有真 WebView、Cloudflare 行为也和手机不同，所以这里只验解析、
/// 年龄确认、超时/重试/静默跳过、会话有界；真机联网验另行标注待验。
String _fixture(String name) =>
    File('test/fixtures/batch_e_$name').readAsStringSync();

class _FakeSession implements HiddenWebView {
  final List<String> loaded = [];
  final List<String> scripts = [];
  final QueueOfResponses responses;
  _FakeSession(this.responses);

  @override
  Future<void> load(Uri url) async {
    loaded.add(url.toString());
    await responses.nextLoad();
  }

  @override
  Future<Object?> evaluate(String javaScript) async {
    scripts.add(javaScript);
    return responses.nextEval(javaScript);
  }
}

class QueueOfResponses {
  final List<Future<void> Function()> loads = [];
  final List<String> outerHtml;
  final List<String> visibleText;
  QueueOfResponses({
    List<String> outerHtml = const [],
    List<String> visibleText = const [],
  }) : outerHtml = List.of(outerHtml),
       visibleText = List.of(visibleText);

  Future<void> nextLoad() {
    if (loads.isEmpty) return Future.value();
    return loads.removeAt(0)();
  }

  String nextEval(String js) {
    if (js == kVisibleTextJs) {
      return visibleText.isNotEmpty ? visibleText.removeAt(0) : '""';
    }
    if (js != kOuterHtmlJs) return 'true';
    if (outerHtml.isNotEmpty) return outerHtml.removeAt(0);
    return '""';
  }
}

void main() {
  test('详情播放复用现有 Sniffer 结果，原生播放器取得直链和 Referer', () async {
    final session = _MediaSession(
      QueueOfResponses(outerHtml: [jsonEncode(_fixture('niacg.html'))]),
    );
    final runner = WebSearchRunner.withSessions(() => session);
    final media = await runner.resolveMedia(
      const VideoItem(
        id: 'niacg-1',
        title: 'test',
        source: 'niacg',
        pageUrl: 'https://www.xpicvid.org/showinfo-21-1-0.html',
      ),
    );
    expect(media?.url, 'https://media.example/video.mp4');
    expect(
      media?.headers['Referer'],
      'https://www.xpicvid.org/showinfo-21-1-0.html',
    );
    expect(session.sniffs, 1);
  });

  test('HTTP 源不等隐藏浏览器，原生卡片先上屏；隐藏失败原因回传', () async {
    final web = _BlockingWebHandler();
    final service = SearchService(
      sources: [_FeedSource(), NiacgSource()],
      webSearch: web,
    );
    final partials = <List<VideoItem>>[];
    final skips = <String, String>{};
    final pending = service.homeFeed(
      onResult: partials.add,
      onSourceSkipped: (id, reason) => skips[id] = reason,
    );
    await Future<void>.delayed(Duration.zero);
    expect(partials.single.single.source, 'local-test');
    web.pending.complete(
      const SourceResult(
        sourceId: 'niacg',
        sourceName: 'niacg',
        error: '验证没通过',
      ),
    );
    final result = await pending;
    expect(result.single.source, 'local-test');
    expect(skips['niacg'], contains('验证没通过'));
  });

  group('隐藏 WebView 管线解析（结构 fixture）', () {
    test('三个源共用 parseWebSearchHtml，HTML 解析成原生条目', () async {
      final responses = QueueOfResponses(
        outerHtml: [
          jsonEncode(_fixture('niacg.html')),
          jsonEncode(_fixture('lianzu11.html')),
          jsonEncode(_fixture('hanime.html')),
        ],
      );
      final runner = WebSearchRunner.withSessions(
        () => _FakeSession(responses),
        retries: 0,
        challengePolls: 2,
        challengePollInterval: Duration.zero,
      );
      final niacg = await runner.search(NiacgSource(), '3d');
      expect(niacg.error, isNull);
      expect(niacg.items.length, 2);
      expect(niacg.items.first.title, '[AlphaG] Capture Yixuan');
      expect(niacg.items.first.author, 'AlphaG');
      expect(
        niacg.items.first.pageUrl,
        'https://www.xpicvid.org/showinfo-21-123456-0.html',
      );

      final lianzu = await runner.search(Lianzu11Source(), '足');
      expect(lianzu.error, isNull);
      expect(lianzu.items.length, 1);
      expect(lianzu.items.first.title, '白丝足交视频 10:23');
      expect(lianzu.items.first.durationSec, 623);

      final hanime = await runner.search(HanimeSource('hanimeone.me'), '足');
      expect(hanime.error, isNull);
      expect(hanime.items.length, 2);
      expect(hanime.items.first.source, 'hanimeone');
      expect(hanime.items.first.poster, contains('hanimeone.me'));
    });

    test('首页走同一管线（webHomeUrl）并解析列表', () async {
      final responses = QueueOfResponses(
        outerHtml: [jsonEncode(_fixture('niacg.html'))],
      );
      final session = _FakeSession(responses);
      final runner = WebSearchRunner.withSessions(
        () => session,
        retries: 0,
        challengePolls: 2,
        challengePollInterval: Duration.zero,
      );
      final r = await runner.fetchFeed(NiacgSource());
      expect(r.items.length, 2);
      expect(session.loaded.single, 'https://www.xpicvid.org/');
    });

    test('年龄确认页自动点击后拿到真页面；验证页特征识别', () async {
      final responses = QueueOfResponses(
        outerHtml: [
          '"<html>Cloudflare: Just a moment...</html>"',
          jsonEncode(_fixture('niacg.html')),
          jsonEncode(_fixture('niacg.html')),
        ],
        visibleText: ['"Are you over 18? Yes, I am 18 or older"'],
      );
      final session = _FakeSession(responses);
      final runner = WebSearchRunner.withSessions(
        () => session,
        retries: 0,
        challengePolls: 6,
        challengePollInterval: Duration.zero,
      );
      final r = await runner.search(NiacgSource(), '3d');
      expect(r.items.length, 2);
      expect(session.scripts.any((s) => s.contains('.click()')), isTrue);
      expect(
        WebSearchRunner.isChallengeHtml('<title>Just a moment...</title>'),
        isTrue,
      );
      expect(WebSearchRunner.isAgeGate('Are you over 18?'), isTrue);
      expect(WebSearchRunner.isAgeGate('normal video list'), isFalse);
    });
  });

  group('超时 / 重试 / 静默跳过', () {
    test('加载超时后最多重试 2 次，返回带原因的跳过结果而不是抛异常', () async {
      var loads = 0;
      final responses = QueueOfResponses();
      responses.loads.addAll(
        List.generate(3, (_) {
          return () async {
            loads++;
            throw TimeoutException('页面加载超时');
          };
        }),
      );
      final runner = WebSearchRunner.withSessions(
        () => _FakeSession(responses),
        retries: 2,
        loadTimeout: const Duration(milliseconds: 10),
        challengePolls: 1,
        challengePollInterval: Duration.zero,
      );
      final r = await runner.search(Lianzu11Source(), '足');
      expect(loads, 3);
      expect(r.items, isEmpty);
      expect(r.error, contains('已试 3 次'));
      expect(r.error, contains('跳过'));
    });

    test('JS 挂起也受超时约束，后续队列还能执行', () async {
      final session = _HangingSession();
      final runner = WebSearchRunner.withSessions(
        () => session,
        retries: 2,
        loadTimeout: const Duration(milliseconds: 5),
      );
      final result = await runner.search(NiacgSource(), 'test');
      expect(result.error, contains('已试 3 次'));
      expect(session.loads, 3);
      final next = await runner.search(Lianzu11Source(), 'test');
      expect(next.error, isNotNull);
      expect(session.loads, 6);
    });

    test('无效会话/重试配置不允许无限制创建', () {
      for (final count in [0, 3]) {
        expect(
          () => WebSearchRunner.withSessions(
            () => _HangingSession(),
            maxSessions: count,
          ),
          throwsArgumentError,
        );
      }
      expect(
        () => WebSearchRunner.withSessions(() => _HangingSession(), retries: 3),
        throwsArgumentError,
      );
    });

    test('一直卡在验证页：静默跳过并记原因', () async {
      final responses = QueueOfResponses(
        outerHtml: List.filled(30, '"<title>Just a moment...</title>"'),
      );
      final runner = WebSearchRunner.withSessions(
        () => _FakeSession(responses),
        retries: 0,
        challengePolls: 2,
        challengePollInterval: Duration.zero,
      );
      final r = await runner.search(NiacgSource(), '3d');
      expect(r.items, isEmpty);
      expect(r.error, contains('验证没通过'));
      expect(r.error, contains('已试 1 次'));
    });

    test('会话数有界：三个源只建最多 maxSessions 个隐藏 WebView', () async {
      final created = <_FakeSession>[];
      final runner = WebSearchRunner.withSessions(
        () {
          final s = _FakeSession(
            QueueOfResponses(outerHtml: [jsonEncode(_fixture('niacg.html'))]),
          );
          created.add(s);
          return s;
        },
        maxSessions: 2,
        retries: 0,
        challengePolls: 1,
        challengePollInterval: Duration.zero,
      );
      await runner.search(NiacgSource(), 'a');
      await runner.search(Lianzu11Source(), 'b');
      await runner.search(HanimeSource('hanimeone.me'), 'c');
      await runner.search(NiacgSource(), 'd');
      await runner.search(Lianzu11Source(), 'e');
      expect(created.length, 2);
    });

    test('Hanime 首选镜像过不了验证时自动换另一镜像', () async {
      final responses = QueueOfResponses(
        outerHtml: [
          '"<title>Just a moment...</title>"',
          '"<title>Just a moment...</title>"',
          jsonEncode(_fixture('hanime.html')),
        ],
      );
      final sessions = <_FakeSession>[];
      final runner = WebSearchRunner.withSessions(
        () {
          final s = _FakeSession(responses);
          sessions.add(s);
          return s;
        },
        retries: 0,
        challengePolls: 2,
        challengePollInterval: Duration.zero,
      );
      final r = await runner.search(HanimeSource('hanime1.me'), '足');
      expect(r.items.length, 2);
      expect(sessions.single.loaded, [
        contains('hanime1.me'),
        contains('hanimeone.me'),
      ]);
    });
  });
}

class _HangingSession implements HiddenWebView {
  int loads = 0;
  @override
  Future<void> load(Uri url) async {
    loads++;
  }

  @override
  Future<Object?> evaluate(String javaScript) => Completer<Object?>().future;
}

class _BlockingWebHandler implements WebSearchHandler {
  final pending = Completer<SourceResult>();
  @override
  Future<SourceResult> search(Source source, String query, {int page = 1}) =>
      pending.future;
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

class _MediaSession extends _FakeSession implements HiddenMediaWebView {
  _MediaSession(super.responses);
  int sniffs = 0;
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
