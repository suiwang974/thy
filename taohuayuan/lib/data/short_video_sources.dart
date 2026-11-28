import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

import '../services/short_video_hls.dart';
import '../transfer/hls_playlist.dart';

import 'package:http/http.dart' as http;

import '../models/video_item.dart';
import 'sources.dart';

/// 批次 E · 两个国外短视频源（SWAG / Pornhub Shorties）。
/// 按 Hentai-Park 只读插件原文翻译：SWAG 走 api.swag.live 的短片流，
/// Shorties 从 /shorties 页内 JSON_SHORTIES 抠竖屏条目；令牌只留在源实例内存。
/// 两个源只取竖屏短视频，且在短视频流里占比很小（默认各 ≤5%）。
const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

bool _isVerticalVideo(Map<String, dynamic> row) {
  double? number(dynamic v) => v is num ? v.toDouble() : double.tryParse('$v');
  final w = number(row['width'] ?? row['videoWidth'] ?? row['w']);
  final h = number(row['height'] ?? row['videoHeight'] ?? row['h']);
  if (w != null && h != null && w > 0 && h > 0) return w < h;
  final orientation = row['orientation']?.toString().toLowerCase();
  if (const ['landscape', 'horizontal'].contains(orientation)) return false;
  final aspect = row['aspectRatio'] ?? row['aspect'];
  if (aspect != null) {
    final ratio = number(aspect);
    if (ratio != null && ratio > 0) return ratio < 1;
    final size = RegExp(r'^(\d+(?:\.\d+)?)\s*[:/x]\s*(\d+(?:\.\d+)?)$')
        .firstMatch('$aspect');
    if (size != null) return double.parse(size[1]!) < double.parse(size[2]!);
  }
  final meta = row['metadata'];
  if (meta is Map<String, dynamic> && !_isVerticalVideo(meta)) return false;
  for (final asset in _asList(row['assets'])) {
    if (asset is Map<String, dynamic> && !_isVerticalVideo(asset)) return false;
  }
  // The upstream endpoints are curated shorts/Shorties. Absent dimensions use
  // that contract; explicit landscape/square dimensions always exclude a row.
  return true;
}

String? _firstString(dynamic value) =>
    value is String && value.isNotEmpty ? value : null;

int _intOf(dynamic value) =>
    value is num ? value.round() : int.tryParse(value?.toString() ?? '') ?? 0;

List<dynamic> _asList(dynamic value) => value is List ? value : const [];

/// SWAG 短视频：真实接口是 api.swag.live，封面在 public.swag.live CDN。
/// 免费、台湾/日本/中国（含韩）短片才收；锁住的、横屏的一律不进流。
class SwagSource extends Source {
  static final shared = SwagSource();
  static const api = 'https://api.swag.live';
  static const public = 'https://public.swag.live';
  static const base = 'https://swag.live';
  static const feedPath = '/feeds/shorts_curated';
  static final idPattern = RegExp(r'^[a-f0-9]{24}$');
  static final _asia = RegExp(
    'taiwan|japan|japanese|korea|korean|china|chinese|hong ?kong|'
    '台灣|台湾|日本|韓國|韩国|中國|中国',
    caseSensitive: false,
  );

  final http.Client _client;
  final Future<String> Function(String manifest, Uint8List key) _publish;
  SwagSource({
    http.Client? client,
    Future<String> Function(String, Uint8List)? publish,
  }) : _client = client ?? http.Client(),
       _publish = publish ?? ShortVideoHls.publish;
  @override
  bool get requiresProxy => true;

  @override
  String get id => 'swag';
  @override
  String get name => 'SWAG 短视频';
  @override
  bool get isDomestic => false;

  @override
  String webSearchUrl(String query) =>
      '$base/search?q=${Uri.encodeComponent(query)}';
  @override
  String get webHomeUrl => '$base/';

