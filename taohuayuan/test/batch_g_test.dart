import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:taohuayuan/data/hentaihaven_api.dart';
import 'package:taohuayuan/data/iwara_api.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/services/home_sections.dart';
import 'package:taohuayuan/services/stream_resolver.dart';

/// 批 G-1 iwara（Hentai-Park iwara.js 0.0.6）。
///
/// 诚实说明：真 API 返回本机拿不到——2026-11-29 17:33 代理 curl
/// api.iwara.tv 回 403 Cloudflare（www.iwara.tv 同样 403）。
/// 下面 fixture 是按插件 item()/mediaList() 的字段用法拼的“插件形状”样本，
/// 不是实录的 API 返回；手机实测（home 出片、点开能播）才是最终验收。
http.Response reply(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status);

/// 插件 item() 形状的一条视频（id 8–32 位字母数字、file.id 必有）。
Map<String, dynamic> videoRow({
  String id = 'AbC12345',
  String title = '  Test MMD dance  ',
  String slug = 'test-mmd-dance',
  String? authorName = 'CreatorA',
  String authorUsername = 'creator_a',
  String fileId = 'file-uuid-1234',
  int duration = 187,
  String rating = 'ecchi',
}) => {
  'id': id,
  'title': title,
  'slug': slug,
  'user': {'name': authorName, 'username': authorUsername},
  'file': {'id': fileId, 'duration': duration},
  'rating': rating,
  'body': 'A nice dance.',
  'tags': [
    {'id': 'mmd'},
    {'id': 'dance'},
    {'id': ''},
  ],
};

