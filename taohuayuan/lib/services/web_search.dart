import 'dart:async';
import 'dart:convert';

import 'package:webview_flutter/webview_flutter.dart';

import '../data/sources.dart';
import '../models/video_item.dart';
import 'adblock_service.dart';
import 'sniffer.dart';
import 'traffic_stats.dart';

/// WebView 内搜索用的回调接口：SearchService 通过它查 webViewOnly 的源，
/// 单元测试可以传假实现，不用真的起 WebView。
abstract class WebSearchHandler {
  Future<SourceResult> search(Source source, String query, {int page = 1});
}

/// 隐藏 WebView 能提供的能力（页面导航 + 执行 JS 拿 HTML/点年龄确认）。
/// WebSearchRunner 只依赖这个接口，单测用假浏览器跑解析/超时/重试，
/// 真机上由 webview_flutter 的 WebViewController 实现。
abstract class HiddenWebView {
  Future<void> load(Uri url);
  Future<Object?> evaluate(String javaScript);
}

abstract class HiddenMediaWebView implements HiddenWebView {
  Future<SniffResult> sniff(String pageUrl);
}

class WebViewControllerWebView implements HiddenMediaWebView {
  final WebViewController controller;
  late final Future<void> _ready = _configure();
  Completer<void>? _navigation;
  WebViewControllerWebView(this.controller);

  Future<void> _configure() async {
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await controller.setNavigationDelegate(
      NavigationDelegate(
        onPageFinished: (url) {
          // Redirects and canonicalized query strings still mean that the
          // requested main-frame document has finished loading.
          if (!isCompletedMainFrameUrl(url)) return;
          final ready = _navigation;
          if (ready != null && !ready.isCompleted) ready.complete();
        },
        onWebResourceError: (error) {
          final ready = _navigation;
          if (error.isForMainFrame == true &&
              ready != null &&
              !ready.isCompleted) {
            ready.completeError(StateError('页面加载失败：${error.description}'));
          }
        },
      ),
    );
  }

  @override
  Future<void> load(Uri url) async {
    await _ready;
    final ready = _navigation = Completer<void>();
    // Install the listener before navigation; completion means a document loaded,
    // not merely that the platform accepted loadRequest.
    final loaded = ready.future;
    loaded.ignore();
    await controller.loadRequest(url);
    await loaded;
  }

  @override
  Future<SniffResult> sniff(String pageUrl) =>
      Sniffer.sniff(controller, pageUrl: pageUrl);

  @override
  Future<Object?> evaluate(String javaScript) =>
      controller.runJavaScriptReturningResult(javaScript);
}

/// Accept any completed HTTP(S) main-frame URL, including redirect targets.
/// Kept pure so redirect completion behavior can be tested without a WebView.
bool isCompletedMainFrameUrl(String url) {
  final uri = Uri.tryParse(url);
  return uri != null &&
      const {'http', 'https'}.contains(uri.scheme) &&
      uri.host.isNotEmpty;
}

/// 浏览器里执行的表达式（返回 JSON 字符串，避免 webview_flutter 给字符串
/// 套引号导致解析出错）。document.body.innerText 同时包含验证页和年龄确认
/// 页的可见文字，能用来判断“过没过验证 / 是不是年龄门”。
const String kOuterHtmlJs =
    "JSON.stringify(document.documentElement ? document.documentElement.outerHTML : '')";
const String kVisibleTextJs =
    "JSON.stringify(document.body ? document.body.innerText : '')";

const String _clickAgeGateJs = '''
(function () {
  var labels = ['Yes, I am 18 or older', 'I am 18', 'I am over 18', 'enter site', '我已满18岁', '我已年滿18歲', '已滿18', '年满18'];
  var nodes = document.querySelectorAll('button, a, input[type=submit], input[type=button], [role=button]');
  for (var i = 0; i < nodes.length; i++) {
    var n = nodes[i], text = ((n.innerText || n.value || n.textContent || '') + ' ' + (n.id || '') + ' ' + (n.className || '')).toLowerCase();
    if (labels.some(function (label) { return text.indexOf(label.toLowerCase()) >= 0; })) {
      n.click();
      return true;
    }
  }
  return false;
})()
''';

