// 批次 C 任务 6：图集源解析 fixture 测试。
// fixture 都是 2026-11-28 VM 实测时从真站裁出的小片段（nhentai / 秀人网 /
// Gelbooru / WNACG / E-Hentai），只裁解析要的那几行，不含整页。
// yandere / Danbooru / 禁漫天堂的 fixture 按插件原文写（VM 下不通，待手机验）。
import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/data/gallery_sources.dart';
import 'package:taohuayuan/models/gallery_item.dart';

void main() {
  group('nhentai（真站 JSON）', () {
    test('搜索结果：标题/页数/封面/语言都解析出来', () {
      // /tmp/nh.json 里第一条（2026-11-28 实测）：id 700864，62 页，
      // tag_ids 含 6346（日文），thumbnail 是 galleries/.../thumb.webp。
      final item = NhentaiGallerySource.parseSearchItem({
        'id': 700864,
        'english_title': '(同人CG集) [Gモン] 陵辱ホルスタイン2',
        'japanese_title': '(同人CG集) [Gモン] 陵辱ホルスタイン2',
        'num_pages': 62,
        'tag_ids': [2937, 6346, 33172, 90671],
        'thumbnail': 'galleries/4362684/thumb.webp',
      });
      expect(item.id, '700864');
      expect(item.title, '(同人CG集) [Gモン] 陵辱ホルスタイン2');
      expect(item.pageCount, 62);
      expect(item.cover, 'https://t1.nhentai.net/galleries/4362684/thumb.webp');
      expect(item.language, '日文');
      expect(item.source, 'nhentai');
    });

    test('语言标签：中文 29963 / 日文 6346 / 英文 12227', () {
      final zh = NhentaiGallerySource.parseSearchItem({
        'id': 1,
        'english_title': 't',
        'num_pages': 10,
        'tag_ids': [29963],
        'thumbnail': '',
      });
      expect(zh.language, '中文');
      final en = NhentaiGallerySource.parseSearchItem({
        'id': 2,
        'english_title': 't',
        'num_pages': 10,
        'tag_ids': [12227],
        'thumbnail': '',
      });
      expect(en.language, '英文');
      final none = NhentaiGallerySource.parseSearchItem({
        'id': 3,
        'english_title': 't',
        'num_pages': 10,
        'tag_ids': <int>[],
        'thumbnail': '',
      });
      expect(none.language, '');
    });

    test('没有封面就不编封面', () {
      final item = NhentaiGallerySource.parseSearchItem({
        'id': 9,
        'english_title': 't',
        'num_pages': 0,
        'tag_ids': <int>[],
        'thumbnail': '',
      });
      expect(item.cover, '');
      expect(item.pageCount, 0);
    });
  });

  group('秀人网（真站 WP JSON）', () {
    test('帖子：标题去 HTML、[82P] 取页数、封面取 featuredmedia', () {
      // /tmp/xr.json 里第一条（2026-11-28 实测）：id 1390417。
      final item = XiurenGallerySource.parsePost({
        'id': 1390417,
        'title': {'rendered': 'AIG No.113_柚柚sasa_紧身裙少女 主题写真 [82P]'},
        'link': 'https://xiuren.biz/aig-no-113_xxx-82p/',
        '_embedded': {
          'wp:featuredmedia': [
            {
              'source_url': 'https://xiuren.biz/wp-content/uploads/2026/11/merged-featured-1390417-1795872836.webp',
            },
          ],
        },
      });
      expect(item.id, '1390417');
      expect(item.title, 'AIG No.113_柚柚sasa_紧身裙少女 主题写真 [82P]');
      expect(item.pageCount, 82);
      expect(
        item.cover,
        'https://xiuren.biz/wp-content/uploads/2026/11/merged-featured-1390417-1795872836.webp',
      );
    });

    test('标题里没 [nP] 就不编页数', () {
      final item = XiurenGallerySource.parsePost({
        'id': 5,
        'title': {'rendered': '没有页数标记的写真'},
        'link': 'https://xiuren.biz/x/',
        '_embedded': {},
      });
      expect(item.pageCount, 0);
      expect(item.cover, '');
    });

    test('正文里的 <img> 全取出来，去重', () {
      final urls = XiurenGallerySource.parseContentImages(
        '<p><img src="https://xiuren.biz/wp-content/uploads/2026/11/a.jpg" />'
            '<img src="https://xiuren.biz/wp-content/uploads/2026/11/b.jpg" />'
            '<img src="https://xiuren.biz/wp-content/uploads/2026/11/a.jpg" /></p>',
        'https://xiuren.biz',
      );
      expect(urls, [
        'https://xiuren.biz/wp-content/uploads/2026/11/a.jpg',
        'https://xiuren.biz/wp-content/uploads/2026/11/b.jpg',
      ]);
    });
  });

  group('Gelbooru（真站 HTML）', () {
    test('列表卡片：id / 封面 / 标题（title 属性）', () {
      // /tmp/gelb.html 里第一张卡（2026-11-28 实测）。
      const html = '''
<a id="p15356700" href="https://gelbooru.com/index.php?page=post&amp;s=view&amp;id=15356700">
<img src="https://img4.gelbooru.com/thumbnails/22/4a/thumbnail_224a7353ce868c6286c6ec73a2966325.jpg" title=" 1girl blonde_hair blue_eyes" />
</a>''';
      final items = GelbooruGallerySource.parseList(html);
      expect(items.length, 1);
      expect(items[0].id, '15356700');
      expect(
        items[0].cover,
        'https://img4.gelbooru.com/thumbnails/22/4a/thumbnail_224a7353ce868c6286c6ec73a2966325.jpg',
      );
      expect(items[0].title, '1girl blonde_hair blue_eyes');
      expect(items[0].pageCount, 1); // 单图画廊
    });

    test('详情页：Original image 链接就是原图', () {
      // /tmp/gelbd.html（2026-11-28 实测）。
      const html = '''
<li><a href="https://img4.gelbooru.com/images/22/4a/224a7353ce868c6286c6ec73a2966325.png" target="_blank" rel="noopener" style="font-weight: bold;">Original image</a></li>''';
      expect(
        GelbooruGallerySource.parseOriginalImage(html),
        'https://img4.gelbooru.com/images/22/4a/224a7353ce868c6286c6ec73a2966325.png',
      );
    });

    test('没有 Original image 就返回空，不编地址', () {
      expect(GelbooruGallerySource.parseOriginalImage('<html></html>'), '');
    });
  });

  group('WNACG（真站 HTML）', () {
    test('列表卡片：id / 封面（协议相对地址补 https）/ 标题实体还原 / 張圖片取页数', () {
      // /tmp/wna.html 里第一张卡（2026-11-28 实测）。
      const html = '''
<li class="li gallary_item">
<div class="pic_box cate-1">
<a href="/photos-index-aid-407835.html" title="[ひとのふんどし (ゆきよし真水)]夏期補習&#124;暑期補習"><img alt="[ひとのふんどし (ゆきよし真水)]夏期補習&#124;暑期補習" src="//t1.qy0.ru/data/thumb/0222/56/01.jpg" /></a>
</div>
<div class="info">
<div class="title">
<a href="/photos-index-aid-407835.html" title="[ひとのふんどし (ゆきよし真水)]夏期補習&#124;暑期補習">[ひとのふんどし (ゆきよし真水)]夏期補習&#124;暑期補習</a>
</div>
<div class="info_col">
285張圖片，
創建於2026-11-28
</div>
</div>
</li>''';
      final items = WnacgGallerySource.parseList(html);
      expect(items.length, 1);
      expect(items[0].id, '407835');
      expect(items[0].title, '[ひとのふんどし (ゆきよし真水)]夏期補習|暑期補習');
      expect(items[0].cover, 'https://t1.qy0.ru/data/thumb/0222/56/01.jpg');
      expect(items[0].pageCount, 285);
    });

    test('“10話”这种没有張圖片的卡，页数就是未知，不编', () {
      const html = '''
<li class="li gallary_item">
<div class="pic_box cate-1">
<a href="/photos-index-aid-407835.html" title="t"><img src="//t1.qy0.ru/x.jpg" /></a>
</div>
<div class="info">
<div class="title"><a href="/photos-index-aid-407835.html" title="t">t</a></div>
<div class="info_col">10話， 更新於2026-11-28</div>
</div>
</li>''';
      final items = WnacgGallerySource.parseList(html);
      expect(items.length, 1);
      expect(items[0].pageCount, 0);
    });

    test('章节页：mReader.initData 里的 page_url 数组全取出来', () {
      // /tmp/wnitem.html（2026-11-28 实测，182 条，这里只裁 2 条）。
      const html = '''
mReader.initData({"page_url":["http://img1.qy0.ru/data/0104/66/13983332055337.jpg?verify=1795867200-Aovh8irPW1yyePdF5yHFD1_2IcjB150mWw_0ECCvogY","http://img1.qy0.ru/data/0104/66/1398333213156.jpg?verify=1795867200-KfgJoRVh3FZEcpXAUd5RKu6mXS-f_xQplFCE4vd29dc"],"page_size":[]});''';
      final urls = WnacgGallerySource.parseChapterImageUrls(html);
      expect(urls.length, 2);
      expect(
        urls[0],
        'http://img1.qy0.ru/data/0104/66/13983332055337.jpg?verify=1795867200-Aovh8irPW1yyePdF5yHFD1_2IcjB150mWw_0ECCvogY',
      );
    });

    test('没有 initData 就返回空列表', () {
      expect(
        WnacgGallerySource.parseChapterImageUrls('<html></html>'),
        isEmpty,
      );
    });
  });

  group('E-Hentai（真站 HTML + gdata 形状）', () {
    test('列表页：/g/<gid>/<token>/ 对子，去重', () {
      // /tmp/eh.html（2026-11-28 实测）裁出的链接。
      const html = '''
<a href="/g/4363518/bab58a18f5/">x</a>
<a href="/g/4363517/35e0117e4d/">y</a>
<a href="/g/4363518/bab58a18f5/">x again</a>''';
      final pairs = EHentaiGallerySource.parsePairs(html);
      expect(pairs, [
        [4363518, 'bab58a18f5'],
        [4363517, '35e0117e4d'],
      ]);
    });

    test('gdata 元数据：标题/页数/封面/作者（artist: 前缀）', () {
      // gdata 形状（2026-11-28 实测 gid 4363518，filecount 66）。
      final item = EHentaiGallerySource.parseMeta({
        'gid': 4363518,
        'token': 'bab58a18f5',
        'title': '[Test] Gallery Title',
        'title_jpn': '[テスト] 画廊标题',
        'filecount': 66,
        'thumb': 'https://ehgt.org/t/xx/yy.jpg',
        'tags': [
          'artist:test-artist',
          'language:chinese',
          'female:big breasts',
        ],
      });
      expect(item.id, '4363518/bab58a18f5');
      expect(item.title, '[Test] Gallery Title');
      expect(item.subtitle, '[テスト] 画廊标题');
      expect(item.pageCount, 66);
      expect(item.cover, 'https://ehgt.org/t/xx/yy.jpg');
      expect(item.author, 'test-artist');
    });

    test('画廊页 #gdt：单图页 /s/ 链接', () {
      const html = '''
<div id="gdt">
<a href="/s/0123456789/4363518-1"><img src="t1.jpg" /></a>
<a href="/s/abcdef0123/4363518-2"><img src="t2.jpg" /></a>
</div>''';
      final links = EHentaiGallerySource.parseImagePageLinks(html, '4363518');
      expect(links, [
        'https://e-hentai.org/s/0123456789/4363518-1',
        'https://e-hentai.org/s/abcdef0123/4363518-2',
      ]);
    });

    test('单图页：<img id="img"> 就是原图直链', () {
      const html = '''
<img id="img" src="https://xxx.hath.network/abc/4363518-1.jpg" />''';
      expect(
        EHentaiGallerySource.parseSingleImage(html),
        'https://xxx.hath.network/abc/4363518-1.jpg',
      );
    });
  });

  group('yande.re / Danbooru（按插件原文，VM 下不通，待手机验）', () {
    test('yandere：tags 字符串拆标签，preview_url 当封面', () {
      final item = YandereGallerySource.parsePost({
        'id': 123456,
        'tags': '1girl blonde_hair blue_eyes',
        'preview_url': 'https://files.yande.re/preview/abc.jpg',
        'file_url': 'https://files.yande.re/image/abc.jpg',
      });
      expect(item.id, '123456');
      expect(item.cover, 'https://files.yande.re/preview/abc.jpg');
      expect(item.tags, ['1girl', 'blonde_hair', 'blue_eyes']);
      expect(item.pageCount, 1);
    });

    test('danbooru：角色/版权拼标题，artist 当作者', () {
      final item = DanbooruGallerySource.parsePost({
        'id': 789,
        'tag_string_artist': 'some_artist',
        'tag_string_character': 'hatsune_miku',
        'tag_string_copyright': 'vocaloid',
        'tag_string_general': '1girl',
        'preview_file_url': 'https://cdn.donmai.us/180x180/xx.jpg',
        'file_url': 'https://cdn.donmai.us/original/xx.jpg',
      });
      expect(item.id, '789');
      expect(item.title, 'hatsune miku、vocaloid');
      expect(item.author, 'some artist');
      expect(item.cover, 'https://cdn.donmai.us/180x180/xx.jpg');
    });

    test('danbooru readable 规则：删了/封了/没原图/不在 cdn 都不要', () {
      final good = {
        'id': 1,
        'file_url': 'https://cdn.donmai.us/original/a.jpg',
        'file_ext': 'jpg',
        'is_deleted': false,
        'is_banned': false,
      };
      expect(DanbooruGallerySource.isReadablePost(good), isTrue);
      expect(
        DanbooruGallerySource.isReadablePost({...good, 'is_deleted': true}),
        isFalse,
      );
      expect(
        DanbooruGallerySource.isReadablePost({...good, 'file_ext': 'zip'}),
        isFalse,
      );
      expect(
        DanbooruGallerySource.isReadablePost({
          ...good,
          'file_url': 'https://other.example/a.jpg',
        }),
        isFalse,
      );
    });
  });

  group('禁漫天堂：直连被拦，不编数据', () {
    test('search / home / detail / chapter 都给用户可读的暂不可用原因', () async {
      const source = JmGallerySource();
      expect(source.directCapable, isFalse);
      await expectLater(
        source.search('test'),
        throwsA(
          isA<GalleryException>().having(
            (e) => e.message,
            'message',
            contains('该源暂时不可用'),
          ),
        ),
      );
      await expectLater(source.home(), throwsA(isA<GalleryException>()));
      await expectLater(source.detail('1'), throwsA(isA<GalleryException>()));
      await expectLater(
        source.chapter('1', '_'),
        throwsA(isA<GalleryException>()),
      );
    });
  });

  group('注册表', () {
    test('9 个源：本地背景图 + 中文站优先，再加 nhentai、E-Hentai、Danbooru 系；哔咔不在里面', () {
      final sources = allGallerySources();
      expect(sources.length, 9);
      expect(sources.map((s) => s.id).toList(), [
        'local-background',
        'nhentai',
        'wnacg',
        'jm',
        'xiuren',
        'ehentai',
        'danbooru',
        'gelbooru',
        'yandere',
      ]);
      expect(sources.any((s) => s.id == 'pica'), isFalse);
    });

    test('分区：本子 4 个、美图 5 个、CG 3 个', () {
      expect(
        gallerySourcesByCategory(GalleryCategory.doujin)
            .map((s) => s.id)
            .toList(),
        ['nhentai', 'wnacg', 'jm', 'ehentai'],
      );
      expect(
        gallerySourcesByCategory(GalleryCategory.photo)
            .map((s) => s.id)
            .toList(),
        ['local-background', 'xiuren', 'danbooru', 'gelbooru', 'yandere'],
      );
      expect(
        gallerySourcesByCategory(GalleryCategory.cg).map((s) => s.id).toList(),
        ['nhentai', 'gelbooru', 'yandere'],
      );
    });

    test('直连能力：6 个通、3 个不通（jm / yandere / danbooru）', () {
      final sources = allGallerySources();
      final ok = sources.where((s) => s.directCapable).map((s) => s.id);
      expect(
        ok.toSet(),
        {'local-background', 'nhentai', 'wnacg', 'xiuren', 'ehentai', 'gelbooru'},
      );
      final pending = sources.where((s) => !s.directCapable).map((s) => s.id);
      expect(pending.toSet(), {'jm', 'yandere', 'danbooru'});
      // 不通的源都有原因说明，不许静默失败。
      for (final s in sources.where((s) => !s.directCapable)) {
        expect(s.statusNote, isNotEmpty);
      }
    });

    test('GalleryItem.pageCountText：有页数才出文案', () {
      expect(
        const GalleryItem(
          id: '1',
          title: 't',
          pageCount: 62,
          source: 'nhentai',
        ).pageCountText,
        '62页',
      );
      expect(
        const GalleryItem(id: '1', title: 't', source: 'nhentai').pageCountText,
        '',
      );
    });
  });

  group('批 L-7：本地背景图源（App 背景进图库）', () {
    test('home 直接给一条：我的背景图，封面就是 App 内置 asset', () async {
      const source = AppBackgroundGallerySource();
      expect(source.id, 'local-background');
      expect(source.category, GalleryCategory.photo);
      expect(source.directCapable, isTrue);
      final home = await source.home();
      expect(home.items.length, 1);
      final item = home.items.first;
      expect(item.title, '我的背景图');
      expect(item.cover, 'asset://assets/app-background.jpg');
      expect(item.originalUrl, 'asset://assets/app-background.jpg');
      expect(item.pageCount, 1);
    });

    test('detail 一章原图，chapter 给 asset 地址，不走网络', () async {
      const source = AppBackgroundGallerySource();
      final detail = await source.detail('app-background');
      expect(detail.chapters.length, 1);
      expect(detail.chapters.first.id, '_');
      final pages = await source.chapter('app-background', '_');
      expect(pages.length, 1);
      expect(pages.first.url, 'asset://assets/app-background.jpg');
      expect(pages.first.width, 960);
      expect(pages.first.height, 1403);
    });

    test('search：空词/背景/DS 能搜到，cosplay 搜不到', () async {
      const source = AppBackgroundGallerySource();
      expect((await source.search('')).items.length, 1);
      expect((await source.search('背景')).items.length, 1);
      expect((await source.search('DS')).items.length, 1);
      expect((await source.search('cosplay')).items, isEmpty);
    });
  });
}
