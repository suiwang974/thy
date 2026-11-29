// 显示层翻译（批次 D · 任务 12）：列表/详情页的标题、简介、标签、评论直接显示译文。
//
// 抄 Hentai-Park 的结构（lib/core/content_translation.dart），但接口继续用
// 桃花源自己的 PageTranslator 6 接口兜底链（Bilibili → 爱词霸 → 彩云 → Yandex
// → Google dict-chrome-ex → Google gtx），不照搬它单 Google 端点。
//
// 5 个坑（对比报告原话）：
// ① 免费端点无保障：429 后整队清空 + 30 秒冷却，失败不缓存、保留原文；
// ② 长文先分段：单次上限 1000 字，Widget 层按 400 rune 切；
// ③ 目标语言跟随界面语言（这里默认 zh-CN，可从 Store 改）；
// ④ 翻译只改显示：原文、搜索、屏蔽、收藏一律用原文，绝不写回数据模型；
// ⑤ 中文词映射是搜索用的，不和翻译混用。
//
// 不做：图片 OCR / 音频转录 / 标签词包系统。

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'page_translator.dart';

/// 注入的翻译函数：返回 null 表示失败（保留原文）。
typedef ContentTranslate = Future<String?> Function(
  String text,
  String target,
  http.Client? client,
);

typedef _Key = ({String text, String target});

/// 目标语言码归一化：跟随界面语言，zh 系归一到 zh-CN。
String normalizeContentTarget(String? locale) {
  final l = locale?.toLowerCase().trim() ?? '';
  if (l.isEmpty) return 'zh-CN';
  if (l.startsWith('zh')) {
    if (l.contains('hant') || l.contains('tw') || l.contains('hk')) {
      return 'zh-TW';
    }
    return 'zh-CN';
  }
  return l.split(RegExp(r'[_-]')).first;
}

/// 独立机器值不翻（URL、邮箱、纯数字、型号），不猜测自然语言语种。
bool isTranslatableContent(String text) {
  final value = text.trim();
  if (!RegExp(r'\p{L}', unicode: true).hasMatch(value)) return false;
  if (RegExp(
    r'^(?:https?://|magnet:|data:|www\.)\S+$',
    caseSensitive: false,
  ).hasMatch(value)) {
    return false;
  }
  if (RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(value)) return false;
  if (RegExp(r'^(?:[A-Za-z]{1,12}[-_])?\d+(?:[-_.]\d+)*$').hasMatch(value)) {
    return false;
  }
  // 已经是中文的不再翻（省请求，避免把中文又译一遍）。
  final chinese = RegExp(r'[\u4e00-\u9fff]').allMatches(value).length;
  if (chinese > 0 && chinese / value.length > 0.3) return false;
  return true;
}

/// 单段上限 1000 字（坑②）；超过要由 Widget 层切段，不静默截断。
class ContentTranslationQueue extends ChangeNotifier {
  ContentTranslationQueue({
    ContentTranslate? translate,
    this.maxTextLength = 1000,
  }) : _translate = translate ?? _defaultTranslate;

  /// 全局实例：所有页面共享队列与缓存。测试用独立实例注入 mock。
  static final instance = ContentTranslationQueue();

  static const int maxConcurrent = 2;
  static const int maxQueued = 32;
  static const int maxCached = 512;
  static const Duration rateLimitCooldown = Duration(seconds: 30);
  static const Duration requestTimeout = Duration(seconds: 20);

  final ContentTranslate _translate;
  final int maxTextLength;
  final _cache = <_Key, String>{};
  final _pending = <_Key, _Job>{};
  final Queue<_Job> _queue = Queue<_Job>();
  int _running = 0;
  bool _pumpScheduled = false;
  DateTime? _rateLimitedUntil;
  int _revision = 0;

  int get revision => _revision;
  bool get rateLimited => _rateLimitedUntil?.isAfter(DateTime.now()) ?? false;
  bool get hasCapacity => _queue.length < maxQueued;
  int get queued => _queue.length;
  int get cacheSize => _cache.length;

  static Future<String?> _defaultTranslate(
    String text,
    String target,
    http.Client? client,
  ) async {
    try {
      return await PageTranslator.translateOne(text, client: client);
    } on PageTranslationException {
      return null;
    }
  }

  /// 读取已有译文（不占队列容量）。失败不缓存，所以只会有成功译文。
  String? cached(String text, String locale) {
    if (!isTranslatableContent(text)) return text;
    final target = normalizeContentTarget(locale);
    final key = (text: text, target: target);
    final value = _cache.remove(key);
    if (value != null) _cache[key] = value;
    return value;
  }

