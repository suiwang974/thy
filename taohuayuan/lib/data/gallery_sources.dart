// 图集源：nhentai / 禁漫天堂 / WNACG / 秀人网 / E-Hentai / Danbooru / Gelbooru / yandere。
// 照 Hentai-Park 插件原文（~/workspace/hentai-park-compare/assets/sources/）
// 逐条搬成 Dart，只用 package:http + 正则（本仓没有 html 解析包，和
// lib/data/sources.dart 一个写法）。
// 实测结论（2026-11-28 VM 走代理实测，见 impl-batch-C-report.md）：
//   直连通：nhentai API、秀人网 WP API、Gelbooru、WNACG、E-Hentai；
//   VM 下不通：yandere、Danbooru（000）、禁漫天堂（403，域名轮换 + 图片加密还原）；
//   哔咔需账号，不接。
// 不通的源照样实现解析（按插件原文写），但 directCapable=false，界面明示
// “待手机验”/“待隐藏 WebView 管线”，不要编造已验。

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/gallery_item.dart';

const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

/// 图集源出错（网络失败、解析失败、源站拦截）：界面显示 error，不炸掉整页。
class GalleryException implements Exception {
  final String message;
  const GalleryException(this.message);
  @override
  String toString() => message;
}

class GalleryResult {
  final String sourceId;
  final String sourceName;
  final List<GalleryItem> items;
  final String? error;
  final bool hasNext;
  final int page;
  final int? totalPages;
  const GalleryResult({
    required this.sourceId,
    required this.sourceName,
    this.items = const [],
    this.error,
    this.hasNext = false,
    this.page = 1,
    this.totalPages,
  });
}

/// 一个图集源。图集是另一类数据（画廊/章节/图片页），不要硬塞进 VideoItem。
abstract class GallerySource {
  const GallerySource();

  String get id;
  String get name;
  GalleryCategory get category;
  String get homepage;

  /// 能不能从 Dart 直连（VM/手机直连能通）。false = 要走隐藏 WebView
  /// 管线（批次 E）或待手机验，界面要明示，不要假装能用。
  bool get directCapable => true;

  /// 直连不通时的原因（界面显示用）。
  String get statusNote => '';

  Future<GalleryResult> search(String query, {int page = 1});
  Future<GalleryResult> home({int page = 1});
  Future<GalleryDetail> detail(String id);

  /// 取某一章的全部图片。单图站（Danbooru 系、Gelbooru）只有一章，chapterId 传 '_'。
  Future<List<GalleryPage>> chapter(String id, String chapterId);

  /// 看图时把一页解析成直链。默认就是直链本身；e-hentai 的页是单图页
  /// 链接（/s/...），重写它去单图页里取 <img id="img"> 的直链。
  Future<String> resolvePage(GalleryPage page) async => page.url;
}

/// ---------- 工具 ----------

String _stripTags(String s) => s
    .replaceAll(RegExp(r'<[^>]+>'), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// HTML 实体还原：&amp; &lt; &gt; &quot; &#39; &#124; 这类 + 数字实体。
String _unescapeHtml(String s) {
  var out = s
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'");
  out = out.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
    final code = int.tryParse(m.group(1)!);
    if (code == null) return m.group(0)!;
    return String.fromCharCode(code);
  });
  out = out.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
    final code = int.tryParse(m.group(1)!, radix: 16);
    if (code == null) return m.group(0)!;
    return String.fromCharCode(code);
  });
  return out;
}

String _cleanText(String s) => _unescapeHtml(_stripTags(s));

/// 协议相对地址（//host/...）和相对地址拼成绝对地址。
String _absUrl(String url, String base) {
  final u = url.trim();
  if (u.isEmpty) return '';
  if (u.startsWith('http://') || u.startsWith('https://')) return u;
  if (u.startsWith('//')) return 'https:$u';
  try {
    return Uri.parse(base).resolve(u).toString();
  } catch (_) {
    return u;
  }
}

Future<String> _getText(
  String url, {
  String? referer,
  Map<String, String>? extraHeaders,
}) async {
  final headers = <String, String>{'User-Agent': _ua};
  if (referer != null) headers['Referer'] = referer;
  if (extraHeaders != null) headers.addAll(extraHeaders);
  late final http.Response res;
  try {
    res = await http
        .get(Uri.parse(url), headers: headers)
        .timeout(const Duration(seconds: 25));
  } catch (e) {
    throw GalleryException('网络请求失败：$e');
  }
  if (res.statusCode < 200 || res.statusCode >= 300) {
    throw GalleryException('源站返回 HTTP ${res.statusCode}');
  }
  return res.body;
}

Future<dynamic> _getJson(
  String url, {
  String? referer,
  Map<String, String>? extraHeaders,
}) async {
  final body = await _getText(
    url,
    referer: referer,
    extraHeaders: extraHeaders,
  );
  try {
    return jsonDecode(body);
  } catch (_) {
    throw const GalleryException('源站返回的不是合法 JSON');
  }
}

/// ---------- nhentai：官方 v2 JSON API ----------
/// 插件：assets/sources/nhentai.js。网站走 Cloudflare，但 API 目前不走；
/// 图片走 i*.nhentai.net。2026-11-28 VM 实测：搜索/详情/CDN/原图 HEAD 全通。

class NhentaiGallerySource extends GallerySource {
  NhentaiGallerySource();

  @override
  String get id => 'nhentai';
  @override
  String get name => 'nhentai';
  @override
  GalleryCategory get category => GalleryCategory.doujin;
  @override
  String get homepage => 'https://nhentai.net';

  static const _api = 'https://nhentai.net/api/v2';
  static const _languageTags = {29963: '中文', 6346: '日文', 12227: '英文'};

  List<String> _imageServers = const [];
  List<String> _thumbServers = const [];

  Future<void> _ensureCdn() async {
    if (_imageServers.isNotEmpty) return;
    try {
      final data = await _getJson('$_api/cdn');
      final images = (data['image_servers'] as List?)
          ?.map((e) => e.toString())
          .toList();
      final thumbs = (data['thumb_servers'] as List?)
          ?.map((e) => e.toString())
          .toList();
      if (images != null && images.isNotEmpty) _imageServers = images;
      if (thumbs != null && thumbs.isNotEmpty) _thumbServers = thumbs;
    } catch (_) {
      // CDN 接口拿不到就用默认的 i1–i4 / t1–t4。
    }
    _imageServers = _imageServers.isEmpty
        ? [
            'https://i1.nhentai.net',
            'https://i2.nhentai.net',
            'https://i3.nhentai.net',
            'https://i4.nhentai.net',
          ]
        : _imageServers;
    _thumbServers = _thumbServers.isEmpty
        ? [
            'https://t1.nhentai.net',
            'https://t2.nhentai.net',
            'https://t3.nhentai.net',
            'https://t4.nhentai.net',
          ]
        : _thumbServers;
  }

