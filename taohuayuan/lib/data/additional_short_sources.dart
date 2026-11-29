// Protocols ported from twobirdsfly/Hentai-Park assets/sources:
// popkontv_shortvideo.js 0.0.6, soop_shortvideo.js 0.0.8, tikporn.js.
// No credentials, paywall bypass or invented media URLs.
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/video_item.dart';
import 'sources.dart';

int _number(dynamic value) =>
    num.tryParse('$value'.replaceAll(',', ''))?.round() ?? 0;
String _text(dynamic value) => value is String ? value.trim() : '';
List<dynamic> _list(dynamic value) => value is List ? value : const [];
String _url(dynamic value, String base) {
  if (_text(value).isEmpty) return '';
  final uri = Uri.tryParse(base)?.resolve(_text(value));
  if (uri == null ||
      !const ['https', 'http'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return '';
  }
  return uri.replace(scheme: 'https').toString();
}

String _media(dynamic value, String base) {
  final url = _url(value, base);
  return RegExp(
        r'\.(mp4|m3u8)$',
        caseSensitive: false,
      ).hasMatch(Uri.tryParse(url)?.path ?? '')
      ? url
      : '';
}

int _duration(dynamic value) {
  if (value is num) return value.ceil();
  final text = _text(value);
  if (!text.contains(':')) return _number(value);
  return text
      .split(':')
      .fold(0, (seconds, part) => seconds * 60 + _number(part));
}

class ShortPlayback {
  const ShortPlayback(this.url, this.headers);
  final String url;
  final Map<String, String> headers;
}

abstract class AdditionalShortSource extends Source {
  AdditionalShortSource({http.Client? client})
    : client = client ?? http.Client();
  final http.Client client;
  @override
  bool get requiresProxy => true;
  @override
  bool get isDomestic => false;
  Future<ShortPlayback?> resolvePlayback(String id);
  Map<String, String> get headers => {
    'Referer': webHomeUrl,
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
  };
  Future<dynamic> request(
    Uri uri, {
    Map<String, dynamic>? json,
    Map<String, String>? form,
  }) async {
    final response =
        await (json != null
                ? client.post(
                    uri,
                    headers: {
                      ...headers,
                      'Content-Type': 'application/json',
                      'Origin': Uri.parse(webHomeUrl).origin,
                    },
                    body: jsonEncode(json),
                  )
                : form != null
                ? client.post(uri, headers: headers, body: form)
                : client.get(uri, headers: headers))
            .timeout(const Duration(seconds: 7));
    if (response.statusCode != 200 ||
        response.bodyBytes.length > 4 * 1024 * 1024) {
      throw StateError('$name 请求失败（HTTP ${response.statusCode}）');
    }
    return jsonDecode(utf8.decode(response.bodyBytes));
  }

  Future<SourceResult> listing(
    Future<List<VideoItem>> Function() read, {
    bool? hasNext,
  }) async {
    try {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: await read(),
        hasNext: hasNext,
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: '$name 暂时不可用，请重试',
      );
    }
  }
}

class PopkonSource extends AdditionalShortSource {
  PopkonSource({super.client});
  static final shared = PopkonSource();
  static const base = 'https://www.popkontv.com';
  @override
  String get id => 'popkontv';
  @override
  String get name => 'PopkonTV 短视频';
  @override
  String get webHomeUrl => '$base/';
  @override
  String webSearchUrl(String query) => '$base/';
  Future<Map<String, dynamic>> _api(
    String path,
    Map<String, dynamic> body,
  ) async {
    final result = await request(
      Uri.parse('$base/api/proxy/vod/v1/$path'),
      json: {...body, 'partnerCode': 'P-00001', 'signId': ''},
    );
    if (result is! Map ||
        result['statusCd'] != 'S2000' ||
        result['data'] is! Map) {
      throw const FormatException('PopkonTV 数据无效');
    }
    return Map<String, dynamic>.from(result['data']);
  }