  Map<String, String> get _headers => const {
    'User-Agent': _ua,
    'Referer': '$base/',
    'Accept-Language': 'zh-TW',
  };

  Future<List<dynamic>> _apiList(String path) async {
    final uri = Uri.parse('$api$path');
    final res = await _client
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 20));
    if (res.statusCode == 404) return const [];
    if (res.statusCode != 200) {
      throw StateError('SWAG 请求失败（HTTP ${res.statusCode}）');
    }
    if (res.bodyBytes.length > 4 * 1024 * 1024) {
      throw const FormatException('SWAG 响应过大');
    }
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (decoded is! List) throw const FormatException('SWAG 返回格式无效');
    return decoded;
  }

  Future<Map<String, dynamic>> _apiObject(
    String path, {
    Map<String, String> headers = const {},
  }) async {
    final uri = Uri.parse('$api$path');
    final res = await _client
        .get(uri, headers: {..._headers, ...headers})
        .timeout(const Duration(seconds: 20));
    if (res.statusCode == 404) return const {};
    if (res.statusCode != 200) {
      throw StateError('SWAG 请求失败（HTTP ${res.statusCode}）');
    }
    if (res.bodyBytes.length > 4 * 1024 * 1024) {
      throw const FormatException('SWAG 响应过大');
    }
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('SWAG 返回格式无效');
    }
    return decoded;
  }

  /// 插件原文 isFreeShort + isAsia + 竖屏过滤。
  static bool isFreeShort(Map<String, dynamic> row) {
    if (row['sfw'] != false) return false;
    if (_firstString(row['type']) != 'short') return false;
    if (num.tryParse('${row['unlockPrice'] ?? row['unlock_price'] ?? 0}') !=
        0) {
      return false;
    }
    if (!_isVerticalVideo(row)) return false;
    return _asList(row['assets']).any((asset) {
      if (asset is! Map<String, dynamic>) return false;
      final contentType = _firstString(asset['content-type']) ?? '';
      return RegExp(
            r'^video/(?:mp4|quicktime)$',
            caseSensitive: false,
          ).hasMatch(contentType) &&
          _firstString(asset['url']) != null;
    });
  }

  static bool isAsia(Map<String, dynamic> row) {
    final caption = row['caption'];
    final text = [
      for (final key in const ['categories', 'hashtags'])
        ..._asList(row[key]).map((v) => v.toString()),
      caption is Map ? caption['text'].toString() : caption?.toString() ?? '',
      row['text']?.toString() ?? '',
    ].join(' ');
    return _asia.hasMatch(text);
  }

  static String coverUrl(Map<String, dynamic> row) {
    final meta = row['metadata'];
    final value = meta is Map
        ? (_firstString(meta['thumbnail_url']) ??
              _firstString(meta['thumbnail_blurred_url']) ??
              '')
        : '';
    if (value.isEmpty) return '';
    final uri = Uri.tryParse(public)?.resolve(value);
    if (uri == null || uri.scheme != 'https') return '';
    return uri.toString();
  }

  static String titleOf(Map<String, dynamic> row, [String fallback = '']) {
    final caption = row['caption'];
    final raw = caption is Map ? caption['text'] : caption ?? row['text'];
    final title = (raw?.toString() ?? '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (title.isEmpty) return fallback.isEmpty ? 'SWAG 短视频' : fallback;
    return title.length > 160 ? title.substring(0, 160) : title;
  }

  static List<VideoItem> parseListing(List<dynamic> rows) {
    final out = <VideoItem>[];
    final seen = <String>{};
    for (final row in rows) {
      if (row is! Map<String, dynamic>) continue;
      final id = _firstString(row['id']) ?? '';
      if (!idPattern.hasMatch(id) || !seen.add(id)) continue;
      if (!isFreeShort(row) || !isAsia(row)) continue;
      final cover = coverUrl(row);
      if (cover.isEmpty) continue;
      out.add(
        VideoItem(
          id: 'swag-$id',
          title: titleOf(row, id),
          poster: cover,
          coverAspect: 9 / 16,
          durationSec: _intOf(row['duration']),
          views: _intOf((row['metadata'] as Map?)?['views']),
          publishedAtMs: _intOf(row['postedAt']) * 1000,
          source: 'swag',
          pageUrl: '$base/post/$id',
          keywords: _asList(row['hashtags'])
              .map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList(),
        ),
      );
    }
    return out;
  }

  /// 插件 videos(id)：取 aes=true 的 m3u8 asset，拼 public CDN 主播放列表地址。
  static String parseMasterUrl(Map<String, dynamic> row) {
    if (!isFreeShort(row) || !isAsia(row)) return '';
    for (final asset in _asList(row['assets'])) {
      if (asset is! Map<String, dynamic>) continue;
      final contentType = _firstString(asset['content-type']) ?? '';
      final assetId = _firstString(asset['id']) ?? '';
      final url = _firstString(asset['url']) ?? '';
      if (asset['aes'] != true ||
          !RegExp(
            r'^video/(?:mp4|quicktime)$',
            caseSensitive: false,
          ).hasMatch(contentType) ||
          !idPattern.hasMatch(assetId) ||
          url != '/assets/$assetId/manifest.m3u8') {
        continue;
      }
      return '$public$url';
    }
    return '';
  }

  // The curated feed may contain summaries. Hydrate through the same message
  // endpoint as the plugin before applying free/region/orientation checks.
  Future<List<dynamic>> _details(List<dynamic> rows) async {
    final result = List<dynamic>.filled(rows.length, null);
    var next = 0;
    await Future.wait(
      List.generate(min(4, rows.length), (_) async {
        while (next < rows.length) {
          final index = next++;
          final row = rows[index];
          if (row is! Map<String, dynamic> ||
              !idPattern.hasMatch('${row['id']}')) {
            continue;
          }
          if (row.containsKey('assets') && row.containsKey('sfw')) {
            result[index] = row;
          } else {
            result[index] = await _apiObject('/messages/${row['id']}');
          }
        }
      }),
    );
    return result.whereType<Map<String, dynamic>>().toList();
  }

  Future<SourceResult> _fetch(String path) async {
    final watch = Stopwatch()..start();
    try {
      final rows = await _apiList(path);
      final items = parseListing(await _details(rows));
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: items,
        elapsedMs: watch.elapsedMilliseconds,
        rawItemCount: rows.length,
      );
    } catch (e) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'SWAG 暂不可用：$e',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }

  @override
  Future<SourceResult> home({int page = 1}) {
    final p = page < 1 ? 1 : page;
    return _fetch('$feedPath?limit=20&page=$p');
  }

  @override
  Future<SourceResult> search(String query) => searchPage(query, 1);

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    final watch = Stopwatch()..start();
    try {
      // 插件只有推荐流，没有关键词接口：在短片流里按标题/标签筛（小流量源）。
      final rows = await _details(
        await _apiList('$feedPath?limit=20&page=${page < 1 ? 1 : page}'),
      );
      final q = query.trim().toLowerCase();
      final matched = rows.where((row) {
        if (row is! Map<String, dynamic>) return false;
        return titleOf(row).toLowerCase().contains(q) ||
            _asList(row['hashtags'])
                .any((tag) => tag.toString().toLowerCase().contains(q));
      }).toList();
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseListing(matched),
        elapsedMs: watch.elapsedMilliseconds,
        rawItemCount: rows.length,
      );
    } catch (e) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'SWAG 暂不可用：$e',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }

  static Uint8List unwrapKey(
    Map<String, dynamic> response,
    String clientId,
    String sessionId,
  ) {
    Uint8List hex(String text, int bytes) {
      if (text.length != bytes * 2 ||
          !RegExp(r'^[0-9a-f]+$', caseSensitive: false).hasMatch(text)) {
        throw const FormatException('SWAG 密钥格式无效');
      }
      return Uint8List.fromList([
        for (var i = 0; i < text.length; i += 2)
          int.parse(text.substring(i, i + 2), radix: 16),
      ]);
    }

    final kek = Uint8List.fromList(
      sha256.convert(utf8.encode(clientId + sessionId)).bytes,
    );
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        false,
        AEADParameters(
          KeyParameter(kek),
          128,
          hex('${response['nonce']}', 12),
          Uint8List(0),
        ),
      );
    final key = cipher.process(hex('${response['wrapped_key']}', 32));
    if (key.length != 16) throw const FormatException('SWAG 密钥长度无效');
    return key;
  }

  static String _uuid() {
    final r = Random.secure();
    final b = List.generate(16, (_) => r.nextInt(256));
    b[6] = (b[6] & 15) | 64;
    b[8] = (b[8] & 63) | 128;
    final h = b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  Future<String> _mediaText(String url) async {
    final uri = Uri.parse(url);
    if (uri.origin != public ||
        uri.hasQuery ||
        !RegExp(
          r'^/assets/[a-f0-9]{24}/[a-z0-9_-]+\.m3u8$',
          caseSensitive: false,
        ).hasMatch(uri.path)) {
      throw const FormatException('SWAG 播放列表地址无效');
    }
    final response = await _client
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200 ||
        response.bodyBytes.length > 2 * 1024 * 1024) {
      throw StateError('SWAG 播放列表请求失败（HTTP ${response.statusCode}）');
    }
    return utf8.decode(response.bodyBytes).trim();
  }

  Future<({String url, String referer})> resolvePlayback(String itemId) async {
    final id = itemId.replaceFirst(RegExp(r'^swag-'), '');
    if (!idPattern.hasMatch(id)) throw const FormatException('SWAG 视频编号无效');
    final row = await _apiObject('/messages/$id');
    final masterUrl = parseMasterUrl(row);
    if (masterUrl.isEmpty) throw StateError('SWAG 视频非免费竖屏短片或暂不可用');
    final master = await _mediaText(masterUrl);
    if (!master.startsWith('#EXTM3U') ||
        RegExp(r'(?:AUDIO|VIDEO|SUBTITLES)=').hasMatch(master)) {
      throw const FormatException('SWAG 主播放列表无效');
    }
    final variants = HlsPlaylist.parseMaster(master, masterUrl);
    variants.removeWhere((variant) {
      final size = variant.resolution.split('x');
      if (size.length != 2) return true;
      final width = int.tryParse(size[0]) ?? 0;
      final height = int.tryParse(size[1]) ?? 0;
      return width <= 0 || height <= width;
    });
    if (variants.isEmpty || variants.length > 8) {
      throw const FormatException('SWAG 清晰度无效');
    }
    variants.sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
    final variant = variants.first;
    final text = await _mediaText(variant.url);
    if (!text.startsWith('#EXTM3U') ||
        !text.split(RegExp(r'\r?\n')).contains('#EXT-X-ENDLIST')) {
      throw const FormatException('SWAG 非完整点播列表');
    }
    final assetId = Uri.parse(masterUrl).pathSegments[1];
    final pattern = RegExp(
      r'^#EXT-X-KEY:METHOD=AES-128,URI="https://mock\.url/messages/<message_id>/assets/([a-f0-9]{24})/key",IV=0x([0-9a-f]{32})$',
      caseSensitive: false,
    );
    var foundKey = false;
    final output = <String>[];
    for (final line in text.split(RegExp(r'\r?\n'))) {
      if (line.startsWith('#EXT-X-KEY:')) {
        final match = pattern.firstMatch(line);
        if (match == null || match[1] != assetId) {
          throw const FormatException('SWAG 加密格式无效');
        }
        foundKey = true;
        output.add(
          '#EXT-X-KEY:METHOD=AES-128,URI="swag-session-key",IV=0x${match[2]}',
        );
      } else if (line.isNotEmpty && !line.startsWith('#')) {
        final uri = Uri.parse(variant.url).resolve(line);
        if (uri.scheme != 'https' || uri.userInfo.isNotEmpty) {
          throw const FormatException('SWAG 分片地址无效');
        }
        output.add('$uri');
      } else {
        if (line.contains('URI=')) throw const FormatException('SWAG 未知媒体引用');
        output.add(line);
      }
    }
    if (!foundKey) throw const FormatException('SWAG 没有可用密钥');
    final clientId = _uuid(), sessionId = _uuid();
    final wrapped = await _apiObject(
      '/messages/$id/assets/$assetId/key',
      headers: {'X-Client-ID': clientId, 'X-Session-ID': sessionId},
    );
    final key = unwrapKey(wrapped, clientId, sessionId);
    try {
      return (url: await _publish(output.join('\n'), key), referer: '$base/');
    } finally {
      key.fillRange(0, key.length, 0);
    }
  }
}