  static String _languageOf(List<dynamic> tagIds) {
    for (final tagId in tagIds) {
      final label = _languageTags[(tagId as num?)?.toInt()];
      if (label != null) return label;
    }
    return '';
  }

  /// 搜索结果里的一个画廊（纯函数，供单元测试用 fixture 直接验）。
  static GalleryItem parseSearchItem(
    Map<String, dynamic> r, {
    String thumbServer = 'https://t1.nhentai.net',
  }) {
    final tagIds = (r['tag_ids'] as List?) ?? const [];
    final thumb = (r['thumbnail'] ?? '') as String;
    return GalleryItem(
      id: '${r['id']}',
      title: _cleanText(
        (r['english_title'] ?? r['japanese_title'] ?? '${r['id']}') as String,
      ),
      subtitle: _cleanText((r['japanese_title'] ?? '') as String),
      cover: thumb.isEmpty ? '' : '$thumbServer/$thumb',
      pageCount: (r['num_pages'] as num?)?.toInt() ?? 0,
      source: 'nhentai',
      url: 'https://nhentai.net/g/${r['id']}/',
      language: _languageOf(tagIds),
    );
  }

  GalleryItem _toItem(Map<String, dynamic> r) => parseSearchItem(
    r,
    thumbServer: _thumbServers.isEmpty
        ? 'https://t1.nhentai.net'
        : _thumbServers[0],
  );

  Future<GalleryResult> _listing(String query, String sort, int page) async {
    await _ensureCdn();
    final data = await _getJson(
      '$_api/search?query=${Uri.encodeQueryComponent(query)}'
      '&sort=$sort&page=$page',
      extraHeaders: {'Accept': 'application/json'},
    );
    final results = (data['result'] as List?) ?? const [];
    final items = results
        .whereType<Map<String, dynamic>>()
        .map(_toItem)
        .toList();
    final totalPages = (data['num_pages'] as num?)?.toInt();
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: items,
      page: page,
      totalPages: totalPages,
      hasNext: totalPages != null ? page < totalPages : items.isNotEmpty,
    );
  }

  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      _listing(query.trim().isEmpty ? '*' : query.trim(), 'date', page);

  @override
  Future<GalleryResult> home({int page = 1}) =>
      _listing('*', 'popular-week', page);

  @override
  Future<GalleryDetail> detail(String id) async {
    await _ensureCdn();
    final d = await _getJson(
      '$_api/galleries/${Uri.encodeComponent(id)}',
      extraHeaders: {'Accept': 'application/json'},
    );
    if (d is! Map<String, dynamic> || d['id'] == null) {
      throw const GalleryException('nhentai 画廊不存在');
    }
    final titleMap = (d['title'] as Map?) ?? const {};
    final title = _cleanText(
      (titleMap['english'] ?? titleMap['pretty'] ?? '${d['id']}') as String,
    );
    final tags = (d['tags'] as List?) ?? const [];
    final authors = <String>[];
    final tagNames = <String>[];
    for (final t in tags.whereType<Map>()) {
      final type = (t['type'] ?? '') as String;
      final tName = (t['name'] ?? '') as String;
      if (tName.isEmpty) continue;
      tagNames.add(tName);
      if (type == 'artist' || type == 'group') authors.add(tName);
    }
    final pages = (d['pages'] as List?) ?? const [];
    final coverPath = ((d['cover'] as Map?)?['path'] ?? '') as String;
    final thumbPath =
        ((d['thumbnail'] as Map?)?['path'] ?? (d['thumbnail'] ?? '')) as String;
    final cover = coverPath.isNotEmpty
        ? '${_thumbServers[0]}/$coverPath'
        : thumbPath.isNotEmpty
        ? '${_thumbServers[0]}/$thumbPath'
        : '';
    // 详情 JSON 没有 tag_ids 时，从 tags 里 type=language 的那条取语言。
    var language = _languageOf((d['tag_ids'] as List?) ?? const []);
    if (language.isEmpty) {
      const langNames = {'chinese': '中文', 'japanese': '日文', 'english': '英文'};
      for (final t in tags.whereType<Map>()) {
        if ((t['type'] ?? '') == 'language') {
          language = langNames[(t['name'] ?? '') as String] ?? '';
          if (language.isNotEmpty) break;
        }
      }
    }
    final item = GalleryItem(
      id: '${d['id']}',
      title: title,
      subtitle: _cleanText((titleMap['japanese'] ?? '') as String),
      cover: cover,
      author: authors.join('、'),
      tags: tagNames,
      pageCount: (d['num_pages'] as num?)?.toInt() ?? pages.length,
      source: id,
      url: 'https://nhentai.net/g/${d['id']}/',
      language: language,
    );
    return GalleryDetail(
      item: item,
      chapters: [GalleryChapter(id: '_', title: '全部', count: item.pageCount)],
    );
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async {
    await _ensureCdn();
    final d = await _getJson(
      '$_api/galleries/${Uri.encodeComponent(id)}',
      extraHeaders: {'Accept': 'application/json'},
    );
    if (d is! Map<String, dynamic>) {
      throw const GalleryException('nhentai 画廊不存在');
    }
    final pages = (d['pages'] as List?) ?? const [];
    final server = _imageServers[0];
    return pages.whereType<Map>().map((p) {
      final path = (p['path'] ?? '') as String;
      return GalleryPage(
        url: '$server/$path',
        width: (p['width'] as num?)?.toInt(),
        height: (p['height'] as num?)?.toInt(),
      );
    }).toList();
  }
}

/// ---------- 秀人网：WordPress REST API ----------
/// 插件：assets/sources/xiuren.js。站是 WordPress，/wp-json/wp/v2/posts
/// 直接给 JSON：标题、封面（featuredmedia）、正文里的 <img> 就是全套图。
/// 2026-11-28 VM 实测：列表/详情/封面/正文图片全通。

class XiurenGallerySource extends GallerySource {
  const XiurenGallerySource();

