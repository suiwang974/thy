import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/video_item.dart';

/// HentaiHaven 公开 API 客户端（批 G-2，照 Hentai-Park 的 hentaihaven.js 0.0.5 重写）。
///
/// 列表/搜索是 JSON（`GET https://hentaihaven.xxx/api/manga/`，data 数组）；
/// 详情页 HTML 抠 `episode-N` 章节；分集页 `script[type="application/ld+json"]`
/// 里的 VideoObject.contentUrl 取 .m3u8，带 `Referer: 分集页 URL`。
/// 2026-11-29 17:50 本机代理实测：API 和官网都回 403 Cloudflare
/// "Just a moment..."。Dart 先走纯 HTTP，403 就报“暂不可用”，手机实测为准。
class HentaihavenApi {
  HentaihavenApi({http.Client? client}) : _client = client ?? http.Client();

  static final shared = HentaihavenApi();
  static const host = 'hentaihaven.xxx';
  static const referer = 'https://hentaihaven.xxx/';
  static const _timeout = Duration(seconds: 30);
  static final _idPattern = RegExp(r'^[a-z0-9-]{1,240}$');

  final http.Client _client;

  Future<List<VideoItem>> listing({String query = '', int page = 1}) async {
    if (page < 1) throw ArgumentError('HentaiHaven 页码无效');
    final trimmed = query.trim();
    // 注意：API 的 page 是 1 起，直接传，不像 iwara 要减 1。
    final params = trimmed.isEmpty
        ? <String, String>{
            'trending_period': 'monthly',
            'per_page': '20',
            'page': '$page',
          }
        : <String, String>{
            'search': trimmed.substring(
              0,
              trimmed.length > 100 ? 100 : trimmed.length,
            ),
            'per_page': '20',
            'page': '$page',
          };
    final response = await _client
        .get(Uri.https(host, '/api/manga/', params), headers: _headers)
        .timeout(_timeout);
    if (response.statusCode == 403) {
      throw StateError('HentaiHaven 被 Cloudflare 拦截（HTTP 403）');
    }
    if (response.statusCode != 200) {
      throw StateError('HentaiHaven 请求失败（HTTP ${response.statusCode}）');
    }
    final dynamic value = jsonDecode(utf8.decode(response.bodyBytes));
    if (value is! Map<String, dynamic>) {
      throw const FormatException('HentaiHaven 返回格式无效');
    }
    return parseListing(value);
  }

  static const _headers = {'Referer': referer};

  static List<VideoItem> parseListing(Map<String, dynamic> data) {
    final rows = data['data'];
    if (rows is! List) throw const FormatException('HentaiHaven 缺少视频列表');
    final items = <String, VideoItem>{};
    for (final row in rows) {
      if (row is! Map<String, dynamic>) continue;
      final item = parseItem(row);
      if (item != null) items[item.id] = item;
    }
    return items.values.toList();
  }

  /// 插件 item() 的 Dart 版：slug 1–240 位小写字母/数字/连字符、标题非空。
  /// 封面 `https://img.hentaihaven.xxx/{meta.vraven_remote_thumbnail}`；
  /// 标题是 `title.rendered`（HTML 实体要解开）。
  static VideoItem? parseItem(Map<String, dynamic> row) {
    final slug = row['slug'];
    if (slug is! String || !_idPattern.hasMatch(slug)) return null;
    final titleRaw = row['title'];
    final title = titleRaw is Map<String, dynamic>
        ? (titleRaw['rendered'] is String
              ? _unescape(titleRaw['rendered'] as String).trim()
              : '')
        : (titleRaw is String ? _unescape(titleRaw).trim() : '');
    if (title.isEmpty) return null;
    final meta = row['meta'];
    final thumb = meta is Map<String, dynamic>
        ? (meta['vraven_remote_thumbnail'] is String
              ? (meta['vraven_remote_thumbnail'] as String).trim()
              : '')
        : '';
    return VideoItem(
      // slug 本身就是跨源唯一标识（带连字符的作品名），不加前缀。
      id: slug,
      title: title,
      source: 'hentaihaven',
      poster: thumb.isEmpty
          ? ''
          : 'https://img.hentaihaven.xxx/${thumb.replaceFirst(RegExp(r'^/+'), '')}',
      coverAspect: 16 / 9,
      pageUrl: 'https://hentaihaven.xxx/watch/$slug/',
    );
  }

  static String _unescape(String s) => s
      .replaceAll('&quot;', '"')
      .replaceAll('&#039;', "'")
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&nbsp;', ' ');

