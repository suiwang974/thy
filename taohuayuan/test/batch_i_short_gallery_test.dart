import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:taohuayuan/data/additional_short_sources.dart';
import 'package:taohuayuan/data/gallery_sources.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/gallery_item.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/content_translation.dart';
import 'package:taohuayuan/services/gallery_preview.dart';
import 'package:taohuayuan/services/shorts_feed.dart';
import 'package:taohuayuan/services/shorts_preload.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/short_title.dart';
import 'package:taohuayuan/ui/shorts_screen.dart';
import 'package:taohuayuan/ui/widgets.dart';

import 'support/fake_video_player.dart';
import 'support/fake_webview.dart';

VideoItem short(
  String id, {
  String source = 'redgifs',
  int seconds = 30,
  double aspect = 16 / 9,
  String? page,
}) => VideoItem(
  id: id,
  title: 'Title $id',
  source: source,
  durationSec: seconds,
  coverAspect: aspect,
  pageUrl: page,
);
http.Response jsonResponse(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json'},
);
String nextPage(Map<String, dynamic> props) =>
    '<script id="__NEXT_DATA__" type="application/json">'
    '${jsonEncode({
      'props': {'pageProps': props},
    })}</script>';
Map<String, dynamic> tikRow(int id) => {
  'id': id,
  'metadata': {'title': 'Original $id'},
  'poster': 'https://cdn.example.test/$id.jpg',
  'duration': 30,
};
Map<String, dynamic> soopRow() => {
  'title_no': 123,
  'title': 'SOOP original',
  'file_type': 'CATCH',
  'vod_category': '00130000',
  'hash_tags': ['섹시댄스'],
  'grade': 0,
  'auth': 'OPEN_ALL',
  'total_file_duration': 45000,
  'thumbnail_path': 'http://cdn.example.test/123.jpg',
};

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final throwing in [false, true]) {
    testWidgets(
      'I-7 empty search stream retries after bounded ${throwing ? 'errors' : 'empty pages'}',
      (tester) async {
        WebViewPlatform.instance = FakeWebViewPlatform();
        ShortsPlaybackGate.setPlayerActive(false);
        final store = await Store.load();
        final pages = <int>[];
        await tester.pumpWidget(
          MaterialApp(
            home: ShortsScreen(
              store: store,
              searchQuery: 'original query',
              searchItems: const [],
              searchPageLoader: (query, page) async {
                expect(query, 'original query');
                pages.add(page);
                if (throwing) throw StateError('temporary failure');
                return [];
              },
            ),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await tester.pump();
        }
        expect(pages, throwing ? [2, 2, 2] : [2, 3, 4]);
        expect(find.text('重试加载'), findsOneWidget);
        await tester.tap(find.text('重试加载'));
        for (var i = 0; i < 10; i++) {
          await tester.pump();
        }
        expect(pages, throwing ? [2, 2, 2, 2, 2, 2] : [2, 3, 4, 5, 6, 7]);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
  testWidgets(
    'I-7 standalone short route continues past empty pages and preloads the next two',
    (tester) async {
      WebViewPlatform.instance = FakeWebViewPlatform();
      ShortsPlaybackGate.setPlayerActive(false);
      final native = FakeVideoPlayerPlatform();
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = native;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      final store = await Store.load();
      await store.setTranslateEnabled(false);
      final pages = <int>[];
      await tester.pumpWidget(
        MaterialApp(
          home: ShortsScreen(
            store: store,
            searchQuery: 'original query',
            searchItems: const [],
            searchPageLoader: (query, page) async {
              pages.add(page);
              if (page < 4) return [];
              return List.generate(
                4,
                (index) => VideoItem(
                  id: 'recovered-short-$index',
                  title: 'Recovered $index',
                  source: 'rule34videos',
                  durationSec: 120,
                  streamUrl: 'https://example.test/recovered-$index.mp4',
                ),
              );
            },
          ),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(pages, [2, 3, 4]);
      expect(find.byType(PageView), findsOneWidget);
      expect(native.streams.length, greaterThanOrEqualTo(3));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 25));
      expect(tester.takeException(), isNull);
    },
  );
  test('I-7 all seven actual adapters are registered; Rule34 long/unknown excluded', () {
    final ids = shortVideoSources().map((s) => s.id).toSet();
    expect(
      ids,
      containsAll([
        'redgifs',
        'swag',
        'shorties',
        'popkontv',
        'soop',
        'tikporn',
        'rule34videos',
      ]),
    );
    expect(
      isVerticalShort(short('a', source: 'rule34videos', seconds: 60)),
      isTrue,
    );
    expect(
      isVerticalShort(short('b', source: 'rule34videos', seconds: 0)),
      isFalse,
    );
    expect(
      isVerticalShort(short('c', source: 'rule34videos', seconds: 900)),
      isFalse,
    );
    expect(
      isVerticalShort(
        short('d', source: 'rule34videos', seconds: 0, aspect: 9 / 16),
      ),
      isTrue,
    );
    expect(isVerticalShort(short('e', source: 'kfan2')), isFalse);
  });
  test('I-7 source cursors advance beyond first pages, empty sources do not starve feed', () async {
    final empty = _Paged('soop', emptyThrough: 2);
    final available = _Paged('redgifs');
    final pager = ShortsPager([empty, available]);
    final first = await pager.next(minItems: 20, rounds: 3);
    expect(empty.pages, [1, 2, 3]);
    expect(available.pages, [1, 2, 3]);
    expect(first, hasLength(4));
    final second = await pager.next(minItems: 20, rounds: 3);
    expect(available.pages, [1, 2, 3, 4, 5, 6]);
    expect(second, hasLength(6));
    expect({...first, ...second}.map((v) => v.id).toSet(), hasLength(10));
  });
  test(
    'I-7 simultaneous next requests coalesce and duplicates are removed',
    () async {
      final source = _Paged('redgifs', duplicate: true);
      final pager = ShortsPager([source]);
      final first = pager.next(minItems: 1);
      final second = pager.next(minItems: 1);
      expect(await first, hasLength(1));
      expect(await second, hasLength(1));
      expect(source.pages, [1]);
      expect(await pager.next(minItems: 1, rounds: 1), hasLength(1));
      expect(source.pages, [1, 2]);
    },
  );
  test('I-7 source errors remain retryable; explicit exhaustion stops that source only', () async {
    final failing = _Paged('soop', fail: true);
    final ended = _Paged('popkontv', ended: true);
    final pager = ShortsPager([failing, ended]);
    await pager.next(minItems: 30, rounds: 2);
    expect(failing.pages, [1, 1]);
    expect(ended.pages, [1]);
    failing.fail = false;
    final recovered = await pager.next(minItems: 1);
    expect(recovered.single.source, 'soop');
    expect(failing.pages, [1, 1, 1]);
  });
  test(
    'I-7 Popkon actual POST pagination and detail playback protocol',
    () async {
      final pages = <int>[];
      final source = PopkonSource(
        client: MockClient((request) async {
          expect(request.method, 'POST');
          final body = jsonDecode(request.body);
          expect(body['partnerCode'], 'P-00001');
          if (request.url.path.endsWith('/detail')) {
            expect(body['idx'], 123);
            return jsonResponse({
              'statusCd': 'S2000',
              'data': {
                'pk_code': 123,
                'vodAddress': 'https://cdn.example.test/123.mp4',
              },
            });
          }
          pages.add(body['pageNum']);
          expect(body['groupCode'], 20);
          return jsonResponse({
            'statusCd': 'S2000',
            'data': {
              'totalCnt': 90,
              'vodList': [
                {
                  'idx': 123,
                  'vodTitle': 'Original',
                  'thumbnailUrl': 'https://cdn.example.test/123.jpg',
                  'viewCntComma': '1,234',
                },
              ],
            },
          });
        }),
      );
      final page = await source.home(page: 4);
      expect(page.error, isNull);
      expect(pages, [4]);
      expect(page.items.single.views, 1234);
      expect(page.hasNext, isTrue);
      final media = await source.resolvePlayback(page.items.single.id);
      expect(media!.url, 'https://cdn.example.test/123.mp4');
      expect(media.headers['Referer'], 'https://www.popkontv.com/');
      expect(await source.resolvePlayback('invalid'), isNull);
    },
  );
  test(
    'I-7 SOOP uses CATCH and original tags; paid/unrelated rows are excluded',
    () async {
      final row = soopRow();
      final parsed = SoopShortSource.parseRows([
        row,
        {...row, 'title_no': 2, 'file_type': 'NORMAL'},
        {...row, 'title_no': 3, 'is_paid': true, 'ppv': true},
        {...row, 'title_no': 4, 'grade': 19},
        {
          ...row,
          'title_no': 5,
          'hash_tags': ['gaming'],
        },
      ]);
      expect(parsed, hasLength(1));
      expect(parsed.single.durationSec, 45);
      expect(parsed.single.poster, startsWith('https://'));
      final source = SoopShortSource(
        client: MockClient((request) async {
          expect(request.url.host, 'sch.sooplive.co.kr');
          expect(request.url.queryParameters['szFileType'], 'CATCH');
          expect(request.url.queryParameters['nPageNo'], '7');
          return jsonResponse({
            'RESULT': 1,
            'DATA': [row],
            'HAS_MORE_LIST': true,
          });
        }),
      );
      final result = await source.home(page: 7);
      expect(result.items, hasLength(1));
      expect(result.hasNext, isTrue);
    },
  );
  test(
    'I-7 SOOP resolves public HLS only and refuses login/subscription',
    () async {
      var locked = false;
      final source = SoopShortSource(
        client: MockClient((request) async {
          expect(request.method, 'POST');
          expect(request.body, contains('nTitleNo=123'));
          return jsonResponse({
            'result': 1,
            'data': {
              ...soopRow(),
              'flag': 'SUCCEED',
              'is_public': 1,
              'adult_status': locked ? 'notLogin' : '',
              'files': [
                {'hide': 'N', 'file': 'https://cdn.example.test/123.m3u8'},
              ],
            },
          });
        }),
      );
      expect(
        (await source.resolvePlayback('soop-123'))!.url,
        'https://cdn.example.test/123.m3u8',
      );
      locked = true;
      expect(await source.resolvePlayback('soop-123'), isNull);
    },
  );
  test(
    'I-7 TikPorn follows related-video cursor, never re-requests the home page',
    () async {
      final paths = <String>[];
      final source = TikPornSource(
        client: MockClient((request) async {
          paths.add(request.url.path);
          final props = request.url.path == '/'
              ? {
                  'videos': {
                    'data': [tikRow(1)],
                  },
                }
              : {
                  'initialRelatedVideos': {
                    'data': [tikRow(1), tikRow(2)],
                  },
                };
          return http.Response(nextPage(props), 200);
        }),
      );
      expect((await source.home()).items.single.id, 'tikporn-1');
      expect((await source.home(page: 2)).items.single.id, 'tikporn-2');
      expect(paths, ['/', '/video/1']);
      await source.home(page: 2);
      expect(paths, hasLength(2));
    },
  );
  test(
    'I-7 TikPorn current detail provides media, malformed pages fail visibly',
    () async {
      final source = TikPornSource(
        client: MockClient(
          (request) async => http.Response(
            nextPage({
              'firstVideo': {
                ...tikRow(9),
                'source': {'src': 'https://cdn.example.test/9.mp4'},
              },
            }),
            200,
          ),
        ),
      );
      expect(
        (await source.resolvePlayback('tikporn-9'))!.url,
        'https://cdn.example.test/9.mp4',
      );
      expect(
        () => TikPornSource.parsePage('<html>blocked</html>'),
        throwsFormatException,
      );
    },
  );
  testWidgets(
    'I-7 manual title translation when auto is off; failure preserves original',
    (tester) async {
      var calls = 0;
      final queue = ContentTranslationQueue(
        translate: (_, _, _) async {
          calls++;
          return calls == 1 ? null : '中文标题';
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ShortTitle(
              title: 'Original title',
              autoTranslate: false,
              queue: queue,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, 0);
      expect(find.text('Original title'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('short-title-translate')));
      await tester.pumpAndSettle();
      expect(find.text('Original title'), findsOneWidget);
      await tester.tap(find.text('翻译失败，点一下重试'));
      await tester.pumpAndSettle();
      expect(find.text('中文标题'), findsOneWidget);
      queue.dispose();
    },
  );
  testWidgets('I-7 automatic title translation follows the global switch', (
    tester,
  ) async {
    final queue = ContentTranslationQueue(translate: (_, _, _) async => '自动翻译');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ShortTitle(
            title: 'Automatic title',
            autoTranslate: true,
            queue: queue,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('自动翻译'), findsOneWidget);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ShortTitle(
            title: 'Automatic title',
            autoTranslate: false,
            queue: queue,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Automatic title'), findsOneWidget);
    queue.dispose();
  });
  testWidgets(
    'I-7 thumbnail appears while original resolves, original replaces it',
    (tester) async {
      final source = _DelayedGallery();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 120,
              height: 240,
              child: GalleryCard(
                item: source.item,
                source: source,
                onTap: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('gallery-preview-thumbnail')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('gallery-preview-original')),
        findsNothing,
      );
      source.resolved.complete(
        GalleryDetail(
          item: source.item.copyWith(
            originalUrl: 'https://example.test/original.jpg',
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      final original = tester.widget<QualityImage>(
        find.byKey(const ValueKey('gallery-preview-original')),
      );
      expect(original.url, 'https://example.test/original.jpg');
      expect(original.placeholder, isNotNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
  test('I-7 preview jobs run at most three at once and discard invisible queued work', () async {
    final source = _BurstGallery();
    var active = true;
    final jobs = [
      for (var i = 0; i < 6; i++)
        GalleryPreview.load(
          source,
          source.item('$i'),
          isActive: i == 5 ? () => active : () => true,
        ),
    ];
    final cancelled = jobs.last.then(
      (_) => false,
      onError: (Object error) => error is GalleryPreviewCancelled,
    );
    expect(source.calls, ['0', '1', '2']);
    active = false;
    GalleryPreview.releaseInactive();
    expect(await cancelled, isTrue);
    for (var i = 0; i < 5; i++) {
      source.pending['$i']!.complete(
        GalleryDetail(
          item: source
              .item('$i')
              .copyWith(originalUrl: 'https://example.test/$i.jpg'),
        ),
      );
      await Future<void>.delayed(Duration.zero);
    }
    await Future.wait(jobs.take(5));
    expect(source.calls, ['0', '1', '2', '3', '4']);
    expect(source.maxRunning, 3);
  });
  test(
    'I-7 failed original-preview resolution can be requested again',
    () async {
      final source = _RetryGallery();
      await expectLater(
        GalleryPreview.load(source, source.item),
        throwsStateError,
      );
      expect(
        (await GalleryPreview.load(source, source.item)).originalUrl,
        'https://example.test/recovered.jpg',
      );
      expect(source.calls, 2);
    },
  );
  test(
    'I-7 original-preview cache reuses work, failures are retryable',
    () async {
      final source = _DelayedGallery();
      final first = GalleryPreview.load(source, source.item);
      final second = GalleryPreview.load(source, source.item);
      expect(identical(first, second), isTrue);
      source.resolved.complete(
        GalleryDetail(
          item: source.item.copyWith(
            originalUrl: 'https://example.test/original.jpg',
          ),
        ),
      );
      expect((await first).originalUrl, endsWith('/original.jpg'));
      expect(source.calls, 1);
    },
  );
}

class _Paged extends Source {
  _Paged(
    this.id, {
    this.emptyThrough = 0,
    this.duplicate = false,
    this.ended = false,
    this.fail = false,
  });
  @override
  final String id;
  @override
  String get name => id;
  final int emptyThrough;
  final bool duplicate, ended;
  bool fail;
  final pages = <int>[];
  @override
  Future<SourceResult> home({int page = 1}) async {
    pages.add(page);
    await Future<void>.delayed(Duration.zero);
    final value = short('$id-$page', source: id);
    return SourceResult(
      sourceId: id,
      sourceName: name,
      error: fail ? 'offline' : null,
      hasNext: ended ? false : null,
      items: ended || page <= emptyThrough ? [] : [value, if (duplicate) value],
    );
  }

  @override
  Future<SourceResult> search(String query) => home();
}

class _DelayedGallery extends GallerySource {
  static int index = 0;
  _DelayedGallery() : suffix = index++;
  final int suffix;
  final resolved = Completer<GalleryDetail>();
  int calls = 0;
  @override
  String get id => 'delayed$suffix';
  @override
  String get name => id;
  @override
  GalleryCategory get category => GalleryCategory.photo;
  @override
  String get homepage => 'https://example.test/';
  GalleryItem get item => GalleryItem(
    id: 'gallery',
    title: 'Gallery title',
    source: id,
    cover: 'https://example.test/tiny.jpg',
  );
  @override
  Future<GalleryResult> home({int page = 1}) async =>
      GalleryResult(sourceId: id, sourceName: name);
  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      home(page: page);
  @override
  Future<GalleryDetail> detail(String id) {
    calls++;
    return resolved.future;
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async =>
      const [];
}

class _BurstGallery extends GallerySource {
  final calls = <String>[];
  final pending = <String, Completer<GalleryDetail>>{};
  int running = 0, maxRunning = 0;
  @override
  String get id => 'batch-i-burst';
  @override
  String get name => id;
  @override
  GalleryCategory get category => GalleryCategory.photo;
  @override
  String get homepage => 'https://example.test/';
  GalleryItem item(String id) =>
      GalleryItem(id: id, title: id, source: this.id);
  @override
  Future<GalleryResult> home({int page = 1}) async =>
      GalleryResult(sourceId: id, sourceName: name);
  @override
  Future<GalleryResult> search(String query, {int page = 1}) =>
      home(page: page);
  @override
  Future<GalleryDetail> detail(String id) {
    calls.add(id);
    running++;
    if (running > maxRunning) maxRunning = running;
    return (pending[id] = Completer<GalleryDetail>()).future.whenComplete(
      () => running--,
    );
  }

  @override
  Future<List<GalleryPage>> chapter(String id, String chapterId) async =>
      const [];
}

class _RetryGallery extends _DelayedGallery {
  @override
  Future<GalleryDetail> detail(String id) async {
    calls++;
    if (calls == 1) throw StateError('offline');
    return GalleryDetail(
      item: item.copyWith(originalUrl: 'https://example.test/recovered.jpg'),
    );
  }
}