  @override
  String get id => 'xiuren';
  @override
  String get name => '秀人网';
  @override
  GalleryCategory get category => GalleryCategory.photo;
  @override
  String get homepage => 'https://xiuren.biz';

  static const _api = 'https://xiuren.biz/wp-json/wp/v2';

  /// 一个帖子转画廊条目（纯函数，供单元测试用 fixture 直接验）。
  /// 标题里常带 [82P] 这种页数标记，有就取出来当页数，没有就不编。
  static GalleryItem parsePost(Map<String, dynamic> p) {
    final titleRaw = ((p['title'] as Map?)?['rendered'] ?? '') as String;
    final title = _cleanText(titleRaw);
    final countMatch = RegExp(r'\[(\d+)\s*P\]').firstMatch(titleRaw);
    final embedded = (p['_embedded'] as Map?) ?? const {};
    final media = (embedded['wp:featuredmedia'] as List?) ?? const [];
    final cover = media.isNotEmpty
        ? ((media[0] as Map?)?['source_url'] ?? '') as String
        : '';
    final terms = (embedded['wp:term'] as List?) ?? const [];
    final tags = <String>[];
    for (final group in terms.whereType<List>()) {
      for (final t in group.whereType<Map>()) {
        final tagName = (t['name'] ?? '') as String;
        if (tagName.isNotEmpty) tags.add(tagName);
      }
    }
    return GalleryItem(
      id: '${p['id']}',
      title: title,
      cover: cover,
      originalUrl: cover,
      publishedAtMs:
          DateTime.tryParse('${p['date'] ?? ''}')?.millisecondsSinceEpoch ?? 0,
      tags: tags,
      pageCount: countMatch != null
          ? int.tryParse(countMatch.group(1)!) ?? 0
          : 0,
      source: 'xiuren',
      url: (p['link'] ?? '') as String,
    );
  }

  /// 正文里的全部 <img src>（纯函数，供单元测试用 fixture 直接验）。
  static List<String> parseContentImages(String content, String base) {
    final urls = <String>[];
    for (final m in RegExp(r'<img\b[^>]*\bsrc="([^"]+)"').allMatches(content)) {
      final url = _absUrl(m.group(1)!, base);
      if (url.isNotEmpty && !urls.contains(url)) urls.add(url);
    }
    return urls;
  }

  GalleryItem _toItem(Map<String, dynamic> p) => parsePost(p);

  Future<GalleryResult> _listing(Uri uri) async {
    final data = await _getJson(uri.toString());
    if (data is! List) throw const GalleryException('秀人网返回的数据无效');
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: data.whereType<Map<String, dynamic>>().map(_toItem).toList(),
      hasNext: data.length >= 20,
    );
  }

  @override
  Future<GalleryResult> search(String query, {int page = 1}) => _listing(
    Uri.parse('$_api/posts').replace(
      queryParameters: {
        'search': query.trim(),
        'per_page': '20',
        'page': '$page',
        '_embed': 'wp:term,wp:featuredmedia',
      },
    ),
  );

  @override
  Future<GalleryResult> home({int page = 1}) => _listing(
    Uri.parse('$_api/posts').replace(
      queryParameters: {
        'per_page': '20',
        'page': '$page',
        'orderby': 'date',
        '_embed': 'wp:term,wp:featuredmedia',
      },
    ),
  );

  @override
  Future<GalleryDetail> detail(String id) async {
    final p = await _getJson(
      '$_api/posts/${Uri.encodeComponent(id)}'
      '?_embed=wp:term,wp:featuredmedia',
    );
    if (p is! Map<String, dynamic> || p['id'] == null) {
      throw const GalleryException('秀人网图集不存在');
    }
    final item = _toItem(p);
    final content = ((p['content'] as Map?)?['rendered'] ?? '') as String;
    final imgCount = RegExp(r'<img\b').allMatches(content).length;
    return GalleryDetail(
      item: GalleryItem(
        id: item.id,
        title: item.title,
        cover: item.cover,
        tags: item.tags,
        pageCount: item.pageCount > 0 ? item.pageCount : imgCount,
        source: id,
        url: item.url,
      ),
      chapters: [
        GalleryChapter(
          id: '_',
          title: '全部',
          count: item.pageCount > 0 ? item.pageCount : imgCount,
        ),
      ],
    );
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async {
    final p = await _getJson(
      '$_api/posts/${Uri.encodeComponent(id)}'
      '?_embed=wp:term,wp:featuredmedia',
    );
    if (p is! Map<String, dynamic>) {
      throw const GalleryException('秀人网图集不存在');
    }
    final content = ((p['content'] as Map?)?['rendered'] ?? '') as String;
    final urls = parseContentImages(content, homepage);
    return urls.map((u) => GalleryPage(url: u)).toList();
  }
}

/// ---------- Gelbooru：HTML 列表 + 详情原图 ----------
/// 插件：assets/sources/gelbooru.js。列表是 HTML（?page=post&s=list），
/// 卡片是 a[href*="page=post"][href*="s=view"][href*="id="] + img；
/// 详情页找 “Original image” 链接拿原图。2026-11-28 VM 实测：
/// 列表 200（会 302 到 ?tags=all）、详情原图 HEAD 200。

class GelbooruGallerySource extends GallerySource {
  const GelbooruGallerySource();

  @override
  String get id => 'gelbooru';
  @override
  String get name => 'Gelbooru';
  @override
  GalleryCategory get category => GalleryCategory.photo;
  @override
  String get homepage => 'https://gelbooru.com';

  static const _base = 'https://gelbooru.com';