  static List<VideoItem> parseRows(List<dynamic> rows) => [
    for (final row in rows.whereType<Map>())
      if (RegExp(r'^[1-9]\d{0,8}$').hasMatch('${row['idx']}') &&
          _text(row['vodTitle']).isNotEmpty)
        VideoItem(
          id: "popkontv-${row['idx']}",
          title: row['vodTitle'],
          source: 'popkontv',
          poster: _url(row['thumbnailUrl'], base),
          coverAspect: 9 / 16,
          views: _number(row['viewCntComma']),
          pageUrl: "$base/clip/${row['idx']}",
          durationSec: _duration(row['duration']),
        ),
  ];
  @override
  Future<SourceResult> home({int page = 1}) async {
    try {
      final data = await _api('list', {
        'category': 1,
        'groupCode': 20,
        'pageNum': page,
        'pageSize': 20,
        'sortType': 2,
      });
      if (data['vodList'] is! List || data['totalCnt'] == null) {
        throw const FormatException('PopkonTV 列表无效');
      }
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseRows(data['vodList']),
        hasNext: page * 20 < _number(data['totalCnt']),
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'PopkonTV 暂时不可用，请重试',
      );
    }
  }

  @override
  Future<SourceResult> search(String query) => searchPage(query, 1);
  @override
  Future<SourceResult> searchPage(String query, int page) async {
    final result = await home(page: page);
    return SourceResult(
      sourceId: id,
      sourceName: name,
      error: result.error,
      hasNext: result.hasNext,
      items: result.items
          .where(
            (item) => item.title.toLowerCase().contains(query.toLowerCase()),
          )
          .toList(),
    );
  }

  @override
  Future<ShortPlayback?> resolvePlayback(String id) async {
    final raw = id.replaceFirst('popkontv-', '');
    if (!RegExp(r'^[1-9]\d{0,8}$').hasMatch(raw)) return null;
    final data = await _api('detail', {'idx': int.parse(raw)});
    if ('${data['pk_code']}' != raw) return null;
    final url = _media(data['vodAddress'], base);
    return url.isEmpty ? null : ShortPlayback(url, {'Referer': webHomeUrl});
  }
}

class SoopShortSource extends AdditionalShortSource {
  SoopShortSource({super.client});
  static final shared = SoopShortSource();
  static const base = 'https://vod.sooplive.co.kr';
  @override
  String get id => 'soop';
  @override
  String get name => 'SOOP 短视频';
  @override
  String get webHomeUrl => '$base/';
  @override
  String webSearchUrl(String query) =>
      'https://www.sooplive.co.kr/total_search.html?szKeyword=${Uri.encodeQueryComponent(query)}';
  static bool matchesFocus(Map row) {
    if (row['file_type'] != 'CATCH' || '${row['vod_category']}' != '00130000') {
      return false;
    }
    final tags = _list(row['hash_tags']).whereType<String>().toSet();
    return tags.any(const {'섹시댄스', '섹시여캠', '섹시남캠', '비키니', '란제리'}.contains) ||
        tags.any(const {'여캠', '남캠', '신입여캠', '신입남캠'}.contains) &&
            tags.contains('섹시') &&
            tags.contains('댄스');
  }