/// Pornhub Shorties：只解析 /shorties 页内 JSON_SHORTIES（全是竖屏），
/// 临时 token 只存这个实例的内存，不持久化；翻页 token/session 同理。
class ShortiesSource extends Source {
  static final shared = ShortiesSource();
  static const base = 'https://www.pornhub.com';
  static final idPattern = RegExp(r'^[a-z0-9]{5,64}$');
  static final _jsonStart = RegExp(
    r'JSON_SHORTIES\s*=\s*(?:insertAfterNthPosition\()?\s*\[',
  );

  final http.Client _client;
  ShortiesSource({http.Client? client}) : _client = client ?? http.Client();
  @override
  bool get requiresProxy => true;

  @override
  String get id => 'shorties';
  @override
  String get name => 'Pornhub Shorties';
  @override
  bool get isDomestic => false;

  @override
  String webSearchUrl(String query) => '$base/shorties';
  @override
  String get webHomeUrl => '$base/shorties';

  /// 会话令牌只在实例内存里，最多 8 个（和插件一致），绝不写 SharedPreferences。
  final Map<int, String> _sessions = {};
  int _nextSession = 0;

  String? get tokenValue =>
      _sessions.values.isEmpty ? null : _sessions.values.last;

  /// 测试可见（只读）：令牌只在实例内存，不提供任何持久化接口。
  int get sessionCount => _sessions.length;