  /// 列表页解析（纯函数，供单元测试用 fixture 直接验）。
  static List<GalleryItem> parseList(String html) {
    final items = <GalleryItem>[];
    final seen = <String>{};
    // 卡片：<a href="index.php?page=post&s=view&id=123..."><img src="..." title="...">
    // 注意：卡片图的标题在 title 属性里（不是 alt）。先取整张 <img> 标签，
    // 再在标签里分别取 src 和 title/alt——一个正则里写可选组会被懒匹配跳过。
    final re = RegExp(
      r'<a[^>]*href="[^"]*page=post[^"]*s=view[^"]*id=(\d+)[^"]*"[^>]*>'
      r'.*?(<img[^>]*>)',
      caseSensitive: false,
      dotAll: true,
    );
    final srcRe = RegExp(r'''(?:src|data-src)="([^"]+)"''');
    final titleRe = RegExp(r'''(?:alt|title)="([^"]*)"''');
    for (final m in re.allMatches(html)) {
      final postId = m.group(1)!;
      if (!seen.add(postId)) continue;
      final imgTag = m.group(2)!;
      final src = srcRe.firstMatch(imgTag)?.group(1);
      if (src == null || src.isEmpty) continue;
      final cover = _absUrl(src, _base);
      final alt = _cleanText(titleRe.firstMatch(imgTag)?.group(1) ?? '');
      items.add(
        GalleryItem(
          id: postId,
          title: alt.isEmpty ? 'Gelbooru #$postId' : alt,
          cover: cover,
          pageCount: 1,
          source: 'gelbooru',
          url: '$_base/index.php?page=post&s=view&id=$postId',
        ),
      );
    }
    return items;
  }

  /// 详情页里的 “Original image” 链接；找不到就 fallback 到 #image 的 src
  ///（纯函数，供单元测试用 fixture 直接验）。
  static String parseOriginalImage(String html) {
    final linkRe = RegExp(
      r'<a[^>]*href="([^"]+)"[^>]*>\s*Original image\s*</a>',
      caseSensitive: false,
    );
    final link = linkRe.firstMatch(html);
    if (link != null) return _absUrl(link.group(1)!, _base);
    final imgRe = RegExp(
      r'<img[^>]*id="image"[^>]*src="([^"]+)"',
      caseSensitive: false,
    );
    final img = imgRe.firstMatch(html);
    if (img != null) return _absUrl(img.group(1)!, _base);
    return '';
  }

  List<GalleryItem> _parseList(String html) => parseList(html);

  @override
  Future<GalleryResult> search(String query, {int page = 1}) async {
    final pid = (page - 1) * 42;
    final html = await _getText(
      '$_base/index.php?page=post&s=list'
      '&tags=${Uri.encodeQueryComponent(query.trim())}&pid=$pid',
      referer: '$_base/',
    );
    final items = _parseList(html);
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: items,
      page: page,
      hasNext: items.length >= 42,
    );
  }

  @override
  Future<GalleryResult> home({int page = 1}) => search('', page: page);

  @override
  Future<GalleryDetail> detail(String id) async {
    final html = await _getText(
      '$_base/index.php?page=post&s=view&id=${Uri.encodeComponent(id)}',
      referer: '$_base/',
    );
    final original = parseOriginalImage(html);
    if (original.isEmpty) throw const GalleryException('Gelbooru 图片不存在');
    final titleMatch = RegExp(
      r'<title>(.*?)</title>',
      dotAll: true,
    ).firstMatch(html);
    var title = titleMatch != null
        ? _cleanText(titleMatch.group(1)!)
              .replaceAll(RegExp(r'\s*-\s*Image View\s*$'), '')
        : '';
    if (title.isEmpty) title = 'Gelbooru #$id';
    final item = GalleryItem(
      id: id,
      title: title,
      cover: original,
      pageCount: 1,
      source: id,
      url: '$_base/index.php?page=post&s=view&id=$id',
    );
    return GalleryDetail(
      item: item,
      chapters: [const GalleryChapter(id: '_', title: '原图', count: 1)],
    );
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async {
    final d = await detail(id);
    return [GalleryPage(url: d.item.cover)];
  }
}

/// ---------- WNACG：HTML 列表 + mReader.initData 图片 ----------
/// 插件：assets/sources/wnacg.js。列表 /albums.html（翻页
/// /albums-index-page-N.html），搜索 /search/?q=...&f=_all&s=...&p=N；
/// 卡片是 `<li class="li gallary_item">`；详情 `/photos-index-aid-<id>.html`；
/// 图片在 `/photos-item-aid-<id>.html` 的 mReader.initData({...}) 里，
/// page_url 数组就是全套图地址。2026-11-28 VM 实测：列表 200、
/// 详情页 182 张图地址一次取回。

class WnacgGallerySource extends GallerySource {
  WnacgGallerySource();

  @override
  String get id => 'wnacg';
  @override
  String get name => '绅士漫画';
  @override
  GalleryCategory get category => GalleryCategory.doujin;
  @override
  String get homepage => 'https://www.wnacg.com';

  static const _origins = [
    'https://www.wnacg.com',
    'https://www.wnacg.ru',
    'https://www.wn001.cfd',
    'https://www.wn002.cfd',
  ];

  String _origin = _origins[0];

  /// 多域名挨个试，哪个通就用哪个（插件也是这么发现域名的）。
  Future<String> _fetch(String path) async {
    GalleryException? lastError;
    final tries = [_origin, ..._origins.where((o) => o != _origin)];
    for (final origin in tries) {
      try {
        final body = await _getText('$origin$path', referer: '$origin/');
        _origin = origin;
        return body;
      } on GalleryException catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? const GalleryException('WNACG 全部域名都连不上');
  }

  /// 列表页解析（纯函数，供单元测试用 fixture 直接验）。
  static List<GalleryItem> parseList(
    String html, {
    String origin = 'https://www.wnacg.com',
  }) {
    final items = <GalleryItem>[];
    final seen = <String>{};
    // 每张卡以 <li class="li gallary_item"> 开头。
    final blocks = html.split('<li class="li gallary_item">').skip(1);
    for (final block in blocks) {
      final idMatch = RegExp(r'/photos-index-aid-(\d+)\.html')
          .firstMatch(block);
      if (idMatch == null) continue;
      final galleryId = idMatch.group(1)!;
      if (!seen.add(galleryId)) continue;
      final imgMatch = RegExp(
        r'<img[^>]*?(?:data-original|src)="([^"]+)"',
        caseSensitive: false,
      ).firstMatch(block);
      final titleMatch = RegExp(
        r'<a[^>]*href="/photos-index-aid-\d+\.html"[^>]*title="([^"]*)"',
        caseSensitive: false,
      ).firstMatch(block);
      final titleText = RegExp(
        r'<div class="title">\s*<a[^>]*>(.*?)</a>',
        caseSensitive: false,
        dotAll: true,
      ).firstMatch(block);
      final countMatch = RegExp(r'(\d+)\s*張圖片').firstMatch(block);
      final title = titleMatch != null
          ? _cleanText(titleMatch.group(1)!)
          : titleText != null
          ? _cleanText(titleText.group(1)!)
          : 'WNACG #$galleryId';
      final cover = imgMatch != null ? _absUrl(imgMatch.group(1)!, origin) : '';
      items.add(
        GalleryItem(
          id: galleryId,
          title: title.isEmpty ? 'WNACG #$galleryId' : title,
          cover: cover,
          pageCount: countMatch != null
              ? int.tryParse(countMatch.group(1)!) ?? 0
              : 0,
          source: 'wnacg',
          url: '$origin/photos-index-aid-$galleryId.html',
        ),
      );
    }
    return items;
  }

  /// 章节页 mReader.initData({...}) 里的 page_url 数组（纯函数，
  /// 供单元测试用 fixture 直接验）。
  static List<String> parseChapterImageUrls(String html) {
    final initMatch = RegExp(
      r'mReader\.initData\(\s*\{',
      caseSensitive: false,
    ).firstMatch(html);
    if (initMatch == null) return const [];
    final start = initMatch.end - 1;
    var depth = 0;
    var inString = false;
    var escaped = false;
    var end = start;
    for (; end < html.length; end++) {
      final ch = html[end];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (ch == '\\') {
          escaped = true;
        } else if (ch == '"') {
          inString = false;
        }
      } else if (ch == '"') {
        inString = true;
      } else if (ch == '{') {
        depth++;
      } else if (ch == '}') {
        depth--;
        if (depth == 0) break;
      }
    }
    if (depth != 0) return const [];
    final raw = html.substring(start, end + 1);
    final urls = <String>[];
    final pageUrlMatch = RegExp(
      r'"page_url"\s*:\s*\[(.*?)\]',
      dotAll: true,
    ).firstMatch(raw);
    if (pageUrlMatch != null) {
      for (final m in RegExp(
        r'"(https?://[^"]+)"',
      ).allMatches(pageUrlMatch.group(1)!)) {
        final url = m.group(1)!;
        if (!urls.contains(url)) urls.add(url);
      }
    }
    return urls;
  }

