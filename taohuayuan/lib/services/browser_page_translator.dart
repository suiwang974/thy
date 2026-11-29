// 浏览器页内翻译（批次 D · 任务 10）：内置浏览器和播放页内嵌浏览器共用一套。
//
// 做实的两点：
// ① 停用 translate.goog 整页代理（XHamster 那句 "Can't translate this page"
//    就是这个代理返回的 HTTP 200 错误页），改成 Hentai-Park 验过的做法：
//    Google 免费接口 translate.googleapis.com/translate_a/single（client=gtx，
//    sl=auto，tl=目标语言，dt=t），直接 GET，不用 key；抽可见文字 → 逐段翻 →
//    JS 注回 DOM，原文始终留在 DOM 属性里。
// ② 播放页内嵌 WebView 复用 PageTranslator.translateTexts（6 接口兜底链，
//    已包含 googleapis 同款 gtx 参数），不再另写一套。
//
// 失败显式抛出 [BrowserTranslationFailure]，调用层必须提示“翻译失败，已保留原文”
// 并带上原因，不许一声不吭留英文。

import 'dart:convert';

import 'package:http/http.dart' as http;

import 'page_translator.dart';

/// 带原因的翻译失败：调用层拿 message 直接显示给用户。
class BrowserTranslationFailure implements Exception {
  final String message;
  const BrowserTranslationFailure(this.message);
  @override
  String toString() => 'BrowserTranslationFailure: $message';
}

/// 一条可见文本节点：id 是 DOM 里的锚点，text 是原文。
class PageTextNode {
  final String id;
  final String text;
  const PageTextNode(this.id, this.text);
}

/// 抽取当前页面可见英文文本节点的 JS（内部常量，测试可断言它的约束）。
/// 每段 ≤1000 字（这里保守截到 200，和 PageTranslator.maxCharsPerText 一致），
/// 跳过脚本/样式/隐藏节点，原文节点打 data-pt-parent 标记供回写。
const String collectVisibleTextJs = PageTranslator.collectJs;

/// 把译文写回 DOM 的 JS（按 id 找到文本节点替换 nodeValue，原文保留在 data 属性）。
String applyTranslationsJs(Map<String, String> translations) =>
    PageTranslator.applyJs(translations);

/// 页面翻译的共享实现：给一个能跑 JS 的 WebView 用。
/// [runJs] 负责调 WebViewController.runJavaScriptReturningResult，
/// [applyJs] 负责 runJavaScript；这样纯 Dart 单测可以 mock 掉 WebView。
class BrowserPageTranslator {
  BrowserPageTranslator({
    required this._runJs,
    required this._applyJs,
    this._client,
    // 批 Q-7：只用指定源翻（长按换源时用户自己逐个测），null = 自动整条链。
    this.onlyProvider,
  });

  final Future<Object?> Function(String js) _runJs;
  final Future<void> Function(String js) _applyJs;
  final http.Client? _client;
  final String? onlyProvider;

  /// 解析 collectVisibleTextJs 的返回（webview_flutter 可能套 1–2 层 JSON 字符串）。
  static List<PageTextNode> parseCollectedNodes(Object? raw) {
    try {
      Object? data = raw;
      if (data is String) {
        data = jsonDecode(data);
        if (data is String) data = jsonDecode(data);
      }
      if (data is! List) return const <PageTextNode>[];
      final out = <PageTextNode>[];
      for (final e in data) {
        if (e is! Map) continue;
        final id = e['id'];
        final text = e['text'];
        if (id is String &&
            text is String &&
            id.isNotEmpty &&
            text.isNotEmpty) {
          out.add(PageTextNode(id, text));
        }
      }
      return out;
    } catch (_) {
      return const <PageTextNode>[];
    }
  }