  Map<String, String> headersFor(String referer) => {
    'User-Agent': _ua,
    'Referer': referer,
    'Accept': 'text/html,application/json',
  };

  /// 从 HTML 中取 JSON_SHORTIES 数组的原文（手写括号配对，跳过字符串里的
  /// 方括号；插件原文就是这个做法）。
  static String? extractJsonArray(String html) {
    final match = _jsonStart.firstMatch(html);
    if (match == null) return null;
    final start = match.end - 1;
    var depth = 0;
    var quoted = false;
    var escaped = false;
    for (var i = start; i < html.length; i++) {
      final c = html[i];
      if (quoted) {
        if (escaped) {
          escaped = false;
        } else if (c == '\\') {
          escaped = true;
        } else if (c == '"') {
          quoted = false;
        }
        continue;
      }
      if (c == '"') {
        quoted = true;
      } else if (c == '[') {
        depth++;
      } else if (c == ']') {
        depth--;
        if (depth == 0) return html.substring(start, i + 1);
      }
    }
    return null;
  }

  static List<dynamic> parseData(String html) {
    final raw = extractJsonArray(html);
    if (raw == null) {
      throw const FormatException('Shorties 页面缺少 JSON_SHORTIES（可能被验证拦截）');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! List) throw const FormatException('Shorties 返回格式无效');
    return decoded;
  }

