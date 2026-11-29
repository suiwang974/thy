import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taohuayuan/data/gallery_sources.dart';
import 'package:taohuayuan/models/gallery_item.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/official_player_layout.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/gallery_screen.dart';
import 'package:taohuayuan/ui/official_player_page.dart';
import 'package:taohuayuan/ui/widgets.dart';

void _phone(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(() {
    tester.view.resetDevicePixelRatio();
    tester.view.resetPhysicalSize();
  });
}

Future<Store> _store() async {
  SharedPreferences.setMockInitialValues({});
  final store = await Store.load();
  await store.setTranslateEnabled(false);
  return store;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('J-6 gallery items compare by source and id', () {
    const a = GalleryItem(id: 'g1', title: '一', source: 'wnacg');
    const b = GalleryItem(id: 'g1', title: '二（重建）', source: 'wnacg');
    const c = GalleryItem(id: 'g2', title: '一', source: 'wnacg');
    const d = GalleryItem(id: 'g1', title: '一', source: 'nhentai');
    expect(a, b);
    expect(a, isNot(c));
    expect(a, isNot(d));
    expect(a.hashCode, b.hashCode);
    expect(a.copyWith(originalUrl: 'https://example.test/o.jpg'), a);
  });

  test('J-6 gallery images carry the site homepage as Referer', () {
    expect(galleryImageHeaders(null), isEmpty);
    expect(galleryImageHeaders(_JGallery('j6-headers')), {
      'Referer': 'https://example.test/',
    });
  });

  testWidgets('J-1 video card cover is taller than square at two columns', (
    tester,
  ) async {
    _phone(tester);
    final store = await _store();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 120,
            child: VideoCard(
              item: const VideoItem(
                id: 'v1',
                title: '测试视频',
                source: 'fixture',
              ),
              store: store,
              onTap: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final ratio = tester.widget<AspectRatio>(
      find.byKey(const ValueKey('video-card-image')),
    );
    expect(ratio.aspectRatio, 0.8);
    // 批 N-8：手机上视频卡片 3 列 → 2 列（他 17:08 主页截图亲口定）。
    expect(ContentCardLayout.columns(390), 2);
    expect(ContentCardLayout.width(390), closeTo((390 - 20 - 6) / 2, 0.01));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('J-1 two-column shelf height fits the taller cover', (
    tester,
  ) async {
    _phone(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            final width = ContentCardLayout.width(390);
            expect(
              ContentCardLayout.videoHeight(context, width),
              closeTo(width / 0.8 + 86, 0.01),
            );
            return const SizedBox();
          },
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'J-6 rebuilding a gallery card with an equal item does not re-resolve its cover',
    (tester) async {
      final source = _JGallery('j6');
      final first = GalleryItem(id: 'g1', title: '本子一', source: 'j6');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 120,
              height: 240,
              child: GalleryCard(item: first, source: source, onTap: () {}),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(source.detailCalls, 1);
      source.resolved.complete(
        GalleryDetail(
          item: first.copyWith(originalUrl: 'https://example.test/o.jpg'),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('gallery-preview-original')),
        findsOneWidget,
      );
      // 列表刷新重建出一个新对象（同源同编号、标题变了）：不许重解析，
      // 已经出过图的卡片不许变回占位/重试。
      final rebuilt = GalleryItem(id: 'g1', title: '本子一（重建）', source: 'j6');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 120,
              height: 240,
              child: GalleryCard(item: rebuilt, source: source, onTap: () {}),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(source.detailCalls, 1);
      expect(
        find.byKey(const ValueKey('gallery-preview-original')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'J-8 gallery viewer defaults to vertical continuous reading with a mode switch',
    (tester) async {
      final source = _JViewerSource();
      await tester.pumpWidget(
        MaterialApp(
          home: GalleryViewerScreen(
            source: source,
            item: source.item,
            chapter: const GalleryChapter(id: '_', title: '原图'),
            vertical: true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(ListView), findsOneWidget);
      expect(find.byType(PageView), findsNothing);
      await tester.tap(find.byKey(const ValueKey('gallery-viewer-mode')));
      await tester.pump();
      expect(find.byType(PageView), findsOneWidget);
      expect(find.byType(ListView), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'J-4/J-5 official player page floats its bar over a full-screen view with a rotate button',
    (tester) async {
      var rotated = false;
      await tester.pumpWidget(
        MaterialApp(
          home: OfficialPlayerPage(
            onBack: () {},
            onReload: () {},
            onRetryDirect: () {},
            onToggleRotate: () => rotated = true,
            onToggleMute: () {},
            isMuted: true,
            isLandscape: false,
            // 批 Q-1：顶栏默认可见，点屏回调空实现（本测试只验布局）。
            controlsVisible: true,
            onPointerDown: () {},
            child: const SizedBox.expand(key: ValueKey('official-child')),
          ),
        ),
      );
      expect(find.byType(AppBar), findsNothing);
      expect(
        find.byKey(const ValueKey('official-player-rotate')),
        findsOneWidget,
      );
      final rect = tester.getRect(find.byKey(const ValueKey('official-child')));
      expect(rect.width, 800);
      expect(rect.height, 600);
      await tester.tap(find.byKey(const ValueKey('official-player-rotate')));
      expect(rotated, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  test('J-4 official layout forces a device-width viewport', () {
    expect(officialPlayerLayoutJs, contains('viewport'));
    expect(officialPlayerLayoutJs, contains('device-width'));
    expect(officialPlayerLayoutJs, contains('max-width:none'));
  });
}

class _JGallery extends GallerySource {
  _JGallery(this.id);
  @override
  final String id;
  int detailCalls = 0;
  final resolved = Completer<GalleryDetail>();
  @override
  String get name => id;
  @override
  GalleryCategory get category => GalleryCategory.doujin;
  @override
  String get homepage => 'https://example.test/';
  GalleryItem get item => GalleryItem(id: 'g1', title: '本子一', source: id);
  @override
  Future<GalleryResult> home({int page = 1}) async =>
      GalleryResult(sourceId: id, sourceName: name);
  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      home(page: page);
  @override
  Future<GalleryDetail> detail(String id) {
    detailCalls++;
    return resolved.future;
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async =>
      const [];
}

class _JViewerSource extends GallerySource {
  @override
  String get id => 'j8';
  @override
  String get name => id;
  @override
  GalleryCategory get category => GalleryCategory.doujin;
  @override
  String get homepage => 'https://example.test/';
  GalleryItem get item => const GalleryItem(id: 'g1', title: '本子', source: 'j8');
  @override
  Future<GalleryResult> home({int page = 1}) async =>
      GalleryResult(sourceId: id, sourceName: name);
  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      home(page: page);
  @override
  Future<GalleryDetail> detail(String id) async => GalleryDetail(
    item: item,
    chapters: const [GalleryChapter(id: '_', title: '原图', count: 2)],
  );
  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async =>
      const [
        GalleryPage(url: 'https://example.test/p1.jpg'),
        GalleryPage(url: 'https://example.test/p2.jpg'),
      ];
}
