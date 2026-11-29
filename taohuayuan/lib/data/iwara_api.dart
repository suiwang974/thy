import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../models/video_item.dart';

/// Iwara 公开 API 客户端（批 G-1，照 Hentai-Park 的 iwara.js 0.0.6 重写）。
///
/// 列表/搜索/详情全是 JSON；播放要给详情里的 fileUrl 拼 SHA-1 签名头
/// `X-Version` 再 GET 一次，返回多清晰度 mp4 数组。
/// 2026-11-29 17:33 本机代理实测：api.iwara.tv 和 www.iwara.tv 都回
/// 403 Cloudflare "Just a moment..."，files.iwara.tv 封面地址本身是通的
/// （假 id 回 404）。Dart 先走纯 HTTP，403 就报“暂不可用”，手机实测为准。
class IwaraApi {
  IwaraApi({http.Client? client}) : _client = client ?? http.Client();

  static final shared = IwaraApi();
  static const apiHost = 'api.iwara.tv';
  static const referer = 'https://www.iwara.tv/';
  static const _timeout = Duration(seconds: 30);
  static final _idPattern = RegExp(r'^[A-Za-z0-9]{8,32}$');

  /// 播放签名的固定盐（插件里公开的常量，不是账号凭据）。
  static const _signatureSecret = 'mSvL05GfEmeEmsEYfGCnVpEjYgTJraJN';

  final http.Client _client;

  /// fileUrl → X-Version 签名（纯函数，单测直接验）。
  /// 拼法（插件 mediaList）：`{url末段}_{expires}_{盐}` 的 SHA-1 hex。
  static String signatureHex(String fileUrl) {
    final uri = Uri.tryParse(fileUrl);
    final segment = uri?.pathSegments.isNotEmpty == true
        ? uri!.pathSegments.last
        : '';
    final expires = uri?.queryParameters['expires'] ?? '';
    if (segment.isEmpty || expires.isEmpty) {
      throw const FormatException('Iwara fileUrl 缺少末段或 expires');
    }
    final source = '${segment}_${expires}_$_signatureSecret';
    return sha1.convert(utf8.encode(source)).toString();
  }

  static Map<String, dynamic> _decode(http.Response response) {
    final dynamic value = jsonDecode(utf8.decode(response.bodyBytes));
    if (value is! Map<String, dynamic>) {
      throw const FormatException('Iwara 返回格式无效');
    }
    return value;
  }

  Future<Map<String, dynamic>> _get(
    String path, [
    Map<String, String>? query,
  ]) async {
    final response = await _client
        .get(
          Uri.https(apiHost, path, query),
          headers: const {'Referer': referer},
        )
        .timeout(_timeout);
    if (response.statusCode == 403) {
      throw StateError('Iwara 被 Cloudflare 拦截（HTTP 403）');
    }
    if (response.statusCode != 200) {
      throw StateError('Iwara 请求失败（HTTP ${response.statusCode}）');
    }
    return _decode(response);
  }

  /// 列表（query 为空）或搜索。第 page 页是 1 起，API 的 page 是 0 起。
  Future<List<VideoItem>> listing({String query = '', int page = 1}) async {
    if (page < 1) throw ArgumentError('Iwara 页码无效');
    final trimmed = query.trim();
    final data = trimmed.isEmpty
        ? await _get('/videos', {
            'sort': 'views',
            'page': '${page - 1}',
            'limit': '20',
          })
        : await _get('/search', {
            'type': 'videos',
            'query': trimmed.substring(
              0,
              trimmed.length > 100 ? 100 : trimmed.length,
            ),
            'page': '${page - 1}',
            'limit': '20',
          });
    return parseListing(data);
  }

  static List<VideoItem> parseListing(Map<String, dynamic> data) {
    final rows = data['results'];
    if (rows is! List) throw const FormatException('Iwara 缺少视频列表');
    final items = <String, VideoItem>{};
    for (final row in rows) {
      if (row is! Map<String, dynamic>) continue;
      final item = parseItem(row);
      if (item != null) items[item.id] = item;
    }
    return items.values.toList();
  }

