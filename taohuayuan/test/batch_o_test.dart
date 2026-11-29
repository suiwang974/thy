import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taohuayuan/data/gallery_sources.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/gallery_item.dart';
import 'package:taohuayuan/services/official_player_layout.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/gallery_screen.dart';
import 'package:taohuayuan/ui/official_player_page.dart';
import 'package:taohuayuan/ui/shorts_screen.dart';

/// 批 O：v28 修复批（用户 2026-11-29 真机验 v27 的 6 个问题）。
void main() {
  group('O-1 kfan2 卡片封面改 w360 小图', () {
    test('w1080/w720 改写成 w360，其余地址不动', () {
      const html = '''
<a href="/v/fd43905289"><img src="https://mediacms.pyvtsq.cn/img/w1080/catalog-covers/2026/f343ce2439581ef340169add6457c233.jpg" alt="第一条" fetchPriority="high" referrerPolicy="no-referrer"/></a>
<a href="/v/b41274753d"><img data-src="https://mediacms.pyvtsq.cn/img/w720/catalog-covers/source/laosiji/01eb88b3082a6a82131c75565a45e28a49e08b29.png" alt="第二条" referrerPolicy="no-referrer"/></a>
<a href="/v/d7aa43c8f3"><img src="https://example.com/other.jpg" alt="第三条"/></a>
''';
      final items = Kfan2Source.parse(html);
      expect(items.length, 3);
      expect(
        items[0].poster,
        'https://mediacms.pyvtsq.cn/img/w360/catalog-covers/2026/f343ce2439581ef340169add6457c233.jpg',
      );
      expect(
        items[1].poster,
        'https://mediacms.pyvtsq.cn/img/w360/catalog-covers/source/laosiji/01eb88b3082a6a82131c75565a45e28a49e08b29.png',
      );
      expect(items[2].poster, 'https://example.com/other.jpg');
    });

    test('已经是 w360 的不动', () {
      const html = '''
<a href="/v/04aa262891"><img src="https://mediacms.pyvtsq.cn/img/w360/catalog-covers/source/laosiji/ad683f58e61cbc963994dd81d9e4db8849d3a622.jpg" alt="已是小图"/></a>
''';
      final items = Kfan2Source.parse(html);
      expect(items.length, 1);
      expect(items[0].poster, contains('/img/w360/'));
    });
  });

  group('O-2 官方播放器：自绘播放器不加原生 controls', () {
    test('自绘播放器容器里的 video 跳过 controls，裸 video 仍加', () {
      expect(
        officialPlayerLayoutJs,
        contains('video.closest(playerSelectors)'),
      );
      expect(officialPlayerLayoutJs, contains("setAttribute('controls'"));
    });

    test('布局脚本仍不碰静音和点播（K-5/I-6 的规矩）', () {
      expect(officialPlayerLayoutJs, isNot(contains('.muted =')));
      expect(officialPlayerLayoutJs, isNot(contains('.play()')));
    });

    testWidgets('顶栏有静音键，图标跟着 isMuted 变，点一下回调', (tester) async {
      var mutedTaps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: OfficialPlayerPage(
            onBack: () {},
            onReload: () {},
            onRetryDirect: () {},
            onToggleRotate: () {},
            onToggleMute: () => mutedTaps++,
            isMuted: true,
            isLandscape: false,
            // Q-1 新增必填参数（批 Q 顶栏自藏）：测试里控制条常显。
            controlsVisible: true,
            onPointerDown: () {},
            child: const SizedBox.expand(),
          ),
        ),
      );
      expect(
        find.byKey(const ValueKey('official-player-mute')),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.volume_off), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('official-player-mute')));
      expect(mutedTaps, 1);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MaterialApp(
          home: OfficialPlayerPage(
            onBack: () {},
            onReload: () {},
            onRetryDirect: () {},
            onToggleRotate: () {},
            onToggleMute: () {},
            isMuted: false,
            isLandscape: false,
            // Q-1 新增必填参数（批 Q 顶栏自藏）：测试里控制条常显。
            controlsVisible: true,
            onPointerDown: () {},
            child: const SizedBox.expand(),
          ),
        ),
      );
      expect(find.byIcon(Icons.volume_up), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('O-3 横屏刷 cover 铺满判定', () {
    test('只有横屏刷 + 横片才铺满', () {
      expect(
        shortsCoverFill(feedLandscape: true, aspectRatio: 16 / 9),
        isTrue,
      );
      expect(
        shortsCoverFill(feedLandscape: true, aspectRatio: 9 / 16),
        isFalse,
      );
      expect(
        shortsCoverFill(feedLandscape: false, aspectRatio: 16 / 9),
        isFalse,
      );
      expect(
        shortsCoverFill(feedLandscape: false, aspectRatio: 9 / 16),
        isFalse,
      );
    });

    test('边界：刚好 1.1 不铺满，1.11 铺满', () {
      expect(
        shortsCoverFill(feedLandscape: true, aspectRatio: 1.1),
        isFalse,
      );
      expect(
        shortsCoverFill(feedLandscape: true, aspectRatio: 1.11),
        isTrue,
      );
    });
  });

  group('O-4 图库浏览器菜单项', () {
    test('有地址 + 有 Store 时三项；没 Store 时只剩默认浏览器和复制链接', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await Store.load();
      const withUrl = GalleryItem(
        id: 'g1',
        title: '本子一',
        source: 'nhentai',
        url: 'https://nhentai.net/g/123/',
      );
      final withStore = galleryBrowserPopupItems(withUrl, store);
      expect(withStore.length, 3);
      expect(
        (withStore[0] as PopupMenuItem<String>).value,
        'browser',
      );
      expect(
        (withStore[1] as PopupMenuItem<String>).value,
        'external',
      );
      expect((withStore[2] as PopupMenuItem<String>).value, 'copy');

      final noStore = galleryBrowserPopupItems(withUrl, null);
      expect(noStore.length, 2);
      expect((noStore[0] as PopupMenuItem<String>).value, 'external');
      expect((noStore[1] as PopupMenuItem<String>).value, 'copy');
    });

    test('没地址时一项都没有', () {
      const noUrl = GalleryItem(id: 'g2', title: '没地址', source: 'nhentai');
      expect(galleryBrowserPopupItems(noUrl, null), isEmpty);
    });

    testWidgets('详情页有地址时 AppBar 有 ⋮ 浏览器菜单', (tester) async {
      const item = GalleryItem(
        id: 'g1',
        title: '本子一',
        source: 'o4',
        url: 'https://example.test/g/1',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryDetailScreen(source: _OGallery(), item: item),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('gallery-detail-browser-menu')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('gallery-detail-browser-menu')),
      );
      await tester.pump();
      expect(find.text('用默认浏览器打开'), findsOneWidget);
      expect(find.text('复制链接'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('详情页没地址时没有 ⋮ 浏览器菜单', (tester) async {
      const item = GalleryItem(id: 'g2', title: '没地址', source: 'o4');
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryDetailScreen(source: _OGallery(), item: item),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('gallery-detail-browser-menu')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  });
}

/// 批 O 测试用的假图库源：detail 直接返回空章节，chapter 为空。
class _OGallery extends GallerySource {
  @override
  String get id => 'o4';
  @override
  String get name => id;
  @override
  GalleryCategory get category => GalleryCategory.doujin;
  @override
  String get homepage => 'https://example.test/';
  @override
  Future<GalleryResult> home({int page = 1}) async =>
      GalleryResult(sourceId: id, sourceName: name);
  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      home(page: page);
  @override
  Future<GalleryDetail> detail(String id) async => GalleryDetail(
    // 详情返回的条目要和点进来的那条一致（有没有地址不能变），
    // 不然详情页加载完后 ⋮ 菜单会跟着变。
    item: GalleryItem(
      id: id,
      title: '本子一',
      source: 'o4',
      url: id == 'g1' ? 'https://example.test/g/1' : '',
    ),
  );
  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async =>
      const [];
}