/// 隐藏 WebView 供片管线：搜索页 + 首页都走同一条路。
/// - 后台隐藏会话打开 webViewOnly 的源（niacg/lianzu11/hanime），
///   验证页/年龄确认自动等待或点击，过不了就换镜像；
/// - 拿 document.documentElement.outerHTML 走源里现成的 parseWebSearchHtml，
///   产出原生条目，列表/推荐/短视频里都出原生卡片，不露源站网页；
/// - 会话数有界：默认最多 2 个 HiddenWebView，串行排队共用；
/// - 超时 + 最多 2 次重试；失败静默跳过该源并返回原因（作者页/列表页
///   的“该源没搜到，为什么”来源），不抛异常、不拖住其他源。
class WebSearchRunner implements WebSearchHandler {
  /// 单次加载/验证等待上限（VM 测试用短值，真机默认 12 秒）。
  final Duration loadTimeout;

  /// 验证后轮询 outerHTML 的次数和间隔；加载、JS 与等待共用单次预算。
  final int challengePolls;
  final Duration challengePollInterval;

  /// 失败重试次数（不含第一次），默认 2。
  final int retries;

  final int maxSessions;

  WebSearchRunner(WebViewController controller)
    : this._(() => WebViewControllerWebView(controller), maxSessions: 1);

  /// 测试用：可注入假浏览器 + 有界会话工厂。
  WebSearchRunner.withSessions(
    HiddenWebView Function() createSession, {
    this.maxSessions = 2,
    this.loadTimeout = const Duration(seconds: 12),
    this.challengePolls = 8,
    this.challengePollInterval = const Duration(seconds: 2),
    this.retries = 2,
  }) : _createSession = createSession {
    if (maxSessions < 1 ||
        maxSessions > 2 ||
        retries < 0 ||
        retries > 2 ||
        challengePolls < 1 ||
        loadTimeout <= Duration.zero) {
      throw ArgumentError('隐藏会话限 1–2 个，重试限 0–2 次，超时必须为正');
    }
  }

  WebSearchRunner._(
    HiddenWebView Function() createSession, {
    required this.maxSessions,
    this.loadTimeout = const Duration(seconds: 12),
    this.challengePolls = 8,
    this.challengePollInterval = const Duration(seconds: 2),
    this.retries = 2,
  }) : _createSession = createSession;

  final HiddenWebView Function() _createSession;

  /// 有界会话池：按源 id 复用会话（Cloudflare cookie 留在同一 WebView 里），
  /// 最多 maxSessions 个，满了就复用最早建的那个（不无限开新会话）。
  final Map<String, HiddenWebView> _sessions = {};
  final List<String> _sessionOrder = [];
  bool _closed = false;
  bool _paused = false;
  bool _captureOnly = false;
  int _pauseGeneration = 0;

  void close() {
    _closed = true;
    for (final session in _sessions.values) {
      if (session is WebViewControllerWebView) {
        unawaited(
          session.controller
              .runJavaScript(
                'window.stop(); document.querySelectorAll("video,audio").forEach(function(v){v.pause();})',
              )
              .catchError((Object _) {}),
        );
      }
    }
    _sessions.clear();
    _sessionOrder.clear();
  }

  /// Stop work in hidden sessions while the foreground player is active.
  /// Sessions remain reusable when the player route closes.
  void pause() {
    _paused = true;
    _captureOnly = false;
    _pauseGeneration++;
    for (final session in _sessions.values) {
      if (session is WebViewControllerWebView) {
        unawaited(
          session.controller
              .runJavaScript(
                'window.stop(); document.querySelectorAll("video,audio").forEach(function(v){v.pause();})',
              )
              .catchError((Object _) {}),
        );
      }
    }
  }

  /// Resume this runner only while playback explicitly needs hidden sniffing.
  void resume() {
    if (!_closed) {
      _paused = false;
      _captureOnly = false;
    }
  }

  void resumeForCapture() {
    if (!_closed) {
      _paused = false;
      _captureOnly = true;
    }
  }

