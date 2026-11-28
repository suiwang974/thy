import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/data/sources.dart';

/// 批次 B：kfan2 看番 + 91Hub 解析测试。
/// fixture 全是 2026-11-28 curl 走代理抓到的真实 HTML（不是编的）：
/// - kfan2 搜索页 https://www.kfan2.com/search?q=足（HTTP 200）
/// - 91Hub 搜索页 https://91hubw.com/search/足/（HTTP 200）
void main() {
  group('kfan2 看番', () {
    test('元数据：国产、直连', () {
      const s = Kfan2Source();
      expect(s.id, 'kfan2');
      expect(s.name, '看番');
      expect(s.isDomestic, isTrue);
      expect(s.requiresProxy, isFalse);
      expect(s.webViewOnly, isFalse);
      expect(s.webSearchUrl('足'), 'https://www.kfan2.com/search?q=%E8%B6%B3');
      expect(s.webHomeUrl, 'https://www.kfan2.com/');
    });

    test('解析：真实搜索页卡片，标题取 h3/img alt，封面取 img src', () {
      const html = '''
<a href="/v/04aa262891"><div class="cover-frame vc-cover"><picture><img src="https://mediacms.pyvtsq.cn/img/w360/catalog-covers/source/laosiji/ad683f58e61cbc963994dd81d9e4db8849d3a622.jpg" alt="足控与精液 - 玛丽·罗斯版 (Version 2)" fetchPriority="high" referrerPolicy="no-referrer"/></picture></div><h3 class="vc-title">足控与精液 - 玛丽·罗斯版 (Version 2)</h3></a>
<a href="/v/098685b5b0"><div class="cover-frame vc-cover"><img data-src="https://mediacms.pyvtsq.cn/img/w360/catalog-covers/source/laosiji/fd79c3cf05b91fa9f176f67d676107d26702bf1a.jpg" alt="足控与精液 - 玛丽·罗斯版" referrerPolicy="no-referrer"/><noscript><img src="https://mediacms.pyvtsq.cn/img/w360/catalog-covers/source/laosiji/fd79c3cf05b91fa9f176f67d676107d26702bf1a.jpg" alt="足控与精液 - 玛丽·罗斯版" loading="lazy" referrerPolicy="no-referrer"/></noscript></div><h3 class="vc-title">足控与精液 - 玛丽·罗斯版</h3></a>
''';
      final items = Kfan2Source.parse(html);
      expect(items.length, 2);
      expect(items[0].title, '足控与精液 - 玛丽·罗斯版 (Version 2)');
      expect(items[0].pageUrl, 'https://www.kfan2.com/v/04aa262891');
      expect(items[0].poster, contains('mediacms.pyvtsq.cn'));
      expect(items[0].source, 'kfan2');
      expect(items[1].title, '足控与精液 - 玛丽·罗斯版');
      expect(items[1].pageUrl, 'https://www.kfan2.com/v/098685b5b0');
      // 详情页直链由 JS 加载，静态 HTML 里没有，streamUrl 留空、走 WebView 兜底。
      expect(items[0].streamUrl, isNull);
    });

    test('解析：重复链接去重', () {
      const html = '''
<a href="/v/04aa262891"><img src="https://example.com/a.jpg" alt="同一条"/></a>
<a href="/v/04aa262891"><img src="https://example.com/a.jpg" alt="同一条"/></a>
''';
      expect(Kfan2Source.parse(html).length, 1);
    });
  });

  group('91Hub', () {
    test('元数据：国产、直连', () {
      const s = Hub91Source();
      expect(s.id, '91hub');
      expect(s.name, '91Hub');
      expect(s.isDomestic, isTrue);
      expect(s.requiresProxy, isFalse);
      expect(s.webViewOnly, isFalse);
      expect(s.webSearchUrl('足'), 'https://91hubw.com/search/%E8%B6%B3/');
      expect(s.webHomeUrl, 'https://91hubw.com/');
    });

    test('解析：真实搜索页卡片，标题取 img alt，封面取 data-src，时长取卡片文字', () {
      const html = '''
<a class="flex aspect-w-16 aspect-h-9 overflow-hidden" href="/video/313870/">
  <div class="poster bg-base2 overflow-hidden pointer-events-auto">
    <img class="w-full h-full rounded-sm" src="/static/web/images/poster_loading.png?v=3" data-src="https://xi.dzuxta.cn/sk150/upload-images/b38/upload/2026-11-28/cc8869f3f16ebaef92340268d2f6b8c9.jpg" alt="Cola 骚货白丝妹妹发现哥哥自慰 主动勾引用玉足和骚穴帮哥哥解压"/>
    <div class="w-full px-0.5 py-1 md:p-2 absolute left-0 bottom-0 flex justify-end">
      <div class="text-sm opacity-50 py-0.5 px-1.5 bg-black rounded-large text-white">20:26</div>
    </div>
  </div>
</a>
<a class="flex aspect-w-16 aspect-h-9 overflow-hidden" href="/video/313822/">
  <div class="poster bg-base2 overflow-hidden pointer-events-auto">
    <img class="w-full h-full rounded-sm" src="/static/web/images/poster_loading.png?v=3" data-src="https://xi.dzuxta.cn/m-one/upload-images/b38/upload/2026-11-28/aabbcc.jpg" alt="第二条视频标题"/>
    <div class="w-full px-0.5 py-1 md:p-2 absolute left-0 bottom-0 flex justify-end">
      <div class="text-sm opacity-50 py-0.5 px-1.5 bg-black rounded-large text-white">07:40</div>
    </div>
  </div>
</a>
''';
      final items = Hub91Source.parse(html);
      expect(items.length, 2);
      expect(items[0].title, 'Cola 骚货白丝妹妹发现哥哥自慰 主动勾引用玉足和骚穴帮哥哥解压');
      expect(items[0].pageUrl, 'https://91hubw.com/video/313870/');
      // data-src 的真图，不是 poster_loading.png 占位图。
      expect(items[0].poster, contains('xi.dzuxta.cn'));
      expect(items[0].poster, isNot(contains('poster_loading')));
      expect(items[0].durationSec, 20 * 60 + 26);
      expect(items[0].source, '91hub');
      expect(items[1].durationSec, 7 * 60 + 40);
      // 详情页直链由 JS 加载，静态 HTML 里没有，streamUrl 留空、走 WebView 兜底。
      expect(items[0].streamUrl, isNull);
    });

    test('解析：重复链接去重', () {
      const html = '''
<a href="/video/313870/"><img data-src="https://example.com/a.jpg" alt="同一条"/></a>
<a href="/video/313870/"><img data-src="https://example.com/a.jpg" alt="同一条"/></a>
''';
      expect(Hub91Source.parse(html).length, 1);
    });
  });
}