void main() {
  group('G-1 iwara 签名（SHA-1，插件 mediaList 的拼法）', () {
    test('url 末段 + expires + 盐 → 固定 hex（python hashlib 核对过）', () {
      expect(
        IwaraApi.signatureHex(
          'https://cdn.iwara.tv/file/abc123/segment.mp4?expires=1799999999',
        ),
        '815c19d34c1c7f48efa178d4193d6dc5fcf3d3b1',
      );
      expect(
        IwaraApi.signatureHex(
          'https://cdn.iwara.tv/file/x/Source_1080p.mp4?expires=1700000000',
        ),
        '8ff69339879daf3d03647e422935e687949292e8',
      );
    });

    test('缺 expires 就报错，不拼一个错签名去试', () {
      expect(
        () => IwaraApi.signatureHex('https://cdn.iwara.tv/file/x/a.mp4'),
        throwsFormatException,
      );
    });
  });

  group('G-1 iwara 列表解析（插件 item() 的字段用法）', () {
    test('一条完整视频：id/标题/封面/作者/时长/页址/标签都对', () {
      final item = IwaraApi.parseItem(videoRow());
      expect(item, isNotNull);
      expect(item!.id, 'iwara-AbC12345');
      expect(item.title, 'Test MMD dance');
      expect(item.author, 'CreatorA');
      expect(
        item.poster,
        'https://files.iwara.tv/image/thumbnail/file-uuid-1234/thumbnail-00.jpg',
      );
      expect(item.pageUrl, 'https://www.iwara.tv/video/AbC12345/test-mmd-dance');
      expect(item.durationSec, 187);
      expect(item.keywords, ['mmd', 'dance']);
      expect(item.description, contains('rating:ecchi'));
      expect(item.coverAspect, 16 / 9);
    });

    test('作者没有 name 就用 username', () {
      final item = IwaraApi.parseItem(videoRow(authorName: null));
      expect(item!.author, 'creator_a');
    });

    test('不合格的条目直接丢掉，不进列表', () {
      expect(IwaraApi.parseItem(videoRow(id: 'abc')), isNull); // 太短
      expect(IwaraApi.parseItem(videoRow(id: 'AbC-12345')), isNull); // 含 -
      expect(IwaraApi.parseItem(videoRow(title: '   ')), isNull);
      expect(IwaraApi.parseItem(videoRow(fileId: '')), isNull);
    });

    test('列表：results 里好坏混着，好条全收、坏条跳过', () {
      final items = IwaraApi.parseListing({
        'results': [videoRow(), videoRow(id: 'bad'), videoRow(id: 'XyZ98765')],
      });
      expect(items.map((v) => v.id), ['iwara-AbC12345', 'iwara-XyZ98765']);
    });

    test('没有 results 就报格式错，不静默回空列表', () {
      expect(() => IwaraApi.parseListing({}), throwsFormatException);
    });
  });

  group('G-1 iwara 多清晰度解析（插件 mediaList/videos 的取法）', () {
    test('view/download/url 三处取址，http 的丢掉，按清晰度降序、首条 preferred', () {
      final rows = IwaraApi.parseMediaRows([
        {
          'src': {'view': 'https://cdn.example.com/720.mp4'},
          'name': 'Source 720p',
        },
        {
          'src': {'download': 'https://cdn.example.com/1080.mp4'},
          'name': 'Source 1080p',
        },
        {'url': 'https://cdn.example.com/orig.mp4', 'quality': 'Source'},
        {
          'src': {'view': 'http://insecure.example.com/480.mp4'},
          'name': 'Source 480p',
        },
        {'name': 'no url'},
      ]);
      expect(rows.map((r) => r.label), [
        'Source 1080p',
        'Source 720p',
        'Source',
      ]);
      expect(rows.map((r) => r.quality), [1080, 720, 0]);
      expect(rows.first.preferred, isTrue);
      expect(rows[1].preferred, isFalse);
    });
  });

  group('G-1 iwara 源（MockClient，不真发请求）', () {
    test('home() 走 /videos?sort=views，页码 1 起转 API 的 0 起', () async {
      String? path;
      Map<String, String>? query;
      final api = IwaraApi(
        client: MockClient((request) async {
          path = request.url.path;
          query = request.url.queryParameters;
          expect(request.headers['Referer'], IwaraApi.referer);
          return reply({
            'results': [videoRow(), videoRow(id: 'XyZ98765')],
          });
        }),
      );
      final source = IwaraSource(api: api);
      final result = await source.home(page: 2);
      expect(path, '/videos');
      expect(query, {'sort': 'views', 'page': '1', 'limit': '20'});
      expect(result.error, isNull);
      expect(result.items.map((v) => v.id), [
        'iwara-AbC12345',
        'iwara-XyZ98765',
      ]);
    });

    test('search() 走 /search?type=videos，词截到 100 字', () async {
      String? path;
      Map<String, String>? query;
      final api = IwaraApi(
        client: MockClient((request) async {
          path = request.url.path;
          query = request.url.queryParameters;
          return reply({'results': [videoRow()]});
        }),
      );
      final result = await IwaraSource(api: api).search('mmd dance');
      expect(path, '/search');
      expect(query?['type'], 'videos');
      expect(query?['query'], 'mmd dance');
      expect(result.items, hasLength(1));
    });

    test('403 就报“暂不可用”，不炸掉整页、不把 Cloudflare 页当 JSON 解', () async {
      final api = IwaraApi(
        client: MockClient(
          (request) async => http.Response('Just a moment...', 403),
        ),
      );
      final result = await IwaraSource(api: api).home();
      expect(result.items, isEmpty);
      expect(result.error, 'Iwara 暂不可用，请检查代理或在内置浏览器里打开');
    });

    test('detail() 抠作者；video() 带 X-Version 签名头取最高清晰度', () async {
      const fileUrl =
          'https://cdn.iwara.tv/file/abc123/segment.mp4?expires=1799999999';
      String? signedHeader;
      final api = IwaraApi(
        client: MockClient((request) async {
          if (request.url.host == IwaraApi.apiHost) {
            expect(request.url.path, '/video/AbC12345');
            return reply({
              ...videoRow(),
              'fileUrl': fileUrl,
            });
          }
          signedHeader = request.headers['X-Version'];
          return reply([
            {
              'src': {'view': 'https://cdn.example.com/720.mp4'},
              'name': 'Source 720p',
            },
            {
              'src': {'view': 'https://cdn.example.com/1080.mp4'},
              'name': 'Source 1080p',
            },
          ]);
        }),
      );
      final detail = await api.detail('AbC12345');
      expect(detail.author, 'CreatorA');
      final video = await api.video('AbC12345');
      expect(video.url, 'https://cdn.example.com/1080.mp4');
      expect(video.headers['Referer'], IwaraApi.referer);
      // 签名头必须是算出来的固定 hex，不能只断言“带了个头”。
      expect(
        signedHeader,
        '815c19d34c1c7f48efa178d4193d6dc5fcf3d3b1',
      );
    });

    test('detail 编号无效直接报错，不发请求', () async {
      final api = IwaraApi(
        client: MockClient((request) async => reply({})),
      );
      await expectLater(api.detail('bad'), throwsArgumentError);
    });
  });

  group('G-1 iwara 注册进 App', () {
    test('allSources 里有 iwara，isDomestic=false、requiresProxy=true', () {
      final source = allSources().where((s) => s.id == 'iwara').single;
      expect(source.name, 'Iwara');
      expect(source.isDomestic, isFalse);
      expect(source.requiresProxy, isTrue);
      expect(source.webHomeUrl, 'https://www.iwara.tv/');
    });

    test('3D 区名单里有 iwara', () {
      expect(homeSectionSources['3D区'], contains('iwara'));
    });
  });

  group('G-2 hentaihaven 列表解析（插件 item() 的字段用法）', () {
    Map<String, dynamic> havenRow({
      String slug = 'overflow-uncensored',
      String title = 'Overflow &amp; Friends',
      String thumb = '/uploads/2024/overflow.jpg',
    }) => {
      'slug': slug,
      'title': {'rendered': title},
      'meta': {'vraven_remote_thumbnail': thumb},
    };

    test('一条完整作品：slug/标题/封面/页址都对，标题实体解开', () {
      final item = HentaihavenApi.parseItem(havenRow());
      expect(item, isNotNull);
      expect(item!.id, 'overflow-uncensored');
      expect(item.title, 'Overflow & Friends');
      expect(
        item.poster,
        'https://img.hentaihaven.xxx/uploads/2024/overflow.jpg',
      );
      expect(item.pageUrl, 'https://hentaihaven.xxx/watch/overflow-uncensored/');
      expect(item.source, 'hentaihaven');
    });

    test('标题也可以是纯字符串；没有缩略图就不填封面', () {
      final item = HentaihavenApi.parseItem({
        'slug': 'plain-title',
        'title': 'Plain Title',
        'meta': {},
      });
      expect(item!.title, 'Plain Title');
      expect(item.poster, '');
    });

    test('不合格的条目直接丢掉', () {
      expect(HentaihavenApi.parseItem(havenRow(slug: 'Overflow')), isNull);
      expect(HentaihavenApi.parseItem(havenRow(slug: 'with_underscore')), isNull);
      expect(HentaihavenApi.parseItem(havenRow(title: '   ')), isNull);
      expect(HentaihavenApi.parseItem({'title': {'rendered': 'No slug'}}), isNull);
    });

    test('列表：data 里好坏混着，好条全收、坏条跳过', () {
      final items = HentaihavenApi.parseListing({
        'data': [
          havenRow(),
          havenRow(slug: 'Bad Slug'),
          havenRow(slug: 'second-work', title: 'Second'),
        ],
      });
      expect(items.map((v) => v.id), ['overflow-uncensored', 'second-work']);
    });

    test('没有 data 就报格式错，不静默回空列表', () {
      expect(() => HentaihavenApi.parseListing({}), throwsFormatException);
    });
  });

  group('G-2 hentaihaven 章节解析（详情页 episode-N 链接）', () {
    const detailHtml = '''
<html><body>
<a href="/watch/overflow-uncensored/episode-2/">Episode 2</a>
<a href="/watch/overflow-uncensored/episode-1/">Episode 1</a>
<a href="https://hentaihaven.xxx/watch/overflow-uncensored/episode-1/">Episode 1 again</a>
<a href="/watch/overflow-uncensored/episode-10/">Episode 10</a>
<a href="/watch/other-work/episode-5/">别家作品，不算</a>
</body></html>
''';

    test('按集号去重、数字升序，标题“第 N 集”，别家作品不算', () {
      final episodes = HentaihavenApi.parseEpisodes(
        detailHtml,
        'overflow-uncensored',
      );
      expect(episodes.map((e) => e.number), [1, 2, 10]);
      expect(episodes.map((e) => e.title), ['第 1 集', '第 2 集', '第 10 集']);
      expect(
        episodes.first.url,
        'https://hentaihaven.xxx/watch/overflow-uncensored/episode-1/',
      );
    });

    test('一集都没有返回空列表', () {
      expect(HentaihavenApi.parseEpisodes('<html></html>', 'no-ep'), isEmpty);
    });
  });

  group('G-2 hentaihaven HLS 解析（分集页 JSON-LD 的 VideoObject）', () {
    test('直给的 VideoObject.contentUrl，https + .m3u8 才收', () {
      const html = '''
<html><head><script type="application/ld+json">
{"@context":"https://schema.org","@type":"VideoObject","name":"EP1",
 "contentUrl":"https://cdn.hh1.example.com/hls/overflow-ep1.m3u8"}
</script></head></html>
''';
      expect(
        HentaihavenApi.parseHlsUrl(
          html,
          'https://hentaihaven.xxx/watch/overflow-uncensored/episode-1/',
        ),
        'https://cdn.hh1.example.com/hls/overflow-ep1.m3u8',
      );
    });

    test('@graph 里的 VideoObject 也找得到；mp4 跳过、m3u8 才收', () {
      const html = '''
<html><head><script type="application/ld+json">
{"@graph":[
 {"@type":"WebPage","name":"x"},
 {"@type":"VideoObject","contentUrl":"https://cdn.hh2.example.com/v.mp4"},
 {"@type":"VideoObject","contentUrl":"https://cdn.hh2.example.com/x/master.m3u8"}
]}
</script></head></html>
''';
      expect(
        HentaihavenApi.parseHlsUrl(
          html,
          'https://hentaihaven.xxx/watch/overflow-uncensored/episode-1/',
        ),
        'https://cdn.hh2.example.com/x/master.m3u8',
      );
    });

    test('相对地址按分集页补全；坏 JSON 的脚本跳过、好的照常', () {
      const html = '''
<html><head>
<script type="application/ld+json">{not json</script>
<script type="application/ld+json">
{"@type":"VideoObject","contentUrl":"/hls/ep1.m3u8"}
</script></head></html>
''';
      expect(
        HentaihavenApi.parseHlsUrl(
          html,
          'https://hentaihaven.xxx/watch/overflow-uncensored/episode-1/',
        ),
        'https://hentaihaven.xxx/hls/ep1.m3u8',
      );
    });

    test('没有 VideoObject / 没有 .m3u8 返回 null', () {
      expect(
        HentaihavenApi.parseHlsUrl(
          '<script type="application/ld+json">{"@type":"WebPage"}</script>',
          'https://hentaihaven.xxx/watch/x/episode-1/',
        ),
        isNull,
      );
      expect(HentaihavenApi.parseHlsUrl('<html></html>', 'https://x/'), isNull);
    });
  });

  group('G-2 hentaihaven 源（MockClient，不真发请求）', () {
    Map<String, dynamic> havenRow({
      String slug = 'overflow-uncensored',
      String title = 'Overflow',
    }) => {
      'slug': slug,
      'title': {'rendered': title},
      'meta': {'vraven_remote_thumbnail': 'u/overflow.jpg'},
    };

    test('home() 走 /api/manga/?trending_period=monthly，页码 1 起直接传', () async {
      Map<String, String>? query;
      final api = HentaihavenApi(
        client: MockClient((request) async {
          expect(request.url.path, '/api/manga/');
          query = request.url.queryParameters;
          expect(request.headers['Referer'], HentaihavenApi.referer);
          return reply({
            'data': [havenRow()],
          });
        }),
      );
      final result = await HentaihavenSource(api: api).home(page: 2);
      expect(query, {'trending_period': 'monthly', 'per_page': '20', 'page': '2'});
      expect(result.error, isNull);
      expect(result.items.map((v) => v.id), ['overflow-uncensored']);
    });

    test('search() 走 ?search=，词截到 100 字', () async {
      Map<String, String>? query;
      final api = HentaihavenApi(
        client: MockClient((request) async {
          query = request.url.queryParameters;
          return reply({'data': [havenRow()]});
        }),
      );
      final result = await HentaihavenSource(api: api).search('overflow');
      expect(query?['search'], 'overflow');
      expect(query?['per_page'], '20');
      expect(result.items, hasLength(1));
    });

    test('403 就报“暂不可用”，不炸掉整页', () async {
      final api = HentaihavenApi(
        client: MockClient(
          (request) async => http.Response('Just a moment...', 403),
        ),
      );
      final result = await HentaihavenSource(api: api).home();
      expect(result.items, isEmpty);
      expect(
        result.error,
        'HentaiHaven 暂不可用，请检查代理或在内置浏览器里打开',
      );
    });

    test('video() 默认播第 1 集：详情页抠分集 → 分集页 JSON-LD 拿 HLS，Referer 带上', () async {
      const watchHtml = '''
<html><body>
<a href="/watch/overflow-uncensored/episode-2/">2</a>
<a href="/watch/overflow-uncensored/episode-1/">1</a>
</body></html>
''';
      const ep1Html = '''
<html><head><script type="application/ld+json">
{"@type":"VideoObject","contentUrl":"https://cdn.hh1.example.com/hls/ep1.m3u8"}
</script></head></html>
''';
      String? episodeFetched;
      String? referer;
      final api = HentaihavenApi(
        client: MockClient((request) async {
          if (request.url.path.endsWith('/episode-1/')) {
            episodeFetched = request.url.toString();
            referer = request.headers['Referer'];
            return http.Response(ep1Html, 200);
          }
          return http.Response(watchHtml, 200);
        }),
      );
      final video = await api.video('overflow-uncensored');
      expect(video.url, 'https://cdn.hh1.example.com/hls/ep1.m3u8');
      expect(
        episodeFetched,
        'https://hentaihaven.xxx/watch/overflow-uncensored/episode-1/',
      );
      expect(video.headers['Referer'], episodeFetched);
      expect(referer, HentaihavenApi.referer);
    });

    test('video() 指定第 2 集就取第 2 集；没分集 / 没 HLS 就报错', () async {
      const watchHtml = '''
<html><body>
<a href="/watch/overflow-uncensored/episode-2/">2</a>
<a href="/watch/overflow-uncensored/episode-1/">1</a>
</body></html>
''';
      const ep2Html = '''
<html><head><script type="application/ld+json">
{"@type":"VideoObject","contentUrl":"https://cdn.hh1.example.com/hls/ep2.m3u8"}
</script></head></html>
''';
      final api = HentaihavenApi(
        client: MockClient((request) async {
          if (request.url.path.endsWith('/episode-2/')) {
            return http.Response(ep2Html, 200);
          }
          return http.Response(watchHtml, 200);
        }),
      );
      final video = await api.video('overflow-uncensored', episodeNumber: 2);
      expect(video.url, 'https://cdn.hh1.example.com/hls/ep2.m3u8');
      await expectLater(
        api.video('overflow-uncensored', episodeNumber: 9),
        throwsStateError,
      );
      final noHls = HentaihavenApi(
        client: MockClient((request) async {
          if (request.url.path.endsWith('/episode-1/')) {
            return http.Response('<html></html>', 200);
          }
          return http.Response(watchHtml, 200);
        }),
      );
      await expectLater(noHls.video('overflow-uncensored'), throwsStateError);
    });

    test('作品编号无效直接报错，不发请求', () async {
      final api = HentaihavenApi(
        client: MockClient((request) async => reply({})),
      );
      await expectLater(api.episodes('Bad_Slug'), throwsArgumentError);
    });
  });

  group('G-2 hentaihaven 注册进 App', () {
    test('allSources 里有 hentaihaven，isDomestic=false、requiresProxy=true', () {
      final source = allSources().where((s) => s.id == 'hentaihaven').single;
      expect(source.name, 'HentaiHaven');
      expect(source.isDomestic, isFalse);
      expect(source.requiresProxy, isTrue);
      expect(source.webHomeUrl, 'https://hentaihaven.xxx/');
    });

    test('3D 区名单里有 hentaihaven', () {
      expect(homeSectionSources['3D区'], contains('hentaihaven'));
    });
  });
  group('G-3 xvideos 卡片解析（thumb-block，2026-11-29 /best 实录）', () {
    // 首条是 2026-11-29 代理 curl /best 拉到的真实 thumb-block，逐字照录
    //（只截到块尾，不含下一块）；第二条是合成的边界样本（没作者、没画质标记）。
    const realBlock = r'''<div id="video-thumb-omeakuv3672" class="thumb-block video" data-video='{"id":"omeakuv3672","isChannel":true,"picIdCdn":21,"isInCasting":false,"isSfwContent":false,"sfwThumbUrl":"https:\/\/thumb-cdn77.xvideos-cdn.com\/489094df-bbdc-41e9-83dd-e23cc53a0aef\/6\/xv_1_t.jpg","sfwThumbUrlAvif":"https:\/\/thumb-cdn77.xvideos-cdn.com\/489094df-bbdc-41e9-83dd-e23cc53a0aef\/6\/xv_1_t.avif","mozaiqueListing":"https:\/\/thumb-cdn77.xvideos-cdn.com\/489094df-bbdc-41e9-83dd-e23cc53a0aef\/6\/mozaique_listing.jpg","previewVideo":"https:\/\/thumb-cdn77.xvideos-cdn.com\/489094df-bbdc-41e9-83dd-e23cc53a0aef\/6\/preview.mp4"}'><div class="thumb"><a class="thumb-link" href="/video.omeakuv3672/alone_with_perfect_stepmom_on_vacation_-_mckenzi_blake_-_luke_cooper" aria-label="Video"><picture><source
			data-srcset="https://thumb-cdn77.xvideos-cdn.com/489094df-bbdc-41e9-83dd-e23cc53a0aef/6/xv_1_t.avif"
			type="image/avif"
					><source
			data-srcset="https://thumb-cdn77.xvideos-cdn.com/489094df-bbdc-41e9-83dd-e23cc53a0aef/6/xv_1_t.jpg"
			type="image/jpeg"
					><img
		src="https://assets-cdn77.xvideos-cdn.com/v4/assets/common/img/blank.gif"		data-src="https://thumb-cdn77.xvideos-cdn.com/489094df-bbdc-41e9-83dd-e23cc53a0aef/6/xv_1_t.jpg"		alt="Alone With Perfect Stepmom On Vacation - Mckenzi Blake - Luke Cooper"
											></picture><script>thl("omeakuv3672",0);</script></a><div class="thumb-overlay"><span class="top-right"><span class="video-cc-mark">CC</span><span class="video-hd-mark">1080p</span></span></div></div><div class="thumb-under"><div class="title" title="Alone With Perfect Stepmom On Vacation - Mckenzi Blake - Luke Cooper"><a href="/video.omeakuv3672/alone_with_perfect_stepmom_on_vacation_-_mckenzi_blake_-_luke_cooper" target="_blank">Alone With Perfect Stepmom On Vacation - Mckenzi Blake - Luke Cooper</a></div><div class="video-metadata"><a class="name" href="/reallukecooper">Lukecooperx</a><span class="sep">-</span><span class="views-count">4.9M</span><span class="views-text">Views</span><span class="sep">-</span><span class="duration-container"><span class="duration">20 min</span></span></div></div></div>''';
    const secondBlock = '''
<div id="video-thumb-omfimbo28e9" class="thumb-block video"><div class="thumb"><a class="thumb-link" href="/video.omfimbo28e9/second_sample_video"><picture><img src="https://assets-cdn77.xvideos-cdn.com/v4/assets/common/img/blank.gif" data-src="https://thumb-cdn77.xvideos-cdn.com/aaa/6/xv_1_t.jpg" alt="Second Sample Video"></picture></a></div><div class="thumb-under"><div class="title" title="Second Sample Video"><a href="/video.omfimbo28e9/second_sample_video">Second Sample Video</a></div><div class="video-metadata"><span class="views-count">1.2K</span><span class="duration-container"><span class="duration">5 min</span></span></div></div></div>
''';

    test('实录首条：标题/封面/时长/播放量/作者/画质全对，封面是 data-src 不是 blank.gif', () {
      final items = XvideosSource.parseCards(
        realBlock,
        'https://www.xvideos.com',
      );
      expect(items, hasLength(1));
      final v = items.single;
      expect(v.id, 'xvideos-xvideos:omeakuv3672');
      expect(
        v.title,
        'Alone With Perfect Stepmom On Vacation - Mckenzi Blake - Luke Cooper',
      );
      expect(
        v.poster,
        'https://thumb-cdn77.xvideos-cdn.com/489094df-bbdc-41e9-83dd-e23cc53a0aef/6/xv_1_t.jpg',
      );
      expect(v.poster, isNot(contains('blank.gif')));
      expect(v.durationSec, 1200);
      expect(v.views, 4900000);
      expect(v.author, 'Lukecooperx');
      expect(v.resolution, '1080p');
      expect(
        v.pageUrl,
        'https://www.xvideos.com/video.omeakuv3672/alone_with_perfect_stepmom_on_vacation_-_mckenzi_blake_-_luke_cooper',
      );
    });

    test('第二条：没作者没画质也收，播放量 1.2K=1200、时长 5 min=300 秒', () {
      final items = XvideosSource.parseCards(
        secondBlock,
        'https://www.xvideos.com',
      );
      expect(items, hasLength(1));
      final v = items.single;
      expect(v.id, 'xvideos-xvideos:omfimbo28e9');
      expect(v.title, 'Second Sample Video');
      expect(v.author, '');
      expect(v.resolution, '');
      expect(v.views, 1200);
      expect(v.durationSec, 300);
    });

    test('同 code 重复只留一条；/videos-i-like 这种导航链接不算', () {
      const dup = '''
<div id="video-thumb-omeakuv3672" class="thumb-block video"><div class="thumb"><a href="/video.omeakuv3672/other_slug">x</a></div><div class="thumb-under"><div class="title" title="Dup Title"><a href="/video.omeakuv3672/other_slug">Dup Title</a></div></div></div>
<div id="video-thumb-nav" class="thumb-block"><div class="thumb"><a href="/videos-i-like">My videos</a></div></div>
''';
      final items = XvideosSource.parseCards(
        '$realBlock$dup',
        'https://www.xvideos.com',
      );
      expect(items.map((v) => v.id), ['xvideos-xvideos:omeakuv3672']);
    });

    test('播放量文本：4.9M / 123K / 1,234 / 空 都转对', () {
      expect(XvideosSource.parseViews('4.9M'), 4900000);
      expect(XvideosSource.parseViews('123K'), 123000);
      expect(XvideosSource.parseViews('1,234'), 1234);
      expect(XvideosSource.parseViews('12.5K'), 12500);
      expect(XvideosSource.parseViews(''), 0);
      expect(XvideosSource.parseViews('0'), 0);
    });
  });

  group('G-3 xvideos /best 分页（2026-11-29 实录分页链接）', () {
    const pagination = r'''<div class="pagination ">
<a class="current" href="" data-page="0">1</a>
<a class="can_hide" href="/best/2026-10/1" data-page="1">2</a>
<a class="can_hide" href="/best/2026-10/2" data-page="2">3</a>
<a class="can_hide" href="/best/2026-10/3" data-page="3">4</a>
<a class="can_hide" href="/best/2026-10/4" data-page="4">5</a>
<a class="can_hide" href="/best/2026-10/5" data-page="5">6</a>
<a class="can_hide" href="/best/2026-10/6" data-page="6">7</a>
<a class="can_hide" href="/best/2026-10/7" data-page="7">8</a>
<a class="can_hide" href="/best/2026-10/8" data-page="8">9</a>
<a class="can_hide" href="/best/2026-10/9" data-page="9">10</a>
<a class="can_hide" href="/best/2026-10/10" data-page="10">11</a>
<a class="can_hide" href="/best/2026-10/11" data-page="11">12</a>
<a class="can_hide" href="/best/2026-10/12" data-page="12">13</a>
<a class="can_hide" href="/best/2026-10/13" data-page="13">14</a>
<a class="can_hide" href="/best/2026-10/14" data-page="14">15</a>
<a class="can_hide" href="/best/2026-10/15" data-page="15">16</a>
<a class="can_hide" href="/best/2026-10/16" data-page="16">17</a>
<div class="ellipsis">...</div>
<a href="/best/2026-10/111" data-page="111">112</a>
<a href="/best/2026-10/1" class="dir next">Next</a>
</div>''';

    test('页 2 跟 data-page=1 的链接走 /best/2026-10/1；页 1 就是 /best', () {
      expect(
        XvideosSource.parseBestCursor(pagination, 2),
        'https://www.xvideos.com/best/2026-10/1',
      );
      expect(
        XvideosSource.parseBestCursor(pagination, 1),
        'https://www.xvideos.com/best',
      );
    });

    test('没有对应分页链接返回 null，不编地址', () {
      expect(XvideosSource.parseBestCursor(pagination, 99), isNull);
      expect(XvideosSource.parseBestCursor('<html></html>', 2), isNull);
    });
  });

  group('G-3 xvideos 源（MockClient，不真发请求）', () {
    const realBlock = r'''<div id="video-thumb-omeakuv3672" class="thumb-block video" data-video='{"id":"omeakuv3672","isChannel":true,"picIdCdn":21,"isInCasting":false,"isSfwContent":false,"sfwThumbUrl":"https:\/\/thumb-cdn77.xvideos-cdn.com\/489094df-bbdc-41e9-83dd-e23cc53a0aef\/6\/xv_1_t.jpg","sfwThumbUrlAvif":"https:\/\/thumb-cdn77.xvideos-cdn.com\/489094df-bbdc-41e9-83dd-e23cc53a0aef\/6\/xv_1_t.avif","mozaiqueListing":"https:\/\/thumb-cdn77.xvideos-cdn.com\/489094df-bbdc-41e9-83dd-e23cc53a0aef\/6\/mozaique_listing.jpg","previewVideo":"https:\/\/thumb-cdn77.xvideos-cdn.com\/489094df-bbdc-41e9-83dd-e23cc53a0aef\/6\/preview.mp4"}'><div class="thumb"><a class="thumb-link" href="/video.omeakuv3672/alone_with_perfect_stepmom_on_vacation_-_mckenzi_blake_-_luke_cooper" aria-label="Video"><picture><source
			data-srcset="https://thumb-cdn77.xvideos-cdn.com/489094df-bbdc-41e9-83dd-e23cc53a0aef/6/xv_1_t.avif"
			type="image/avif"
					><source
			data-srcset="https://thumb-cdn77.xvideos-cdn.com/489094df-bbdc-41e9-83dd-e23cc53a0aef/6/xv_1_t.jpg"
			type="image/jpeg"
					><img
		src="https://assets-cdn77.xvideos-cdn.com/v4/assets/common/img/blank.gif"		data-src="https://thumb-cdn77.xvideos-cdn.com/489094df-bbdc-41e9-83dd-e23cc53a0aef/6/xv_1_t.jpg"		alt="Alone With Perfect Stepmom On Vacation - Mckenzi Blake - Luke Cooper"
											></picture><script>thl("omeakuv3672",0);</script></a><div class="thumb-overlay"><span class="top-right"><span class="video-cc-mark">CC</span><span class="video-hd-mark">1080p</span></span></div></div><div class="thumb-under"><div class="title" title="Alone With Perfect Stepmom On Vacation - Mckenzi Blake - Luke Cooper"><a href="/video.omeakuv3672/alone_with_perfect_stepmom_on_vacation_-_mckenzi_blake_-_luke_cooper" target="_blank">Alone With Perfect Stepmom On Vacation - Mckenzi Blake - Luke Cooper</a></div><div class="video-metadata"><a class="name" href="/reallukecooper">Lukecooperx</a><span class="sep">-</span><span class="views-count">4.9M</span><span class="views-text">Views</span><span class="sep">-</span><span class="duration-container"><span class="duration">20 min</span></span></div></div></div>''';
    const pagination = r'''<div class="pagination ">
<a class="current" href="" data-page="0">1</a>
<a class="can_hide" href="/best/2026-10/1" data-page="1">2</a>
<a class="can_hide" href="/best/2026-10/2" data-page="2">3</a>
<a class="can_hide" href="/best/2026-10/3" data-page="3">4</a>
<a class="can_hide" href="/best/2026-10/4" data-page="4">5</a>
<a class="can_hide" href="/best/2026-10/5" data-page="5">6</a>
<a class="can_hide" href="/best/2026-10/6" data-page="6">7</a>
<a class="can_hide" href="/best/2026-10/7" data-page="7">8</a>
<a class="can_hide" href="/best/2026-10/8" data-page="8">9</a>
<a class="can_hide" href="/best/2026-10/9" data-page="9">10</a>
<a class="can_hide" href="/best/2026-10/10" data-page="10">11</a>
<a class="can_hide" href="/best/2026-10/11" data-page="11">12</a>
<a class="can_hide" href="/best/2026-10/12" data-page="12">13</a>
<a class="can_hide" href="/best/2026-10/13" data-page="13">14</a>
<a class="can_hide" href="/best/2026-10/14" data-page="14">15</a>
<a class="can_hide" href="/best/2026-10/15" data-page="15">16</a>
<a class="can_hide" href="/best/2026-10/16" data-page="16">17</a>
<div class="ellipsis">...</div>
<a href="/best/2026-10/111" data-page="111">112</a>
<a href="/best/2026-10/1" class="dir next">Next</a>
</div>''';

    test('home() 页 1 拉 /best 就出片', () async {
      final api = XvideosSource(
        client: MockClient((request) async {
          expect(request.url.path, '/best');
          return http.Response(realBlock, 200);
        }),
      );
      final result = await api.home();
      expect(result.error, isNull);
      expect(result.items.map((v) => v.id), ['xvideos-xvideos:omeakuv3672']);
    });

    test('home() 页 2 先拉 /best 拿分页链接，再跟去 /best/2026-10/1', () async {
      final seen = <String>[];
      final api = XvideosSource(
        client: MockClient((request) async {
          seen.add(request.url.toString());
          if (request.url.path == '/best') {
            return http.Response(pagination, 200);
          }
          expect(request.url.path, '/best/2026-10/1');
          return http.Response(realBlock, 200);
        }),
      );
      final result = await api.home(page: 2);
      expect(result.items, hasLength(1));
      expect(seen, [
        'https://www.xvideos.com/best',
        'https://www.xvideos.com/best/2026-10/1',
      ]);
    });

    test('search() 前 3 页串行取，空页就停；403 报“暂不可用”', () async {
      final pages = <int>[];
      final api = XvideosSource(
        client: MockClient((request) async {
          final p = int.parse(request.url.queryParameters['p']!);
          pages.add(p);
          expect(request.url.queryParameters['k'], 'foot');
          if (p == 1) return http.Response(realBlock, 200);
          return http.Response('<html></html>', 200);
        }),
      );
      final result = await api.search('foot');
      expect(result.items, hasLength(1));
      expect(pages, [1, 2]);

      final blocked = XvideosSource(
        client: MockClient(
          (request) async => http.Response('Forbidden', 403),
        ),
      );
      final failed = await blocked.searchPage('foot', 1);
      expect(failed.items, isEmpty);
      expect(
        failed.error,
        'XVideos 暂不可用，请检查代理或在内置浏览器里打开',
      );
    });
  });

  group('G-3 xvideos 注册进 App', () {
    test('allSources 里是独立 XvideosSource，requiresProxy=true、isDomestic=false', () {
      final source = allSources().where((s) => s.id == 'xvideos').single;
      expect(source, isA<XvideosSource>());
      expect(source.name, 'XVideos');
      expect(source.isDomestic, isFalse);
      expect(source.requiresProxy, isTrue);
      expect(source.webHomeUrl, 'https://www.xvideos.com/');
      expect(source.webSearchUrl('foot'), 'https://www.xvideos.com/?k=foot');
    });
  });

  group('G-4 pornhub 卡片解析（li[data-video-vkey]，2026-11-29 /recommended 实录）', () {
    // 首条是 2026-11-29 代理 curl /recommended 拉到的真实卡片，逐字照录；
    // 第二条是合成的另一种布局样本（videoDetailBlock + 图标+var 播放量 +
    // bgShadeEffect duration）；第三条是无标题的坏卡。
    const realCard = r'''<li class="pcVideoListItem js-pop videoblock videoBox  "
                                    id="v493055065"
                data-video-id="493055065"
        data-video-type="1"
        data-video-vkey="6ad4130cbbf8e"
        data-id="493055065"
        data-segment="straight"
        data-entrycode="VidPg-premVid"
        tabindex="0"
        data-video-segment="1"
        data-action="index"
    >
        
        <div class="wrap flexibleHeight ">
                            <div class="phimage"
                                                        >
                                                                <div class="preloadLine"></div>
                                                                                    <a   href="/view_video.php?viewkey=6ad4130cbbf8e" title="BLACKED Blonde beauty Emma loves black men"                                 class=" fade fadeUp videoPreviewBg linkVideoThumb js-linkVideoThumb img"
                                data-related-url="/api/v1/video/ajax_related_video?vkey=6ad4130cbbf8e"
                                                    >
                                                                                                                                                <img
                                        src="https://pix-fl.phncdn.com/c6541/videos/202610/18/66199535/original/01a152f5-ee3c-7eee-b97f-bf7b832bdcc9.jpg/plain/rs:fit:320:180?hdnea=st=1795946302~exp=1796032702~hdl=-1~hmac=3410b7a7cc2c4f3096afef44377377a9d03c7f40"
                                        alt="BLACKED Blonde beauty Emma loves black men"
                                        data-pix=""                                        loading="lazy"
                                                                                                                data-image="https://pix-fl.phncdn.com/c6541/videos/202610/18/66199535/original/01a152f5-ee3c-7eee-b97f-bf7b832bdcc9.jpg/plain/rs:fit:320:180?hdnea=st=1795946302~exp=1796032702~hdl=-1~hmac=3410b7a7cc2c4f3096afef44377377a9d03c7f40"
                                                                                                                data-mediabook="https://kw.phncdn.com/c6541/videos/202610/18/66199535/360P_360K_66199535_fb.mp4?hdnea=st=1795946320~exp=1795949920~hdl=-1~hmac=5bdff158723fb5b285dedd1200953c521bec26cd"
                                                                            class="js-menuSwap js-pop js-videoThumb js-videoThumbFlip thumb js-videoPreview"
                                        width="320" height="180"
                                     class="rotating" data-video-id="493055065" data-thumbs="16" data-path="/c6541/videos/202610/18/66199535/original/01a152f5-ee3c-7eee-b97f-bf7b832bdcc9.jpg/plain/rs:fit:240:180{index}.jpg"                                        title="BLACKED Blonde beauty Emma loves black men" />
                                                                                                                                                                        <div class="marker-overlays js-noFade">
                                <var class="duration">15:31</var>
                                                                                                                                                                                                                            </div>
                        </a>
                </div>
                                                                            <div class="add-to-playlist-icon display-none" tabindex="0">
                        <button type="button" data-title="Add to a Playlist" class="tooltipTrig open-playlist-link playlist-trigger" onclick="return false;" data-video-id="493055065" data-vtype="1">
                            <span class="nf-sprite-icons"></span>
                        </button>
                    </div>
                                                        <div class="thumbnail-info-wrapper clearfix">
                    <div class="thumbnail-info">
                        <span class="title">
                                                                                                <a href="/view_video.php?viewkey=6ad4130cbbf8e" title="BLACKED Blonde beauty Emma loves black men" class="gtm-event-thumb-click"                                                                                 >
                                        BLACKED Blonde beauty Emma loves black men                                    </a>
                                                                                    </span>
                                                    <div class="videoUploaderBlock clearfix">
                                <div class="usernameWrap">
                                    
                                                                                                                        <a href="/channels/blacked" class="bolded " >Blacked</a>
                                                                                                            </div>
                                <span class="bg-channel-badge producer-icon userBadges spriteUi tooltipTrig channel-icon main-sprite searchPageIcon" data-title="Content Partner"></span><span class="trophyChannel trophyPornStar bg-trophy-channel tooltipTrig award-icon userBadges spriteUi bg-sprite-icons-profile" data-title="Pornhub Awards Winner"></span>                            </div>
                                                <div class="videoDetailsBlock">
                                                            <div>
                                                                        <span class="views"><var>204K</var> views</span>
                                                                                                    </div>
                                                                                            
                                                        <var class="added">56 years ago</var>
                        </div>

                                            </div>
                                    </div>
                                </div>

            </li>''';
    const altCard = '''
<li class="pcVideoListItem" data-video-vkey="6ae55723d0d0a" data-video-id="493699885">
<div class="wrap"><div class="phimage"><a href="/view_video.php?viewkey=6ae55723d0d0a" title="ourdream | Big Tits Brunette Receptionist Sneaks Into His Room for Rough Sex"><img src="https://pix-fl.phncdn.com/c6541/videos/202610/18/66199535/original/abc.jpg" alt="ourdream | Big Tits Brunette Receptionist Sneaks Into His Room for Rough Sex"></a><div class="marker-overlays js-noFade"><var class="bgShadeEffect duration tooltipTrig" data-title="Video Duration">8:19</var></div></div>
<div class="thumbnail-info-wrapper"><div class="thumbnail-info"><span class="title"><a href="/view_video.php?viewkey=6ae55723d0d0a">ourdream | Big Tits Brunette Receptionist Sneaks Into His Room for Rough Sex</a></span>
<div class="videoUploaderBlock"><div class="usernameWrap"><a href="/users/ourdream">ourdream</a></div></div>
<div class="videoDetailBlock"><span class="views"><i class="ph-icon-view-on tooltipTrig" data-title="Total Views"></i><var>3.5M</var></span><var class="added">3 weeks ago</var></div>
</div></div></li>
''';
    const junkCard = '''
<li data-video-vkey="6ab0000000000"><div class="wrap"><a href="/view_video.php?viewkey=6ab0000000000"><img src="https://pix-fl.phncdn.com/x.jpg"></a></div></li>
''';

    test('实录首条：标题/封面/时长/播放量/作者全对', () {
      final items = PornhubSource.parseCards(
        realCard,
        'https://www.pornhub.com',
      );
      expect(items, hasLength(1));
      final v = items.single;
      expect(v.id, 'pornhub-6ad4130cbbf8e');
      expect(v.title, 'BLACKED Blonde beauty Emma loves black men');
      expect(v.poster, startsWith('https://pix-fl.phncdn.com/'));
      expect(v.poster, contains('rs:fit:320:180'));
      expect(v.durationSec, 931);
      expect(v.views, 204000);
      expect(v.author, 'Blacked');
      expect(
        v.pageUrl,
        'https://www.pornhub.com/view_video.php?viewkey=6ad4130cbbf8e',
      );
    });

    test('另一种布局：bgShadeEffect 时长 + 图标+var 播放量也认得出', () {
      final items = PornhubSource.parseCards(
        altCard,
        'https://www.pornhub.com',
      );
      expect(items, hasLength(1));
      final v = items.single;
      expect(v.id, 'pornhub-6ae55723d0d0a');
      expect(
        v.title,
        'ourdream | Big Tits Brunette Receptionist Sneaks Into His Room for Rough Sex',
      );
      expect(v.durationSec, 499);
      expect(v.views, 3500000);
      expect(v.author, 'ourdream');
    });

    test('同 viewkey 重复只留一条；没标题的坏卡直接丢', () {
      final items = PornhubSource.parseCards(
        '$realCard$realCard$junkCard',
        'https://www.pornhub.com',
      );
      expect(items.map((v) => v.id), ['pornhub-6ad4130cbbf8e']);
    });
  });

  group('G-4 pornhub 播放数据解析（2026-11-29 详情页 + get_media 实录）', () {
    // mediaDefinitions 是详情页 flashvars 里的 5 条数组原文（get_media 的
    // s= 会话 token 已截掉）；get_media 数组是带详情页 Cookie 调回来的
    // 4 档 mp4（videoUrl 截掉了 ? 后面的签名参数）。
    const mediaDefinitionsJson = r'''[{"group": 1, "height": 1080, "width": 1920, "defaultQuality": false, "format": "hls", "videoUrl": "https://ev-h.phncdn.com/hls/c6541/videos/202610/18/66199535/1080P_4000K_66199535.mp4/master.m3u8?validfrom=1795943353&validto=1795950553&ipa=1&hdl=-1&hash=%2B7QDYa3fX9MQ%2Byc0wgGuLRv72qA%3D", "quality": "1080", "segmentFormats": {"audio": "ts_aac", "video": "mpeg2_ts"}}, {"group": 1, "height": 240, "width": 426, "defaultQuality": false, "format": "hls", "videoUrl": "https://ev-h.phncdn.com/hls/c6541/videos/202610/18/66199535/240P_1000K_66199535.mp4/master.m3u8?validfrom=1795943353&validto=1795950553&ipa=1&hdl=-1&hash=zJi9ZXyjPDl7l8IXvSgtrQLSZX4%3D", "quality": "240", "segmentFormats": {"audio": "ts_aac", "video": "mpeg2_ts"}}, {"group": 1, "height": 480, "width": 852, "defaultQuality": false, "format": "hls", "videoUrl": "https://ev-h.phncdn.com/hls/c6541/videos/202610/18/66199535/480P_2000K_66199535.mp4/master.m3u8?validfrom=1795943353&validto=1795950553&ipa=1&hdl=-1&hash=GLF9IO17aCjErT101JReXu32j8w%3D", "quality": "480", "segmentFormats": {"audio": "ts_aac", "video": "mpeg2_ts"}}, {"group": 1, "height": 720, "width": 1280, "defaultQuality": true, "format": "hls", "videoUrl": "https://ev-h.phncdn.com/hls/c6541/videos/202610/18/66199535/720P_4000K_66199535.mp4/master.m3u8?validfrom=1795943353&validto=1795950553&ipa=1&hdl=-1&hash=Q4tINcgL9lQtpT1BgEFjCWYk%2Fuw%3D", "quality": "720", "segmentFormats": {"audio": "ts_aac", "video": "mpeg2_ts"}}, {"group": 1, "height": 2160, "width": 3840, "defaultQuality": false, "format": "mp4", "videoUrl": "https://www.pornhub.com/video/get_media?s=eyJrIjoiMjZkOTI2NT…TOKEN_TRUNCATED…", "quality": [], "remote": true}]''';
    const getMediaJson = r'''[{"quality": "240", "format": "mp4", "videoUrl": "https://ev.phncdn.com/c6541/videos/202610/18/66199535/240P_1000K_66199535.mp4"}, {"quality": "480", "format": "mp4", "videoUrl": "https://ev.phncdn.com/c6541/videos/202610/18/66199535/480P_2000K_66199535.mp4"}, {"quality": "720", "format": "mp4", "videoUrl": "https://ev.phncdn.com/c6541/videos/202610/18/66199535/720P_4000K_66199535.mp4"}, {"quality": "1080", "format": "mp4", "videoUrl": "https://ev.phncdn.com/c6541/videos/202610/18/66199535/1080P_4000K_66199535.mp4"}]''';

    test('mediaDefinitions：4 档 HLS + 1 条 get_media 接口地址', () {
      final defs = StreamResolver.parsePornhubMediaDefinitions(
        '<script>var flashvars_12345 = {"mediaDefinitions": $mediaDefinitionsJson};</script>',
      );
      expect(defs, hasLength(5));
      expect(defs.where((e) => e.format == 'hls').map((e) => e.quality),
          ['1080', '240', '480', '720']);
      final mp4 = defs.where((e) => e.format == 'mp4').single;
      expect(mp4.url, startsWith('https://www.pornhub.com/video/get_media?s='));
    });

    test('get_media：4 档 mp4，240/480/720/1080，地址都是 .mp4', () {
      final got = StreamResolver.parsePornhubGetMedia(getMediaJson);
      expect(got.map((e) => e.quality), ['240', '480', '720', '1080']);
      expect(got.every((e) => e.url.endsWith('.mp4')), isTrue);
      expect(got.last.url, contains('/1080P_4000K_'));
    });

    test('没 JSON / 坏 JSON 返回空，不炸', () {
      expect(StreamResolver.parsePornhubMediaDefinitions('<html></html>'),
          isEmpty);
      expect(StreamResolver.parsePornhubGetMedia('not json'), isEmpty);
      expect(StreamResolver.parsePornhubGetMedia('[]'), isEmpty);
    });
  });

  group('G-4 pornhub 源（MockClient，不真发请求）', () {
    const realCard = r'''<li class="pcVideoListItem js-pop videoblock videoBox  "
                                    id="v493055065"
                data-video-id="493055065"
        data-video-type="1"
        data-video-vkey="6ad4130cbbf8e"
        data-id="493055065"
        data-segment="straight"
        data-entrycode="VidPg-premVid"
        tabindex="0"
        data-video-segment="1"
        data-action="index"
    >
        
        <div class="wrap flexibleHeight ">
                            <div class="phimage"
                                                        >
                                                                <div class="preloadLine"></div>
                                                                                    <a   href="/view_video.php?viewkey=6ad4130cbbf8e" title="BLACKED Blonde beauty Emma loves black men"                                 class=" fade fadeUp videoPreviewBg linkVideoThumb js-linkVideoThumb img"
                                data-related-url="/api/v1/video/ajax_related_video?vkey=6ad4130cbbf8e"
                                                    >
                                                                                                                                                <img
                                        src="https://pix-fl.phncdn.com/c6541/videos/202610/18/66199535/original/01a152f5-ee3c-7eee-b97f-bf7b832bdcc9.jpg/plain/rs:fit:320:180?hdnea=st=1795946302~exp=1796032702~hdl=-1~hmac=3410b7a7cc2c4f3096afef44377377a9d03c7f40"
                                        alt="BLACKED Blonde beauty Emma loves black men"
                                        data-pix=""                                        loading="lazy"
                                                                                                                data-image="https://pix-fl.phncdn.com/c6541/videos/202610/18/66199535/original/01a152f5-ee3c-7eee-b97f-bf7b832bdcc9.jpg/plain/rs:fit:320:180?hdnea=st=1795946302~exp=1796032702~hdl=-1~hmac=3410b7a7cc2c4f3096afef44377377a9d03c7f40"
                                                                                                                data-mediabook="https://kw.phncdn.com/c6541/videos/202610/18/66199535/360P_360K_66199535_fb.mp4?hdnea=st=1795946320~exp=1795949920~hdl=-1~hmac=5bdff158723fb5b285dedd1200953c521bec26cd"
                                                                            class="js-menuSwap js-pop js-videoThumb js-videoThumbFlip thumb js-videoPreview"
                                        width="320" height="180"
                                     class="rotating" data-video-id="493055065" data-thumbs="16" data-path="/c6541/videos/202610/18/66199535/original/01a152f5-ee3c-7eee-b97f-bf7b832bdcc9.jpg/plain/rs:fit:240:180{index}.jpg"                                        title="BLACKED Blonde beauty Emma loves black men" />
                                                                                                                                                                        <div class="marker-overlays js-noFade">
                                <var class="duration">15:31</var>
                                                                                                                                                                                                                            </div>
                        </a>
                </div>
                                                                            <div class="add-to-playlist-icon display-none" tabindex="0">
                        <button type="button" data-title="Add to a Playlist" class="tooltipTrig open-playlist-link playlist-trigger" onclick="return false;" data-video-id="493055065" data-vtype="1">
                            <span class="nf-sprite-icons"></span>
                        </button>
                    </div>
                                                        <div class="thumbnail-info-wrapper clearfix">
                    <div class="thumbnail-info">
                        <span class="title">
                                                                                                <a href="/view_video.php?viewkey=6ad4130cbbf8e" title="BLACKED Blonde beauty Emma loves black men" class="gtm-event-thumb-click"                                                                                 >
                                        BLACKED Blonde beauty Emma loves black men                                    </a>
                                                                                    </span>
                                                    <div class="videoUploaderBlock clearfix">
                                <div class="usernameWrap">
                                    
                                                                                                                        <a href="/channels/blacked" class="bolded " >Blacked</a>
                                                                                                            </div>
                                <span class="bg-channel-badge producer-icon userBadges spriteUi tooltipTrig channel-icon main-sprite searchPageIcon" data-title="Content Partner"></span><span class="trophyChannel trophyPornStar bg-trophy-channel tooltipTrig award-icon userBadges spriteUi bg-sprite-icons-profile" data-title="Pornhub Awards Winner"></span>                            </div>
                                                <div class="videoDetailsBlock">
                                                            <div>
                                                                        <span class="views"><var>204K</var> views</span>
                                                                                                    </div>
                                                                                            
                                                        <var class="added">56 years ago</var>
                        </div>

                                            </div>
                                    </div>
                                </div>

            </li>''';

    test('home() 页 1 拉 /recommended；页 2 走 /recommended?page=2', () async {
      final seen = <String>[];
      final api = PornhubSource(
        client: MockClient((request) async {
          seen.add(request.url.toString());
          return http.Response(realCard, 200);
        }),
      );
      final first = await api.home();
      expect(first.items, hasLength(1));
      final second = await api.home(page: 2);
      expect(second.items, hasLength(1));
      expect(seen, [
        'https://www.pornhub.com/recommended',
        'https://www.pornhub.com/recommended?page=2',
      ]);
    });

    test('search() 前 3 页串行取，空页就停；403 报“暂不可用”', () async {
      final pages = <int>[];
      final api = PornhubSource(
        client: MockClient((request) async {
          final p = int.parse(request.url.queryParameters['page']!);
          pages.add(p);
          expect(request.url.queryParameters['search'], 'foot');
          if (p == 1) return http.Response(realCard, 200);
          return http.Response('<html></html>', 200);
        }),
      );
      final result = await api.search('foot');
      expect(result.items, hasLength(1));
      expect(pages, [1, 2]);

      final blocked = PornhubSource(
        client: MockClient(
          (request) async => http.Response('Forbidden', 403),
        ),
      );
      final failed = await blocked.searchPage('foot', 1);
      expect(failed.items, isEmpty);
      expect(
        failed.error,
        'Pornhub 暂不可用，请检查代理或在内置浏览器里打开',
      );
    });
  });

  group('G-4 pornhub 注册进 App', () {
    test('allSources 里是独立 PornhubSource，requiresProxy=true、isDomestic=false', () {
      final source = allSources().where((s) => s.id == 'pornhub').single;
      expect(source, isA<PornhubSource>());
      expect(source.name, 'Pornhub');
      expect(source.isDomestic, isFalse);
      expect(source.requiresProxy, isTrue);
      expect(source.webHomeUrl, 'https://www.pornhub.com/');
      expect(
        source.webSearchUrl('foot'),
        'https://www.pornhub.com/video/search?search=foot',
      );
    });
  });

  group('G-5 spankbang 卡片解析（[data-testid="video-item"]，插件形状样本）', () {
    // 诚实说明：本机代理 403 没见过真页——下面 fixture 是按插件 cards() 的
    // 字段用法拼的“插件形状”样本（锚点 href、img data-src/alt 的位置都按
    // 插件原文），不是实录；手机实测（home 出片、点开能播）才是最终验收。
    const cardsHtml = '''
<div data-testid="video-item"><a href="/abc123/video/hot-footjob-video" title="Hot Footjob Video"><img data-src="https://cdn.sb.com/thumbs/1.jpg" src="https://cdn.sb.com/thumbs/1.jpg" alt="Hot Footjob Video"></a></div>
<div data-testid="video-item"><a href="/def456/video/second-sample-video" title="Second Sample Video"><img src="https://cdn.sb.com/thumbs/2.jpg"></a></div>
<div data-testid="video-item"><a href="/abc123/video/other-slug-same-code"><img data-src="https://cdn.sb.com/thumbs/3.jpg" alt="Other Slug Same Code"></a></div>
<div data-testid="video-item"><a href="/ghi789/video/no-image-video">No Image Here</a></div>
<div data-testid="video-item"><a href="/tags/foot"><img data-src="https://cdn.sb.com/thumbs/4.jpg" alt="Tag Page"></a></div>
''';

    test('两条都收：data-src 封面 + alt 标题；src 封面 + 锚点 title 标题', () {
      final items = SpankbangSource.parseCards(
        cardsHtml,
        'https://spankbang.com',
      );
      expect(items, hasLength(2));
      final first = items[0];
      expect(first.id, 'spankbang-abc123/hot-footjob-video');
      expect(first.title, 'Hot Footjob Video');
      expect(first.poster, 'https://cdn.sb.com/thumbs/1.jpg');
      expect(
        first.pageUrl,
        'https://spankbang.com/abc123/video/hot-footjob-video',
      );
      final second = items[1];
      expect(second.id, 'spankbang-def456/second-sample-video');
      expect(second.title, 'Second Sample Video');
      expect(second.poster, 'https://cdn.sb.com/thumbs/2.jpg');
    });

    test('同 code 不同 slug 只留一条；没图的块、非 /video/ 的锚点直接丢', () {
      final items = SpankbangSource.parseCards(
        cardsHtml,
        'https://spankbang.com',
      );
      expect(
        items.map((v) => v.id),
        ['spankbang-abc123/hot-footjob-video', 'spankbang-def456/second-sample-video'],
      );
    });
  });

  group('G-5 spankbang 分页（插件 listing() 的做法）', () {
    test('首页翻页跟 /trending_videos/… 走；没有对应链接返回 null', () {
      const pagination =
          '<div class="pagination"><a href="/trending_videos/2/">2</a>'
          '<a href="/trending_videos/3/">3</a></div>';
      expect(
        SpankbangSource.parseCursor(pagination, 2, '/trending_videos/'),
        'https://spankbang.com/trending_videos/2/',
      );
      expect(
        SpankbangSource.parseCursor(pagination, 99, '/trending_videos/'),
        isNull,
      );
      expect(
        SpankbangSource.parseCursor('<html></html>', 2, '/trending_videos/'),
        isNull,
      );
    });

    test('搜索翻页跟 /s/{词}/… 走', () {
      const pagination =
          '<div class="pagination"><a href="/s/foot/2/">2</a></div>';
      expect(
        SpankbangSource.parseCursor(pagination, 2, '/s/foot/'),
        'https://spankbang.com/s/foot/2/',
      );
    });
  });

  group('G-5 spankbang 播放数据解析（var stream_data，插件形状样本）', () {
    // 诚实说明：同上，fixture 是按插件 parseVideos() 的正则拼的样本。
    const streamData = r'''
<script>
var stream_data = {
  "720p": ["https:\/\/cdn.sb.com\/v\/720p.mp4", "https:\/\/cdn.sb.com\/v\/720p_alt.mp4"],
  "480p": ["https:\/\/cdn.sb.com\/v\/480p.mp4"],
  "360p": ["https:\/\/cdn.sb.com\/v\/360p.mp4"],
  "4k": ["https:\/\/cdn.sb.com\/v\/4k.mp4"]
};
</script>
''';

    test('每档取数组里第一个地址，\\/ 还原，降序，preferred 是 720p', () {
      final videos = StreamResolver.parseSpankbangVideos(streamData);
      expect(videos.map((v) => v.quality), [2160, 720, 480, 360]);
      expect(videos.map((v) => v.label), ['2160P', '720P', '480P', '360P']);
      expect(videos[1].url, 'https://cdn.sb.com/v/720p.mp4');
      expect(videos[1].preferred, isTrue);
      expect(videos.where((v) => v.preferred), hasLength(1));
    });

    test('没有 720p 及以下时 preferred 取最低档；没 stream_data 返回空', () {
      const only4k = r'''
<script>
var stream_data = { "4k": ["https:\/\/cdn.sb.com\/v\/4k.mp4"] };
</script>
''';
      final videos = StreamResolver.parseSpankbangVideos(only4k);
      expect(videos, hasLength(1));
      expect(videos.single.preferred, isTrue);
      expect(StreamResolver.parseSpankbangVideos('<html></html>'), isEmpty);
    });

    test('非 https 地址跳过', () {
      const bad = r'''
<script>
var stream_data = {
  "720p": ["http://cdn.sb.com/v/720p.mp4"],
  "480p": ["https:\/\/cdn.sb.com\/v\/480p.mp4"]
};
</script>
''';
      final videos = StreamResolver.parseSpankbangVideos(bad);
      expect(videos.map((v) => v.quality), [480]);
    });
  });

  group('G-5 spankbang 源（MockClient，不真发请求）', () {
    const page1Cards = '''
<div data-testid="video-item"><a href="/abc123/video/hot-footjob-video"><img data-src="https://cdn.sb.com/thumbs/1.jpg" alt="Hot Footjob Video"></a></div>
<div data-testid="video-item"><a href="/def456/video/second-sample-video"><img data-src="https://cdn.sb.com/thumbs/2.jpg" alt="Second Sample Video"></a></div>
<div class="pagination"><a href="/s/foot/2/">2</a></div>
''';
    const page2Cards = '''
<div data-testid="video-item"><a href="/ghi789/video/third-sample-video"><img data-src="https://cdn.sb.com/thumbs/3.jpg" alt="Third Sample Video"></a></div>
''';
    const homePagination =
        '<div class="pagination"><a href="/trending_videos/2/">2</a></div>';

    test('home() 页 1 拉 / 就出片', () async {
      final api = SpankbangSource(
        client: MockClient((request) async {
          expect(request.url.path, '/');
          return http.Response(page1Cards, 200);
        }),
      );
      final result = await api.home();
      expect(result.error, isNull);
      expect(result.items, hasLength(2));
    });

    test('home() 页 2 先拉 / 拿分页链接，再跟去 /trending_videos/2/', () async {
      final seen = <String>[];
      final api = SpankbangSource(
        client: MockClient((request) async {
          seen.add(request.url.toString());
          if (request.url.path == '/') {
            return http.Response(homePagination, 200);
          }
          expect(request.url.path, '/trending_videos/2/');
          return http.Response(page1Cards, 200);
        }),
      );
      final result = await api.home(page: 2);
      expect(result.items, hasLength(2));
      expect(seen, [
        'https://spankbang.com/',
        'https://spankbang.com/trending_videos/2/',
      ]);
    });

    test('search() 前 3 页串行取，第 2 页走分页链接，空页就停', () async {
      final seen = <String>[];
      final api = SpankbangSource(
        client: MockClient((request) async {
          seen.add(request.url.toString());
          if (request.url.path == '/s/foot/2/') {
            return http.Response(page2Cards, 200);
          }
          return http.Response(page1Cards, 200);
        }),
      );
      final result = await api.search('foot');
      expect(result.items, hasLength(3));
      expect(seen, [
        'https://spankbang.com/s/foot/',
        'https://spankbang.com/s/foot/',
        'https://spankbang.com/s/foot/2/',
        'https://spankbang.com/s/foot/',
      ]);
    });

    test('403 报 Cloudflare 拦截；年龄确认墙报年龄确认，不闪退', () async {
      final blocked = SpankbangSource(
        client: MockClient(
          (request) async => http.Response('Forbidden', 403),
        ),
      );
      final failed = await blocked.home();
      expect(failed.items, isEmpty);
      expect(
        failed.error,
        'SpankBang 被 Cloudflare 拦住了（HTTP 403），去内置浏览器里嗅探下载',
      );

      final walled = SpankbangSource(
        client: MockClient(
          (request) async =>
              http.Response('<div id="av-wrapper">age check</div>', 200),
        ),
      );
      final walledResult = await walled.home();
      expect(walledResult.items, isEmpty);
      expect(
        walledResult.error,
        'SpankBang 要先过年龄确认，请在内置浏览器里打开一次',
      );
    });
  });

  group('G-5 spankbang 注册进 App', () {
    test('allSources 里是独立 SpankbangSource，requiresProxy=true、isDomestic=false', () {
      final source = allSources().where((s) => s.id == 'spankbang').single;
      expect(source, isA<SpankbangSource>());
      expect(source.name, 'SpankBang');
      expect(source.isDomestic, isFalse);
      expect(source.requiresProxy, isTrue);
      expect(source.webHomeUrl, 'https://spankbang.com/');
      expect(source.webSearchUrl('foot'), 'https://spankbang.com/s/foot/');
    });
  });

}