  /// 插件 item() 的 Dart 版：id 8–32 位字母数字、标题非空、file.id 必须有。
  /// 封面 `https://files.iwara.tv/image/thumbnail/{fileId}/thumbnail-00.jpg`；
  /// 作者 `user.name` 否则 `user.username`；时长是 file.duration（秒）。
  static VideoItem? parseItem(Map<String, dynamic> row) {
    final id = row['id'];
    final title = row['title'];
    final file = row['file'];
    if (id is! String ||
        !_idPattern.hasMatch(id) ||
        title is! String ||
        title.trim().isEmpty ||
        file is! Map<String, dynamic> ||
        file['id'] is! String ||
        (file['id'] as String).isEmpty) {
      return null;
    }
    final fileId = file['id'] as String;
    final user = row['user'];
    final author = user is Map<String, dynamic>
        ? (user['name'] is String && (user['name'] as String).isNotEmpty
              ? user['name'] as String
              : (user['username'] is String ? user['username'] as String : ''))
        : '';
    final slug = row['slug'] is String ? row['slug'] as String : '';
    final rating = row['rating'] is String ? row['rating'] as String : 'unknown';
    final body = row['body'] is String ? row['body'] as String : '';
    final tags = row['tags'] is List
        ? (row['tags'] as List)
              .whereType<Map<String, dynamic>>()
              .map((t) => t['id'])
              .whereType<String>()
              .where((s) => s.isNotEmpty)
              .toList()
        : <String>[];
    return VideoItem(
      // 跨源防撞（仿 redgifs- 前缀）：裸 id 只有 8–32 位字母数字。
      id: 'iwara-$id',
      title: title.trim(),
      description: '$body\nrating:$rating',
      source: 'iwara',
      poster:
          'https://files.iwara.tv/image/thumbnail/${Uri.encodeComponent(fileId)}/thumbnail-00.jpg',
      coverAspect: 16 / 9,
      pageUrl: 'https://www.iwara.tv/video/$id/$slug',
      author: author,
      durationSec: file['duration'] is num
          ? (file['duration'] as num).toInt()
          : 0,
      keywords: tags,
    );
  }

  /// 详情（原始 JSON，mediaList 要用里面的 fileUrl）。
  Future<Map<String, dynamic>> detailJson(String id) async {
    if (!_idPattern.hasMatch(id)) throw ArgumentError('Iwara 视频编号无效');
    return _get('/video/$id');
  }

  /// 详情 → VideoItem（作者从 user.name 抠，批 G 通用规则）。
  Future<VideoItem> detail(String id) async {
    final item = parseItem(await detailJson(id));
    if (item == null) throw StateError('Iwara 视频不存在');
    return item;
  }

  /// 详情里的 fileUrl 拼签名头 GET 一次，返回多清晰度 mp4 数组
  /// （按 quality 降序，首条 preferred）。插件 mediaList 的 Dart 版。
  Future<List<IwaraStream>> mediaList(Map<String, dynamic> detail) async {
    final fileUrl = detail['fileUrl'];
    if (fileUrl is! String || fileUrl.isEmpty) {
      throw StateError('Iwara 视频没有 fileUrl');
    }
    final response = await _client
        .get(
          Uri.parse(fileUrl),
          headers: {'X-Version': signatureHex(fileUrl), 'Referer': referer},
        )
        .timeout(_timeout);
    if (response.statusCode == 403) {
      throw StateError('Iwara 播放地址被 Cloudflare 拦截（HTTP 403）');
    }
    if (response.statusCode != 200) {
      throw StateError('Iwara 播放地址请求失败（HTTP ${response.statusCode}）');
    }
    final dynamic value = jsonDecode(utf8.decode(response.bodyBytes));
    if (value is! List) throw const FormatException('Iwara 播放地址格式无效');
    return parseMediaRows(value);
  }

  /// 播放地址数组解析（纯函数，单测直接验）：src.view || src.download || url，
  /// 只收 https；label = name || quality || '原站'；quality 取 label 里第一个
  /// 数字；按 quality 降序，首条 preferred。
  static List<IwaraStream> parseMediaRows(List<dynamic> rows) {
    final out = <IwaraStream>[];
    for (final row in rows) {
      if (row is! Map<String, dynamic>) continue;
      dynamic src;
      final srcMap = row['src'];
      if (srcMap is Map<String, dynamic>) {
        src = srcMap['view'] ?? srcMap['download'];
      }
      src ??= row['url'];
      if (src is! String) continue;
      final uri = Uri.tryParse(src);
      if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) continue;
      final label = row['name'] is String && (row['name'] as String).isNotEmpty
          ? row['name'] as String
          : (row['quality'] is String &&
                    (row['quality'] as String).isNotEmpty
                ? row['quality'] as String
                : '原站');
      final quality =
          int.tryParse(RegExp(r'\d+').firstMatch(label)?.group(0) ?? '') ?? 0;
      out.add((url: src, label: label, quality: quality, preferred: false));
    }
    out.sort((a, b) => b.quality.compareTo(a.quality));
    if (out.isNotEmpty) {
      final first = out[0];
      out[0] = (
        url: first.url,
        label: first.label,
        quality: first.quality,
        preferred: true,
      );
    }
    return out;
  }

  /// 详情 → 首选（最高清晰度）mp4 直链 + Referer（仿 RedGifsApi.video）。
  Future<({String url, Map<String, String> headers})> video(String id) async {
    final rows = await mediaList(await detailJson(id));
    if (rows.isEmpty) throw StateError('Iwara 视频没有可用播放地址');
    return (url: rows.first.url, headers: const {'Referer': referer});
  }
}

/// 一条多清晰度播放地址（record，preferred 只有首条为 true）。
typedef IwaraStream = ({
  String url,
  String label,
  int quality,
  bool preferred,
});
