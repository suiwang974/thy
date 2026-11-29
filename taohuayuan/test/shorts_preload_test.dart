import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/shorts_preload.dart';
import 'package:taohuayuan/services/stream_resolver.dart';
import 'package:video_player/video_player.dart';

VideoItem item(String id) => VideoItem(id: id, title: 't', source: 'eporner');

/// 假建造：只建播放器、不 initialize（单元测试里没有平台实现，
/// initialize 会调平台通道；建播放器本身不调平台，dispose 也不调——
/// video_player 2.14.1 的 dispose 在没 initialize 时直接跳过平台释放）。
/// 每个测试结束时把到手的播放器 dispose 掉。
ShortControllerBuilder fakeBuilder(Map<String, int> calls) {
  return (VideoItem item) async {
    calls[item.id] = (calls[item.id] ?? 0) + 1;
    return PreloadedShort(
      VideoPlayerController.networkUrl(
          Uri.parse('https://example.com/${item.id}.mp4')),
      const ResolvedStream('https://example.com/x.mp4'),
    );
  };
}

void main() {
  test('第 66 条：预加载只探当前往后 1、2 条，越界的不要', () {
    expect(preloadIndices(0, 10), [1, 2]);
    expect(preloadIndices(8, 10), [9]);
    expect(preloadIndices(9, 10), isEmpty);
    expect(preloadIndices(0, 1), isEmpty);
    expect(preloadIndices(0, 0), isEmpty);
    expect(preloadIndices(0, 10, ahead: 1), [1]);
  });

  test('第 66 条：预加载窗口是当前 ±2 段，滑远了就释放', () {
    expect(keepPreloaded(1, 1), isTrue);
    expect(keepPreloaded(3, 1), isTrue);
    expect(keepPreloaded(4, 1), isFalse);
    expect(keepPreloaded(0, 2), isTrue);
    expect(keepPreloaded(5, 2), isFalse);
  });

  test('第 66 条：take 没现成的就现建一个', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final got = await preloader.take(item('a'));
    expect(got, isNotNull);
    expect(calls['a'], 1);
    expect(preloader.readyCount, 0); // 接手的不进缓存
    await got!.controller.dispose();
    preloader.dispose();
  });

  test('第 66 条：预加载和页面共用同一个 Future，不重复建', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final items = [item('a'), item('b'), item('c'), item('d')];
    preloader.precache(items, 0); // 批 M-2：preloadAhead 2→1，只建 b
    expect(calls.keys.toSet(), {'b'});
    // 页面来拿 b：等的是预加载那个 Future，建造只算一次。
    final got = await preloader.take(item('b'));
    expect(got, isNotNull);
    expect(calls['b'], 1);
    await got!.controller.dispose();
    // b 已被接手，缓存里没有现成的；c 没建过，拿它要现建。
    expect(preloader.readyCount, 0);
    final gotC = await preloader.take(item('c'));
    expect(gotC, isNotNull);
    expect(calls['c'], 1);
    await gotC!.controller.dispose();
    preloader.dispose();
  });

  test('第 66 条：接手过的下次再拿要重新建，不拿旧的冒充', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final first = await preloader.take(item('a'));
    await first!.controller.dispose();
    final second = await preloader.take(item('a'));
    expect(calls['a'], 2);
    expect(second, isNotNull);
    expect(identical(first.controller, second!.controller), isFalse);
    await second.controller.dispose();
    preloader.dispose();
  });

  test('第 66 条：窗口滑远了，现成的释放掉，再拿重新建', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final items = [item('a'), item('b'), item('c'), item('d'), item('e'), item('f'), item('g')];
    preloader.precache(items, 0); // 批 M-2：只建 b
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(preloader.readyCount, 1);
    preloader.precache(items, 4); // 窗口移到 f，b 释放
    expect(preloader.readyCount, 0);
    expect(calls.keys.toSet(), {'b', 'f'});
    final again = await preloader.take(item('b'));
    expect(calls['b'], 2); // b 被释放过，再拿重新建
    await again!.controller.dispose();
    preloader.dispose();
  });

  test('第 66 条：建失败（返回 null）的不缓存，下次再拿重新建', () async {
    var calls = 0;
    final preloader = ShortsPreloader(builder: (_) async {
      calls++;
      return null;
    });
    expect(await preloader.take(item('a')), isNull);
    expect(await preloader.take(item('a')), isNull);
    expect(calls, 2);
    preloader.dispose();
  });

  test('第 66 条：reset 废掉现成的，drop 废掉指定的一条', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final items = [item('a'), item('b'), item('c')];
    preloader.precache(items, 0); // 批 M-2：只建 b
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(preloader.readyCount, 1);
    preloader.drop('b');
    expect(preloader.readyCount, 0);
    final b = await preloader.take(item('b'));
    expect(calls['b'], 2);
    await b!.controller.dispose();
    preloader.reset();
    expect(preloader.readyCount, 0);
    final c = await preloader.take(item('c'));
    expect(calls['c'], 1);
    await c!.controller.dispose();
    preloader.dispose();
  });

  test('批次 C 任务 8：快速滑动，池子里永不超 4 个播放器实例', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final items = [
      for (var i = 0; i < 10; i++) item('v$i'),
    ];
    // 快速连续滑 0→8，不等建造完成（模拟手指快速滑动）。
    for (var current = 0; current <= 8; current++) {
      preloader.precache(items, current);
      expect(
        preloader.pooledControllerCount,
        lessThanOrEqualTo(ShortsPreloader.maxPooledControllers),
        reason: '滑到第 $current 段时池子超了 2 个',
      );
    }
    expect(ShortsPreloader.maxPooledControllers, 2);
    // 建造全部落定后，池子还是不超 2。
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(
      preloader.pooledControllerCount,
      lessThanOrEqualTo(ShortsPreloader.maxPooledControllers),
    );
    preloader.dispose();
  });

  test('批 M-2：保留最近 1 段，滑回来直接拿同一台，不重建', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final a = await preloader.take(item('a'));
    final b = await preloader.take(item('b'));
    // 页面滑远，把播放器还回来（不要直接 dispose）。
    preloader.release(item('a'), a!);
    preloader.release(item('b'), b!);
    // 批 M-2：keepRecent 2→1，只留最后还回来的 b，a 已被关掉。
    expect(preloader.recentCount, 1);
    // 滑回 b：拿到的就是刚才那台，不重建。
    final backB = await preloader.take(item('b'));
    expect(identical(backB!.controller, b.controller), isTrue);
    expect(calls['b'], 1);
    // a 已被关掉：再拿要重新建。
    final againA = await preloader.take(item('a'));
    expect(calls['a'], 2);
    expect(identical(againA!.controller, a.controller), isFalse);
    await backB.controller.dispose();
    await againA.controller.dispose();
    preloader.dispose();
  });

  test('批 M-2：最近看过只留 1 段，第 2 段还回来时最老的那段被关掉', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final a = await preloader.take(item('a'));
    final b = await preloader.take(item('b'));
    final c = await preloader.take(item('c'));
    preloader.release(item('a'), a!);
    preloader.release(item('b'), b!);
    preloader.release(item('c'), c!);
    expect(preloader.recentCount, 1);
    // a、b 都是最老的，已被关掉：再拿要重新建。
    final againA = await preloader.take(item('a'));
    expect(calls['a'], 2);
    expect(identical(againA!.controller, a.controller), isFalse);
    final againB = await preloader.take(item('b'));
    expect(calls['b'], 2);
    expect(identical(againB!.controller, b.controller), isFalse);
    // c 还在：拿回来的是同一台。
    final backC = await preloader.take(item('c'));
    expect(identical(backC!.controller, c.controller), isTrue);
    await againA.controller.dispose();
    await againB.controller.dispose();
    await backC.controller.dispose();
    preloader.dispose();
  });

  test('批次 C 任务 8：take 永远能拿到（当前条目优先，池子满了也不饿死）', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final items = [for (var i = 0; i < 8; i++) item('v$i')];
    // 先把池子塞满：快速滑几下。
    for (var current = 0; current <= 5; current++) {
      preloader.precache(items, current);
    }
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(
      preloader.pooledControllerCount,
      lessThanOrEqualTo(ShortsPreloader.maxPooledControllers),
    );
    // 池子满了，当前条目 take 还是能现建一个。
    final current = await preloader.take(item('v0'));
    expect(current, isNotNull);
    await current!.controller.dispose();
    preloader.dispose();
  });

  test('批次 C 任务 8：drop 也清掉“最近看过”里的那段', () async {
    final calls = <String, int>{};
    final preloader = ShortsPreloader(builder: fakeBuilder(calls));
    final a = await preloader.take(item('a'));
    preloader.release(item('a'), a!);
    expect(preloader.recentCount, 1);
    preloader.drop('a'); // 重试直链：旧地址过期，别再拿它播
    expect(preloader.recentCount, 0);
    final again = await preloader.take(item('a'));
    expect(calls['a'], 2);
    await again!.controller.dispose();
    preloader.dispose();
  });
}
