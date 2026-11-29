// 批 M-1：封面磁盘缓存测试。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/cover_disk_cache.dart';
import 'package:taohuayuan/ui/widgets.dart';

// 1x1 透明 PNG（flutter_test 的 kTransparentImage 同款字节）。
const _png1x1 = <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
];

void main() {
  group('M-1 fileNameFor', () {
    test('同一 URL 每次算出的文件名相同，不同 URL 不同', () {
      const a = 'https://example.test/a.jpg';
      const b = 'https://example.test/b.jpg';
      expect(CoverDiskCache.fileNameFor(a), CoverDiskCache.fileNameFor(a));
      expect(CoverDiskCache.fileNameFor(a), isNot(CoverDiskCache.fileNameFor(b)));
    });

    test('扩展名只保留常见图片后缀，未知后缀不要', () {
      expect(
        CoverDiskCache.fileNameFor('https://example.test/a.png'),
        endsWith('.png'),
      );
      expect(
        CoverDiskCache.fileNameFor('https://example.test/a.php?id=1'),
        isNot(contains('.')),
      );
    });
  });

  group('M-1 prune', () {
    test('超上限时先删最旧的', () async {
      final dir = await Directory.systemTemp.createTemp('cover-prune-');
      addTearDown(() => dir.delete(recursive: true));
      final old = File('${dir.path}/old.jpg')
        ..writeAsBytesSync(List.filled(100, 1));
      await old.setLastModified(DateTime.now().subtract(const Duration(days: 2)));
      final mid = File('${dir.path}/mid.jpg')
        ..writeAsBytesSync(List.filled(100, 2));
      await mid.setLastModified(DateTime.now().subtract(const Duration(days: 1)));
      final fresh = File('${dir.path}/fresh.jpg')
        ..writeAsBytesSync(List.filled(100, 3));
      // 总量 300 字节，上限 150：删掉 old（100）还剩 200，再删 mid 才到 100。
      await CoverDiskCache.instance.prune(dir, 150);
      expect(await old.exists(), isFalse);
      expect(await mid.exists(), isFalse);
      expect(await fresh.exists(), isTrue);
    });

    test('没超上限时一个都不删', () async {
      final dir = await Directory.systemTemp.createTemp('cover-prune-');
      addTearDown(() => dir.delete(recursive: true));
      final f = File('${dir.path}/a.jpg')..writeAsBytesSync(List.filled(10, 1));
      await CoverDiskCache.instance.prune(dir, 1024);
      expect(await f.exists(), isTrue);
    });
  });

  group('M-1 getFile', () {
    late Directory cacheDir;
    var hits = 0;

    setUp(() async {
      hits = 0;
      cacheDir = await Directory.systemTemp.createTemp('cover-cache-');
      CoverDiskCache.directoryOverride = () => cacheDir;
      // flutter_test 里真实 HTTP 一律 400 且不真发请求，用注入的假取图。
      CoverDiskCache.fetchOverride = (url, headers) async {
        hits++;
        if (url.path == '/missing.jpg') return null;
        return Uint8List.fromList(_png1x1);
      };
    });

    tearDown(() async {
      CoverDiskCache.directoryOverride = null;
      CoverDiskCache.fetchOverride = null;
      await cacheDir.delete(recursive: true);
    });

    test('下一次存起来，第二次直接读本地、不再发请求', () async {
      const url = 'https://example.test/a.jpg';
      final first = await CoverDiskCache.instance.getFile(url);
      expect(first.serviceUp, isTrue);
      expect(first.file, isNotNull);
      expect(await first.file!.exists(), isTrue);
      expect(hits, 1);
      final second = await CoverDiskCache.instance.getFile(url);
      expect(second.file?.path, first.file?.path);
      expect(hits, 1);
    });

    test('404 不写文件，调用方按失败处理', () async {
      const url = 'https://example.test/missing.jpg';
      final fetch = await CoverDiskCache.instance.getFile(url);
      expect(fetch.serviceUp, isTrue);
      expect(fetch.file, isNull);
      expect(hits, 1);
    });

    test('evict 删掉文件，下次再下', () async {
      const url = 'https://example.test/a.jpg';
      final first = await CoverDiskCache.instance.getFile(url);
      expect(await first.file!.exists(), isTrue);
      await CoverDiskCache.instance.evict(url);
      expect(await first.file!.exists(), isFalse);
      await CoverDiskCache.instance.getFile(url);
      expect(hits, 2);
    });
  });

  group('M-1 cardPoster', () {
    test('有小图用小图，没有回落原图', () {
      const withThumb = VideoItem(
        id: 'x',
        title: 't',
        source: 'xhamster',
        poster: 'https://example.test/full.jpg',
        thumbPoster: 'https://example.test/thumb.jpg',
      );
      expect(withThumb.cardPoster, 'https://example.test/thumb.jpg');
      const noThumb = VideoItem(
        id: 'x',
        title: 't',
        source: 'eporner',
        poster: 'https://example.test/full.jpg',
      );
      expect(noThumb.cardPoster, 'https://example.test/full.jpg');
    });
  });

  group('M-1 QualityImage 走磁盘缓存', () {
    testWidgets('缓存里已有的图直接读本地，不发网络请求', (tester) async {
      // 注意：testWidgets 体内是假时间区，真实文件 I/O 必须包在 runAsync
      // 里才跑得动，直接 await 会永远挂住（已实测两次）。
      final cacheDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('cover-qi-'),
      ))!;
      addTearDown(() async {
        CoverDiskCache.directoryOverride = null;
        await tester.runAsync(() => cacheDir.delete(recursive: true));
      });
      CoverDiskCache.directoryOverride = () => cacheDir;
      const url = 'https://example.test/cached.jpg';
      final file = File('${cacheDir.path}/${CoverDiskCache.fileNameFor(url)}');
      await tester.runAsync(() => file.writeAsBytes(Uint8List.fromList(_png1x1)));
      // _load 在 initState 里发起真实文件 I/O：必须在 runAsync 里 pump，
      // 不然那次 I/O 在假时间区里永远回不来（已实测）。
      await tester.runAsync(() async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 112,
                height: 63,
                child: QualityImage(url: url),
              ),
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey('quality-image-retry')), findsNothing);
      expect(find.byType(Image), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