  /// 直接调 Hentai-Park 验过的 googleapis gtx 端点翻一条（不需要 key）。
  /// 保留给直接调用和单测；translatePage 不再拿它当首选（批 L-8）——
  /// 它绕过失败计数/冷却，国内被墙时每条文本都先烧 4 秒超时。
  /// 页内翻译走 PageTranslator.translateOne 的统一链（Bilibili 首选）。
  static Future<String> translateViaGoogleApis(
    String text, {
    String target = PageTranslator.targetLang,
    http.Client? client,
  }) async {
    final ownClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      final uri = Uri.https('translate.googleapis.com', '/translate_a/single', {
        'client': 'gtx',
        'sl': 'auto',
        'tl': target,
        'dt': 't',
        'q': text,
      });
      final response = await httpClient
          .get(
            uri,
            headers: const <String, String>{
              'User-Agent':
                  'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
                  'Chrome/120.0 Mobile Safari/537.36',
            },
          )
          .timeout(PageTranslator.providerTimeout);
      if (response.statusCode != 200) {
        throw BrowserTranslationFailure(
          'Google 翻译接口返回 HTTP ${response.statusCode}',
        );
      }
      final body = utf8.decode(response.bodyBytes);
      final data = jsonDecode(body);
      if (data is! List || data.isEmpty || data[0] is! List) {
        throw const BrowserTranslationFailure('Google 翻译接口返回格式异常');
      }
      final parts = data[0] as List;
      final result = parts
          .map((p) => p is List && p.isNotEmpty ? '${p[0] ?? ''}' : '')
          .join()
          .trim();
      if (result.isEmpty) {
        throw const BrowserTranslationFailure('Google 翻译接口返回空译文');
      }
      return result;
    } on BrowserTranslationFailure {
      rethrow;
    } catch (e) {
      throw BrowserTranslationFailure('Google 翻译接口请求失败：$e');
    } finally {
      if (ownClient) httpClient.close();
    }
  }

  /// 当前页整页翻译：抽节点 → 去重 → 统一走 PageTranslator.translateOne
  ///（6 接口兜底链，国内网络优先）→ 写回。
  /// 返回写入的节点数；没有任何可翻节点返回 0；失败抛 [BrowserTranslationFailure]。
  /// 单条失败不打断整页：那条留原文，其余照翻；全部失败才抛。
  /// 批 L-8：不要再先单调 googleapis gtx——它绕过失败计数/冷却，
  /// 国内被墙时每条文本都先烧 4 秒超时，一页几十条永远翻不完。
  /// 文本 4 条一组并发翻，一页几十条几秒翻完，不再一条一条等。
  Future<int> translatePage({http.Client? client}) async {
    final httpClient = client ?? _client ?? http.Client();
    final ownsClient = client == null && _client == null;
    try {
      final raw = await _runJs(collectVisibleTextJs);
      final nodes = parseCollectedNodes(raw);
      if (nodes.isEmpty) return 0;

      final texts = <String>[];
      final seen = <String>{};
      for (final n in nodes) {
        if (seen.add(n.text)) texts.add(n.text);
      }

      final byText = <String, String>{};
      Future<void> translateOneText(String text) async {
        final log = <TranslationAttempt>[];
        try {
          final translated = await PageTranslator.translateOne(
            text,
            client: httpClient,
            onlyProvider: onlyProvider,
            attemptLog: log,
          );
          if (translated.trim().isNotEmpty) {
            byText[text] = translated.trim();
          } else {
            _lastReason ??= '该段所有翻译接口都失败';
            _lastAttemptLog = log;
          }
        } on PageTranslationException catch (e) {
          _lastReason = e.message;
          _lastAttemptLog = log;
        } catch (e) {
          _lastReason = e.toString();
          _lastAttemptLog = log;
        }
      }

      const concurrency = 4;
      for (var i = 0; i < texts.length; i += concurrency) {
        final chunk = texts.skip(i).take(concurrency);
        await Future.wait(chunk.map(translateOneText));
      }

      final writes = <String, String>{};
      for (final n in nodes) {
        final t = byText[n.text];
        if (t != null && t.isNotEmpty) writes[n.id] = t;
      }
      if (writes.isEmpty) {
        // 批 Q-7：失败提示带逐源原因（“Bilibili：超时；爱词霸：返回 HTTP 429；…”），
        // 不再只报一句“全部都失败了”。
        throw BrowserTranslationFailure(_failureDetail());
      }
      await _applyJs(applyTranslationsJs(writes));
      return writes.length;
    } finally {
      if (ownsClient) httpClient.close();
    }
  }

  String? _lastReason;

  /// 最近一次多段翻译中记录的原因（供失败提示写清为什么）。
  String? get lastReason => _lastReason;

  /// 批 Q-7：最近一次失败那段的逐源尝试记录。
  List<TranslationAttempt>? _lastAttemptLog;

  List<TranslationAttempt> get lastAttemptLog =>
      List.unmodifiable(_lastAttemptLog ?? const <TranslationAttempt>[]);

  /// 批 Q-7：把逐源记录拼成“源：原因；源：原因”；没记录时退回 _lastReason。
  String _failureDetail() {
    final log = _lastAttemptLog;
    if (log != null && log.isNotEmpty) {
      final failed = log.where((a) => !a.ok).toList();
      if (failed.isNotEmpty) {
        return failed
            .map(
              (a) =>
                  '${PageTranslator.providerDisplayName(a.provider)}'
                  '${a.reason == null ? '失败' : '：${a.reason}'}',
            )
            .join('；');
      }
    }
    return _lastReason ?? '翻译失败，已保留原文';
  }
}