  static String? _token(String html) {
    final m = RegExp(
      r'''(?:id="shorties"|class="slider-container")[^>]*data-token="([^"]+)"''',
    ).firstMatch(html);
    if (m != null) return m.group(1);
    final alt = RegExp(
      r'''data-token="([^"]+)"[^>]*(?:id="shorties"|class="slider-container")''',
    ).firstMatch(html);
    return alt?.group(1);
  }

  static int _number(String html, String name) =>
      int.tryParse(
        RegExp('$name\\s*=\\s*(\\d+)').firstMatch(html)?.group(1) ?? '',
      ) ??
      0;

  static VideoItem? item(Map<String, dynamic> row) {
    final vkey = _firstString(row['vkey']) ?? '';
    final title = _firstString(row['videoTitle']) ?? '';
    if (!idPattern.hasMatch(vkey) || title.isEmpty) return null;
    final cover =
        [
          _firstString(row['largePreviewUrl']),
          _firstString(row['imageUrl']),
        ].firstWhere(
          (url) =>
              url != null &&
              url.startsWith('https://') &&
              !url.contains('blank.gif'),
          orElse: () => null,
        );
    if (cover == null) return null;
    if (!_isVerticalVideo(row)) return null;
    return VideoItem(
      id: 'shorties-$vkey',
      title: title,
      poster: cover,
      coverAspect: 9 / 16,
      views: _intOf(row['likeNumber']),
      source: 'shorties',
      pageUrl: '$base/shorties/$vkey',
      keywords: [
        if ((row['name'] ?? '').toString().isNotEmpty) row['name'].toString(),
      ],
    );
  }