  HiddenWebView _sessionFor(String sourceId) {
    if (_closed) throw StateError('隐藏浏览器会话已关闭');
    final existing = _sessions[sourceId];
    if (existing != null) return existing;
    HiddenWebView session;
    if (_sessionOrder.length >= maxSessions) {
      final oldest = _sessionOrder.removeAt(0);
      session = _sessions.remove(oldest)!;
    } else {
      session = _createSession();
    }
    _sessions[sourceId] = session;
    _sessionOrder.add(sourceId);
    return session;
  }

  /// 排队串行：一个 WebView 一次只能开一页，并行 load 会互相顶掉。
  Future<void> _tail = Future.value();

  @override
  Future<SourceResult> search(Source source, String query, {int page = 1}) =>
      _enqueue(source, query, page, home: false);

  Future<SourceResult> fetchFeed(
    Source source, {
    String query = '',
    int page = 1,
  }) => _enqueue(source, query, page, home: true);

  Future<SourceResult> _enqueue(
    Source source,
    String query,
    int page, {
    required bool home,
  }) {
    final generation = _pauseGeneration;
    // Includes queue time. An expired queued job never navigates later.
    final deadline = DateTime.now().add(const Duration(seconds: 25));
    final f = _tail.then<SourceResult>(
      (_) => _paused || _captureOnly || generation != _pauseGeneration
          ? SourceResult(
              sourceId: source.id,
              sourceName: source.name,
              error: '后台浏览会话已暂停',
            )
          : _runWithRetry(source, query, page, home: home, deadline: deadline),
    );
    _tail = f.then((_) {}, onError: (_) {});
    return f;
  }

  /// Playback uses the same serialized session and the existing Sniffer;
  /// no second DOM/media parser or visible source page is created.
  Future<({String url, Map<String, String> headers})?> resolveMedia(
    VideoItem item,
  ) {
    if (_paused || _closed) return Future.value(null);
    // v33：流量统计——隐藏嗅探次数。
    TrafficStats.instance.countHiddenSniff();
    final generation = _pauseGeneration;
    final deadline = DateTime.now().add(const Duration(seconds: 25));
    final f = _tail.then((_) async {
      final page = item.pageUrl;
      if (_closed ||
          _paused ||
          generation != _pauseGeneration ||
          page == null ||
          !DateTime.now().isBefore(deadline)) {
        return null;
      }
      final session = _sessionFor(item.source);
      if (session is! HiddenMediaWebView) return null;
      try {
        await _fetchHtml(session, page, loadTimeout);
        // v33：页加载完先把视频停住、不预加载，再嗅——隐藏页 25 秒里
        // 视频静音自动播/预加载是 200MB 的嫌疑之一。嗅探不靠播：DOM、
        // HTML、已发出的 performance 请求都还在，停了照样嗅得到。
        // 晚初始化的播放器（加载完才建 video）这一下停不住，嗅完
        // release() 还会再停一次，残余窗口就是嗅的这几秒。
        try {
          await session.evaluate(
            'window.stop(); document.querySelectorAll("video,audio").forEach(function(v){v.pause();});'
            ' document.querySelectorAll("video").forEach(function(v){v.preload="none";});',
          );
        } catch (_) {}
        final result = await session.sniff(page).timeout(loadTimeout);
        for (final media in result.items) {
          if (!media.playableOnly &&
              const {'mp4', 'm3u8', 'webm'}.contains(media.kind) &&
              media.url.startsWith('https://')) {
            return (url: media.url, headers: <String, String>{'Referer': page});
          }
        }
      } catch (_) {
        return null;
      }
      return null;
    });
    _tail = f.then((_) {}, onError: (_) {});
    return f;
  }

  /// Cloudflare/验证页特征（标题或正文里有这些词就是还没通过验证）。
  static bool isChallengeHtml(String html) {
    final l = html.toLowerCase();
    return l.contains('just a moment') ||
        l.contains('attention required') ||
        l.contains('cf-challenge') ||
        l.contains('checking your browser') ||
        l.contains('verify you are human') ||
        l.contains('请完成验证');
  }