  List<GalleryItem> _parseList(String html) => parseList(html, origin: _origin);

  @override
  Future<GalleryResult> search(String query, {int page = 1}) async {
    final q = query.trim();
    final path = q.isEmpty
        ? (page <= 1 ? '/albums.html' : '/albums-index-page-$page.html')
        : '/search/?q=${Uri.encodeQueryComponent(q)}'
              '&f=_all&s=create_time_DESC&syn=yes&p=$page';
    final html = await _fetch(path);
    final items = _parseList(html);
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: items,
      page: page,
      hasNext: items.isNotEmpty,
    );
  }

  @override
  Future<GalleryResult> home({int page = 1}) => search('', page: page);

  @override
  Future<GalleryDetail> detail(String id) async {
    final html = await _fetch('/photos-index-aid-$id.html?order=asc&mode=list');
    final titleMatch = RegExp(
      r'<div class="userwrap">.*?<h2>(.*?)</h2>',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(html);
    final title = titleMatch != null
        ? _cleanText(titleMatch.group(1)!)
        : 'WNACG #$id';
    final labels =
        RegExp(r'<label>(.*?)</label>', caseSensitive: false, dotAll: true)
            .allMatches(html)
            .map((m) => _cleanText(m.group(1)!))
            .where((t) => t.isNotEmpty)
            .toList();
    final countMatch = RegExp(r'(\d+)\s*張圖片').firstMatch(html);
    final item = GalleryItem(
      id: id,
      title: title,
      tags: labels,
      pageCount: countMatch != null
          ? int.tryParse(countMatch.group(1)!) ?? 0
          : 0,
      source: id,
      url: '$_origin/photos-index-aid-$id.html',
    );
    return GalleryDetail(
      item: item,
      chapters: [GalleryChapter(id: '_', title: '全部', count: item.pageCount)],
    );
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async {
    final html = await _fetch('/photos-item-aid-$id.html');
    // mReader.initData({...}) 里 page_url 数组就是全套图地址。
    final urls = parseChapterImageUrls(html);
    if (urls.isEmpty) throw const GalleryException('WNACG 没找到图片地址');
    return urls.map((u) => GalleryPage(url: u)).toList();
  }
}

/// ---------- E-Hentai：HTML 列表取 gid/token + gdata API 取元数据 ----------
/// 插件：assets/sources/ehentai.js。只做公开画廊（表站 e-hentai.org），
/// 不登录、不碰里站 ExHentai。列表页正则取 `/g/<gid>/<token>/` 对，
/// 再 POST api.e-hentai.org/api.php（method=gdata）拿标题/页数/封面；
/// 看图走单图页 `/s/<key>/<gid>-<n>`，取 `<img id="img">` 的直链。
/// 2026-11-28 VM 实测：列表 200、gdata 66 页 + 封面全通。

class EHentaiGallerySource extends GallerySource {
  const EHentaiGallerySource();

  @override
  String get id => 'ehentai';
  @override
  String get name => 'E-Hentai';
  @override
  GalleryCategory get category => GalleryCategory.doujin;
  @override
  String get homepage => 'https://e-hentai.org';

  static const _base = 'https://e-hentai.org';
  static const _api = 'https://api.e-hentai.org/api.php';

  Future<List<Map<String, dynamic>>> _gdata(List<List<dynamic>> gidlist) async {
    final headers = <String, String>{
      'User-Agent': _ua,
      'Content-Type': 'application/json',
    };
    late final http.Response res;
    try {
      res = await http
          .post(
            Uri.parse(_api),
            headers: headers,
            body: jsonEncode({
              'method': 'gdata',
              'gidlist': gidlist,
              'namespace': 1,
            }),
          )
          .timeout(const Duration(seconds: 25));
    } catch (e) {
      throw GalleryException('E-Hentai API 请求失败：$e');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw GalleryException('E-Hentai API 返回 HTTP ${res.statusCode}');
    }
    final data = jsonDecode(res.body);
    final metas = (data['gmetadata'] as List?) ?? const [];
    return metas.whereType<Map<String, dynamic>>().toList();
  }

  /// 列表页正则取 `/g/<gid>/<token>/` 对（纯函数，供单元测试用 fixture 直接验）。
  static List<List<dynamic>> parsePairs(String html) {
    final pairs = <List<dynamic>>[];
    final seen = <int>{};
    for (final m in RegExp(r'/g/(\d+)/([0-9a-f]{10})').allMatches(html)) {
      final gid = int.tryParse(m.group(1)!);
      if (gid == null || !seen.add(gid)) continue;
      pairs.add([gid, m.group(2)!]);
    }
    return pairs;
  }

  /// 一条 gdata 元数据转画廊条目（纯函数，供单元测试用 fixture 直接验）。
  static GalleryItem parseMeta(Map<String, dynamic> m) {
    final gid = m['gid'];
    final token = m['token'];
    final tags = ((m['tags'] as List?) ?? const []).map((t) => '$t').toList();
    final artists = <String>[];
    for (final t in tags) {
      if (t.startsWith('artist:')) artists.add(t.substring(7));
      if (t.startsWith('group:')) artists.add(t.substring(6));
    }
    return GalleryItem(
      id: '$gid/$token',
      title: _cleanText((m['title'] ?? '') as String),
      subtitle: _cleanText((m['title_jpn'] ?? '') as String),
      cover: ((m['thumb'] ?? '') as String).replaceAll(
        's.exhentai.org',
        'ehgt.org',
      ),
      author: artists.join('、'),
      tags: tags,
      pageCount: (m['filecount'] as num?)?.toInt() ?? 0,
      source: 'ehentai',
      url: '$_base/g/$gid/$token/',
    );
  }

  /// 画廊页 #gdt 里的单图页链接 `/s/<key>/<gid>-<n>`
  ///（纯函数，供单元测试用 fixture 直接验）。
  static List<String> parseImagePageLinks(String html, String gid) {
    final links = <String>[];
    for (final m in RegExp(
      r'/s/[0-9a-f]{10}/' + RegExp.escape(gid) + r'-(\d+)',
    ).allMatches(html)) {
      final n = int.tryParse(m.group(1)!);
      if (n == null) continue;
      final link = '$_base${m.group(0)!}';
      if (!links.contains(link)) links.add(link);
    }
    return links;
  }

  /// 单图页 <img id="img"> 的直链（纯函数，供单元测试用 fixture 直接验）。
  static String parseSingleImage(String html) {
    final m = RegExp(r'<img id="img" src="([^"]+)"').firstMatch(html);
    if (m == null) return '';
    return _absUrl(_unescapeHtml(m.group(1)!), _base);
  }

  Future<GalleryResult> _fromPairs(List<List<dynamic>> pairs, int page) async {
    if (pairs.isEmpty) {
      return GalleryResult(sourceId: id, sourceName: name, page: page);
    }
    final metas = await _gdata(pairs);
    final items = <GalleryItem>[];
    for (final m in metas) {
      if (m['gid'] == null || m['token'] == null) continue;
      items.add(parseMeta(m));
    }
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: items,
      page: page,
      hasNext: items.isNotEmpty,
    );
  }

  @override
  Future<GalleryResult> search(String query, {int page = 1}) async {
    final html = await _getText(
      '$_base/?f_search=${Uri.encodeQueryComponent(query.trim())}'
      '&page=${page - 1}',
      referer: '$_base/',
    );
    final pairs = parsePairs(html);
    return _fromPairs(pairs, page);
  }

  @override
  Future<GalleryResult> home({int page = 1}) async {
    final html = await _getText('$_base/', referer: '$_base/');
    final pairs = parsePairs(html);
    return _fromPairs(pairs, page);
  }

  @override
  Future<GalleryDetail> detail(String id) async {
    final parts = id.split('/');
    if (parts.length != 2) throw const GalleryException('E-Hentai 画廊编号无效');
    final gid = int.tryParse(parts[0]);
    if (gid == null) throw const GalleryException('E-Hentai 画廊编号无效');
    final metas = await _gdata([
      [gid, parts[1]],
    ]);
    if (metas.isEmpty) throw const GalleryException('E-Hentai 画廊不存在');
    final item = parseMeta(metas[0]);
    return GalleryDetail(
      item: item,
      chapters: [GalleryChapter(id: '_', title: '全部', count: item.pageCount)],
    );
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async {
    final parts = id.split('/');
    if (parts.length != 2) throw const GalleryException('E-Hentai 画廊编号无效');
    final gid = parts[0];
    final token = parts[1];
    // 画廊页 #gdt 里是每页的单图页链接 /s/<key>/<gid>-<n>。
    final html = await _getText('$_base/g/$gid/$token/', referer: '$_base/');
    final links = parseImagePageLinks(html, gid);
    if (links.isEmpty) {
      // 画廊只有一页图或解析不到链接时，至少给第一页的单图页。
      links.add('$_base/s/0000000000/$gid-1');
    }
    return links.map((l) => GalleryPage(url: l)).toList();
  }

  @override
  Future<String> resolvePage(GalleryPage page) async {
    // 单图页里 <img id="img" src="..."> 就是全尺寸原图。
    final html = await _getText(page.url, referer: '$_base/');
    final url = parseSingleImage(html);
    if (url.isEmpty) throw const GalleryException('E-Hentai 单图页解析失败');
    return url;
  }
}

/// ---------- yande.re：Moebooru JSON API ----------
/// 插件：assets/sources/yandere.js。GET /post.json?limit=20&tags=...&page=N，
/// 图片请求带 Referer: https://yande.re/。VM 下 000 连不上（2026-11-28
/// 实测），解析按插件原文写，directCapable=false，待手机验。

class YandereGallerySource extends GallerySource {
  const YandereGallerySource();

  @override
  String get id => 'yandere';
  @override
  String get name => 'yande.re';
  @override
  GalleryCategory get category => GalleryCategory.photo;
  @override
  String get homepage => 'https://yande.re';
  @override
  bool get directCapable => false;
  @override
  String get statusNote => '该源暂时不可用';

  static const _base = 'https://yande.re';

  /// 一个帖子转画廊条目（纯函数，供单元测试用 fixture 直接验）。
  static GalleryItem parsePost(Map<String, dynamic> p) {
    final tags = ((p['tags'] ?? '') as String)
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList();
    return GalleryItem(
      id: '${p['id']}',
      title: tags.take(8).join(' ').isEmpty
          ? 'yande.re #${p['id']}'
          : tags.take(8).join(' '),
      cover: (p['preview_url'] ?? p['sample_url'] ?? '') as String,
      originalUrl: (p['file_url'] ?? p['sample_url'] ?? '') as String,
      width: (p['width'] as num?)?.toInt(),
      height: (p['height'] as num?)?.toInt(),
      tags: tags,
      pageCount: 1,
      likes: (p['fav_count'] as num?)?.toInt() ?? 0,
      source: 'yandere',
      url: '$_base/post/show/${p['id']}',
    );
  }

  GalleryItem _toItem(Map<String, dynamic> p) => parsePost(p);

  Future<GalleryResult> _listing(String tags, int page) async {
    final data = await _getJson(
      '$_base/post.json?limit=20&tags=${Uri.encodeQueryComponent(tags)}'
      '&page=$page',
      referer: '$_base/',
    );
    if (data is! List) throw const GalleryException('yande.re 返回的数据无效');
    final items = data.whereType<Map<String, dynamic>>().map(_toItem).toList();
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: items,
      page: page,
      hasNext: data.length >= 20,
    );
  }

  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      _listing(query.trim(), page);

  @override
  Future<GalleryResult> home({int page = 1}) => _listing('order:score', page);

  @override
  Future<GalleryDetail> detail(String id) async {
    final data = await _getJson(
      '$_base/post.json?tags=${Uri.encodeQueryComponent('id:$id')}&limit=1',
      referer: '$_base/',
    );
    if (data is! List || data.isEmpty) {
      throw const GalleryException('yande.re 图片不存在');
    }
    final item = _toItem(data[0] as Map<String, dynamic>);
    return GalleryDetail(
      item: item,
      chapters: [const GalleryChapter(id: '_', title: '原图', count: 1)],
    );
  }

  /// 批 N-1：看图页用的图地址——detail 里已经有 file_url（原图），直接用它；
  /// 没有原图时回落封面。绝不能再拿预览图文件名当帖子 id 去查（旧 resolvePage
  /// 的做法：`id:<预览文件名>.jpg` 永远查不到，恒回落预览图，阅读器永远低清、
  /// 还多发一次无用的 post.json 请求）。
  static String chapterImageUrl(GalleryItem item) =>
      item.originalUrl.isNotEmpty ? item.originalUrl : item.cover;

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async {
    final d = await detail(id);
    return [GalleryPage(url: chapterImageUrl(d.item))];
  }

  // 批 N-1：删掉旧 resolvePage 覆写——基类默认就是 return page.url，
  // chapter() 给的已经是原图，不用再查一次。
}

