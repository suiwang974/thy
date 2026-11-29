import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/shorts_preload.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/services/stream_resolver.dart';
import 'package:taohuayuan/ui/widgets.dart';
import 'package:video_player/video_player.dart';

/// 批 M-5 · 省流量开关：
/// ① Store.dataSaver 默认关、持久化、ValueNotifier 跟着变；
/// ② 开时短视频不预载（preloadAhead 视为 0）；
/// ③ 开时封面只用小图，没小图显示占位、点一下才下原图。

VideoItem _item(String id) => VideoItem(id: id, title: 't', source: 'eporner');

/// 假建造：只建播放器、不 initialize（见 shorts_preload_test.dart）。
ShortControllerBuilder _fakeBuilder(Map<String, int> calls) {
  return (VideoItem item) async {
    calls[item.id] = (calls[item.id] ?? 0) + 1;
    return PreloadedShort(
      VideoPlayerController.networkUrl(
        Uri.parse('https://example.com/${item.id}.mp4'),
      ),
      const ResolvedStream('https://example.com/x.mp4'),
    );
  };
}

void main() {
  test('Store.dataSaver 默认关、持久化、Listenable 跟着变', () async {
    SharedPreferences.setMockInitialValues({});
    final store = await Store.load();
    expect(store.dataSaver, isFalse);
    expect(store.dataSaverListenable.value, isFalse);
    await store.setDataSaver(true);
    expect(store.dataSaver, isTrue);
    expect(store.dataSaverListenable.value, isTrue);
    // 重载：持久化了，还在
    final reloaded = await Store.load();
    expect(reloaded.dataSaver, isTrue);
    await reloaded.setDataSaver(false);
    expect(reloaded.dataSaver, isFalse);
    expect(reloaded.dataSaverListenable.value, isFalse);
  });

  test('省流量开时短视频不预载，关时只预载下一条', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: _fakeBuilder(calls));
    addTearDown(preloader.dispose);
    final items = [_item('a'), _item('b'), _item('c'), _item('d')];
    preloader.dataSaver = true;
    preloader.precache(items, 0);
    expect(calls, isEmpty);
    expect(preloader.pooledControllerCount, 0);
    preloader.dataSaver = false;
    preloader.precache(items, 0);
    expect(calls.keys.toSet(), {'b'});
    // take 掉预载的播放器，避免悬空
    final got = await preloader.take(_item('b'));
    await got?.controller.dispose();
  });

  Future<void> pumpThumb(
    WidgetTester tester,
    VideoItem item, {
    required bool dataSaver,
  }) async {
    // 批 M-1 的教训：QualityImage 在 initState 里发起真实 I/O，
    // pumpWidget 本身要包进 runAsync 里，不然假时间区里等不到回包。
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PosterThumb(item: item, dataSaver: dataSaver),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
  }

  testWidgets('省流量开时封面只用小图', (tester) async {
    const item = VideoItem(
      id: 'x-1',
      title: 't',
      source: 'xhamster',
      poster: 'https://example.com/big.jpg',
      thumbPoster: 'https://example.com/thumb.jpg',
    );
    await pumpThumb(tester, item, dataSaver: true);
    final image = tester.widget<QualityImage>(find.byType(QualityImage));
    expect(image.url, 'https://example.com/thumb.jpg');
  });

  testWidgets('省流量开、没小图时显示占位，点一下才下原图', (tester) async {
    const item = VideoItem(
      id: 'x-2',
      title: 't',
      source: 'xhamster',
      poster: 'https://example.com/big.jpg',
    );
    await pumpThumb(tester, item, dataSaver: true);
    expect(find.byType(QualityImage), findsNothing);
    expect(find.text('点一下加载原图'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('点一下加载原图'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
    final image = tester.widget<QualityImage>(find.byType(QualityImage));
    expect(image.url, 'https://example.com/big.jpg');
  });

  testWidgets('省流量关时没小图直接下原图', (tester) async {
    const item = VideoItem(
      id: 'x-3',
      title: 't',
      source: 'xhamster',
      poster: 'https://example.com/big.jpg',
    );
    await pumpThumb(tester, item, dataSaver: false);
    final image = tester.widget<QualityImage>(find.byType(QualityImage));
    expect(image.url, 'https://example.com/big.jpg');
  });
}
