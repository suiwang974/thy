// 浏览器页内翻译：内置浏览器和官方播放器的 WebView 共用。
// 页面收集/写回按 browse v6.1 的索引、原文暂存、2000 节点和 payload 约定；
// MutationObserver 参照 xnx3/translate，只标记动态内容，重翻时才发请求。
// Hentai-Park 的参照仅是显示层 ContentTranslationQueue（并发/缓存/冷却），
// 它没有浏览器整页翻译；详情/视频标题翻译也不是浏览器标题翻译。
// 接口沿用 PageTranslator.translateOne 的六接口链，不经整页代理。
// 仅可访问 open Shadow DOM 和同源 iframe；跨域 iframe 无法从顶层 JS 读取。

import 'dart:convert';

import 'package:http/http.dart' as http;

import 'content_translation.dart';
import 'page_translator.dart';

class BrowserTranslationFailure implements Exception {
  final String message;
  const BrowserTranslationFailure(this.message);
  @override
  String toString() => 'BrowserTranslationFailure: $message';
}

class PageTextNode {
  final String id;
  final String text;
  const PageTextNode(this.id, this.text);
}

/// 全局序号对应 texts 的下标；空洞保留为空字符串，避免移除节点后错位。
/// 多个文本共用父元素时，额外的 slots 保存各自下标/原文，不插包装元素改布局。
const String collectVisibleTextJs = r'''
(() => {
  const MAX_NODES = 2000;
  const skipped = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEXTAREA',
    'INPUT', 'SELECT', 'OPTION', 'BUTTON', 'CODE', 'PRE']);
  const state = window.__ptTranslationState || (window.__ptTranslationState = {
    records: [], byNode: new WeakMap(), roots: new WeakSet(), truncated: false
  });
  function visible(el) {
    while (el) {
      if (skipped.has(el.tagName)) return false;
      const view = el.ownerDocument.defaultView;
      const style = view.getComputedStyle(el);
      if (style.display === 'none' || style.visibility === 'hidden' ||
          style.visibility === 'collapse') return false;
      if (el.tagName !== 'BODY' && el.tagName !== 'HTML' &&
          el.offsetParent === null) return false;
      if (el.getClientRects().length === 0) return false;
      const root = el.getRootNode();
      if (el.parentElement) el = el.parentElement;
      else if (root.host) el = root.host;
      else {
        try { el = view.frameElement; } catch (_) { el = null; }
      }
    }
    return true;
  }
  function eligible(value) {
    const text = value.trim();
    return text.length > 0 && text.length <= 200 && /[A-Za-z]/.test(text);
  }
  function stamp(record) {
    const el = record.node.parentElement;
    if (!el) return;
    const ci = Array.prototype.indexOf.call(el.childNodes, record.node);
    const slots = el.__ptTextSlots || (el.__ptTextSlots = Object.create(null));
    slots[record.id] = {ci: ci, orig: record.original};
    el.setAttribute('data-pt-tr', String(record.id));
    el.setAttribute('data-pt-ci', String(ci));
    el.setAttribute('data-pt-orig', record.original);
    // 所有兄弟文本的原文都留在元素上，主属性只代表其中一条。
    el.setAttribute('data-pt-slots', JSON.stringify(slots));
  }
  function mark(node) {
    if (node.nodeType !== 3 || !node.parentElement ||
        !visible(node.parentElement)) return true;
    const value = node.nodeValue || '';
    let record = state.byNode.get(node);
    if (record && record.lastValue === value) {
      stamp(record);
      return true;
    }
    if (!eligible(value)) {
      if (record) {
        record.original = value;
        record.lastValue = value;
        stamp(record);
      }
      return true;
    }
    if (!record) {
      if (state.records.length >= MAX_NODES) {
        state.truncated = true;
        return false;
      }
      record = {id: state.records.length, node: node, original: value,
        lastValue: value};
      state.records.push(record);
      state.byNode.set(node, record);
    } else {
      record.original = value;
      record.lastValue = value;
    }
    stamp(record);
    return true;
  }
  function observe(root) {
    if (state.observer && !state.roots.has(root)) {
      state.observer.observe(root, {childList: true, characterData: true, subtree: true});
      state.roots.add(root);
    }
  }
  function walk(root) {
    const stack = [root];
    const visited = new WeakSet();
    while (stack.length) {
      const node = stack.pop();
      if (!node || visited.has(node)) continue;
      visited.add(node);
      if (node.nodeType === 3) {
        if (!mark(node)) return;
        continue;
      }
      if (node.nodeType === 1) {
        if (!visible(node)) continue;
        if (node.tagName === 'IFRAME') {
          try {
            const child = node.contentDocument;
            if (child && child.body) {
              observe(child.body);
              stack.push(child.body);
            }
          } catch (_) { /* 跨域 iframe 不可读，继续其他节点。 */ }
        }
        if (node.shadowRoot) {
          observe(node.shadowRoot);
          stack.push(node.shadowRoot);
        }
      }
      for (let i = node.childNodes.length - 1; i >= 0; i--) {
        stack.push(node.childNodes[i]);
      }
    }
  }
  // 回调使用本次收集更新的函数；不翻译、不通知 Dart 自动重翻。
  state.mark = mark;
  state.walk = walk;
  if (!window.__ptObserverInstalled && document.body) {
    state.observer = new MutationObserver(mutations => {
      mutations.forEach(mutation => {
        if (mutation.type === 'characterData') state.mark(mutation.target);
        else {
          mutation.addedNodes.forEach(node => state.walk(node));
          // 插入兄弟节点会改变 childNodes 下标，顺手刷新已有文本的索引。
          mutation.target.childNodes.forEach(node => {
            if (node.nodeType === 3) state.mark(node);
          });
        }
      });
    });
    window.__ptObserverInstalled = true;
  }
  if (document.body) {
    observe(document.body);
    walk(document.body);
  }
  const texts = state.records.map(record => {
    const node = record.node;
    if (!node.isConnected || !node.parentElement ||
        !visible(node.parentElement) || !eligible(record.original)) return '';
    return record.original.trim();
  });
  return JSON.stringify({title: document.title || '', texts: texts,
    truncated: state.truncated});
})();
''';

