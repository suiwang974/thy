import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/video_item.dart';

/// RedGifs temporary authorization belongs to this runtime and HTTP client.
/// There is deliberately no storage/cache serialization API for credentials.
class RedGifsApi {
  RedGifsApi({http.Client? client}) : _client = client ?? http.Client();

  static final shared = RedGifsApi();
  static const referer = 'https://www.redgifs.com/';
  static const _timeout = Duration(seconds: 15);
  static final _idPattern = RegExp(r'^[A-Za-z0-9]{4,32}$');
  static final _animationTag = RegExp(
    r'\b(?:3d|animation|animated|anime|hentai|cartoon|cgi)\b',
    caseSensitive: false,
  );

  final http.Client _client;
  String? _token;
  Future<String>? _authorizing;

  Future<String> _authorize() {
    final pending = _authorizing;
    if (pending != null) return pending;
    final request = _fetchToken();
    _authorizing = request;
    return request.whenComplete(() => _authorizing = null);
  }

  Future<String> _fetchToken() async {
    final response = await _client
        .get(
          Uri.https('api.redgifs.com', '/v2/auth/temporary'),
          headers: const {'Referer': referer},
        )
        .timeout(_timeout);
    if (response.statusCode != 200) {
      throw StateError('RedGifs 临时授权失败（HTTP ${response.statusCode}）');
    }
    final data = _decode(response);
    final token = data['token'];
    if (token is! String || token.isEmpty) {
      throw const FormatException('RedGifs 未返回临时令牌');
    }
    _token = token;
    return token;
  }

  static Map<String, dynamic> _decode(http.Response response) {
    final dynamic value = jsonDecode(utf8.decode(response.bodyBytes));
    if (value is! Map<String, dynamic>) {
      throw const FormatException('RedGifs 返回格式无效');
    }
    return value;
  }