  static List<VideoItem> parseRows(List<dynamic> rows) => [
    for (final row in rows.whereType<Map>())
      if (matchesFocus(row) &&
          RegExp(r'^[1-9]\d{0,11}$').hasMatch('${row['title_no']}') &&
          _text(row['title']).isNotEmpty &&
          _number(row['grade']) < 19 &&
          row['ppv'] != true &&
          _number(row['ppv']) == 0 &&
          row['ppv_yn'] != 'Y' &&
          _number(row['fan_flag']) == 0 &&
          _number(row['subs_flag']) == 0 &&
          (row['auth'] == null ||
              row['auth'] == '' ||
              row['auth'] == 'OPEN_ALL'))
        VideoItem(
          id: "soop-${row['title_no']}",
          title: row['title'],
          source: 'soop',
          poster: _url(
            row['v_thumb'] ?? row['thumbnail_path'] ?? row['thumbnail'],
            base,
          ),
          coverAspect: _text(row['v_thumb']).isNotEmpty ? 9 / 16 : 16 / 9,
          pageUrl: "$base/player/${row['title_no']}",
          author: _text(row['user_nick']),
          views: _number(row['view_cnt']),
          durationSec:
              _number(row['total_file_duration'] ?? row['vod_duration']) > 0
              ? (_number(row['total_file_duration'] ?? row['vod_duration']) /
                        1000)
                    .ceil()
              : _duration(row['duration']),
          keywords: _list(row['hash_tags']).whereType<String>().toList(),
        ),
  ];
  @override
  Future<SourceResult> home({int page = 1}) => searchPage('섹시댄스', page);
  @override
  Future<SourceResult> search(String query) => searchPage(query, 1);
  @override
  Future<SourceResult> searchPage(String query, int page) async {
    try {
      final data = await request(
        Uri.https('sch.sooplive.co.kr', '/api.php', {
          'l': 'DF',
          'm': 'vodSearch',
          'w': 'webk',
          'isMobile': '0',
          'szType': 'json',
          'c': 'UTF-8',
          'v': '5.0',
          'tab': 'vod',
          'isHashSearch': '0',
          'szKeyword': query,
          'szFileType': 'CATCH',
          'szTerm': '1year',
          'nPageNo': '$page',
          'nListCnt': '30',
          'location': 'total_search',
          'szOrder': 'view_cnt',
        }),
      );
      if (data is! Map ||
          _number(data['RESULT']) != 1 ||
          data['DATA'] is! List ||
          data['HAS_MORE_LIST'] is! bool) {
        throw const FormatException();
      }
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: parseRows(data['DATA']),
        hasNext: data['HAS_MORE_LIST'],
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'SOOP 暂时不可用，请重试',
      );
    }
  }

  @override
  Future<ShortPlayback?> resolvePlayback(String id) async {
    final raw = id.replaceFirst('soop-', '');
    if (!RegExp(r'^[1-9]\d{0,11}$').hasMatch(raw)) return null;
    final response = await request(
      Uri.parse('https://api.m.sooplive.co.kr/station/video/a/view'),
      form: {'nTitleNo': raw, 'nApiLevel': '10'},
    );
    final data = response is Map ? response['data'] : null;
    if (response is! Map ||
        _number(response['result']) != 1 ||
        data is! Map ||
        '${data['title_no']}' != raw ||
        !matchesFocus(data) ||
        data['adult_status'] == 'notLogin' ||
        _number(data['code']) < 0 ||
        data['sub_upload_type'] == true ||
        _number(data['sub_upload_type']) > 0 ||
        data['is_paid'] == true ||
        _number(data['is_paid']) > 0 ||
        data['is_ppv'] == true ||
        _number(data['is_ppv']) > 0 ||
        data['flag'] != 'SUCCEED' ||
        _number(data['is_public']) != 1) {
      return null;
    }
    final files = _list(data['files']);
    if (files.length != 1 ||
        files.first is! Map ||
        files.first['hide'] != 'N') {
      return null;
    }
    final url = _media(files.first['file'], base);
    return url.isEmpty
        ? null
        : ShortPlayback(url, {'Referer': '$base/player/$raw'});
  }
}

class TikPornSource extends AdditionalShortSource {
  TikPornSource({super.client});
  static final shared = TikPornSource();
  static const base = 'https://tik.porn';
  final _pages = <int, List<VideoItem>>{};
  final _pending = <int, Future<List<VideoItem>>>{};
  @override
  String get id => 'tikporn';
  @override
  String get name => 'TikPorn 短视频';
  @override
  String get webHomeUrl => '$base/';
  @override
  String webSearchUrl(String query) =>
      '$base/?s=${Uri.encodeQueryComponent(query)}';
  static Map<String, dynamic> parsePage(String html) {
    final text = RegExp(
      r'''<script\b[^>]*\bid=["']__NEXT_DATA__["'][^>]*>([\s\S]*?)</script>''',
    ).firstMatch(html)?.group(1);
    final json = text == null ? null : jsonDecode(text);
    final props = json is Map && json['props'] is Map
        ? json['props']['pageProps']
        : null;
    if (props is! Map<String, dynamic>) {
      throw const FormatException('TikPorn 数据无效');
    }
    return props;
  }