/// 两层 jsonEncode：外层是 JS 字符串字面量，内层是待 JSON.parse 的映射。
/// 不把原文/译文拼进 JS 语句，保留引号、反斜杠、换行和 </script>。
String applyTranslationsJs(Map<String, String> translations) {
  final payload = jsonEncode(jsonEncode(translations));
  return r'''
(() => {
  const translations = JSON.parse(__PT_PAYLOAD__);
  window.__ptApplied = 0;
  window.__ptApplyFailed = 0;
  function find(root, attribute, id, visited) {
    if (visited.has(root)) return null;
    visited.add(root);
    const direct = root.querySelector('[' + attribute + '="' + id + '"]');
    if (direct) return {el: direct, ci: Number(direct.getAttribute('data-pt-ci'))};
    const elements = root.querySelectorAll('*');
    for (const el of elements) {
      // 一个父元素里的多条文本各有独立的序号/childNodes 下标。
      if (attribute === 'data-pt-tr' && el.__ptTextSlots &&
          Object.prototype.hasOwnProperty.call(el.__ptTextSlots, id)) {
        return {el: el, ci: el.__ptTextSlots[id].ci};
      }
      if (el.shadowRoot) {
        const found = find(el.shadowRoot, attribute, id, visited);
        if (found) return found;
      }
      if (el.tagName === 'IFRAME') {
        try {
          const child = el.contentDocument;
          if (child) {
            const found = find(child, attribute, id, visited);
            if (found) return found;
          }
        } catch (_) { /* 无跨域读取/注入通道。 */ }
      }
    }
    return null;
  }
  for (const [id, value] of Object.entries(translations)) {
    try {
      if (id === 'pt-title') {
        document.title = value;
        window.__ptApplied++;
        continue;
      }
      const current = /^pt-(\d+)$/.exec(id);
      const legacy = /^pt-(\d+)-(\d+)$/.exec(id);
      let found = null;
      if (current) found = find(document, 'data-pt-tr', current[1], new WeakSet());
      else if (legacy) {
        found = find(document, 'data-pt-parent', 'p-' + legacy[1], new WeakSet());
        if (found) found.ci = Number(legacy[2]);
      }
      const node = found && found.el.childNodes[found.ci];
      const state = window.__ptTranslationState;
      const record = current && state && state.records[Number(current[1])];
      if (!node || node.nodeType !== 3 || (record && record.node !== node)) {
        window.__ptApplyFailed++;
        continue;
      }
      if (record) record.lastValue = value; // observer 不能把译文覆盖成“原文”。
      node.nodeValue = value;
      window.__ptApplied++;
    } catch (_) { window.__ptApplyFailed++; }
  }
})();
'''
      .replaceFirst('__PT_PAYLOAD__', payload);
}