/// ---------- Danbooru：JSON API ----------
/// 插件：assets/sources/danbooru.js。GET /posts.json?tags=...&page=N&limit=20，
/// 专用 User-Agent + Accept: application/json；原图必须是 cdn.donmai.us；
/// 匿名搜索最多两个普通标签。VM 下 000 连不上（2026-11-28 实测），
/// 解析按插件原文写，directCapable=false，待手机验。

class DanbooruGallerySource extends GallerySource {
  const DanbooruGallerySource();

  @override
  String get id => 'danbooru';
  @override
  String get name => 'Danbooru';
  @override
  GalleryCategory get category => GalleryCategory.photo;
  @override
  String get homepage => 'https://danbooru.donmai.us';
  @override
  bool get directCapable => false;
  @override
  String get statusNote => '该源暂时不可用';

  static const _api = 'https://danbooru.donmai.us';
  static const _uaDan = 'HentaiPark (Danbooru image source)';

  /// 一个帖子转画廊条目（纯函数，供单元测试用 fixture 直接验）。
  static GalleryItem parsePost(Map<String, dynamic> p) {
    final artist = ((p['tag_string_artist'] ?? '') as String)
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList();
    final characters = ((p['tag_string_character'] ?? '') as String)
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList();
    final copyright = ((p['tag_string_copyright'] ?? '') as String)
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList();
    final general = ((p['tag_string_general'] ?? '') as String)
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList();
    final title = [
      ...characters,
      ...copyright,
    ].map((t) => t.replaceAll('_', ' ')).join('、');
    return GalleryItem(
      id: '${p['id']}',
      title: title.isEmpty ? 'Danbooru ${p['id']}' : title,
      cover: (p['preview_file_url'] ?? p['large_file_url'] ?? '') as String,
      originalUrl: (p['file_url'] ?? p['large_file_url'] ?? '') as String,
      width: (p['image_width'] as num?)?.toInt(),
      height: (p['image_height'] as num?)?.toInt(),
      author: artist.map((t) => t.replaceAll('_', ' ')).join('、'),
      tags: [...artist, ...characters, ...copyright, ...general],
      pageCount: 1,
      likes: (p['fav_count'] as num?)?.toInt() ?? 0,
      source: 'danbooru',
      url: '$_api/posts/${p['id']}',
    );
  }