  Future<Map<String, dynamic>> _page(String path) async {
    final response = await client
        .get(Uri.parse('$base$path'), headers: headers)
        .timeout(const Duration(seconds: 7));
    if (response.statusCode != 200 ||
        response.bodyBytes.length > 4 * 1024 * 1024) {
      throw const FormatException('TikPorn 请求失败');
    }
    return parsePage(utf8.decode(response.bodyBytes));
  }

  static List<VideoItem> parseRows(List<dynamic> rows) {
    final items = <String, VideoItem>{};
    for (final row in rows.whereType<Map>()) {
      final id = '${row['id'] ?? row['video_id']}';
      final title = _text(
        (row['metadata'] is Map ? row['metadata']['title'] : null) ??
            row['action_name'] ??
            (row['texts'] is Map ? row['texts']['title'] : null),
      );
      if (!RegExp(r'^[1-9]\d{0,11}$').hasMatch(id) || title.isEmpty) continue;
      items[id] = VideoItem(
        id: 'tikporn-$id',
        source: 'tikporn',
        title: title,
        poster: _url(row['poster'] ?? row['poster_url'], base),
        coverAspect: 9 / 16,
        pageUrl: '$base/video/$id',
        durationSec: _duration(row['duration']),
        likes: _number(row['likes'] ?? row['like_count']),
        views: _number(row['views'] ?? row['view_count']),
      );
    }
    return items.values.toList();
  }

  Future<List<VideoItem>> _feed(int page) {
    if (_pages.containsKey(page)) return Future.value(_pages[page]);
    if (_pending.containsKey(page)) return _pending[page]!;
    final future = _fetchFeed(page);
    _pending[page] = future;
    return future.whenComplete(() => _pending.remove(page));
  }

  Future<List<VideoItem>> _fetchFeed(int page) async {
    if (page < 1 || page > 500) return const [];
    final previous = page == 1 ? <VideoItem>[] : await _feed(page - 1);
    if (page > 1 && previous.isEmpty) return const [];
    final path = page == 1
        ? '/'
        : '/video/${Uri.parse(previous.last.pageUrl!).pathSegments.last}';
    final props = await _page(path);
    final seen = _pages.values
        .expand((items) => items)
        .map((item) => item.id)
        .toSet();
    final rows = [
      if (page == 1) ..._list(props['videos']?['data']),
      ..._list(props['initialRelatedVideos']?['data']),
    ];
    final result = parseRows(rows)
        .where((item) => !seen.contains(item.id))
        .toList();
    _pages[page] = result;
    return result;
  }

  @override
  Future<SourceResult> home({int page = 1}) async {
    try {
      final items = await _feed(page);
      return SourceResult(
        sourceId: id,
        sourceName: name,
        items: items,
        hasNext: items.isNotEmpty,
      );
    } catch (_) {
      return SourceResult(
        sourceId: id,
        sourceName: name,
        error: 'TikPorn 暂时不可用，请重试',
      );
    }
  }

  @override
  Future<SourceResult> search(String query) => searchPage(query, 1);
  @override
  Future<SourceResult> searchPage(String query, int page) => listing(() async {
    if (query.trim().isEmpty) return _feed(page);
    final props = await _page(
      '/?s=${Uri.encodeQueryComponent(query)}&page=$page',
    );
    final data = props['initialVideoResults'];
    if (data is! Map || data['data'] is! List) throw const FormatException();
    return parseRows(data['data']);
  });
  @override
  Future<ShortPlayback?> resolvePlayback(String id) async {
    final raw = id.replaceFirst('tikporn-', '');
    if (!RegExp(r'^[1-9]\d{0,11}$').hasMatch(raw)) return null;
    final props = await _page('/video/$raw');
    final row = props['firstVideo'];
    if (row is! Map || '${row['id']}' != raw) return null;
    for (final source in [
      row['source'],
      ..._list(row['sources']),
    ].whereType<Map>()) {
      final url = _media(source['src'], base);
      if (url.isNotEmpty) return ShortPlayback(url, {'Referer': webHomeUrl});
    }
    return null;
  }
}
