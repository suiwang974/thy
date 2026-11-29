import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:taohuayuan/data/gallery_sources.dart';
import 'package:taohuayuan/models/gallery_item.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/home_sections.dart';
import 'package:taohuayuan/services/recommend.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/content_categories.dart';
import 'package:taohuayuan/ui/gallery_screen.dart';
import 'package:taohuayuan/ui/home_screen.dart';
import 'package:taohuayuan/ui/widgets.dart';

import 'support/fake_webview.dart';

VideoItem video(
  String id, {
  String source = 'niacg',
  List<String> tags = const [],
  String? page,
}) => VideoItem(
  id: id,
  title: '测试视频 $id',
  source: source,
  keywords: tags,
  pageUrl: page,
);
Future<Store> store() async {
  SharedPreferences.setMockInitialValues({});
  final value = await Store.load();
  await value.setTranslateEnabled(false);
  return value;
}

Future<void> phone(
  WidgetTester tester, {
  double width = 390,
  double height = 844,
}) async {
  await tester.binding.setSurfaceSize(Size(width, height));
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, height);
  addTearDown(() async {
    await tester.binding.setSurfaceSize(null);
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<void> capture(WidgetTester tester, GlobalKey key, String name) async {
  final dir = Platform.environment['BATCH_I_EVIDENCE'];
  if (dir == null) return;
  await tester.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    await Directory(dir).create(recursive: true);
    await File('$dir/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

Widget testApp({required Widget home, TransitionBuilder? builder}) {
  final theme = ThemeData.dark();
  final evidence = Platform.environment['BATCH_I_EVIDENCE'] != null;
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme.copyWith(
      scaffoldBackgroundColor: const Color(0xFF141419),
      colorScheme: const ColorScheme.dark(primary: Colors.pinkAccent),
      appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF141419)),
      textTheme: evidence
          ? theme.textTheme.apply(fontFamily: 'EvidenceSans')
          : theme.textTheme,
    ),
    builder: (context, child) {
      final surface = Material(child: child);
      return builder == null ? surface : builder(context, surface);
    },
    home: home,
  );
}

void main() {
  setUpAll(() async {
    // Optional local visual evidence: use real CJK/icon fonts instead of Ahem.
    // Production assets and the ordinary widget-test path are unchanged.
    if (Platform.environment['BATCH_I_EVIDENCE'] == null) return;
    for (final font in {
      'EvidenceSans': '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc',
      'MaterialIcons': '/home/hatch/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    }.entries) {
      final loader = FontLoader(font.key);
      loader.addFont(
        Future.value(
          ByteData.sublistView(await File(font.value).readAsBytes()),
        ),
      );
      await loader.load();
    }
  });
  setUp(() {
    WebViewPlatform.instance = FakeWebViewPlatform();
  });
  test(
    'I-4 unique ids/pages, recommendations first, only displayed reserved',
    () {
      final ranked = [
        video('r1', page: 'https://niacg.com/video/1/'),
        video('r1'),
        video('alias', page: 'https://www.xpicvid.org/video/1/#watch'),
        video('r2'),
        video('three', source: 'kfan2'),
        video('domestic', source: 'lianzu11'),
        video('foreign', source: 'eporner'),
        video('off', source: 'xvideos'),
      ];
      final sections = homeDisplaySections(
        ranked,
        [video('r1', source: 'redgifs'), video('short', source: 'redgifs')],
        {'xvideos'},
        limit: 2,
      );
      expect(sections['推荐']!.map((v) => v.id), ['r1', 'r2']);
      expect(
        homeSectionItems('3D区', [
          video('same', source: 'eporner'),
          video('same'),
        ], {}).single.source,
        'niacg',
      );
      expect(sections['3D区']!.map((v) => v.id), ['three']);
      expect(sections['国产区']!.map((v) => v.id), ['domestic']);
      expect(sections['外国区']!.map((v) => v.id), ['foreign']);
      expect(sections['短视频区']!.map((v) => v.id), ['short']);
      final ids = sections.values.expand((v) => v).map((v) => v.id).toList();
      expect(ids.toSet(), hasLength(ids.length));
      expect(homeSectionItems('3D区', ranked, {}).map((v) => v.id), [
        'r1',
        'r2',
        'three',
      ]);
    },
  );
  test('I-4 all five populated shelves contain no shared video', () {
    final ranked = [
      ...List.generate(14, (i) => video('3d$i')),
      ...List.generate(14, (i) => video('cn$i', source: 'lianzu11')),
      ...List.generate(14, (i) => video('foreign$i', source: 'eporner')),
    ];
    final sections = homeDisplaySections(ranked, [
      video('3d0', source: 'redgifs'),
      video('short', source: 'redgifs'),
    ], {});
    expect(sections.values.every((v) => v.isNotEmpty), isTrue);
    final ids = sections.values.expand((v) => v).map((v) => v.id).toList();
    expect(ids.toSet(), hasLength(ids.length));
    // 批 N-7a：推荐每源上限 3。夹具只有 3 个源（niacg/lianzu11/eporner），
    // 12 个位置只填满 9 条（3+3+3）；被截掉的 3d3 起仍能进 3D 区。
    expect(sections['推荐'], hasLength(9));
    expect(sections['3D区']!.first.id, '3d3');
  });
  testWidgets('I-1 tiny plain corner text, title favorites below pictures', (
    tester,
  ) async {
    await phone(tester);
    final local = await store();
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: testApp(
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(
                  width: 120,
                  height: 236,
                  child: VideoCard(
                    item: const VideoItem(
                      id: 'badge',
                      title: '中文字幕视频的两行长标题',
                      source: 'niacg',
                      resolution: '1080p',
                      durationSec: 62,
                      keywords: ['COS', '0:44'],
                    ),
                    store: local,
                    onTap: () {},
                  ),
                ),
                SizedBox(
                  width: 120,
                  height: 236,
                  child: GalleryCard(
                    item: const GalleryItem(
                      id: 'gallery',
                      title: '图集标题',
                      source: 'fake',
                      pageCount: 62,
                      likes: 15,
                    ),
                    store: local,
                    onTap: () {},
                  ),
                ),
                SizedBox(
                  width: 120,
                  height: 236,
                  child: VideoCard(
                    item: video('unknown'),
                    store: local,
                    onTap: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final first = find.byType(VideoCard).first;
    final image = find.descendant(
      of: first,
      matching: find.byKey(const ValueKey('video-card-image')),
    );
    final rect = tester.getRect(image);
    expect(rect.width, 120);
    expect(rect.height, 150);
    expect(
      find.descendant(of: image, matching: find.byType(IconButton)),
      findsNothing,
    );
    expect(find.byIcon(Icons.play_circle_fill), findsNothing);
    expect(find.byIcon(Icons.play_circle_outline), findsNothing);
    expect(find.byIcon(Icons.download), findsNothing);
    final badges = find.text('[1080p] [中字]');
    final duration = find.text('1:02');
    final likes = find.descendant(of: first, matching: find.text('❤ —'));
    for (final text in [badges, duration, likes]) {
      expect(tester.widget<Text>(text).style!.fontSize, lessThanOrEqualTo(10));
      expect(
        find.ancestor(
          of: text,
          matching: find.byWidgetPredicate(
            (w) => w is Container && w.decoration != null,
          ),
        ),
        findsNothing,
      );
    }
    expect(tester.getRect(badges).top, rect.top + 4);
    expect(rect.right - tester.getRect(badges).right, lessThanOrEqualTo(5));
    expect(tester.getRect(likes).left, rect.left + 4);
    expect(rect.bottom - tester.getRect(duration).bottom, lessThanOrEqualTo(5));
    expect(
      tester
          .getRect(
            find.descendant(
              of: first,
              matching: find.byKey(const ValueKey('video-card-favorite')),
            ),
          )
          .top,
      greaterThan(rect.bottom),
    );
    expect(find.text('[62页]'), findsOneWidget);
    expect(find.text('❤ 15'), findsOneWidget);
    expect(find.text('时长未知'), findsOneWidget);
    expect(find.text('0:44'), findsNothing);
    final gallery = tester.getRect(
      find.byKey(const ValueKey('gallery-card-image')),
    );
    expect(
      tester.getRect(find.byKey(const ValueKey('gallery-card-favorite'))).top,
      greaterThan(gallery.bottom),
    );
    await capture(tester, key, 'card-corners');
    expect(tester.takeException(), isNull);
  });
  for (final width in [320.0, 390.0, 480.0]) {
    for (final scale in [1.0, 1.4]) {
      testWidgets(
        'I-2 two full columns at $width, text scale $scale; scrolling',
        (tester) async {
          await phone(tester, width: width);
          final local = await store();
          final key = GlobalKey();
          await tester.pumpWidget(
            RepaintBoundary(
              key: key,
              child: testApp(
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!,
                ),
                home: HomeCategoryScreen(
                  title: '推荐',
                  fetchPages: false,
                  store: local,
                  items: List.generate(
                    12,
                    (i) => ScoredItem(
                      video('长标题测试$i', tags: ['COS', 'CG']),
                      0,
                      '推荐',
                    ),
                  ),
                  onOpen: (_, {playlist}) {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final images = find.byKey(const ValueKey('video-card-image'));
          final a = tester.getRect(images.at(0)),
              b = tester.getRect(images.at(1)),
              c = tester.getRect(images.at(2));
          // 批 N-8：两列。a/b 同行，c 是下一行首张；行尾卡贴右沿、间距 6。
          expect(a.top, b.top);
          expect(c.top, greaterThan(b.top));
          expect(b.right, lessThanOrEqualTo(width - 9));
          expect(b.left - a.right, closeTo(6, .01));
          expect(a.height, closeTo(a.width / 0.8, .01));
          expect(tester.takeException(), isNull);
          if (width == 390 && scale == 1) {
            await capture(tester, key, 'video-list');
          }
          await tester.drag(find.byType(GridView), const Offset(0, -800));
          await tester.pumpAndSettle();
          await tester.drag(find.byType(GridView), const Offset(0, 1000));
          await tester.pumpAndSettle();
          expect(find.text('测试视频 长标题测试0'), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
  testWidgets('I-2/I-4 home reserves recommendations; both axes scroll', (
    tester,
  ) async {
    await phone(tester);
    final local = await store();
    // 批 N-7a：推荐每源上限 3，单源夹具只能填满 3 张卡、横栏滑不动。
    // 改成 4 个源各 12 条，推荐 3×4=12 张卡，横滑和“无重复”都照旧验。
    await local.saveFeedCache([
      ...List.generate(12, (i) => video('kfan$i', source: 'kfan2', tags: ['COS'])),
      ...List.generate(12, (i) => video('hub$i', source: '91hub', tags: ['COS'])),
      ...List.generate(12, (i) => video('ep$i', source: 'eporner', tags: ['COS'])),
      ...List.generate(12, (i) => video('r34$i', source: 'rule34videos', tags: ['COS'])),
    ]);
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: testApp(
          home: HomeScreen(store: local, autoLoad: false, onAuthorTap: (_) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final shelf = find.byKey(const ValueKey('home-shelf-推荐'));
    final cards = find.descendant(of: shelf, matching: find.byType(VideoCard));
    final rects = List.generate(3, (i) => tester.getRect(cards.at(i)));
    // 批 N-8：两列，390 宽一屏只露 2 张卡（第 3 张在右沿外）。
    expect(rects[1].right, lessThanOrEqualTo(380));
    expect(rects[1].left - rects[0].right, closeTo(6, .01));
    final firstId = tester.widget<VideoCard>(cards.first).item.id;
    await capture(tester, key, 'home');
    await tester.drag(shelf, const Offset(-1300, 0));
    await tester.pumpAndSettle();
    expect(tester.widget<VideoCard>(cards.first).item.id, isNot(firstId));
    await tester.drag(shelf, const Offset(1800, 0));
    await tester.pumpAndSettle();
    expect(tester.widget<VideoCard>(cards.first).item.id, firstId);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home-more-3D区')),
      180,
      scrollable: find.byType(Scrollable).first,
    );
    final ids = tester
        .widgetList<VideoCard>(find.byType(VideoCard))
        .map((c) => c.item.id)
        .toList();
    expect(ids.toSet(), hasLength(ids.length));
    expect(find.textContaining('右侧幻灯片'), findsNothing);
    await tester.drag(find.byType(ListView).first, const Offset(0, 2000));
    await tester.pumpAndSettle();
    expect(find.text('桃花源'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'I-5 fixed category choices, opaque panel, highlight, dismissal and filtering',
    (tester) async {
      await phone(tester);
      final local = await store();
      final key = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: testApp(
            home: HomeCategoryScreen(
              title: '推荐',
              fetchPages: false,
              store: local,
              items: [
                ScoredItem(video('cos', tags: ['cosplay', '0:44']), 0, ''),
                ScoredItem(video('manga', tags: ['manga', '6:02']), 0, ''),
              ],
              onOpen: (_, {playlist}) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('category-filter')));
      await tester.pumpAndSettle();
      final dropdown = tester.widget<DropdownButtonFormField<String>>(
        find.byType(DropdownButtonFormField<String>).first,
      );
      expect(dropdown.barrierDismissible, isTrue);
      final button = tester
          .widgetList<DropdownButton<String>>(
            find.byType(DropdownButton<String>),
          )
          .first;
      expect(button.items!.map((i) => i.value), contentCategories);
      expect(button.dropdownColor!.a, 1);
      for (final label in contentCategories) {
        final option = find.byKey(ValueKey('dropdown-类别-$label')).last;
        expect(option, findsOneWidget);
        expect(tester.getRect(option).top, greaterThanOrEqualTo(0));
        expect(tester.getRect(option).bottom, lessThan(844));
      }
      final selected = tester.widget<Container>(
        find.byKey(const ValueKey('dropdown-类别-全部')).last,
      );
      expect((selected.decoration! as BoxDecoration).color, isNotNull);
      expect(find.text('0:44'), findsNothing);
      expect(find.text('6:02'), findsNothing);
      await capture(tester, key, 'category-dropdown');
      await tester.tapAt(const Offset(380, 800));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('dropdown-类别-CG')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('category-filter')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('dropdown-类别-COS')).last);
      await tester.pumpAndSettle();
      expect(find.text('测试视频 cos'), findsOneWidget);
      expect(find.text('测试视频 manga'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'J-7 gallery filter is a website-source selector, not the video categories',
    (tester) async {
      await phone(tester);
      final local = await store();
      final source = _GalleryFeed();
      await tester.pumpWidget(
        testApp(
          home: GallerySectionScreen(
            title: '本本推荐',
            category: GalleryCategory.doujin,
            store: local,
            sources: [source],
            initialItems: [(source, source.item)],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('gallery-source-filter')));
      await tester.pumpAndSettle();
      final button = tester
          .widgetList<DropdownButton<String>>(
            find.byType(DropdownButton<String>),
          )
          .first;
      expect(button.items!.map((i) => i.value), ['全部源', '图集']);
      expect(
        button.items!.map((i) => i.value),
        isNot(containsAll(contentCategories)),
      );
      await tester.tap(find.byKey(const ValueKey('dropdown-网址源-图集')).last);
      await tester.pumpAndSettle();
      expect(find.byType(GalleryCard), findsOneWidget);
      // 封面原图解析失败会自己重试两次（1s、2s 退避），把退避计时器跑完再收尾。
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
    },
  );
  test('I-3 no slideshow hints or internal environment notes', () {
    final forbidden = [
      '右侧幻灯片查看更多',
      'VM 下',
      '待手机验',
      '待隐藏 WebView',
      '内部备注',
      '调试模式',
      '内置浏览器跟真浏览器一样',
      '嗅到的直链播就没有广告',
      '这个站本身没广告',
      '常被验证拦住',
      '已自动切到能打开',
      'TODO:',
    ];
    for (final file
        in Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))) {
      final lines = file
          .readAsLinesSync()
          .where((l) => !l.trimLeft().startsWith('//'))
          .join('\n');
      for (final text in forbidden) {
        expect(lines, isNot(contains(text)), reason: '${file.path}: $text');
      }
    }
  });
}

class _GalleryFeed extends GallerySource {
  final queries = <String>[];
  final item = const GalleryItem(
    id: 'batch-i-gallery',
    title: '图集',
    source: 'batch-i-gallery',
  );
  @override
  String get id => 'batch-i-gallery';
  @override
  String get name => '图集';
  @override
  String get homepage => 'https://example.test';
  @override
  GalleryCategory get category => GalleryCategory.doujin;
  @override
  Future<GalleryResult> home({int page = 1}) async =>
      GalleryResult(sourceId: id, sourceName: name, items: [item]);
  @override
  Future<GalleryResult> search(String query, {int page = 1}) async {
    queries.add(query);
    return home(page: page);
  }

  @override
  Future<GalleryDetail> detail(String id) async => GalleryDetail(item: item);
  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async =>
      const [];
}