class _CollectedPage {
  const _CollectedPage(this.nodes, {this.title = '', this.truncated = false});
  final List<PageTextNode> nodes;
  final String title;
  final bool truncated;
}

/// 队列的错误旁路不改变队列实现；每段失败在抛给队列前保存逐源记录。
class _QueueFailure {
  const _QueueFailure(this.reason, this.attempts);
  final String reason;
  final List<TranslationAttempt> attempts;
}

class _BrowserTranslationQueue extends ContentTranslationQueue {
  factory _BrowserTranslationQueue(String? onlyProvider) =>
      _BrowserTranslationQueue._(<String, _QueueFailure>{}, onlyProvider);

  _BrowserTranslationQueue._(
    Map<String, _QueueFailure> failures,
    String? provider,
  ) : failures = failures,
      super(
        translate: (text, target, client) async {
          final log = <TranslationAttempt>[];
          try {
            return await PageTranslator.translateOne(
              text,
              client: client,
              onlyProvider: provider,
              attemptLog: log,
            );
          } catch (error) {
            failures[text] = _QueueFailure(
              error is PageTranslationException ? error.message : '$error',
              List.of(log),
            );
            if (failures.length > ContentTranslationQueue.maxCached) {
              failures.remove(failures.keys.first);
            }
            // 自动链的最终异常隐藏了 HTTP 状态。把日志里的 429 带给
            // 原有队列的 catch，才能触发其清队/30 秒冷却；不另写限流。
            if (!error.toString().contains('429') &&
                log.any((a) => a.reason?.contains('429') ?? false)) {
              throw PageTranslationException('$error；HTTP 429');
            }
            rethrow;
          }
        },
      );

  final Map<String, _QueueFailure> failures;
}

class BrowserPageTranslator {
  BrowserPageTranslator({
    required this._runJs,
    required this._applyJs,
    this._client,
    this.onlyProvider,
    ContentTranslationQueue? queue,
    this.onProgress,
  }) : _queue = queue ?? createQueue(onlyProvider: onlyProvider);

  final Future<Object?> Function(String js) _runJs;
  final Future<void> Function(String js) _applyJs;
  final http.Client? _client;
  final String? onlyProvider;
  final ContentTranslationQueue _queue;
  final void Function(int done, int total)? onProgress;

  /// State 持有并跨导航复用；换源才创建新队列，缓存不混源。
  static ContentTranslationQueue createQueue({String? onlyProvider}) =>
      _BrowserTranslationQueue(onlyProvider);

  bool truncated = false;