  /// 详情页 HTML → 章节列表（纯函数，单测直接验）。
  /// 找所有 `a[href*="/watch/{slug}/episode-"]`，按集号去重、数字升序，
  /// 标题“第 N 集”。一集都没有返回空列表（调用方再决定报“分集不存在”）。
  static List<HentaihavenEpisode> parseEpisodes(String html, String slug) {
    final hrefRe = RegExp(
      'href="([^"]*?/watch/${RegExp.escape(slug)}/episode-(\\d+)[^"]*)"',
    );
    final byNumber = <int, HentaihavenEpisode>{};
    for (final m in hrefRe.allMatches(html)) {
      final number = int.tryParse(m.group(2)!);
      if (number == null) continue;
      final rawHref = m.group(1)!;
      final url = _absUrl(rawHref);
      if (url.isEmpty) continue;
      byNumber.putIfAbsent(
        number,
        () => (number: number, title: '第 $number 集', url: url),
      );
    }
    final episodes = byNumber.values.toList()
      ..sort((a, b) => a.number.compareTo(b.number));
    return episodes;
  }

  static String _absUrl(String href) {
    if (href.startsWith('http://') || href.startsWith('https://')) {
      return href;
    }
    if (href.startsWith('/')) return 'https://hentaihaven.xxx$href';
    return '';
  }

  /// 作品详情页 → 章节列表（第 1 集默认播）。
  Future<List<HentaihavenEpisode>> episodes(String slug) async {
    if (!_idPattern.hasMatch(slug)) throw ArgumentError('HentaiHaven 作品编号无效');
    final response = await _client
        .get(Uri.parse('https://hentaihaven.xxx/watch/$slug/'), headers: _headers)
        .timeout(_timeout);
    if (response.statusCode == 403) {
      throw StateError('HentaiHaven 被 Cloudflare 拦截（HTTP 403）');
    }
    if (response.statusCode != 200) {
      throw StateError('HentaiHaven 作品页请求失败（HTTP ${response.statusCode}）');
    }
    return parseEpisodes(utf8.decode(response.bodyBytes), slug);
  }

  /// 分集页 HTML → 第一条公网 https + 路径以 .m3u8 结尾的 VideoObject.contentUrl
  /// （纯函数，单测直接验）。JSON-LD 里 @type / @graph 都递归找；contentUrl
  /// 可能是相对地址，按分集页地址补全。
  static String? parseHlsUrl(String html, String episodeUrl) {
    final scriptRe = RegExp(
      r'<script[^>]*type="application/ld\+json"[^>]*>(.*?)</script>',
      dotAll: true,
      caseSensitive: false,
    );
    final candidates = <String>[];
    for (final m in scriptRe.allMatches(html)) {
      dynamic value;
      try {
        value = jsonDecode(m.group(1)!);
      } catch (_) {
        continue;
      }
      _collectContentUrls(value, candidates);
    }
    for (final candidate in candidates) {
      final uri = Uri.tryParse(candidate.trim());
      if (uri == null) continue;
      final resolved = uri.hasScheme
          ? uri
          : Uri.tryParse(episodeUrl)?.resolveUri(uri);
      if (resolved == null) continue;
      if (resolved.scheme == 'https' &&
          resolved.host.isNotEmpty &&
          resolved.path.toLowerCase().endsWith('.m3u8')) {
        return resolved.toString();
      }
    }
    return null;
  }

  static void _collectContentUrls(dynamic value, List<String> out) {
    if (value is Map<String, dynamic>) {
      if (value['@type'] == 'VideoObject' &&
          value['contentUrl'] is String) {
        out.add(value['contentUrl'] as String);
      }
      for (final child in value.values) {
        _collectContentUrls(child, out);
      }
    } else if (value is List) {
      for (final child in value) {
        _collectContentUrls(child, out);
      }
    }
  }

  /// 作品 → 第 1 集（或指定集）的 HLS 直链 + Referer（仿 RedGifsApi.video）。
  /// App 没有分集 UI，默认播第 1 集；分集切换以后再接。
  Future<({String url, Map<String, String> headers})> video(
    String slug, {
    int? episodeNumber,
  }) async {
    final list = await episodes(slug);
    final episode = episodeNumber == null
        ? (list.isEmpty ? null : list.first)
        : list.where((e) => e.number == episodeNumber).firstOrNull;
    if (episode == null) throw StateError('HentaiHaven 分集不存在');
    final response = await _client
        .get(Uri.parse(episode.url), headers: _headers)
        .timeout(_timeout);
    if (response.statusCode == 403) {
      throw StateError('HentaiHaven 分集页被 Cloudflare 拦截（HTTP 403）');
    }
    if (response.statusCode != 200) {
      throw StateError('HentaiHaven 分集页请求失败（HTTP ${response.statusCode}）');
    }
    final url = parseHlsUrl(utf8.decode(response.bodyBytes), episode.url);
    if (url == null) throw StateError('HentaiHaven 此分集没有可用 HLS');
    return (url: url, headers: {'Referer': episode.url});
  }
}

/// 一集：集号、标题“第 N 集”、分集页地址。
typedef HentaihavenEpisode = ({int number, String title, String url});