  /// 年龄确认页特征：系统 WebView 里自动点一次“我已满 18 岁”。
  static bool isAgeGate(String visibleText) {
    final l = visibleText.toLowerCase();
    return (l.contains('18') &&
            (RegExp(r'\bage\b').hasMatch(l) ||
                l.contains('年龄') ||
                l.contains('年滿'))) ||
        l.contains('are you over') ||
        l.contains('confirm your age');
  }

  static String _jsonString(Object? value) {
    var text = value?.toString() ?? '';
    // Android may quote the JSON.stringify result once more than WebKit.
    for (var i = 0; i < 2; i++) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is! String) break;
        text = decoded;
      } catch (_) {
        break;
      }
    }
    return text;
  }

  Future<SourceResult> _runWithRetry(
    Source source,
    String query,
    int page, {
    bool home = false,
    required DateTime deadline,
  }) async {
    String lastError = '加载失败';
    final generation = _pauseGeneration;
    var attempts = 0;
    for (var attempt = 0; attempt <= retries; attempt++) {
      if (_paused || generation != _pauseGeneration) {
        lastError = '后台浏览会话已暂停';
        break;
      }
      if (_closed) {
        lastError = '隐藏浏览器会话已关闭';
        break;
      }
      if (!DateTime.now().isBefore(deadline)) {
        lastError = '隐藏浏览器排队/供片超时';
        break;
      }
      attempts++;
      final urls = <String>[
        if (home && page <= 1)
          source.webHomeUrl
        else
          source.webSearchUrlPage(query, page),
      ];
      // Hanime：首选镜像过不了验证就试另一个镜像（同一站两个域名）。
      if (source is HanimeSource) {
        final mirror = HanimeSource.mirrorUrl(urls.first);
        if (mirror != urls.first) urls.add(mirror);
      }
      for (final url in urls) {
        if (_paused) {
          lastError = '后台浏览会话已暂停';
          break;
        }
        if (url.isEmpty) {
          lastError = '这个源没有${home ? '首页' : '搜索'}地址';
          continue;
        }
        try {
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) throw TimeoutException('供片超时');
          final budget = remaining < loadTimeout ? remaining : loadTimeout;
          final html = await _fetchHtml(_sessionFor(source.id), url, budget);
          if (isChallengeHtml(html)) {
            lastError = '验证没通过（Cloudflare 一直在验证）';
            continue;
          }
          if (_paused || generation != _pauseGeneration) break;
          final parsed = source.parseWebSearchHtml(html);
          final anchors = parseGenericWebSearchAnchors(source, html);
          final seen = <String>{};
          final items = [
            for (final item in [...parsed, ...anchors])
              if (seen.add(item.pageUrl ?? item.id)) item,
          ];
          return SourceResult(
            sourceId: source.id,
            sourceName: source.name,
            items: items,
            error: items.isEmpty ? '该源没搜到：页面已加载，但没有匹配条目' : null,
          );
        } catch (e) {
          lastError = e.toString();
        }
      }
    }
    // 静默跳过：带原因返回，由界面显示“该源没搜到，为什么”。
    return SourceResult(
      sourceId: source.id,
      sourceName: source.name,
      error: '$lastError，已试 $attempts 次，这次跳过',
    );
  }

  Future<String> _fetchHtml(
    HiddenWebView session,
    String url,
    Duration budget,
  ) async {
    final generation = _pauseGeneration;
    final end = DateTime.now().add(budget);
    Duration remaining() {
      if (_closed || _paused || generation != _pauseGeneration) {
        throw StateError('隐藏浏览器会话已暂停');
      }
      final value = end.difference(DateTime.now());
      if (value <= Duration.zero) throw TimeoutException('页面加载/验证超时');
      return value;
    }

    Future<T> bounded<T>(Future<T> Function() operation) {
      final duration = remaining();
      return operation().timeout(duration);
    }

    await bounded(() => session.load(Uri.parse(url)));
    var clickedAge = false;
    for (var i = 0; i < challengePolls; i++) {
      final html = _jsonString(
        await bounded(() => session.evaluate(kOuterHtmlJs)),
      );
      if (html.length > 4 * 1024 * 1024) throw const FormatException('页面过大');
      final visible = _jsonString(
        await bounded(() => session.evaluate(kVisibleTextJs)),
      );
      final ageGate = isAgeGate(visible);
      if (ageGate && !clickedAge) {
        await bounded(() => session.evaluate(_clickAgeGateJs));
        clickedAge = true;
      } else if (html.trim().isNotEmpty && !isChallengeHtml(html) && !ageGate) {
        // 批 M-4：HTML 已拿到手（解析用的是这个字符串），再把页面里的图
        // 删掉——隐藏页不需要图，删掉能停掉还在下的缩略图/广告图。
        // video/audio/source 不动，嗅探不受影响；失败也不影响返回。
        try {
          await bounded(
            () => session.evaluate(AdblockService.stripImagesJs),
          );
        } catch (_) {}
        return html;
      }
      if (i + 1 < challengePolls) {
        await bounded(() => Future<void>.delayed(challengePollInterval));
      }
    }
    throw StateError('验证没通过（Cloudflare/年龄确认或页面尚未加载）');
  }
}