  Future<Map<String, dynamic>> _get(
    String path, [
    Map<String, String>? query,
  ]) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final token = _token ?? await _authorize();
      final response = await _client
          .get(
            Uri.https('api.redgifs.com', path, query),
            headers: {'Authorization': 'Bearer $token', 'Referer': referer},
          )
          .timeout(_timeout);
      if (response.statusCode == 401) {
        if (_token == token) _token = null;
        if (attempt == 0) continue;
      }
      if (response.statusCode != 200) {
        // Do not copy response bodies/headers into errors: they may contain
        // device identifiers or credentials.
        throw StateError('RedGifs 请求失败（HTTP ${response.statusCode}）');
      }
      final data = _decode(response);
      if (data.containsKey('error')) {
        throw StateError('RedGifs API 拒绝请求，请在手机端重试');
      }
      return data;
    }
    throw StateError('RedGifs 授权失败，请在手机端重试');
  }

  /// Always search within animation tags; never call the general trending feed.
  Future<List<VideoItem>> listing({
    String query = '',
    int page = 1,
    String order = 'trending',
  }) async {
    if (page < 1 || !const {'trending', 'latest'}.contains(order)) {
      throw ArgumentError('RedGifs 分页或排序无效');
    }
    final items = <String, VideoItem>{};
    for (final tag in const ['3d', 'animation']) {
      final trimmed = query.trim();
      final text = trimmed.isEmpty
          ? tag
          : '$tag ${trimmed.substring(0, trimmed.length > 80 ? 80 : trimmed.length)}';
      final data = await _get('/v2/gifs/search', {
        'search_text': text,
        'order': order,
        'count': '40',
        'page': '$page',
      });
      for (final item in parseListing(data)) {
        items[item.id] = item;
      }
    }
    return items.values.toList();
  }

  static List<VideoItem> parseListing(Map<String, dynamic> data) {
    final rows = data['gifs'];
    if (rows is! List) throw const FormatException('RedGifs 缺少视频列表');
    final items = <String, VideoItem>{};
    for (final row in rows) {
      if (row is! Map<String, dynamic>) continue;
      final item = parseItem(row);
      if (item != null) items[item.id] = item;
    }
    return items.values.toList();
  }

  static bool _https(dynamic value) =>
      value is String &&
      Uri.tryParse(value)?.scheme == 'https' &&
      (Uri.tryParse(value)?.host.isNotEmpty ?? false);

  static VideoItem? parseItem(Map<String, dynamic> row) {
    final id = row['id'];
    final width = row['width'];
    final height = row['height'];
    if (id is! String ||
        !_idPattern.hasMatch(id) ||
        width is! num ||
        height is! num ||
        !isPortrait(width, height)) {
      return null;
    }
    final tags = row['tags'] is List
        ? (row['tags'] as List).whereType<String>().toList()
        : <String>[];
    if (!tags.any(_animationTag.hasMatch)) return null;
    final urls = row['urls'];
    if (urls is! Map) return null;
    final cover = _https(urls['thumbnail']) ? urls['thumbnail'] : urls['sd'];
    if (!_https(cover)) return null;
    final title = [
      row['title'],
      row['name'],
      id,
    ].whereType<String>().firstWhere((s) => s.trim().isNotEmpty).trim();
    return VideoItem(
      id: 'redgifs-$id',
      title: title,
      source: 'redgifs',
      poster: cover as String,
      coverAspect: width / height,
      pageUrl: '${referer}watch/$id',
      author: row['userName'] is String ? row['userName'] as String : '',
      durationSec: row['duration'] is num ? (row['duration'] as num).ceil() : 0,
      keywords: tags,
      views: row['views'] is num ? (row['views'] as num).toInt() : 0,
      likes: row['likes'] is num ? (row['likes'] as num).toInt() : 0,
      publishedAtMs: row['createDate'] is num
          ? ((row['createDate'] as num) * 1000).toInt()
          : 0,
    );
  }

  static bool isPortrait(num width, num height) =>
      width.isFinite &&
      height.isFinite &&
      width > 0 &&
      height > 0 &&
      width / height < 0.7;

  /// Only expose animation categories; the general tag directory also
  /// contains live-action categories that do not belong in this source.
  Future<List<({String name, int count})>> animationTags() async {
    final data = await _get('/v1/tags');
    final rows = data['tags'];
    if (rows is! List) {
      throw const FormatException('RedGifs 缺少标签列表');
    }
    final tags = <String, ({String name, int count})>{};
    for (final row in rows) {
      if (row is! Map || row['name'] is! String) continue;
      final name = (row['name'] as String).trim();
      if (name.isEmpty || name.length > 100 || !_animationTag.hasMatch(name)) {
        continue;
      }
      tags.putIfAbsent(
        name.toLowerCase(),
        () => (
          name: name,
          count: row['count'] is num ? (row['count'] as num).toInt() : 0,
        ),
      );
    }
    return tags.values.toList();
  }

  Future<({String url, Map<String, String> headers})> video(String id) async {
    if (!_idPattern.hasMatch(id)) throw ArgumentError('RedGifs 视频编号无效');
    final data = await _get('/v2/gifs/$id');
    final dynamic row = data['gif'] ?? data;
    if (row is! Map<String, dynamic> || parseItem(row) == null) {
      throw StateError('RedGifs 视频不符合竖屏动漫筛选');
    }
    final urls = row['urls'] as Map;
    // Portrait 1080p is 1080 x 1920. HD may be the original file; when
    // its dimensions exceed that limit use the site's SD rendition.
    final width = row['width'] as num;
    final height = row['height'] as num;
    final hdWithinLimit = width <= 1080 && height <= 1920;
    final dynamic url = hdWithinLimit && _https(urls['hd'])
        ? urls['hd']
        : urls['sd'];
    if (!_https(url)) throw StateError('RedGifs 没有符合画质上限的 MP4');
    return (url: url as String, headers: const {'Referer': referer});
  }
}