  static List<VideoItem> parseListing(String html) =>
      parseData(html)
          .whereType<Map<String, dynamic>>()
          .map(item)
          .whereType<VideoItem>()
          .toList();

  Future<String> _page(
    String path, {
    Map<String, String>? query,
    String? referer,
    String? token,
  }) async {
    final uri = Uri.parse('$base$path').replace(queryParameters: query);
    final res = await _client
        .get(
          uri,
          headers: {
            ...headersFor(referer ?? '$base/'),
            'X-Request-Token': ?token,
          },
        )
        .timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) {
      throw StateError('Shorties 请求失败（HTTP ${res.statusCode}）');
    }
    if (res.bodyBytes.length > 4 * 1024 * 1024) {
      throw const FormatException('Shorties 页面过大');
    }
    return utf8.decode(res.bodyBytes);
  }

  Future<SourceResult> _fetch({String query = ''}) async {
    final watch = Stopwatch()..start();
    try {
      final html = await _page('/shorties');
      final items = parseListing(html);
      final q = query.trim().toLowerCase();
      final matched = q.isEmpty
          ? items
          : items
                .where(
                  (v) =>
                      v.title.toLowerCase().contains(q) ||
                      v.keywords.any((k) => k.toLowerCase().contains(q)),
                )
                .toList();
      final token = _token(html);
      if (token == null) throw const FormatException('Shorties 缺少分页令牌');
      rememberCursor(html);
      _pageNumber = 1;
      _activeQuery = query.trim().toLowerCase();
      {
        _sessions[++_nextSession] = token;
        while (_sessions.length > 8) {
          _sessions.remove(_sessions.keys.first);
        }
      }
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: matched,
        elapsedMs: watch.elapsedMilliseconds,
      );
    } catch (e) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'Shorties 暂不可用：$e',
        elapsedMs: watch.elapsedMilliseconds,
      );
    }
  }

  String _activeQuery = '';
  int _pageNumber = 0;
  @override
  Future<SourceResult> home({int page = 1}) async {
    if (page <= 1 || _sessions.isEmpty) return _fetch();
    if (page != _pageNumber + 1) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'Shorties 请按顺序翻页或刷新列表',
      );
    }
    return nextPage();
  }

  @override
  Future<SourceResult> search(String query) => _fetch(query: query);

  @override
  Future<SourceResult> searchPage(String query, int page) async {
    if (page <= 1) return search(query);
    final q = query.trim().toLowerCase();
    if (q != _activeQuery || page != _pageNumber + 1) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'Shorties 搜索会话已变化，请刷新列表',
      );
    }
    final result = await nextPage();
    return SourceResult(
      sourceId: id,
      sourceName: name,
      error: result.error,
      items: result.items
          .where(
            (v) =>
                v.title.toLowerCase().contains(q) ||
                v.keywords.any((k) => k.toLowerCase().contains(q)),
          )
          .toList(),
    );
  }

  /// 翻页：token 只在内存里；没有 token 就返回空（界面提示刷新），不持久化。
  Future<SourceResult> nextPage() async {
    if (_sessions.isEmpty) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'Shorties 请刷新短视频列表（会话令牌已过期）',
      );
    }
    final session = _sessions.keys.last;
    final token = _sessions[session]!;
    final seed = _seed;
    final offset = _offset;
    try {
      final body = await _page(
        '/shorties/get',
        query: {
          'seed': '$seed',
          'offset': '$offset',
          'token': token,
          'orientation': 'straight',
        },
        referer: '$base/shorties',
        token: token,
      );
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Shorties 返回格式无效');
      }
      if (decoded['videos'] is! List) {
        throw const FormatException('Shorties 分页缺少 videos');
      }
      final rows = _asList(decoded['videos']);
      final items = rows
          .whereType<Map<String, dynamic>>()
          .map(item)
          .whereType<VideoItem>()
          .toList();
      _seed = _intOf(decoded['seed']);
      _offset = _intOf(decoded['offset']);
      _pageNumber++;
      return SourceResult(sourceId: id, sourceName: name, items: items);
    } catch (e) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'Shorties 暂不可用：$e',
      );
    }
  }

  int _seed = 0;
  int _offset = 0;

  void rememberCursor(String html) {
    _seed = _number(html, 'ddSeed');
    _offset = _number(html, 'ddOffset');
  }

  /// 插件 videos(id)：从短片详情页的 JSON_SHORTIES 里找 vkey 对应的条目，
  /// 只取 hls 格式的 mediaDefinitions（竖屏流）。
  static List<({String url, int quality})> parseMedia(
    String html,
    String vkey,
  ) {
    final rows = parseData(html);
    final out = <({String url, int quality})>[];
    final seen = <String>{};
    for (final row in rows) {
      if (row is! Map<String, dynamic> ||
          row['vkey'] != vkey ||
          !_isVerticalVideo(row)) {
        continue;
      }
      for (final media in _asList(row['mediaDefinitions'])) {
        if (media is! Map<String, dynamic>) continue;
        final format = _firstString(media['format']) ?? '';
        if (format.toLowerCase() != 'hls') continue;
        final url = _firstString(media['videoUrl']) ?? '';
        final uri = Uri.tryParse(url);
        if (uri == null ||
            uri.scheme != 'https' ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty ||
            !seen.add(url)) {
          continue;
        }
        final quality = num.tryParse('${media['quality']}');
        if (quality == null ||
            quality % 1 != 0 ||
            quality < 144 ||
            quality > 4320) {
          continue;
        }
        out.add((url: url, quality: quality.toInt()));
      }
    }
    out.sort((a, b) => b.quality.compareTo(a.quality));
    return out;
  }

  Future<({String url, String referer})> resolvePlayback(String itemId) async {
    final vkey = itemId.replaceFirst(RegExp(r'^shorties-'), '');
    if (!idPattern.hasMatch(vkey)) return (url: '', referer: '');
    try {
      final html = await _page('/shorties/$vkey', referer: '$base/shorties');
      final medias = parseMedia(html, vkey);
      if (medias.isEmpty) return (url: '', referer: '');
      return (url: medias.first.url, referer: '$base/shorties');
    } catch (_) {
      return (url: '', referer: '');
    }
  }
}
