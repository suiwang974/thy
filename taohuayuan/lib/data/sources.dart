import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/video_item.dart';
import 'hentaihaven_api.dart';
import 'iwara_api.dart';
import 'redgifs_api.dart';
import 'short_video_sources.dart';
import 'additional_short_sources.dart';
import '../services/traffic_stats.dart';

/// 全部 10 个在线源：直接照 JS 插件（~/workspace/super-library/plugins/）逐条搬成 Dart，
/// 规则（用户 2026-11-07 定下的，一直沿用）：
/// - 有标题就收录，没封面也不丢，只显示文字卡；
/// - 热门词不能只返回 20 条，能翻页就翻页。

const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

/// 一个源的搜索结果：成功时 items；失败时 error（界面显示“该源暂不可用”，不炸掉整页）。
/// elapsedMs 是这次调用花了多少毫秒（记下来，慢的源后台再试）。
class SourceResult {
  final String sourceId;
  final String sourceName;
  final List<VideoItem> items;
  final String? error;
  final int elapsedMs;

  /// 去重/过滤前这个源实际返回的条数（第 36 条：总数口径用它，
  /// “各源返回 X 条，去重后显示 Y 条”，差额写明，别让总数比单源还小）。
  /// 不填时等于 items.length。
  final int? rawItemCount;
  final bool? hasNext;
  const SourceResult({
    required this.sourceId,
    required this.sourceName,
    this.items = const [],
    this.error,
    this.elapsedMs = 0,
    this.rawItemCount,
    this.hasNext,
  });

  int get returnedCount => rawItemCount ?? items.length;
}

abstract class Source {
  const Source();

  String get id;
  String get name;

  /// Source metadata used by feeds and network-aware filtering.
  /// Unknown sources default to domestic/direct so adding a source or using a
  /// test double without metadata does not silently remove all of its results.
  bool get isDomestic => !const {
    'eporner',
    'rule34videos',
    'xvideos',
    'xhamster',
    'pornhub',
    'spankbang',
  }.contains(id.toLowerCase());
  bool get requiresProxy =>
      const {'hanime1', 'hanimeone'}.contains(id.toLowerCase());

  /// true = 这个源要过 Cloudflare 验证，App 的纯 HTTP 请求会被拦，
  /// 只能在 WebView 内置浏览器里打开（真浏览器带 JS，验证能过）。
  /// 目前只有 Hanime1 / HanimeOne。
  bool get webViewOnly => false;

  /// 内置浏览器用的搜索地址 / 首页地址（webViewOnly 的源必须有；
  /// 其他源也提供：搜不到/握手失败时点状态条就能去内置浏览器里看，不卡死）。
  String webSearchUrl(String query) => '';
  String get webHomeUrl => '';

  /// 第 41 条：WebView 内搜索用的分页地址（默认第 1 页就是 webSearchUrl；
  /// niacg/lianzu11/hanime 各自拼 page 参数）。
  String webSearchUrlPage(String query, int page) => webSearchUrl(query);

  /// 第 41 条：WebView 里抓到的搜索页 HTML -> 条目（浏览器能过验证，
  /// 拿 outerHTML 走同一套解析）。默认空（不参与 WebView 搜索）。
  List<VideoItem> parseWebSearchHtml(String html) => const [];

  Future<SourceResult> search(String query);
  Future<SourceResult> home({int page = 1});

  /// 分页搜第 page 页（搜索分页加载用）。默认实现：只有第 1 页走 search，
  /// 第 2 页起返回空；各源按需重写成真正的单页抓取。
  Future<SourceResult> searchPage(String query, int page) async {
    if (page <= 1) return search(query);
    return SourceResult(sourceId: id, sourceName: name);
  }

  /// “最新”（第 48 条：短视频“最新”标签）：默认走 home()（热门里按时间排，
  /// 没发布时间的放后面）；eporner 用 API order=latest 真拉新片。
  Future<SourceResult> latest({int page = 1}) async => home(page: page);
}

/// ---------- 工具 ----------