  /// 请求翻译一段：null = 失败/限流/超长/不翻，调用方保留原文。
  /// [isActive] 用于页面销毁/切走时取消（不再回写）。
  Future<String?> request(
    String text,
    String locale, {
    bool Function()? isActive,
    http.Client? client,
  }) {
    final waiter = _Waiter(isActive);
    final target = normalizeContentTarget(locale);
    if (text.trim().isEmpty || text.length > maxTextLength || !waiter.active) {
      return Future.value();
    }
    if (!isTranslatableContent(text)) return Future.value(text);
    final key = (text: text, target: target);
    final translated = cached(text, locale);
    if (translated != null) return Future.value(translated);
    if (rateLimited) return Future.value();
    final existing = _pending[key];
    if (existing != null) {
      existing.waiters.add(waiter);
      waiter.arm(_discardInactive);
      return waiter.result.future;
    }
    _discardInactive();
    if (_queue.length >= maxQueued) return Future.value();
    final job = _Job(key, waiter, client);
    _pending[key] = job;
    _queue.add(job);
    waiter.arm(_discardInactive);
    _schedulePump();
    return waiter.result.future;
  }

  void _schedulePump() {
    if (_pumpScheduled) return;
    _pumpScheduled = true;
    scheduleMicrotask(() {
      _pumpScheduled = false;
      _discardInactive();
      while (!rateLimited && _running < maxConcurrent && _queue.isNotEmpty) {
        final job = _queue.removeFirst();
        _running++;
        unawaited(_run(job));
      }
      if (hasCapacity) notifyListeners();
    });
  }

  void _discardInactive() {
    final discarded = _queue
        .where((job) => !job.waiters.any((waiter) => waiter.active))
        .toList();
    for (final job in discarded) {
      _queue.remove(job);
      _pending.remove(job.key);
      _complete(job, null);
    }
  }

  Future<void> _run(_Job job) async {
    String? translated;
    bool hit429 = false;
    try {
      translated = (await _translate(
        job.key.text,
        job.key.target,
        job.client,
      ).timeout(requestTimeout))?.trim();
      if (translated == null || translated.isEmpty) {
        translated = null;
      } else {
        // 429 特征：有些兜底端点把 429 包装在异常 message 里。
        _cache[job.key] = translated;
        _revision++;
        if (_cache.length > maxCached) _cache.remove(_cache.keys.first);
      }
    } catch (error) {
      final text = error.toString().toLowerCase();
      hit429 = text.contains('429') || text.contains('too many requests');
      if (hit429) {
        // 坑①：429 后整队清空 + 30 秒冷却；失败不缓存、保留原文。
        _rateLimitedUntil = DateTime.now().add(rateLimitCooldown);
        for (final pending in _queue.toList()) {
          _pending.remove(pending.key);
          _complete(pending, null);
        }
        _queue.clear();
      }
      translated = null;
    } finally {
      _running--;
      _pending.remove(job.key);
      _complete(job, hit429 ? null : translated);
      _schedulePump();
    }
  }

  void _complete(_Job job, String? text) {
    for (final waiter in job.waiters) {
      waiter.timer?.cancel();
      if (!waiter.result.isCompleted) {
        waiter.result.complete(waiter.active ? text : null);
      }
    }
  }

  /// 手动重试入口：清掉限流状态（用户点“重试翻译”时才调用）。
  void resetRateLimit() {
    _rateLimitedUntil = null;
    notifyListeners();
  }

  /// 仅供测试：清空缓存/队列/限流。
  void reset() {
    _cache.clear();
    _pending.clear();
    _queue.clear();
    _rateLimitedUntil = null;
    _running = 0;
    notifyListeners();
  }
}

class _Job {
  _Job(this.key, _Waiter waiter, this.client) : waiters = [waiter];
  final _Key key;
  final http.Client? client;
  final List<_Waiter> waiters;
}

class _Waiter {
  _Waiter(this.isActive);
  final bool Function()? isActive;
  final Completer<String?> result = Completer<String?>();
  Timer? timer;
  bool expired = false;
  void arm(void Function() discard) {
    timer = Timer(ContentTranslationQueue.requestTimeout, () {
      expired = true;
      if (!result.isCompleted) result.complete(null);
      discard();
    });
  }

  bool get active {
    try {
      return !expired && (isActive?.call() ?? true);
    } catch (_) {
      return false;
    }
  }
}

/// Unicode 安全切段：按 400 rune 切，拼接后与原文逐 rune 一致（坑②）。
/// 每段最多 400 rune < 1000 字上限。
List<String> translationChunks(String text) {
  final runes = text.runes.toList();
  final out = <String>[];
  for (var start = 0; start < runes.length; start += 400) {
    final end = (start + 400).clamp(0, runes.length);
    out.add(String.fromCharCodes(runes.sublist(start, end)));
  }
  return out;
}