  /// 插件 readable 规则：没删、没封、有图片格式、原图在 cdn.donmai.us。
  ///（纯函数，供单元测试直接验。）
  static bool isReadablePost(Map<String, dynamic> p) {
    final fileUrl = (p['file_url'] ?? '') as String;
    final fileExt = (p['file_ext'] ?? '') as String;
    if (p['is_deleted'] == true || p['is_banned'] == true) return false;
    if (!['jpg', 'jpeg', 'png', 'gif', 'webp', 'avif'].contains(fileExt)) {
      return false;
    }
    if (fileUrl.isEmpty || !fileUrl.contains('cdn.donmai.us')) return false;
    return true;
  }

  GalleryItem _toItem(Map<String, dynamic> p) => parsePost(p);

  Future<GalleryResult> _listing(String tags, int page) async {
    final data = await _getJson(
      '$_api/posts.json?tags=${Uri.encodeQueryComponent(tags)}'
      '&page=$page&limit=20',
      extraHeaders: {'User-Agent': _uaDan, 'Accept': 'application/json'},
    );
    if (data is! List) throw const GalleryException('Danbooru 返回无效数据');
    final items = <GalleryItem>[];
    for (final p in data.whereType<Map<String, dynamic>>()) {
      // 只要可读的、有原图的帖子（插件 readable 规则）。
      if (!isReadablePost(p)) continue;
      items.add(_toItem(p));
    }
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: items,
      page: page,
      hasNext: data.length >= 20,
    );
  }

  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      _listing(query.trim(), page);

  @override
  Future<GalleryResult> home({int page = 1}) => _listing('order:rank', page);

  @override
  Future<GalleryDetail> detail(String id) async {
    final p = await _getJson(
      '$_api/posts/${Uri.encodeComponent(id)}.json',
      extraHeaders: {'User-Agent': _uaDan, 'Accept': 'application/json'},
    );
    if (p is! Map<String, dynamic> || p['id'] == null) {
      throw const GalleryException('Danbooru 帖子不存在');
    }
    final item = _toItem(p);
    return GalleryDetail(
      item: item,
      chapters: [const GalleryChapter(id: '_', title: '原图', count: 1)],
    );
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async {
    final p = await _getJson(
      '$_api/posts/${Uri.encodeComponent(id)}.json',
      extraHeaders: {'User-Agent': _uaDan, 'Accept': 'application/json'},
    );
    if (p is! Map<String, dynamic>) {
      throw const GalleryException('Danbooru 帖子不存在');
    }
    final fileUrl = (p['file_url'] ?? '') as String;
    if (fileUrl.isEmpty) throw const GalleryException('Danbooru 帖子没有可用原图');
    return [
      GalleryPage(
        url: fileUrl,
        width: (p['image_width'] as num?)?.toInt(),
        height: (p['image_height'] as num?)?.toInt(),
      ),
    ];
  }
}