String _stripTags(String s) => s
    .replaceAll(RegExp(r'<[^>]+>'), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

String? _first(RegExp re, String s) => re.firstMatch(s)?.group(1);

/// '10:23' / '1:02:03' / '30 sec' / '5 min' / '30'（纯秒数）-> 秒数；解析不到返回 0（时长未知）。
int _parseDuration(String s) {
  final t = s.trim();
  if (t.isEmpty) return 0;
  final secMatch = RegExp(r'^(\d+)\s*sec$').firstMatch(t);
  if (secMatch != null) return int.parse(secMatch.group(1)!);
  final minMatch = RegExp(r'^(\d+)\s*min$').firstMatch(t);
  if (minMatch != null) return int.parse(minMatch.group(1)!) * 60;
  if (RegExp(r'^\d+$').hasMatch(t)) return int.parse(t);
  final parts = t.split(':').map(int.tryParse).toList();
  if (parts.any((p) => p == null)) return 0;
  final nums = parts.cast<int>();
  if (nums.length == 2) return nums[0] * 60 + nums[1];
  if (nums.length == 3) return nums[0] * 3600 + nums[1] * 60 + nums[2];
  return 0;
}

/// 第 37 条：从 HTML 里找时长——只能在可见文本/时长专属元素里找，绝不能在原始
/// HTML 里直接扫。Pornhub 缩略图地址里含 `rs:fit:320:180`（图片缩放参数），
/// 旧代码在锚点内先命中 `320:18`（`320:180` 的前半截），全站卡片时长都错成
/// 320:18（= 19218 秒），还连带把 15 分钟正片误判成“带水印的预览”。
/// 两道防线：①优先 `<var|span class="duration">` 里的值；②其余一律先去标签
/// 再扫可见文本；③正则后加 `(?!\d)`，`320:18` 后面跟了个 `0` 就不算时长。
final _durationTextRe = RegExp(r'(\d+:\d{2}(?::\d{2})?)(?!\d)');

/// 时长专属元素（pornhub 是 `<var class="duration">10:05</var>`，
/// xvideos 是 `<span class="duration">9 min</span>`）里的值。
String? _durationFromElement(String html) {
  final m = RegExp(
    r'''<(?:var|span)[^>]*class="[^"]*duration[^"]*"[^>]*>([^<]+)</(?:var|span)>''',
  ).firstMatch(html);
  return m?.group(1)?.trim();
}

/// 可见文本里的第一个时长（已去标签）；没有返回 ''。
String _durationFromText(String visibleText) =>
    _durationTextRe.firstMatch(visibleText)?.group(1) ?? '';

/// niacg 标题里的 [作者] 前缀（站内标题都这么写，如 “[AlphaG] Capture Yixuan”）。
/// 排除纯标签词（[中文字幕] 这类不是作者）。
String _niacgAuthorFromTitle(String title) {
  final m = RegExp(r'^\[([^\]]+)\]').firstMatch(title.trim());
  if (m == null) return '';
  final a = m.group(1)!.trim();
  if (RegExp(r'^(中文字幕|字幕|中文|4K|1080p|720p|无码|有码)$').hasMatch(a)) return '';
  return a;
}

/// 解 HTML 实体（&quot; &#039; &amp; &lt; &gt; &nbsp;）。
String _decodeEntities(String s) => s
    .replaceAll('&quot;', '"')
    .replaceAll('&#039;', "'")
    .replaceAll('&#39;', "'")
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&nbsp;', ' ');

/// 从一小段 HTML 里挑封面：优先懒加载的真图（data-src），再是 src。
/// 跳过占位图：data: 内联 gif、lightbox-blank.gif、.svg logo、1px 占位图。
/// （实测教训：xvideos 的 <img src> 是 blank.gif，真图在 data-src；旧解析按 src 抓，
///  25 张“封面”全是空白图。）
String _pickPoster(String html, String base) {
  const attrs = ['data-src', 'data-thumb', 'data-mediumthumb', 'data-original'];
  for (final attr in attrs) {
    final v = _first(RegExp('$attr="([^"]+)"'), html);
    if (v != null && _isRealPoster(v)) return _absUrl(v, base);
  }
  final srcset = _first(RegExp(r'srcset="([^"]+)"'), html);
  if (srcset != null) {
    final first = srcset.split(',').first.trim().split(' ').first;
    if (_isRealPoster(first)) return _absUrl(first, base);
  }
  final src = _first(RegExp(r'''<img[^>]+src="([^"]+)"'''), html);
  if (src != null && _isRealPoster(src)) return _absUrl(src, base);
  return '';
}

bool _isRealPoster(String url) {
  final u = url.trim().toLowerCase();
  if (u.isEmpty) return false;
  if (u.startsWith('data:')) return false;
  if (u.contains('blank.gif') || u.contains('lightbox-blank')) return false;
  if (u.endsWith('.svg')) return false;
  if (u.contains('1px.gif') ||
      u.contains('pixel.gif') ||
      u.contains('spacer.gif')) {
    return false;
  }
  return true;
}

String _absUrl(String url, String base) {
  if (url.startsWith('http')) return url;
  if (url.startsWith('//')) return 'https:$url';
  if (url.startsWith('/')) return base + url;
  return url;
}

/// HTTP 正文一律按 UTF-8 解（不要用 res.body：Dart 的 http 包在服务端
/// 不给 charset 时默认按 latin1 解，中文/全角标点标题会变成乱码，
/// 比如 eporner 标题里的 ’ 会变成 â€™）。
String _decodeBody(http.Response res) {
  // v33：流量统计——列表/搜索走 Dart http 的正文的字节数（解压后的
  // 数据量；WebView 里下的东西 Dart 侧看不到，不混进来）。
  TrafficStats.instance.addHomeBytes(res.bodyBytes.length);
  try {
    return utf8.decode(res.bodyBytes);
  } catch (_) {
    return res.body;
  }
}

/// 标题清洗（所有解析入口最后都过这一道）：
/// - 先修乱码（UTF-8 被当 latin1 解的产物，见 VideoItem.repairMojibake）；
/// - 去掉页面垃圾后缀：img alt 里的 " thumbnail"（r34 详情页相关视频的 alt
///   都是 "<标题> thumbnail"）；
/// - 压空白。注意：不要动标题里的画质词（比如 "4k ultra hd" 是标题本身，
///   用户真机截图里就这么显示，剥了反而改了他认得的标题）。
/// 洗完是空的返回 ''，由调用方按“没真标题”处理。
String _cleanTitle(String raw) {
  var t = VideoItem.repairMojibake(raw);
  // 末尾的 " thumbnail"（可能连着好几个）去掉；不区分大小写。
  t = t.replaceAll(RegExp(r'(\s+thumbnail)+$', caseSensitive: false), '');
  return t.replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// 标题是不是“假标题”：只有星号（xhamster 占位符）、只有时长数字、只有标点——
/// 这种不要，宁可丢掉这条也不拿空卡充数。
bool _isJunkTitle(String title) {
  final t = title.trim();
  if (t.isEmpty) return true;
  if (RegExp(r'^\*+$').hasMatch(t)) return true;
  if (RegExp(r'^[\d:.,\-/ ]+$').hasMatch(t)) return true;
  return false;
}

/// ---------- 1. Eporner：官方 JSON API，无需解析 HTML ----------

class EpornerSource extends Source {
  @override
  String get id => 'eporner';
  @override
  String get name => 'Eporner';

  @override
  bool get webViewOnly => false;

  @override
  String webSearchUrl(String query) =>
      'https://www.eporner.com/search/${Uri.encodeComponent(query)}/';

  @override
  String get webHomeUrl => 'https://www.eporner.com/';

  /// 供单元测试直接验：把 Eporner API 返回的 videos 数组转成条目。
  static List<VideoItem> parseVideos(List vids) {
    return vids.map((v) {
      final m = v as Map<String, dynamic>;
      final len = (m['length_sec'] ?? 0) as num;
      final keywords = <String>[];
      final kw = (m['keywords'] ?? '').toString();
      if (kw.isNotEmpty) {
        keywords.addAll(
          kw
              .split(',')
              .map((e) => e.trim().toLowerCase())
              .where((e) => e.isNotEmpty),
        );
      }
      var publishedAtMs = 0;
      final added = (m['added'] ?? '').toString();
      if (added.isNotEmpty) {
        try {
          publishedAtMs = DateTime.parse(added).millisecondsSinceEpoch;
        } catch (_) {}
      }
      return VideoItem(
        id: 'eporner-${m['id']}',
        title: _cleanTitle((m['title'] ?? '(no title)').toString()),
        durationSec: len.toInt(),
        poster: ((m['default_thumb'] as Map?)?['src'] ?? '').toString(),
        source: 'eporner',
        pageUrl: (m['url'] ?? 'https://www.eporner.com/embed/${m['id']}/')
            .toString(),
        keywords: keywords,
        views: ((m['views'] ?? 0) as num).toInt(),
        publishedAtMs: publishedAtMs,
      );
    }).toList();
  }

  Future<SourceResult> _fetchPage(
    String query,
    int page, {
    int perPage = 100,
  }) async {
    final uri = Uri.parse(
      'https://www.eporner.com/api/v2/video/search/'
      '?query=${Uri.encodeComponent(query)}&per_page=$perPage&page=$page&format=json',
    );
    final res = await http
        .get(uri, headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 20));
    if (res.statusCode != 200) {
      throw HttpException('HTTP ${res.statusCode}');
    }
    final json = jsonDecode(_decodeBody(res)) as Map<String, dynamic>;
    final vids = (json['videos'] ?? []) as List;
    return SourceResult(
      sourceId: id,
      sourceName: name,
      items: parseVideos(vids),
    );
  }

  @override
  Future<SourceResult> search(String query) async {
    // 之前是 5 页串行取：每页 1–3 秒，5 页经常超过搜索服务的 8 秒总超时，
    // 第一轮永远报“超时（8秒）”，只能靠后台重试——用户截图 2 就是这么来的。
    // 现在 5 页并行取，总耗时约等于最慢的一页；个别页失败不拖累其他页。
    try {
      const perPage = 100;
      const maxPages = 5;
      final pages = await Future.wait(
        List.generate(
          maxPages,
          (i) => _fetchPage(
            query,
            i + 1,
            perPage: perPage,
          ).then((r) => r.items).catchError((_) => <VideoItem>[]),
        ),
      );
      final out = pages.expand((e) => e).toList();
      return SourceResult(sourceId: id, sourceName: name, items: out);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    try {
      return await _fetchPage(query, page);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> home({int page = 1}) async {
    try {
      final uri = Uri.parse(
        'https://www.eporner.com/api/v2/video/search/'
        '?query=&per_page=100&page=$page&order=most-popular&format=json',
      );
      final res = await http
          .get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 20));
      final json = jsonDecode(_decodeBody(res)) as Map<String, dynamic>;
      final vids = (json['videos'] ?? []) as List;
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseVideos(vids),
      );
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> latest({int page = 1}) async {
    // 第 48 条：短视频“最新”标签用 API order=latest 真拉新片
    // （VM 验通：返回 11-06~11-08 的新片，added 字段就是发布时间）。
    try {
      final uri = Uri.parse(
        'https://www.eporner.com/api/v2/video/search/'
        '?query=&per_page=100&page=$page&order=latest&format=json',
      );
      final res = await http
          .get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 20));
      final json = jsonDecode(_decodeBody(res)) as Map<String, dynamic>;
      final vids = (json['videos'] ?? []) as List;
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseVideos(vids),
      );
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }
}

/// ---------- 2. Rule34Video：搜索页 HTML 解析，详情页有 master.m3u8 ----------

class Rule34VideosSource extends Source {
  static const _base = 'https://rule34-videos.com';
  @override
  String get id => 'rule34videos';
  @override
  String get name => 'Rule34Video';

  @override
  bool get webViewOnly => false;

  @override
  String webSearchUrl(String query) =>
      'https://rule34-videos.com/search/?q=${Uri.encodeComponent(query)}';

  @override
  String get webHomeUrl => 'https://rule34-videos.com/';

  /// 供单元测试直接验：搜索页 HTML -> 条目。
  static List<VideoItem> parseSearchHtml(String html) {
    final out = <VideoItem>[];
    final re = RegExp(
      r'''<a[^>]+href=(?:"(\/video\/[^"]+)"|(\/video\/[^>\s]+))[^>]*>([\s\S]*?)<\/a>''',
    );
    for (final m in re.allMatches(html)) {
      if (out.length >= 100) break;
      final href = m.group(1) ?? m.group(2) ?? '';
      final inner = m.group(3) ?? '';
      final alt = _first(RegExp(r'alt="([^"]+)"'), inner);
      final thumbs = _first(RegExp(r'data-thumbnails=([^ >]+)'), inner);
      var poster = '';
      if (thumbs != null) {
        // 真站的 data-thumbnails 通常不加引号；加了引号的先去掉首尾引号。
        final t = thumbs
            .split(',')
            .first
            .replaceAll('"', '')
            .replaceAll("'", '');
        final candidate = t.startsWith('http') ? t : _base + t;
        if (_isRealPoster(candidate)) poster = candidate;
      }
      if (poster.isEmpty) poster = _pickPoster(inner, _base);
      // 第 37 条：时长只在可见文本里找，不扫原始 HTML 属性（同 HtmlSearchSource）。
      final durText =
          _durationFromElement(inner) ?? _durationFromText(_stripTags(inner));
      final text = _stripTags(inner);
      out.add(
        VideoItem(
          id: 'r34-$href',
          title: _cleanTitle(
            alt ??
                (text.isEmpty
                    ? href
                    : text.substring(0, text.length > 80 ? 80 : text.length)),
          ),
          durationSec: _parseDuration(durText),
          poster: poster,
          source: 'rule34videos',
          pageUrl: _base + href,
          keywords: [if (durText.isNotEmpty) durText],
        ),
      );
    }
    return out;
  }

  @override
  Future<SourceResult> search(String query) async {
    try {
      final uri = Uri.parse('$_base/search/?q=${Uri.encodeComponent(query)}');
      final res = await http
          .get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) {
        throw HttpException('被拦了（HTTP ${res.statusCode}），去内置浏览器看');
      }
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseSearchHtml(_decodeBody(res)),
      );
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    try {
      final uri = Uri.parse(
        '$_base/search/?q=${Uri.encodeComponent(query)}&page=$page',
      );
      final res = await http
          .get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) {
        throw HttpException('被拦了（HTTP ${res.statusCode}），去内置浏览器看');
      }
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseSearchHtml(_decodeBody(res)),
      );
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> home({int page = 1}) async {
    try {
      final res = await http
          .get(Uri.parse('$_base/?page=$page'), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) {
        throw HttpException('被拦了（HTTP ${res.statusCode}），去内置浏览器看');
      }
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseSearchHtml(_decodeBody(res)),
      );
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }
}

/// ---------- 3. Niacg：搜索页解析；详情页有 xunge mp4，必须带 Referer ----------
/// 注意（2026-11-09 Dart 实测，根因已钉死）：niacg 的 WAF 按 TLS 指纹拦请求——
/// 同一台 VM 上 curl（OpenSSL）能拿到 302→200、结果页 12 条，Dart 的
/// package:http（BoringSSL）直接 403、甚至连接被掐断；手机上同样是 Dart，
/// 所以手机搜也是 0 条——不是 VM 网络问题，也不是解析问题。
/// 更坑的是旧代码不判状态码：403 的拦截页解析出 0 条、error 还是 null，
/// 界面就显示成“0 条”，看起来像“确实没这个片”。
/// 修法：标 webViewOnly（系统 WebView 是 Chrome 指纹，能过验证），搜索走内置浏览器；
/// HTTP 入口保留但先判状态码，非 200 直接报“被拦了”，不静默 0 条。
/// 详情页 xunge mp4 是 2026-11-07 ffprobe 实测过的（20 条里 16 条真 1080p，
/// 带 Referer 返回 200/206），直链本身能抓到。
/// niacg 官方站本身没广告，拿不到直链时嵌官方播放器当备选。

class NiacgSource extends Source {
  @override
  String get id => 'niacg';
  @override
  String get name => 'Niacg';

  @override
  bool get webViewOnly => true;

  @override
  String webSearchUrl(String query) =>
      'https://www.xpicvid.org/e/search/?searchget=1&keyboard=${Uri.encodeComponent(query)}&show=title&classid=21';

  @override
  String webSearchUrlPage(String query, int page) =>
      'https://www.xpicvid.org/e/search/?searchget=1&keyboard=${Uri.encodeComponent(query)}&show=title&classid=21&page=$page';

  @override
  List<VideoItem> parseWebSearchHtml(String html) => parseSearchHtml(html);

  @override
  String get webHomeUrl => 'https://www.xpicvid.org/';

  /// 供单元测试直接验：搜索页 HTML -> 条目。
  /// 第 45 条：真页的 <a> 里 title 属性可能在 href 前面（旧正则要求 href 在
  /// 前、title 紧跟在后，属性一换顺序就 0 条——三个源搜不到的头号嫌疑）。
  /// 先按 href 抓锚点，再从整个标签里取 title 属性，取不到取 img 的 alt，
  /// 再取不到取锚点可见文字。时长：niacg 列表页不显示时长（站方没给），
  /// 不编一个，durationSec=0 就是“未知”，过滤不过滤、卡片标“时长未知”。
  static List<VideoItem> parseSearchHtml(String html) {
    final out = <VideoItem>[];
    final seen = <String>{};
    final re = RegExp(
      r'<a\b[^>]*href="(\/showinfo-21-(\d+)-0\.html)"[^>]*>(.*?)</a>',
      dotAll: true,
    );
    for (final m in re.allMatches(html)) {
      if (out.length >= 100 || seen.contains(m.group(2))) continue;
      seen.add(m.group(2)!);
      final tag = m.group(0)!;
      final inner = m.group(3) ?? '';
      final title =
          RegExp(r'''title="([^"]*)"''').firstMatch(tag)?.group(1) ??
          RegExp(r'''<img[^>]+alt="([^"]*)"''').firstMatch(inner)?.group(1) ??
          _stripTags(inner);
      // 第 42 条：niacg 标题里的 [作者] 前缀就是发布者。
      final niacgTitle = _cleanTitle(_decodeEntities(title));
      if (niacgTitle.isEmpty) continue;
      out.add(
        VideoItem(
          id: 'niacg-${m.group(2)}',
          title: niacgTitle,
          author: _niacgAuthorFromTitle(niacgTitle),
          source: 'niacg',
          pageUrl: 'https://www.xpicvid.org${m.group(1)}',
        ),
      );
    }
    return out;
  }