  static _CollectedPage _parseCollected(Object? raw) {
    try {
      Object? data = raw;
      for (var i = 0; i < 2 && data is String; i++) {
        data = jsonDecode(data);
      }
      final out = <PageTextNode>[];
      if (data is List) {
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
        return _CollectedPage(out);
      }
      if (data is! Map || data['texts'] is! List) {
        return const _CollectedPage([]);
      }
      final texts = data['texts'] as List;
      for (var i = 0; i < texts.length; i++) {
        final text = texts[i];
        if (text is String && text.trim().isNotEmpty) {
          out.add(PageTextNode('pt-$i', text));
        }
      }
      return _CollectedPage(
        out,
        title: data['title'] is String ? data['title'] as String : '',
        truncated: data['truncated'] == true,
      );
    } catch (_) {
      return const _CollectedPage([]);
    }
  }

  /// 老数组和新对象都接受；标题由 translatePage 单独加入 pt-title。
  static List<PageTextNode> parseCollectedNodes(Object? raw) =>
      _parseCollected(raw).nodes;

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

  /// 32 条一组喂现成队列；每完成 4 段立即串行写回，不等待整页。
  Future<int> translatePage({http.Client? client}) async {
    _lastReason = null;
    _lastAttemptLog = [];
    truncated = false;
    final httpClient = client ?? _client ?? http.Client();
    final ownsClient = client == null && _client == null;
    try {
      var page = _parseCollected(await _runJs(collectVisibleTextJs));
      if (page.nodes.isEmpty) {
        await Future<void>.delayed(const Duration(seconds: 2));
        page = _parseCollected(await _runJs(collectVisibleTextJs));
      }
      truncated = page.truncated;
      final title = page.title.trim();
      final nodes = <PageTextNode>[
        if (_needsTitleTranslation(title)) PageTextNode('pt-title', title),
        ...page.nodes.where((n) => isTranslatableContent(n.text)),
      ];
      if (nodes.isEmpty) return 0;

      final byText = <String, List<String>>{};
      for (final node in nodes) {
        byText.putIfAbsent(node.text, () => []).add(node.id);
      }
      final texts = byText.keys.toList();
      final ready = <({String text, String translation})>[];
      final hasTitle = nodes.first.id == 'pt-title';
      var titleSettled = !hasTitle;
      var intended = 0;
      var written = 0;
      var translated = 0;
      var writeChain = Future<void>.value();

      void flush({bool remainder = false}) {
        if (!titleSettled) return;
        while (ready.length >= 4 || (remainder && ready.isNotEmpty)) {
          final count = ready.length < 4 ? ready.length : 4;
          final batch = ready.take(count).toList();
          ready.removeRange(0, count);
          final writes = <String, String>{};
          for (final segment in batch) {
            for (final id in byText[segment.text]!) {
              writes[id] = segment.translation;
            }
          }
          intended += writes.length;
          translated += writes.length;
          final done = translated;
          writeChain = writeChain.then((_) async {
            var applied = 0;
            try {
              await _applyJs(applyTranslationsJs(writes));
              // 旧 mock 对任何 JS 都返回收集 JSON，无法读到整数时按计划数回落。
              applied = writes.length;
              try {
                final raw = await _runJs('window.__ptApplied||0');
                applied = (_appliedCount(raw) ?? writes.length).clamp(
                  0,
                  writes.length,
                );
              } catch (_) {
                /* 无法读数兼容旧 WebView/mock。 */
              }
            } catch (_) {
              /* 本批写回失败，继续后面的批次。 */
            }
            written += applied;
            onProgress?.call(done, nodes.length);
          });
        }
      }

      for (
        var start = 0;
        start < texts.length;
        start += ContentTranslationQueue.maxQueued
      ) {
        final group = texts.skip(start).take(ContentTranslationQueue.maxQueued);
        await Future.wait(
          group.map((text) async {
            final result = await _request(text, httpClient);
            final isTitle = hasTitle && text == title;
            if (isTitle) titleSettled = true;
            if (result != null) {
              final segment = (text: text, translation: result);
              if (isTitle) {
                ready.insert(0, segment);
              } else {
                ready.add(segment);
              }
            }
            flush();
          }),
        );
        flush(remainder: true);
        await writeChain;
      }
      if (written > 0) return written;
      if (intended > 0) {
        throw const BrowserTranslationFailure('译文写回页面失败（写回失败：页面结构已变），已保留原文');
      }
      throw BrowserTranslationFailure(_failureDetail());
    } finally {
      if (ownsClient) httpClient.close();
    }
  }