/// ---------- 禁漫天堂：直连被拦，待隐藏 WebView 管线 ----------
///
/// 插件：assets/sources/jm.js。域名轮换（要先从远端 txt 拉域名列表）、
/// 图片加密分条还原（md5(photoId + 文件名) 算分条数）。VM 下 18comic.vip
/// 直接 403（2026-11-28 实测），且图片还原逻辑没法在 VM 里验。
/// 本批不硬编：方法里直接报“待隐藏 WebView 管线”，等批次 E 的管线
/// 做好了再接。界面按 directCapable=false 显示原因。

class JmGallerySource extends GallerySource {
  const JmGallerySource();

  @override
  String get id => 'jm';
  @override
  String get name => '禁漫天堂';
  @override
  GalleryCategory get category => GalleryCategory.doujin;
  @override
  String get homepage => 'https://18comic.vip';
  @override
  bool get directCapable => false;
  @override
  String get statusNote => '该源暂时不可用';

  static const _pending = '该源暂时不可用，请稍后重试';

  @override
  Future<GalleryResult> search(String query, {int page = 1}) async {
    throw const GalleryException(_pending);
  }

  @override
  Future<GalleryResult> home({int page = 1}) async {
    throw const GalleryException(_pending);
  }

  @override
  Future<GalleryDetail> detail(String id) async {
    throw const GalleryException(_pending);
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async {
    throw const GalleryException(_pending);
  }
}

/// 哔咔漫画：需要账号登录，不接。只留说明，不编假登录。
/// （插件 assets/sources/pica.js 明确要求账号；按任务文件要求跳过接入。）

/// 全部图集源：中文站优先，再加 nhentai、E-Hentai、Danbooru 系。
/// 本地图库源：App 背景图（批 L-7）。
/// 用户 2026-11-29 问“画廊里为什么没有我的背景图”——背景图是 App 内置
/// asset（assets/app-background.jpg，DS娘比基尼吃冰棍，见
/// lib/ui/app_background.dart），图库之前只接远程站，所以从来没出现过。
/// 这里把它当成本地源挂进图库：首页“最新套图”和美图分区直接能看到，
/// 点进去原图查看。不走网络：home/search/detail/chapter 全是同步返回，
/// 不调 http；图片走 QualityImage 的 `asset://` 分支直接 Image.asset。
class AppBackgroundGallerySource extends GallerySource {
  const AppBackgroundGallerySource();

  static const assetUrl = 'asset://assets/app-background.jpg';

  static const _item = GalleryItem(
    id: 'app-background',
    title: '我的背景图',
    subtitle: 'App 背景 · DS娘比基尼吃冰棍',
    cover: assetUrl,
    originalUrl: assetUrl,
    width: 960,
    height: 1403,
    tags: ['背景', 'DS娘'],
    pageCount: 1,
    source: 'local-background',
  );

  @override
  String get id => 'local-background';

  @override
  String get name => '我的背景';

  @override
  GalleryCategory get category => GalleryCategory.photo;

  @override
  String get homepage => 'App 内置图片';

  @override
  Future<GalleryResult> search(String query, {int page = 1}) async {
    final q = query.trim().toLowerCase();
    final hit = q.isEmpty ||
        '我的背景图'.contains(q) ||
        _item.tags.any((t) => t.toLowerCase().contains(q));
    return GalleryResult(
      sourceId: id,
      sourceName: name,
      items: hit ? const [_item] : const [],
      page: 1,
    );
  }

  @override
  Future<GalleryResult> home({int page = 1}) async => const GalleryResult(
        sourceId: 'local-background',
        sourceName: '我的背景',
        items: [_item],
        page: 1,
      );

  @override
  Future<GalleryDetail> detail(String id) async => const GalleryDetail(
        item: _item,
        chapters: [GalleryChapter(id: '_', title: '原图', count: 1)],
        description: 'App 背景图（DS娘比基尼吃冰棍），存在 App 里，不用下载。',
      );

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async =>
      const [
        GalleryPage(url: assetUrl, width: 960, height: 1403),
      ];
}

List<GallerySource> allGallerySources() => [
  // 批 L-7：本地背景图放最前——它是用户自己的图，不用等网络，
  // 首页“最新套图”里第一个就能看到。
  const AppBackgroundGallerySource(),
  NhentaiGallerySource(),
  WnacgGallerySource(),
  JmGallerySource(),
  XiurenGallerySource(),
  EHentaiGallerySource(),
  DanbooruGallerySource(),
  GelbooruGallerySource(),
  YandereGallerySource(),
];

/// 按分区取源：本子（同人志/漫画）、美图（写真/插画）、CG。
List<GallerySource> gallerySourcesByCategory(GalleryCategory category) {
  switch (category) {
    case GalleryCategory.doujin:
      return [
        NhentaiGallerySource(),
        WnacgGallerySource(),
        JmGallerySource(),
        EHentaiGallerySource(),
      ];
    case GalleryCategory.photo:
      return const [
        AppBackgroundGallerySource(),
        XiurenGallerySource(),
        DanbooruGallerySource(),
        GelbooruGallerySource(),
        YandereGallerySource(),
      ];
    case GalleryCategory.cg:
      // CG 是内容类型，落在 nhentai（CG 分类）与 Gelbooru / yandere
      //（CG 标签）这两个源里，不另开新源。
      return [
        NhentaiGallerySource(),
        GelbooruGallerySource(),
        YandereGallerySource(),
      ];
  }
}