  Future<SourceResult> _fetchSearchPage(String query, int page) async {
    final uri = Uri.parse(
      'https://www.xpicvid.org/e/search/?searchget=1&keyboard=${Uri.encodeComponent(query)}&show=title&classid=21&page=$page',
    );
    final res = await http
        .get(uri, headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 25));
    if (res.statusCode != 200) {
      // WAF 拦截页别当成“没结果”：非 200 直接报错，界面会给内置浏览器入口。
      throw HttpException('被拦了（HTTP ${res.statusCode}），去内置浏览器看');
    }
    return SourceResult(
      sourceId: id,
      sourceName: name,
      items: parseSearchHtml(_decodeBody(res)),
    );
  }

  @override
  Future<SourceResult> search(String query) async {
    try {
      final out = <VideoItem>[];
      for (var p = 1; p <= 3; p++) {
        final got = await _fetchSearchPage(query, p);
        out.addAll(got.items);
        if (got.items.isEmpty) break;
      }
      return SourceResult(sourceId: id, sourceName: name, items: out);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    try {
      return await _fetchSearchPage(query, page);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> home({int page = 1}) async =>
      const SourceResult(sourceId: 'niacg', sourceName: 'Niacg');
}

/// ---------- 4. Lianzu11：WordPress 站，?s= 搜索，详情页有直链 mp4 ----------
/// 注意（2026-11-09 Dart/curl 实测，根因已钉死）：lianzu11.com 现在挂了
/// Cloudflare“Just a moment”验证，纯 HTTP 请求一律 403——手机上同样 0 条，
/// 不是 VM 网络问题，也不是解析问题（2026-11-07 探针还通，是站方后来加的验证）。
/// 修法：标 webViewOnly，搜索走内置浏览器（Chrome 指纹能过验证）；
/// HTTP 入口保留但先判状态码，非 200 直接报错，不静默 0 条。

class Lianzu11Source extends Source {
  @override
  String get id => 'lianzu11';
  @override
  String get name => 'Lianzu11';

  @override
  bool get webViewOnly => true;

  @override
  String webSearchUrl(String query) =>
      'https://lianzu11.com/?s=${Uri.encodeComponent(query)}';

  @override
  String webSearchUrlPage(String query, int page) =>
      'https://lianzu11.com/${page > 1 ? 'page/$page/' : ''}?s=${Uri.encodeComponent(query)}';

  @override
  List<VideoItem> parseWebSearchHtml(String html) => parseSearchHtml(html);

  @override
  String get webHomeUrl => 'https://lianzu11.com/';

  /// 供单元测试直接验：搜索页 HTML -> 条目。
  static List<VideoItem> parseSearchHtml(String html) {
    final out = <VideoItem>[];
    final seen = <String>{};
    // 第 45 条：首页链接本身（https://lianzu11.com/）不是视频，导航里的
    // “首页”点进来会变成一条标题叫“首页”的假视频，先排除。
    final re = RegExp(
      r'''<a[^>]+href="(https:\/\/lianzu11\.com\/[^"]+)"[^>]*>([\s\S]*?)<\/a>''',
    );
    for (final m in re.allMatches(html)) {
      if (out.length >= 100) break;
      final href = m.group(1)!;
      if (seen.contains(href) ||
          href == 'https://lianzu11.com/' ||
          RegExp(r'page\/|category|tag\/').hasMatch(href) ||
          // v33：导航/账号类链接按 URL 段再挡一层（我的账号/收藏夹/
          // 登录/注册）——第 45 条只排了首页一个导航，其他导航没排，
          // 全成了“视频”。按整段匹配，别用子串（/post-user-1 这类
          // 真视频链接里带 user 也不误伤）。
          RegExp(
            r'/(account|login|register|favorites|my-account|wp-login|user|member)(/|$|\?|#|\.)',
          ).hasMatch(href)) {
        continue;
      }
      final inner = m.group(2) ?? '';
      // v33：只认真视频卡——锚点里必须有 <img>（有缩略图）。导航链接
      // （我的账号/收藏夹/登录/注册）没有图，之前全成了标题是导航文字、
      // 封面是坏图占位、时长未知的假视频。
      // 时长不强制：真视频卡的锚点文本里也未必带时长（现有测试的
      // post-1/post-9 就没有），硬要时长会把真视频也丢了；导航卡
      // 靠“没图 + URL 段”这两层已经挡干净了。
      if (!inner.contains('<img')) {
        continue;
      }
      final text = _stripTags(inner);
      if (text.isEmpty) {
        continue;
      }
      seen.add(href);
      // 第 37 条：时长只在可见文本里找，不扫原始 HTML 属性。
      final durText =
          _durationFromElement(inner) ?? _durationFromText(_stripTags(inner));
      out.add(
        VideoItem(
          id: 'lianzu11-$href',
          title: _cleanTitle(text.length > 120 ? text.substring(0, 120) : text),
          durationSec: _parseDuration(durText),
          poster: _pickPoster(inner, 'https://lianzu11.com'),
          source: 'lianzu11',
          pageUrl: href,
        ),
      );
    }
    return out;
  }

  Future<SourceResult> _fetchSearchPage(String query, int page) async {
    final uri = Uri.parse(
      'https://lianzu11.com/${page > 1 ? 'page/$page/' : ''}?s=${Uri.encodeComponent(query)}',
    );
    final res = await http
        .get(uri, headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 25));
    if (res.statusCode != 200) {
      throw HttpException('被拦了（HTTP ${res.statusCode}），去内置浏览器看');
    }
    return SourceResult(
      sourceId: id,
      sourceName: name,
      items: parseSearchHtml(_decodeBody(res)),
    );
  }

  @override
  Future<SourceResult> search(String query) async {
    try {
      final out = <VideoItem>[];
      for (var p = 1; p <= 3; p++) {
        final got = await _fetchSearchPage(query, p);
        out.addAll(got.items);
        if (got.items.isEmpty) break;
      }
      return SourceResult(sourceId: id, sourceName: name, items: out);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    try {
      return await _fetchSearchPage(query, page);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> home({int page = 1}) async {
    // WordPress 首页就是最新文章列表，同一套解析能用。
    try {
      final res = await http
          .get(Uri.parse('https://lianzu11.com/'), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseSearchHtml(_decodeBody(res)),
      );
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }
}

/// ---------- 5/7/8. 通用搜索页解析源：XVideos / Pornhub / SpankBang ----------
/// （XHamster 单独一节走 JSON；niacg、lianzu11 也各有专节。）
/// 播的时候先试解析直链（xvideos 有 setVideoUrlHigh/Low/HLS，优先直链），
/// 解析不到就走官方播放器/官方页备选（有广告的站要如实说，见 StreamResolver）。

class HtmlSearchSource extends Source {
  final String _id;
  final String _name;
  final String Function(String q, int page) _url;
  final RegExp _linkRe;

  HtmlSearchSource(this._id, this._name, this._url, String linkPattern)
    : _linkRe = RegExp(linkPattern);

  @override
  String get id => _id;
  @override
  String get name => _name;

  @override
  bool get webViewOnly => false;

  @override
  String webSearchUrl(String query) => _url(query, 1);

  @override
  String get webHomeUrl => _baseOf(_url('', 1));

  /// 供单元测试直接验：搜索页 HTML -> 条目。
  /// 标题优先级：<a> 的 title 属性（pornhub）> img alt > aria-label（xhamster）
  /// > 锚点内文字（去掉开头的时长）> URL slug（xvideos 的标题在 slug 里）。
  /// 没真标题的不要（xhamster 占位符 ***、只有时长），宁可少几条也不拿空卡充数。
  /// 时长：锚点内先找；没有就往 </a> 后面 400 字符里找（xvideos 的时长在锚点外面的兄弟节点）。
  /// 画质：锚点里有 1080p/720p/4K 标记（xvideos 的 video-hd-mark）就记下来，供“只看 1080p+”过滤。
  List<VideoItem> parse(String html, String base) =>
      parseHtml(html, base, _id, _linkRe.pattern);

  /// 视频本身的去重 key（第 36 条）：同一视频换个参数、换个 slug
  /// 还是同一条——pornhub 认 viewkey、xvideos 认 `/video.<id>`、
  /// xhamster 认 `/videos/<id>`，其他认去掉参数后的路径。
  /// 供单元测试直接验。
  static String videoKey(String href) {
    final viewkey = RegExp(r'[?&]viewkey=([A-Za-z0-9]+)')
        .firstMatch(href)
        ?.group(1);
    if (viewkey != null) return 'viewkey:$viewkey';
    final xv = RegExp(r'/video\.([A-Za-z0-9]+)').firstMatch(href)?.group(1);
    if (xv != null) return 'xvideos:$xv';
    final xh = RegExp(r'/videos/([A-Za-z0-9]+)').firstMatch(href)?.group(1);
    if (xh != null) return 'xhamster:$xh';
    return href.split('?').first.split('#').first;
  }

  static List<VideoItem> parseHtml(
    String html,
    String base,
    String sourceId,
    String linkPattern,
  ) {
    final out = <VideoItem>[];
    final seen = <String>{};
    final linkRe = RegExp(linkPattern);
    final re = RegExp(
      '<a([^>]*href="(${linkRe.pattern})"[^>]*)>([\\s\\S]*?)<\\/a>',
    );
    for (final m in re.allMatches(html)) {
      if (out.length >= 100) break;
      final openTag = m.group(1) ?? '';
      final href = m.group(2)!;
      // 第 36 条：同一视频在同一页出现两次、href 不同（多带了参数），
      // 按 href 去重去不掉——按视频本身的 key 去重（pornhub 的 viewkey、
      // xvideos 的 /video.<id>、xhamster 的 /videos/<id>），
      // 条目 id 也用这个 key，跨页/跨源合并时 dedupeById 才能认出来。
      final key = videoKey(href);
      if (seen.contains(key)) continue;
      seen.add(key);
      final inner = m.group(3) ?? '';
      var title = _decodeEntities(
        _first(RegExp(r'''title="([^"]+)"'''), openTag) ?? '',
      );
      if (title.isEmpty) {
        title = _decodeEntities(
          _first(RegExp(r'''<img[^>]+alt="([^"]+)"'''), inner) ?? '',
        );
      }
      if (title.isEmpty) {
        title = _decodeEntities(
          _first(RegExp(r'''aria-label="([^"]+)"'''), openTag) ?? '',
        );
      }
      if (title.isEmpty) {
        var text = _stripTags(inner);
        // 去掉开头的时长（xhamster/pornhub 的锚点文字经常以“20:08”开头）
        // 和画质标记（xvideos 锚点里的 video-hd-mark "1080p" 不是标题）。
        text = text.replaceFirst(RegExp(r'^\d+:\d{2}(?::\d{2})?\s*'), '');
        text = text
            .replaceAll(RegExp(r'\b(2160p|1440p|1080p|720p|4K)\b'), '')
            .trim();
        title = text.length > 120 ? text.substring(0, 120) : text;
      }
      if (title.isEmpty) {
        // URL slug 当标题：/video.xxx/chill_cherry_pov_footjob -> chill cherry pov footjob。
        // 只有 slug 里含 _ 或 -（分词符）时才用；纯 ID（xhamster 的 ccc333）不算标题。
        final slug = href.split('/').last.split('?').first;
        if (slug.contains('_') || slug.contains('-')) {
          title = Uri.decodeComponent(slug)
              .replaceAll(RegExp(r'[_\-]+'), ' ')
              .trim();
        }
      }
      title = _cleanTitle(title);
      if (_isJunkTitle(title)) continue;
      // 第 37 条：时长只认时长元素里的值，其次锚点可见文本，最后锚点后面的兄弟节点；
      // 原始 HTML 属性里的数字（如 img 地址 rs:fit:320:180）不许当成时长。
      var durText =
          _durationFromElement(inner) ?? _durationFromText(_stripTags(inner));
      if (durText.isEmpty) {
        final tail = html.substring(m.end, (m.end + 400).clamp(0, html.length));
        durText =
            _durationFromElement(tail) ?? _durationFromText(_stripTags(tail));
        if (durText.isEmpty) {
          // "30 sec" -> 纯秒数；"5 min" -> 带 min 后缀（_parseDuration 会 x60）。
          final tailText = _stripTags(tail);
          final secs = _first(RegExp(r'(\d+)\s*sec'), tailText);
          final mins = secs == null
              ? _first(RegExp(r'(\d+)\s*min'), tailText)
              : null;
          if (secs != null) {
            durText = secs;
          } else if (mins != null) {
            durText = '$mins min';
          }
        }
      }
      // 第 42 条：搜索时顺带抠作者（视频页解析是第二道，见 StreamResolver.parseVideoAuthor）。
      // - pornhub：锚点后面的 usernameWrap 里 data-label="thumb_username"
      //   或 class="usernameLink" 的链接文字就是上传者（model/频道/个人号都长这样）。
      // - xvideos：锚点后面的 metadata 里 <span class="name"> 就是上传者。
      // 尾巴窗口按源收紧：取到的是这条自己的作者，不许串到下一条去。
      var author = '';
      if (sourceId == 'pornhub') {
        final tail2 = html.substring(
          m.end,
          (m.end + 2000).clamp(0, html.length),
        );
        author = _cleanTitle(
          _first(
                RegExp(
                  r'''(?:data-label="thumb_username"|class="usernameLink")[^>]*>([^<]+)<''',
                ),
                tail2,
              ) ??
              '',
        );
      } else if (sourceId == 'xvideos') {
        final tail2 = html.substring(
          m.end,
          (m.end + 900).clamp(0, html.length),
        );
        author = _cleanTitle(
          _first(RegExp(r'<span class="name">([^<]+)</span>'), tail2) ?? '',
        );
      }
      final res =
          _first(RegExp(r'\b(2160p|1440p|1080p|720p|4K)\b'), inner) ?? '';
      out.add(
        VideoItem(
          id: '$sourceId-$key',
          title: title,
          author: author,
          durationSec: _parseDuration(durText),
          resolution: res,
          poster: _pickPoster(inner, base),
          source: sourceId,
          pageUrl: href.startsWith('http') ? href : base + href,
        ),
      );
    }
    return out;
  }

  Future<SourceResult> _fetchPage(String query, int page) async {
    final url = _url(query, page);
    final res = await http
        .get(Uri.parse(url), headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 25));
    if (res.statusCode != 200) {
      throw HttpException('被拦了（HTTP ${res.statusCode}），去内置浏览器看');
    }
    return SourceResult(
      sourceId: id,
      sourceName: name,
      items: parse(_decodeBody(res), _baseOf(url)),
    );
  }

  @override
  Future<SourceResult> search(String query) async {
    try {
      final out = <VideoItem>[];
      for (var p = 1; p <= 3; p++) {
        final got = await _fetchPage(query, p);
        out.addAll(got.items);
        if (got.items.isEmpty) break;
      }
      return SourceResult(sourceId: id, sourceName: name, items: out);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    try {
      return await _fetchPage(query, page);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  String _baseOf(String url) {
    final u = Uri.parse(url);
    return '${u.scheme}://${u.host}';
  }

  @override
  Future<SourceResult> home({int page = 1}) async =>
      SourceResult(sourceId: id, sourceName: name);
}

/// ---------- 5b. XVideos：排行榜 /best + 搜索 /?k=，thumb-block 解析 ----------
///
/// 批 G-3：原来是 HtmlSearchSource 的通用锚点解析，home() 是空的（排行榜没接）、
/// 搜索页的时长/作者/播放量靠锚点后面的兄弟节点硬抠。按 Hentai-Park 的
/// xvideos.js 0.0.13 改成独立源：卡片按 `div.thumb-block` 切块，标题取
/// `.title a`、封面取 img data-src、时长 `.duration`、播放量 `.views-count`、
/// 作者 `.name`；home() = GET /best（排行榜，本月最佳）；搜索沿用
/// `/?k={词}&p={页}`。
/// 本机代理实测（2026-11-29）：/best 200、119,841 字节、27 个 thumb-block；
/// 详情页 200、setVideoUrlHigh/Low 各 1 条（同地址 mp4_sd.mp4，带 secure= 签名，
/// 无 \/ 转义）；video_related=[...] 在页里。
/// 直链解析早已在 StreamResolver（parseXvideosDirectLink：High → HLS → Low，
/// 2026-11-09 VM 验通），本批只核对不改；直链带 secure= 时间戳签名（插件
/// media.scope 'session'），本批把 xvideos 加进 _signedSources，不进缓存。
class XvideosSource extends Source {
  XvideosSource({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  static const _base = 'https://www.xvideos.com';

  @override
  String get id => 'xvideos';
  @override
  String get name => 'XVideos';

  @override
  bool get webViewOnly => false;

  // 批 G-3 纠正：旧代码里 xvideos 的 requiresProxy 是 false（基类只认
  // hanime1/hanimeone）；但 xvideos 在国内直连打不开，必须走代理——按规格改成 true。
  @override
  bool get requiresProxy => true;

  @override
  String webSearchUrl(String query) =>
      '$_base/?k=${Uri.encodeComponent(query)}';

  @override
  String get webHomeUrl => '$_base/';

  /// 供单元测试直接验：排行榜/搜索页 HTML -> 条目（照插件 cards()）。
  /// 按 `div.thumb-block` 切块；标题取 `.title` 的 title 属性 > 标题锚点文字
  /// > img alt > slug 分词；封面取 img data-src（src 是 blank.gif 占位）；
  /// 时长 `.duration`、播放量 `.views-count`、作者 `.name`；按 video.<code>
  /// 去重；没封面也不丢（只显示文字卡），没真标题的才丢。
  /// id 沿用旧格式 'xvideos-xvideos:<code>'（收藏/去重都认它，不改）。
  static List<VideoItem> parseCards(String html, String base) {
    final out = <VideoItem>[];
    final seen = <String>{};
    // 每个块从 `<div id="video-thumb-` 开始，到下一个同类标记为止。
    final chunks = html.split('<div id="video-thumb-');
    for (var i = 1; i < chunks.length; i++) {
      final block = chunks[i];
      final href = _first(RegExp(r'''href="(/video\.[^"]+)"'''), block);
      if (href == null) continue;
      final code = RegExp(
        r'/video\.([A-Za-z0-9]+)',
      ).firstMatch(href)?.group(1);
      if (code == null || code.length < 5 || code.length > 32) continue;
      if (!seen.add(code)) continue;
      var title = _decodeEntities(
        _first(RegExp(r'''<div class="title"[^>]*title="([^"]+)"'''), block) ??
            '',
      );
      if (title.isEmpty) {
        final anchor = RegExp(
          r'''<div class="title"[^>]*>[\s\S]*?<a[^>]*>([\s\S]*?)</a>''',
        ).firstMatch(block)?.group(1);
        title = _decodeEntities(_stripTags(anchor ?? '').trim());
      }
      if (title.isEmpty) {
        title = _decodeEntities(
          _first(RegExp(r'''<img[^>]+alt="([^"]+)"'''), block) ?? '',
        );
      }
      if (title.isEmpty) {
        // URL slug 当标题：/video.xxx/chill_cherry_pov_footjob -> 分词。
        final slug = href.split('/').last.split('?').first;
        if (slug.contains('_') || slug.contains('-')) {
          title = Uri.decodeComponent(
            slug,
          ).replaceAll(RegExp(r'[_\-]+'), ' ').trim();
        }
      }
      title = _cleanTitle(title);
      if (_isJunkTitle(title)) continue;
      final durText = _durationFromElement(block) ?? '';
      final viewsText =
          _first(
            RegExp(r'''<span class="views-count">([^<]+)</span>'''),
            block,
          ) ??
          '';
      final author = _cleanTitle(
        _first(RegExp(r'''<a class="name"[^>]*>([^<]+)</a>'''), block) ?? '',
      );
      final resolution =
          _first(
            RegExp(r'''<span class="video-hd-mark">([^<]+)</span>'''),
            block,
          ) ??
          '';
      out.add(
        VideoItem(
          id: 'xvideos-xvideos:$code',
          title: title,
          author: author,
          durationSec: _parseDuration(durText),
          resolution: resolution,
          poster: _pickPoster(block, base),
          source: 'xvideos',
          pageUrl: href.startsWith('http') ? href : base + href,
          views: parseViews(viewsText),
        ),
      );
    }
    return out;
  }

  /// 供单元测试直接验：/best 页的分页链接 -> 第 page 页的地址。
  /// /best 的分页是按月分的：页 1 是 /best 本身，页 2 起是 /best/{年月}/{页-1}
  ///（2026-11-29 实录：data-page="1" -> /best/2026-10/1）。月份从页面的
  /// 分页链接里现取，不按今天日期猜（/best 是上一个完整月的榜）。
  static String? parseBestCursor(String html, int page) {
    if (page <= 1) return '$_base/best';
    // 属性顺序不固定（实录是 href 在前、data-page 在后），先按 <a ...> 切，
    // 再在标签里分别找 data-page 和 href。
    for (final m in RegExp(r'<a[^>]*>').allMatches(html)) {
      final tag = m.group(0)!;
      if (!tag.contains('data-page="${page - 1}"')) continue;
      final href = RegExp(r'''href="([^"]+)"''').firstMatch(tag)?.group(1);
      if (href == null || href.isEmpty) return null;
      if (href.startsWith('http')) return href;
      if (href.startsWith('/')) return _base + href;
      return null;
    }
    return null;
  }

  /// 播放量文本 -> 数字："4.9M" -> 4900000，"123K" -> 123000，"1,234" -> 1234。
  static int parseViews(String raw) {
    final t = raw.trim().replaceAll(',', '').replaceAll(' ', '');
    if (t.isEmpty) return 0;
    final m = RegExp(r'^([\d.]+)([KM]?)$', caseSensitive: false).firstMatch(t);
    if (m == null) return 0;
    final value = double.tryParse(m.group(1)!) ?? 0;
    final unit = m.group(2)!.toUpperCase();
    final factor = unit == 'M' ? 1000000 : unit == 'K' ? 1000 : 1;
    return (value * factor).round();
  }

  Future<SourceResult> _fetch(String url) async {
    final res = await _client
        .get(Uri.parse(url), headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 25));
    if (res.statusCode != 200) {
      throw HttpException('HTTP ${res.statusCode}');
    }
    return SourceResult(
      sourceId: id,
      sourceName: name,
      items: parseCards(_decodeBody(res), _base),
    );
  }

  @override
  Future<SourceResult> home({int page = 1}) async {
    try {
      if (page <= 1) return await _fetch('$_base/best');
      // 页 2 起要先拉 /best 拿当月分页链接（/best/{年月}/{页-1}），再跟过去。
      final first = await _client
          .get(Uri.parse('$_base/best'), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (first.statusCode != 200) {
        throw HttpException('HTTP ${first.statusCode}');
      }
      final cursor = parseBestCursor(_decodeBody(first), page);
      if (cursor == null) {
        return SourceResult(sourceId: id, sourceName: name);
      }
      return await _fetch(cursor);
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'XVideos 暂不可用，请检查代理或在内置浏览器里打开',
      );
    }
  }

  @override
  Future<SourceResult> search(String query) async {
    // 沿用旧 HtmlSearchSource 的行为：前 3 页串行取，空页就停。
    try {
      final out = <VideoItem>[];
      for (var p = 1; p <= 3; p++) {
        final got = await searchPage(query, p);
        out.addAll(got.items);
        if (got.items.isEmpty) break;
      }
      return SourceResult(sourceId: id, sourceName: name, items: out);
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'XVideos 暂不可用，请检查代理或在内置浏览器里打开',
      );
    }
  }

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    try {
      return await _fetch(
        '$_base/?k=${Uri.encodeComponent(query)}&p=$page',
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'XVideos 暂不可用，请检查代理或在内置浏览器里打开',
      );
    }
  }
}

/// ---------- 5c. Pornhub：推荐 /recommended + 搜索 /video/search，li[data-video-vkey] 解析 ----------
///
/// 批 G-4：原来是 HtmlSearchSource 的通用锚点解析，home() 是空的（推荐没接）。
/// 按 Hentai-Park 的 pornhub.js 0.0.13 改成独立源：卡片按 `li[data-video-vkey]`
/// 切块，标题取 `.title a` 的文字（没有就取锚点 title 属性 / img alt）、封面取
/// img data-image（没有就取 src）、时长 `_durationFromElement`（两种 var 写法
/// 都认）、播放量 `.views var`（两种布局都认：videoDetailsBlock 与
/// videoDetailBlock）、作者 `.usernameWrap a`；home() = GET /recommended
///（页 2 起 ?page=N）；搜索沿用 `/video/search?search={词}&page={页}`。
/// 本机代理实测（2026-11-29）：/recommended 200、1,009,853 字节、25 个 vkey；
/// 详情页 200、1,580,253 字节，flashvars 里 mediaDefinitions 5 条（4 档 HLS
/// master + 1 条 get_media 接口地址）；get_media 不带会话 Cookie 回 []，
/// 带详情页 Cookie + Referer 才回 quality 数组（见 StreamResolver 的
/// _fetchPornhubGetMediaWithSession）。
class PornhubSource extends Source {
  PornhubSource({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  static const _base = 'https://www.pornhub.com';

  @override
  String get id => 'pornhub';
  @override
  String get name => 'Pornhub';

  @override
  bool get webViewOnly => false;

  // 批 G-4：和 xvideos 一样，旧代码里 pornhub 的 requiresProxy 是 false
  //（基类只认 hanime1/hanimeone）；但 pornhub 在国内直连打不开，必须走代理。
  @override
  bool get requiresProxy => true;

  @override
  String webSearchUrl(String query) =>
      '$_base/video/search?search=${Uri.encodeComponent(query)}';

  @override
  String get webHomeUrl => '$_base/';

  /// 供单元测试直接验：推荐/搜索页 HTML -> 条目（照插件 cards()，按实录修正）。
  /// 按 `li[data-video-vkey]` 切块；标题取 `.title a` 文字 > 锚点 title 属性
  /// > img alt（.phimage 里的锚点只有图、没文字）；封面取 img data-image
  ///（没有就取 src，须 https）；时长取 var.duration 元素
  ///（`class="duration"` 与 `class="bgShadeEffect duration ..."` 两种写法
  /// 都认）；播放量取 span.views 里的 var
  ///（videoDetailsBlock 与 videoDetailBlock 两种布局都认）；作者取
  /// `.usernameWrap a`（没有就取 `.uploaderLink`）；按 viewkey 去重。
  /// id 用 'pornhub-' + viewkey（和相关视频解析的格式一致，同一条能对上）。
  /// 没封面也不丢，没真标题的才丢。
  static List<VideoItem> parseCards(String html, String base) {
    final out = <VideoItem>[];
    final seen = <String>{};
    final starts = RegExp(
      r'<li[^>]*data-video-vkey="([a-z0-9]{5,64})"[^>]*>',
    ).allMatches(html).toList();
    for (var i = 0; i < starts.length; i++) {
      final viewkey = starts[i].group(1)!;
      if (!seen.add(viewkey)) continue;
      final block = html.substring(
        starts[i].start,
        i + 1 < starts.length ? starts[i + 1].start : html.length,
      );
      var title = '';
      final titleAnchor = RegExp(
        r'''<span class="title">[\s\S]{0,500}?<a[^>]*>([\s\S]*?)</a>''',
      ).firstMatch(block)?.group(1);
      if (titleAnchor != null) {
        title = _decodeEntities(_stripTags(titleAnchor).trim());
      }
      if (title.isEmpty) {
        title = _decodeEntities(
          _first(RegExp(r'''<a[^>]*title="([^"]+)"'''), block) ?? '',
        );
      }
      if (title.isEmpty) {
        title = _decodeEntities(
          _first(RegExp(r'''<img[^>]+alt="([^"]+)"'''), block) ?? '',
        );
      }
      title = _cleanTitle(title);
      if (_isJunkTitle(title)) continue;
      var poster = _first(RegExp(r'''data-image="([^"]+)"'''), block) ?? '';
      if (poster.isEmpty) {
        poster = _first(RegExp(r'''<img[^>]+src="([^"]+)"'''), block) ?? '';
      }
      if (!_isRealPoster(poster) || !poster.startsWith('https://')) {
        poster = '';
      }
      final durText = _durationFromElement(block) ?? '';
      final viewsText =
          RegExp(
            r'''<span class="views">[\s\S]{0,300}?<var>([^<]+)</var>''',
          ).firstMatch(block)?.group(1) ??
          '';
      final author = _cleanTitle(
        RegExp(
              r'''<div class="usernameWrap">[\s\S]{0,300}?<a[^>]*>([^<]+)</a>''',
            ).firstMatch(block)?.group(1) ??
            _first(
              RegExp(
                r'''<a[^>]*class="[^"]*uploaderLink[^"]*"[^>]*>([^<]+)</a>''',
              ),
              block,
            ) ??
            '',
      );
      out.add(
        VideoItem(
          id: 'pornhub-$viewkey',
          title: title,
          author: author,
          durationSec: _parseDuration(durText),
          poster: poster,
          source: 'pornhub',
          pageUrl: '$_base/view_video.php?viewkey=$viewkey',
          views: XvideosSource.parseViews(viewsText),
        ),
      );
    }
    return out;
  }

  Future<SourceResult> _fetch(String url) async {
    final res = await _client
        .get(Uri.parse(url), headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 25));
    if (res.statusCode != 200) {
      throw HttpException('HTTP ${res.statusCode}');
    }
    return SourceResult(
      sourceId: id,
      sourceName: name,
      items: parseCards(_decodeBody(res), _base),
    );
  }

  @override
  Future<SourceResult> home({int page = 1}) async {
    try {
      // 插件 listing()：页 1 就是 /recommended，页 2 起加 ?page=N。
      final url = page <= 1 ? '$_base/recommended' : '$_base/recommended?page=$page';
      return await _fetch(url);
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'Pornhub 暂不可用，请检查代理或在内置浏览器里打开',
      );
    }
  }

  @override
  Future<SourceResult> search(String query) async {
    // 沿用旧 HtmlSearchSource 的行为：前 3 页串行取，空页就停。
    try {
      final out = <VideoItem>[];
      for (var p = 1; p <= 3; p++) {
        final got = await searchPage(query, p);
        out.addAll(got.items);
        if (got.items.isEmpty) break;
      }
      return SourceResult(sourceId: id, sourceName: name, items: out);
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'Pornhub 暂不可用，请检查代理或在内置浏览器里打开',
      );
    }
  }

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    try {
      return await _fetch(
        '$_base/video/search?search=${Uri.encodeComponent(query)}&page=$page',
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'Pornhub 暂不可用，请检查代理或在内置浏览器里打开',
      );
    }
  }
}

/// ---------- 5d. SpankBang：首页 / + 搜索 /s/{词}/，[data-testid="video-item"] 解析 ----------
///
/// 批 G-5：原来是 HtmlSearchSource 的通用锚点解析，home() 是空的（首页没接）。
/// 按 Hentai-Park 的 spankbang.js 0.0.12 改成独立源：卡片按
/// `[data-testid="video-item"]` 切块，锚点 `a[href*="/video/"]`，标题取
/// img alt（没有就取锚点 title 属性）、封面取 img data-src（没有就取 src）；
/// home() = GET `/`（页 2 起跟分页锚点走 /trending_videos/…）；搜索
/// `GET /s/{词}/`（页 2 起跟分页锚点走 /s/{词}/…）；播放是详情页
/// `var stream_data` 里的每档 mp4（见 StreamResolver.parseSpankbangVideos）。
/// 本机代理实测（2026-11-29）：首页与搜索页都是 **403 Cloudflare**
///（3,214 / 5,631 字节的验证页，0 个 video-item），真页拿不到——
/// fixture 是按插件字段用法拼的“插件形状”样本，不是实录。
/// 年龄确认墙：插件 page() 遇 `#av-wrapper` 要 Cookie（av: simple +
/// age_pass=1，或 advanced + required=False），App 的纯 HTTP 拿不到——
/// 遇墙/403 直接报错，让播放页走内置浏览器（真浏览器带 JS 能过验证）。
class SpankbangSource extends Source {
  SpankbangSource({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  static const _base = 'https://spankbang.com';

  @override
  String get id => 'spankbang';
  @override
  String get name => 'SpankBang';

  @override
  bool get webViewOnly => false;

  // 批 G-5：和 xvideos/pornhub 一样，旧代码里 spankbang 的 requiresProxy
  // 是 false（基类只认 hanime1/hanimeone）；但 spankbang 在国内直连打不开，
  // 必须走代理。
  @override
  bool get requiresProxy => true;

  @override
  String webSearchUrl(String query) =>
      '$_base/s/${Uri.encodeComponent(query.toLowerCase())}/';

  @override
  String get webHomeUrl => '$_base/';

  /// 供单元测试直接验：首页/搜索页 HTML -> 条目（照插件 cards()）。
  /// 按 `[data-testid="video-item"]` 切块；块里取第一个 `a[href*="/video/"]`
  ///（须是 `/<code>/video/<slug>`，code 1–12 位小写字母数字）；标题取锚点里
  /// img 的 alt（没有就取锚点 title 属性）；封面取 img data-src（没有就取
  /// src，须 https）；按 code 去重（插件按 code 去重，不是按整条 id）。
  /// id 用 'spankbang-' + code + '/' + slug（插件 idValue 把 '/video/' 归一掉）。
  /// 没图/没标题的块直接丢。
  static List<VideoItem> parseCards(String html, String base) {
    final out = <VideoItem>[];
    final seen = <String>{};
    final chunks = html.split('data-testid="video-item"');
    for (var i = 1; i < chunks.length; i++) {
      final block = chunks[i];
      final anchor = RegExp(
        r'''<a[^>]*href="([^"]*?/video/[^"]*)"[^>]*>([\s\S]*?)</a>''',
      ).firstMatch(block);
      if (anchor == null) continue;
      final href = anchor.group(1)!;
      final pathMatch = RegExp(
        r'/([a-z0-9]{1,12})/video/([^/"?#]+)',
      ).firstMatch(href);
      if (pathMatch == null) continue;
      final code = pathMatch.group(1)!;
      final slug = pathMatch.group(2)!;
      if (!seen.add(code)) continue;
      final inner = anchor.group(2)!;
      final img = RegExp(r'<img[^>]*>').firstMatch(inner);
      if (img == null) continue;
      final imgTag = img.group(0)!;
      var title = _decodeEntities(
        _first(RegExp(r'''alt="([^"]+)"'''), imgTag) ?? '',
      );
      if (title.isEmpty) {
        title = _decodeEntities(
          _first(RegExp(r'''title="([^"]+)"'''), anchor.group(0)!) ?? '',
        );
      }
      title = _cleanTitle(title);
      if (_isJunkTitle(title)) continue;
      var poster =
          _first(RegExp(r'''data-src="([^"]+)"'''), imgTag) ??
          _first(RegExp(r'''src="([^"]+)"'''), imgTag) ??
          '';
      if (!_isRealPoster(poster) || !poster.startsWith('https://')) {
        poster = '';
      }
      out.add(
        VideoItem(
          id: 'spankbang-$code/$slug',
          title: title,
          poster: poster,
          source: 'spankbang',
          pageUrl: href.startsWith('http') ? href : '$base/$code/video/$slug',
        ),
      );
    }
    return out;
  }

  /// 供单元测试直接验：分页锚点 -> 第 page 页的地址。
  /// 插件 listing() 的做法：页上找文字正好是页码的锚点（首页要求 href 以
  /// /trending_videos/ 开头，搜索页要求 href 以 /s/{词}/ 开头）。
  static String? parseCursor(String html, int page, String prefix) {
    final re = RegExp('<a[^>]*href="([^"]+)"[^>]*>\\s*$page\\s*</a>');
    for (final m in re.allMatches(html)) {
      final href = m.group(1)!;
      if (!href.startsWith(prefix)) continue;
      if (href.startsWith('http')) return href;
      return _base + href;
    }
    return null;
  }

  static String _errorText(Object e) {
    final msg = e.toString();
    if (msg.contains('AGE_WALL')) {
      return 'SpankBang 要先过年龄确认，请在内置浏览器里打开一次';
    }
    final code = RegExp(r'HTTP (\d+)').firstMatch(msg)?.group(1);
    if (code == '403') {
      return 'SpankBang 被 Cloudflare 拦住了（HTTP 403），去内置浏览器里嗅探下载';
    }
    return 'SpankBang 暂不可用，请检查代理或在内置浏览器里打开';
  }

  Future<SourceResult> _fetch(String url) async {
    final res = await _client
        .get(Uri.parse(url), headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 25));
    if (res.statusCode != 200) {
      throw HttpException('HTTP ${res.statusCode}');
    }
    final body = _decodeBody(res);
    if (body.contains('id="av-wrapper"') ||
        body.contains("id='av-wrapper'")) {
      throw HttpException('AGE_WALL');
    }
    return SourceResult(
      sourceId: id,
      sourceName: name,
      items: parseCards(body, _base),
    );
  }

  @override
  Future<SourceResult> home({int page = 1}) async {
    try {
      if (page <= 1) return await _fetch('$_base/');
      // 页 2 起先拉首页拿分页链接，再跟过去；没对应链接返回空列表、不编地址。
      final first = await _client
          .get(Uri.parse('$_base/'), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (first.statusCode != 200) {
        throw HttpException('HTTP ${first.statusCode}');
      }
      final body = _decodeBody(first);
      if (body.contains('id="av-wrapper"') ||
          body.contains("id='av-wrapper'")) {
        throw HttpException('AGE_WALL');
      }
      final cursor = parseCursor(body, page, '/trending_videos/');
      if (cursor == null) {
        return SourceResult(sourceId: id, sourceName: name);
      }
      return await _fetch(cursor);
    } catch (e) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: _errorText(e),
      );
    }
  }

  @override
  Future<SourceResult> search(String query) async {
    // 沿用旧 HtmlSearchSource 的行为：前 3 页串行取，空页就停。
    try {
      final out = <VideoItem>[];
      for (var p = 1; p <= 3; p++) {
        final got = await searchPage(query, p);
        out.addAll(got.items);
        if (got.items.isEmpty) break;
      }
      return SourceResult(sourceId: id, sourceName: name, items: out);
    } catch (e) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: _errorText(e),
      );
    }
  }

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    final basePath =
        '/s/${Uri.encodeComponent(query.toLowerCase()).replaceAll('%20', '+')}/';
    try {
      if (page <= 1) return await _fetch('$_base$basePath');
      final first = await _client
          .get(Uri.parse('$_base$basePath'), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (first.statusCode != 200) {
        throw HttpException('HTTP ${first.statusCode}');
      }
      final body = _decodeBody(first);
      if (body.contains('id="av-wrapper"') ||
          body.contains("id='av-wrapper'")) {
        throw HttpException('AGE_WALL');
      }
      final cursor = parseCursor(body, page, basePath);
      if (cursor == null) {
        return SourceResult(sourceId: id, sourceName: name);
      }
      return await _fetch(cursor);
    } catch (e) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: _errorText(e),
      );
    }
  }
}