  /// AppBar 独立显示的标题也走本页队列，与 document.title/正文共用缓存。
  /// 失败返回 null，调用方保留原标题，不影响已翻好的正文。
  Future<String?> translateTitle(String title, {http.Client? client}) async {
    final text = title.trim();
    if (!_needsTitleTranslation(text)) return null;
    final httpClient = client ?? _client ?? http.Client();
    final ownsClient = client == null && _client == null;
    try {
      return await _request(text, httpClient);
    } catch (_) {
      return null;
    } finally {
      if (ownsClient) httpClient.close();
    }
  }

  static bool _needsTitleTranslation(String text) =>
      text.isNotEmpty &&
      RegExp(r'[A-Za-z]').hasMatch(text) &&
      isTranslatableContent(text) &&
      RegExp(r'[\u4e00-\u9fff]').allMatches(text).length / text.length < 0.3;

  Future<String?> _request(String text, http.Client client) async {
    final result = await _queue.request(text, 'zh-CN', client: client);
    if (result == null) {
      final queue = _queue;
      if (queue is _BrowserTranslationQueue) {
        final failure = queue.failures.remove(text);
        if (failure != null) _recordFailure(failure);
      }
      _lastReason ??= _queue.rateLimited
          ? '冷却中（HTTP 429，30 秒后可重试）'
          : '该段所有翻译接口都失败';
      return null;
    }
    final translated = result.trim();
    // 队列会直接返回不需要翻译的原文；不能把它算作成功译文。
    if (translated.isEmpty || translated == text.trim()) return null;
    return translated;
  }

  static int? _appliedCount(Object? raw) {
    try {
      for (var i = 0; i < 2 && raw is String; i++) {
        final integer = int.tryParse(raw);
        if (integer != null) return integer;
        raw = jsonDecode(raw);
      }
      if (raw is int) return raw;
      if (raw is num && raw.isFinite && raw == raw.roundToDouble()) {
        return raw.toInt();
      }
    } catch (_) {
      /* 非整数结果使用计划数。 */
    }
    return null;
  }

  String? _lastReason;
  String? get lastReason => _lastReason;
  List<TranslationAttempt>? _lastAttemptLog;
  List<TranslationAttempt> get lastAttemptLog =>
      List.unmodifiable(_lastAttemptLog ?? const <TranslationAttempt>[]);

  void _recordFailure(_QueueFailure failure) {
    if (_lastReason == null || _lastReason!.contains('冷却中')) {
      _lastReason = failure.reason;
    }
    final byProvider = {for (final a in lastAttemptLog) a.provider: a};
    for (final attempt in failure.attempts.where((a) => !a.ok)) {
      final previous = byProvider[attempt.provider];
      if (previous == null ||
          ((previous.reason?.contains('冷却中') ?? true) &&
              !(attempt.reason?.contains('冷却中') ?? true))) {
        byProvider[attempt.provider] = attempt;
      }
    }
    _lastAttemptLog = [
      for (final provider in PageTranslator.providerOrder)
        if (byProvider.containsKey(provider)) byProvider[provider]!,
    ];
  }

  String _failureDetail() {
    final failed = lastAttemptLog.where((a) => !a.ok).toList();
    if (failed.isNotEmpty) {
      return failed
          .map(
            (a) =>
                '${PageTranslator.providerDisplayName(a.provider)}：${a.reason ?? '失败'}',
          )
          .join('；');
    }
    return _lastReason ?? '翻译失败，已保留原文';
  }
}