/// Conservative fallback when a source-specific search selector stops
/// matching: harvest detail-like anchors and nearby title/image labels.
List<VideoItem> parseGenericWebSearchAnchors(Source source, String html) {
  final out = <VideoItem>[];
  final seen = <String>{};
  final anchors = RegExp(r'<a\b[^>]*>[\s\S]*?</a>', caseSensitive: false);
  for (final match in anchors.allMatches(html)) {
    if (out.length >= 100) break;
    final tag = match.group(0)!;
    final href = RegExp(
      r'''\bhref\s*=\s*["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(tag)?.group(1);
    if (href == null) continue;
    var absolute = Uri.tryParse(source.webHomeUrl)
        ?.resolve(href.replaceAll('&amp;', '&'));
    if (source.id == 'niacg' &&
        absolute != null &&
        const {'niacg.com', 'www.niacg.com'}.contains(absolute.host)) {
      absolute = absolute.replace(scheme: 'https', host: 'www.xpicvid.org');
    }
    if (absolute == null || !absolute.hasScheme || absolute.host.isEmpty) {
      continue;
    }
    final origin = Uri.parse(source.webHomeUrl).host.replaceFirst('www.', '');
    if (absolute.host.replaceFirst('www.', '') != origin ||
        !const {'http', 'https'}.contains(absolute.scheme)) {
      continue;
    }
    final path = absolute.path.toLowerCase();
    final looksLikeDetail =
        path.contains('/showinfo-') ||
        RegExp(
          r'/(?:video|videos|v)/[^/]+',
          caseSensitive: false,
        ).hasMatch(path) ||
        (source.id == 'lianzu11' &&
            path.split('/').where((p) => p.isNotEmpty).length == 1 &&
            !RegExp(r'^(category|tag|author|page|search)$')
                .hasMatch(path.split('/').last));
    if (!looksLikeDetail || seen.contains(absolute.toString())) continue;
    final inner = tag
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final title =
        (RegExp(
                  r'''\btitle\s*=\s*["']([^"']+)["']''',
                  caseSensitive: false,
                ).firstMatch(tag)?.group(1) ??
                RegExp(
                  r'''<img\b[^>]*\balt\s*=\s*["']([^"']+)["']''',
                  caseSensitive: false,
                ).firstMatch(tag)?.group(1) ??
                inner)
            .trim();
    if (title.length < 2) continue;
    seen.add(absolute.toString());
    final image = RegExp(
      r'''<img\b[^>]*?(?:data-original|data-src|src)\s*=\s*["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(tag)?.group(1);
    final detailId =
        RegExp(r'/showinfo-\d+-(\d+)-').firstMatch(path)?.group(1) ??
        absolute.pathSegments.where((part) => part.isNotEmpty).last;
    out.add(
      VideoItem(
        id: '${source.id}-$detailId',
        poster: image == null ? '' : absolute.resolve(image).toString(),
        title: title.replaceAll('&amp;', '&').replaceAll('&quot;', '"'),
        source: source.id,
        pageUrl: absolute.toString(),
      ),
    );
  }
  return out;
}