/// ---------- 6. XHamster：搜索页嵌着 JSON（videoThumbProps），直接解析它 ----------
/// 静态 HTML 里大部分卡片是占位符（标题被打成 ***、没有 img），只有前十来张是真的；
/// 但同一页嵌的 videoThumbProps JSON 里有全部 46 条的真实标题、时长（秒）、封面、
/// 播放量、作者（landing.name）、是否超清。JSON 拿不到时退回通用锚点解析。
class XhamsterSource extends Source {
  @override
  String get id => 'xhamster';
  @override
  String get name => 'XHamster';

  @override
  bool get webViewOnly => false;

  @override
  String webSearchUrl(String query) =>
      'https://xhamster.com/search/${Uri.encodeComponent(query)}';

  @override
  String get webHomeUrl => 'https://xhamster.com/';

  /// 供单元测试直接验：搜索页 HTML 里的 videoThumbProps JSON -> 条目。
  static List<VideoItem> parseJson(String html) {
    final m = RegExp(
      r'"videoThumbProps":\[(.*?)\]\s*,\s*"',
      dotAll: true,
    ).firstMatch(html);
    if (m == null) return [];
    try {
      final list = jsonDecode('[${m.group(1)}]') as List;
      return list
          .map((e) {
            final v = e as Map<String, dynamic>;
            final landing = v['landing'] as Map<String, dynamic>?;
            return VideoItem(
              id: 'xhamster-${v['id']}',
              title: _cleanTitle((v['title'] ?? '').toString()),
              author: (landing?['name'] ?? '').toString(),
              durationSec: ((v['duration'] ?? 0) as num).toInt(),
              resolution: (v['isUHD'] == true) ? '2160p' : '',
              poster: (v['imageURL'] ?? v['thumbURL'] ?? '').toString(),
              // 批 M-1：xhamster 列表同时给了小图 thumbURL 和大图 imageURL，
              // 卡片只下小图，详情页再下大图。
              thumbPoster: (v['thumbURL'] ?? '').toString(),
              source: 'xhamster',
              pageUrl: (v['pageURL'] ?? '').toString(),
              views: ((v['views'] ?? 0) as num).toInt(),
              publishedAtMs: ((v['created'] ?? 0) as num).toInt() * 1000,
            );
          })
          .where((v) => v.title.isNotEmpty && (v.pageUrl?.isNotEmpty ?? false))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<SourceResult> _fetchPage(String query, int page) async {
    final uri = Uri.parse(
      'https://xhamster.com/search/${Uri.encodeComponent(query)}?pagenumber=$page',
    );
    final res = await http
        .get(uri, headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 25));
    if (res.statusCode != 200) {
      throw HttpException('被拦了（HTTP ${res.statusCode}），去内置浏览器看');
    }
    var items = parseJson(_decodeBody(res));
    if (items.isEmpty) {
      // JSON 拿不到时退回通用锚点解析（只有前十来张是真的，标题可能是 *** 占位符）。
      items = HtmlSearchSource.parseHtml(
        _decodeBody(res),
        'https://xhamster.com',
        'xhamster',
        r'https:\/\/xhamster\.com\/videos\/[^"]+',
      );
    }
    return SourceResult(sourceId: id, sourceName: name, items: items);
  }

  @override
  Future<SourceResult> search(String query) async {
    try {
      final out = <VideoItem>[];
      for (var p = 1; p <= 3; p++) {
        final got = await _fetchPage(query, p);
        out.addAll(got.items);
        if (got.items.isEmpty) break;
      }
      return SourceResult(sourceId: id, sourceName: name, items: out);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    try {
      return await _fetchPage(query, page);
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  @override
  Future<SourceResult> home({int page = 1}) async =>
      SourceResult(sourceId: id, sourceName: name);
}

/// 成人动漫源 Hanime1 / HanimeOne（hanime1.me / hanimeone.me，互为镜像）。
/// 接法按 Kazumi 规则 Hanime1.json v0.3（AzlmZ-del/Kazumi-Plus-Rules）：
/// 搜 `https://hanime1.me/search?query={词}&page={页}&genre=裏番`，
/// 结果是 href 里带 "watch" 的链接，标题在 div.title 或
/// div.home-rows-videos-title 里。
/// ！！！未验（2026-11-09，VM 实测）：hanime1.me 和 hanimeone.me 在 VM 下都被
/// Cloudflare 拦（403 "Just a moment..." / "Attention Required!"），
/// 没见过真实搜索页 HTML，上面这套解析是按 Kazumi 规则写的，没跑通过真页。
/// 所以这两个源标 webViewOnly：App 里 HTTP 搜不到就走内置浏览器（WebView），
/// 在视频页里嗅到 <video> 直链再切原生播放器；不要把没验过的写成已验。
/// 镜像说明（2026-11-09 用户反馈，第 20 条）：hanime1.me 和 hanimeone.me
/// 是同一个站的两个镜像域名，内容一样，不是两个站；hanime1.me 常被
/// Cloudflare 验证拦住，hanimeone.me 能进。App 里只当成一个站显示，
/// 一个打不开就自动切另一个（见 mirrorUrl / preferredHost）。
class HanimeSource extends Source {
  final String _host; // 'hanime1.me' 或 'hanimeone.me'
  HanimeSource(this._host);

  /// 两个镜像域名（同一站，内容一样）。
  static const hosts = ['hanime1.me', 'hanimeone.me'];

  /// 能进的那个镜像优先（2026-11-09 用户实测：hanimeone.me 可以，hanime1.me 不行）。
  static const preferredHost = 'hanimeone.me';

  static bool isHanimeHost(String host) => hosts.contains(host);

  /// 给定一个 hanime 地址，换成另一个镜像的同地址（路径/query 不变）；
  /// 不是 hanime 地址就原样返回。
  static String mirrorUrl(String url) {
    final u = Uri.tryParse(url);
    if (u == null || !isHanimeHost(u.host)) return url;
    final other = u.host == 'hanime1.me' ? 'hanimeone.me' : 'hanime1.me';
    return url.replaceFirst(u.host, other);
  }

  @override
  String get id => _host == 'hanime1.me' ? 'hanime1' : 'hanimeone';

  @override
  String get name => _host == 'hanime1.me'
      ? 'Hanime1 (hanime1.me)'
      : 'HanimeOne (hanimeone.me)';

  @override
  bool get webViewOnly => true;

  @override
  String get webHomeUrl => 'https://$_host/';

  /// 内置浏览器用的搜索地址（genre=裏番，只搜成人动漫）。
  @override
  String webSearchUrl(String query, [int page = 1]) =>
      'https://$_host/search?query=${Uri.encodeComponent(query)}&page=$page&genre=%E8%A3%8F%E7%95%AA';

  @override
  String webSearchUrlPage(String query, int page) => webSearchUrl(query, page);

  @override
  List<VideoItem> parseWebSearchHtml(String html) =>
      parseSearchHtml(html, _host, id);

  @override
  Future<SourceResult> search(String query) async =>
      _fetch(webSearchUrl(query));

  @override
  Future<SourceResult> searchPage(String query, int page) async =>
      _fetch(webSearchUrl(query, page));

  @override
  Future<SourceResult> home({int page = 1}) async => _fetch(webHomeUrl);

  Future<SourceResult> _fetch(String url) async {
    try {
      final res = await http
          .get(
            Uri.parse(url),
            headers: {'User-Agent': _ua, 'Referer': 'https://$_host/'},
          )
          .timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) {
        // Cloudflare 验证页：App 的纯 HTTP 请求过不了，内置浏览器里才能开。
        return SourceResult(
          sourceId: id,
          sourceName: name,
          error: 'Cloudflare 验证拦住了（去内置浏览器里开）',
        );
      }
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseSearchHtml(_decodeBody(res), _host, id),
      );
    } catch (e) {
      return SourceResult(sourceId: id, sourceName: name, error: e.toString());
    }
  }

  /// 供单元测试直接验：搜索页 HTML -> 条目（按 Kazumi 规则结构写的假 HTML；
  /// 真页没见过，手机上若 HTTP 通了按此解析，否则走 WebView）。
  static List<VideoItem> parseSearchHtml(
    String html,
    String host,
    String sourceId,
  ) {
    final base = 'https://$host';
    final items = <VideoItem>[];
    final seen = <String>{};
    // 第 45 条：视频链接不只 "watch" 一种写法（/videos/hentai/... 也要认，
    // 旧正则只认 watch，真页换种写法就 0 条）。
    final anchorRe = RegExp(
      r'<a\b[^>]*href="([^"]*(?:watch|/videos?/)[^"]*)"[^>]*>(.*?)</a>',
      dotAll: true,
      caseSensitive: false,
    );
    for (final m in anchorRe.allMatches(html)) {
      final pageUrl = _absUrl(m.group(1)!, base);
      if (!seen.add(pageUrl)) continue;
      final inner = m.group(2)!;
      // 标题：div.title / div.home-rows-videos-title 优先，其次锚点文字。
      var title = '';
      final titleDiv = RegExp(
        r'<div[^>]*class="[^"]*(?:title|home-rows-videos-title)[^"]*"[^>]*>(.*?)</div>',
        dotAll: true,
      ).firstMatch(inner)?.group(1);
      if (titleDiv != null && titleDiv.trim().isNotEmpty) {
        title = _decodeEntities(_stripTags(titleDiv));
      } else {
        title = _decodeEntities(_stripTags(inner));
      }
      title = _cleanTitle(title);
      if (_isJunkTitle(title)) continue;
      String poster = '';
      final img = RegExp(r'''<img[^>]+(?:data-src|src)=["']([^"']+)["']''')
          .firstMatch(inner)
          ?.group(1);
      if (img != null && img.isNotEmpty && _isRealPoster(img)) {
        poster = _absUrl(img, base);
      }
      // 第 37 条：时长只在可见文本里找，不扫原始 HTML 属性。
      final durEl = _durationFromElement(inner);
      final dur = (durEl != null && durEl.isNotEmpty)
          ? durEl
          : _durationFromText(_stripTags(inner));
      items.add(
        VideoItem(
          id: '$sourceId-$pageUrl',
          title: title,
          durationSec: dur.isEmpty ? 0 : _parseDuration(dur),
          poster: poster,
          source: sourceId,
          pageUrl: pageUrl,
        ),
      );
    }
    return items;
  }
}

/// Only portrait animation/3D videos from the temporary-token API.
class RedGifsSource extends Source {
  RedGifsSource({RedGifsApi? api}) : _api = api ?? RedGifsApi.shared;

  final RedGifsApi _api;

  @override
  String get id => 'redgifs';
  @override
  String get name => 'RedGifs';
  @override
  bool get isDomestic => false;
  @override
  bool get requiresProxy => true;
  @override
  String get webHomeUrl => 'https://www.redgifs.com/gifs/animation';
  @override
  String webSearchUrl(String query) =>
      'https://www.redgifs.com/gifs/${Uri.encodeComponent('animation ${query.trim()}'.trim())}';
  @override
  String webSearchUrlPage(String query, int page) => webSearchUrl(query);
  @override
  Future<SourceResult> search(String query) => searchPage(query, 1);
  @override
  Future<SourceResult> searchPage(String query, int page) =>
      _fetch(query: query, page: page);
  @override
  Future<SourceResult> home({int page = 1}) => _fetch(page: page);
  @override
  Future<SourceResult> latest({int page = 1}) =>
      _fetch(page: page, order: 'latest');

  Future<SourceResult> _fetch({
    String query = '',
    int page = 1,
    String order = 'trending',
  }) async {
    final watch = Stopwatch()..start();
    try {
      final items = await _api.listing(query: query, page: page, order: order);
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: items,
        elapsedMs: watch.elapsedMilliseconds,
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'RedGifs 暂不可用，请检查代理或在内置浏览器里打开',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }
}

/// Iwara（国外、需代理）：MMD/动画创作视频，公开 API 列表/搜索/详情全是 JSON，
/// 播放是详情里的 fileUrl 拼 SHA-1 签名头 X-Version 再 GET 多清晰度 mp4。
/// 实测（2026-11-29，本机代理）：API 和官网都回 403 Cloudflare，Dart 先走纯
/// HTTP，403 就报“暂不可用”，手机实测为准；手机验不过再走 WebView 取 JSON。
/// 详情见 lib/data/iwara_api.dart。
class IwaraSource extends Source {
  IwaraSource({IwaraApi? api}) : _api = api ?? IwaraApi.shared;

  final IwaraApi _api;

  @override
  String get id => 'iwara';
  @override
  String get name => 'Iwara';
  @override
  bool get isDomestic => false;
  @override
  bool get requiresProxy => true;
  @override
  String get webHomeUrl => 'https://www.iwara.tv/';
  // 站内搜索地址插件里没给、官网本机 403 验不了，不编：只给首页。
  @override
  Future<SourceResult> search(String query) => searchPage(query, 1);
  @override
  Future<SourceResult> searchPage(String query, int page) =>
      _fetch(query: query, page: page);
  @override
  Future<SourceResult> home({int page = 1}) => _fetch(page: page);

  Future<SourceResult> _fetch({String query = '', int page = 1}) async {
    final watch = Stopwatch()..start();
    try {
      final items = await _api.listing(query: query, page: page);
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: items,
        elapsedMs: watch.elapsedMilliseconds,
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'Iwara 暂不可用，请检查代理或在内置浏览器里打开',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }
}

/// HentaiHaven（国外、需代理）：里番目录，公开 API 列表/搜索是 JSON，
/// 详情页 HTML 抠 episode-N 章节，分集页 JSON-LD 拿 HLS。
/// 实测（2026-11-29，本机代理）：API 和官网都回 403 Cloudflare，Dart 先走纯
/// HTTP，403 就报“暂不可用”，手机实测为准；手机验不过再走 WebView 取 JSON。
/// App 没有分集 UI，默认播第 1 集。详情见 lib/data/hentaihaven_api.dart。
class HentaihavenSource extends Source {
  HentaihavenSource({HentaihavenApi? api}) : _api = api ?? HentaihavenApi.shared;

  final HentaihavenApi _api;

  @override
  String get id => 'hentaihaven';
  @override
  String get name => 'HentaiHaven';
  @override
  bool get isDomestic => false;
  @override
  bool get requiresProxy => true;
  @override
  String get webHomeUrl => 'https://hentaihaven.xxx/';
  // 站内搜索地址插件里没给、官网本机 403 验不了，不编：只给首页。
  @override
  Future<SourceResult> search(String query) => searchPage(query, 1);
  @override
  Future<SourceResult> searchPage(String query, int page) =>
      _fetch(query: query, page: page);
  @override
  Future<SourceResult> home({int page = 1}) => _fetch(page: page);

  Future<SourceResult> _fetch({String query = '', int page = 1}) async {
    final watch = Stopwatch()..start();
    try {
      final items = await _api.listing(query: query, page: page);
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: items,
        elapsedMs: watch.elapsedMilliseconds,
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'HentaiHaven 暂不可用，请检查代理或在内置浏览器里打开',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }
}

/// kfan2 看番（国产、直连）：搜索/列表页是静态 HTML，Dart 直接抓解析。
/// 实测（2026-11-28，curl 走代理）：
/// - 首页 https://www.kfan2.com/ HTTP 200，视频卡片 `<a href="/v/<10位hex>">`，
///   标题在 img alt 和卡片 <p> 里，封面在 img src（真实地址）。
/// - 搜索 https://www.kfan2.com/search?q=<词> HTTP 200，搜“足”有结果。
/// - 详情页是 Next.js（Turbopack），视频直链由 JS 动态加载，静态 HTML 里没有
///   mp4/m3u8、也没有 __NEXT_DATA__，所以 streamUrl 留空、pageUrl 给全，
///   播放走内置浏览器（WebView）兜底；搜索/列表是直连的，不标 webViewOnly。
class Kfan2Source extends Source {
  const Kfan2Source();

  @override
  String get id => 'kfan2';
  @override
  String get name => '看番';
  @override
  bool get isDomestic => true;
  @override
  bool get requiresProxy => false;

  @override
  String webSearchUrl(String query) =>
      'https://www.kfan2.com/search?q=${Uri.encodeComponent(query)}';
  @override
  String get webHomeUrl => 'https://www.kfan2.com/';

  /// 供单元测试直接验：搜索/首页 HTML -> 条目（标题取 img alt 或卡片文字）。
  ///
  /// 批 O-1：卡片封面改走 w360 小图——列表页给的是 `/img/w1080/`（83KB）
  /// 或 `/img/w720/`，他手机慢网（11–37 KB/s）下几十张并发，12 秒期限内
  /// 下不完就转圈/重试；同一张图 w360 只有 17KB（2026-11-29 实测 200）。
  /// 只改 poster，详情页/原图不受影响。
  ///
  /// 批 P-2：首页按分区打标签——卡片前面最近的 `<h2>` 是哪个分区，
  /// 条目 keywords 就加哪个标签（『国产精选』→ '国产'，动漫/3D/MMD/
  /// 同人/新番/里番分区 → '动漫'），3D区/国产区按标签分流，不再只按源名分。
  /// 搜索页没有分区标题、顶部轮播在第一个标题之前，都不打标签，老行为不变。
  static List<VideoItem> parse(String html) => HtmlSearchSource.parseHtml(
    html,
    'https://www.kfan2.com',
    'kfan2',
    r'/v/[A-Za-z0-9]+',
  ).map((item) {
    final tag = _sectionTag(html, item.pageUrl);
    return item.copyWith(
      poster: _smallPoster(item.poster),
      keywords: tag == null ? item.keywords : [...item.keywords, tag],
    );
  }).toList();

  /// 批 P-2：卡片所属首页分区（纯函数，供单测）。在原文里找这条卡片的
  /// `href="/v/<id>"`，再往前找最近的 `<h2>` 文本；找不到卡片或标题时返回 null。
  static String? _sectionTag(String html, String? pageUrl) {
    final id = pageUrl?.split('/').last;
    if (id == null || id.isEmpty) return null;
    final anchor = html.indexOf('href="/v/$id"');
    if (anchor < 0) return null;
    final heads = RegExp(
      r'<h[12][^>]*>(.*?)</h[12]>',
      dotAll: true,
    ).allMatches(html.substring(0, anchor));
    if (heads.isEmpty) return null;
    final text = heads.last
        .group(1)!
        .replaceAll(RegExp(r'<[^>]*>'), '')
        .trim();
    if (text.contains('国产')) return '国产';
    if (RegExp(r'动漫|3D|MMD|同人|新番|里番').hasMatch(text)) return '动漫';
    return null;
  }

  /// 批 O-1：kfan2 封面改小档（纯函数，供单测）。只认 mediacms 的
  /// `/img/w1080/`、`/img/w720/` 前缀，其余地址原样返回。
  static String _smallPoster(String poster) => poster
      .replaceFirst('/img/w1080/', '/img/w360/')
      .replaceFirst('/img/w720/', '/img/w360/');

  @override
  Future<SourceResult> search(String query) => searchPage(query, 1);
  @override
  Future<SourceResult> searchPage(String query, int page) async {
    final watch = Stopwatch()..start();
    final uri = page <= 1
        ? Uri.parse(webSearchUrl(query))
        : Uri.parse('${webSearchUrl(query)}&page=$page');
    try {
      final res = await http
          .get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) {
        return SourceResult(
          sourceId: id,
          sourceName: name,
          error: '看番暂不可用（HTTP ${res.statusCode}）',
          elapsedMs: watch.elapsedMilliseconds,
        );
      }
      final items = parse(_decodeBody(res));
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: items,
        elapsedMs: watch.elapsedMilliseconds,
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: '看番暂不可用，请检查网络或在内置浏览器里打开',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }

  @override
  Future<SourceResult> home({int page = 1}) async {
    final watch = Stopwatch()..start();
    final uri = page <= 1
        ? Uri.parse(webHomeUrl)
        : Uri.parse('$webHomeUrl?page=$page');
    try {
      final res = await http
          .get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) {
        return SourceResult(
          sourceId: id,
          sourceName: name,
          error: '看番暂不可用（HTTP ${res.statusCode}）',
          elapsedMs: watch.elapsedMilliseconds,
        );
      }
      final items = parse(_decodeBody(res));
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: items,
        elapsedMs: watch.elapsedMilliseconds,
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: '看番暂不可用，请检查网络或在内置浏览器里打开',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }
}

/// 91Hub（国产、直连）：搜索/列表页是静态 HTML，Dart 直接抓解析。
/// 实测（2026-11-28，curl 走代理）：
/// - 首页 https://91hubw.com/ HTTP 200，78 个视频链接，卡片 `<a href="/video/<id>/">`，
///   标题在 img alt 里，封面在 img data-src（懒加载，_pickPoster 先取 data-src）。
/// - 搜索 https://91hubw.com/search/<词>/ HTTP 200（/search/<词> 会 301 到带斜杠的），
///   搜“足”得 24 条，标题“足视频|最好的91Hub原创成人视频|91Hub”。
/// - 详情页视频直链由 JS 动态加载，静态 HTML 里没有 <video>/<source>，
///   所以 streamUrl 留空、pageUrl 给全，播放走内置浏览器兜底。
/// - 站内有弹窗广告，抓取只取视频数据，不碰广告逻辑。
class Hub91Source extends Source {
  const Hub91Source();

  @override
  String get id => '91hub';
  @override
  String get name => '91Hub';
  @override
  bool get isDomestic => true;
  @override
  bool get requiresProxy => false;

  @override
  String webSearchUrl(String query) =>
      'https://91hubw.com/search/${Uri.encodeComponent(query)}/';
  @override
  String get webHomeUrl => 'https://91hubw.com/';

  /// 供单元测试直接验：搜索/首页 HTML -> 条目。
  static List<VideoItem> parse(String html) => HtmlSearchSource.parseHtml(
    html,
    'https://91hubw.com',
    '91hub',
    r'/video/\d+/',
  );

  @override
  Future<SourceResult> search(String query) => searchPage(query, 1);
  @override
  Future<SourceResult> searchPage(String query, int page) async {
    final watch = Stopwatch()..start();
    final uri = page <= 1
        ? Uri.parse(webSearchUrl(query))
        : Uri.parse(
            'https://91hubw.com/search/${Uri.encodeComponent(query)}/page/$page/',
          );
    try {
      final res = await http
          .get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) {
        return SourceResult(
          sourceId: id,
          sourceName: name,
          error: '91Hub 暂不可用（HTTP ${res.statusCode}）',
          elapsedMs: watch.elapsedMilliseconds,
        );
      }
      final items = parse(_decodeBody(res));
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: items,
        elapsedMs: watch.elapsedMilliseconds,
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: '91Hub 暂不可用，请检查网络或在内置浏览器里打开',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }

  @override
  Future<SourceResult> home({int page = 1}) async {
    final watch = Stopwatch()..start();
    final uri = page <= 1
        ? Uri.parse(webHomeUrl)
        : Uri.parse('$webHomeUrl?page=$page');
    try {
      final res = await http
          .get(uri, headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) {
        return SourceResult(
          sourceId: id,
          sourceName: name,
          error: '91Hub 暂不可用（HTTP ${res.statusCode}）',
          elapsedMs: watch.elapsedMilliseconds,
        );
      }
      final items = parse(_decodeBody(res));
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: items,
        elapsedMs: watch.elapsedMilliseconds,
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: '91Hub 暂不可用，请检查网络或在内置浏览器里打开',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }
}

/// Registered online sources; source switches apply to RedGifs as well.
List<Source> allSources() => [
  EpornerSource(),
  Rule34VideosSource(),
  NiacgSource(),
  Lianzu11Source(),
  // 成人动漫源（网站版有、App 之前缺的两个，2026-11-09 补上）：
  // Hanime1 / HanimeOne 要过 Cloudflare 验证，纯 HTTP 搜不到，
  // 走内置浏览器（WebView）+ 视频页嗅直链；见 HanimeSource 上的“未验”说明。
  HanimeSource('hanime1.me'),
  HanimeSource('hanimeone.me'),
  // xvideos 链接收紧成 /video.xxx/…：/videos-i-like 这种导航链接不再混进来。
  // 批 G-3：改成独立 XvideosSource（thumb-block 解析 + home() 接 /best）。
  XvideosSource(),
  XhamsterSource(),
  // 批 G-4：改成独立 PornhubSource（li[data-video-vkey] 解析 + home() 接 /recommended）。
  PornhubSource(),
  // 批 G-5：改成独立 SpankbangSource（[data-testid="video-item"] 解析 + home() 接 /）。
  SpankbangSource(),
  RedGifsSource(),
  // 批 G-1：Iwara（3D 区），公开 API；本机代理 403，手机实测为准。
  IwaraSource(),
  // 批 G-2：HentaiHaven（3D 区），公开 API + 详情页抠分集 + JSON-LD 拿 HLS；
  // 本机代理 403，手机实测为准。
  HentaihavenSource(),
  // 国产新源（批次 B）：kfan2 看番 + 91Hub，搜索/列表直连解析，
  // 详情页直链由 JS 加载，播放走内置浏览器兜底。
  Kfan2Source(),
  Hub91Source(),
  // 批次 E：两个国外短视频源，只在短视频流里小比例出现。
  SwagSource.shared,
  ShortiesSource.shared,
  PopkonSource.shared,
  SoopShortSource.shared,
  TikPornSource.shared,
];
