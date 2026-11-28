import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:taohuayuan/data/short_video_sources.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/search_service.dart';

/// 批次 E · SWAG / Shorties 按插件原文的解析 + 竖屏过滤 + 占比上限。
/// SWAG fixture 是插件接口结构（api.swag.live 返回行），Shorties fixture
/// 是 /shorties 页内 JSON_SHORTIES 的结构；VM 真联网抓取结果见批次 E 报告。
String _fixture(String name) =>
    File('test/fixtures/batch_e_$name').readAsStringSync();

VideoItem _item(String source, [String? id]) => VideoItem(
  id: id ?? '$source-${source.length}',
  title: 'test',
  source: source,
);

void main() {
  group('SWAG', () {
    test('元数据：国外源、竖屏短视频标识', () {
      final s = SwagSource();
      expect(s.id, 'swag');
      expect(s.name, 'SWAG 短视频');
      expect(s.isDomestic, isFalse);
      expect(s.webHomeUrl, 'https://swag.live/');
    });

    test('只收免费 + 东亚 + 竖屏短视频，横屏/锁住/长片不进流', () {
      final rows = jsonDecode(_fixture('swag.json')) as List<dynamic>;
      final items = SwagSource.parseListing(rows);
      expect(items.length, 2);
      expect(items.every((v) => v.coverAspect < 1), isTrue);
      final sample = Map<String, dynamic>.from(rows.first as Map);
      expect(
        SwagSource.isFreeShort({...sample, 'width': 1280, 'height': 720}),
        isFalse,
      );
      expect(
        SwagSource.isFreeShort({...sample, 'width': '720', 'height': '720'}),
        isFalse,
      );
      expect(SwagSource.isFreeShort({...sample, 'unlockPrice': 0.1}), isFalse);
      sample.remove('sfw');
      expect(SwagSource.isFreeShort(sample), isFalse);
      expect(items.first.id, 'swag-65a1b2c3d4e5f607182930a1');
      expect(items.first.title, '台灣 白絲 足交 短片');
      expect(
        items.first.pageUrl,
        'https://swag.live/post/65a1b2c3d4e5f607182930a1',
      );
      expect(items.first.durationSec, 42);
      expect(items.every((v) => v.source == 'swag'), isTrue);
      expect(items.first.keywords, contains('taiwan'));
      expect(
        SwagSource.coverUrl(rows.first as Map<String, dynamic>),
        startsWith('https://public.swag.live/'),
      );
    });

    test('AES-GCM 包装密钥通过认证解开，错误客户端不能解密', () {
      final key = Uint8List.fromList(List.generate(16, (i) => i));
      final nonce = Uint8List(12);
      final kek = Uint8List.fromList(
        sha256
            .convert(
              utf8.encode(
                'client'
                'session',
              ),
            )
            .bytes,
      );
      final cipher = GCMBlockCipher(AESEngine())
        ..init(
          true,
          AEADParameters(KeyParameter(kek), 128, nonce, Uint8List(0)),
        );
      String hex(List<int> bytes) =>
          bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final response = <String, dynamic>{
        'nonce': hex(nonce),
        'wrapped_key': hex(cipher.process(key)),
      };
      expect(SwagSource.unwrapKey(response, 'client', 'session'), key);
      expect(
        () => SwagSource.unwrapKey(response, 'wrong', 'session'),
        throwsA(anything),
      );
    });

    test('SWAG 播放完整走消息、主清单、变体、会话密钥与本地发布', () async {
      final row =
          (jsonDecode(_fixture('swag.json')) as List).first
              as Map<String, dynamic>;
      const asset = 'aa11bb22cc33dd44ee55ff66';
      final key = Uint8List.fromList(List.generate(16, (i) => i));
      var published = false;
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/key')) {
          final client = request.headers['X-Client-ID']!;
          final session = request.headers['X-Session-ID']!;
          expect(client, matches(RegExp(r'^[0-9a-f-]{36}$')));
          final kek = Uint8List.fromList(
            sha256.convert(utf8.encode(client + session)).bytes,
          );
          final nonce = Uint8List(12);
          final cipher = GCMBlockCipher(AESEngine())
            ..init(
              true,
              AEADParameters(KeyParameter(kek), 128, nonce, Uint8List(0)),
            );
          String hex(List<int> bytes) =>
              bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
          return http.Response(
            jsonEncode({
              'nonce': hex(nonce),
              'wrapped_key': hex(cipher.process(key)),
            }),
            200,
          );
        }
        if (path.startsWith('/messages/')) {
          return http.Response(
            jsonEncode(row),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (path.endsWith('manifest.m3u8')) {
          return http.Response(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000,RESOLUTION=720x1280\n720.m3u8',
            200,
          );
        }
        if (path.endsWith('720.m3u8')) {
          return http.Response(
            '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="https://mock.url/messages/<message_id>/assets/$asset/key",IV=0x00000000000000000000000000000001\n#EXTINF:4,\nsegment.ts\n#EXT-X-ENDLIST',
            200,
          );
        }
        throw StateError('Unexpected request $path');
      });
      final source = SwagSource(
        client: client,
        publish: (manifest, actualKey) async {
          expect(actualKey, key);
          expect(manifest, contains('URI="swag-session-key"'));
          expect(
            manifest,
            contains('https://public.swag.live/assets/$asset/segment.ts'),
          );
          expect(manifest, isNot(contains('mock.url')));
          published = true;
          return 'http://127.0.0.1:12345/test/index.m3u8';
        },
      );
      final result = await source.resolvePlayback('swag-${row['id']}');
      expect(published, isTrue);
      expect(result.url, contains('127.0.0.1'));
    });

    test('主播放列表地址按插件 AES asset 规则拼，横屏源拿不到', () {
      final rows = jsonDecode(_fixture('swag.json')) as List<dynamic>;
      final first = rows.first as Map<String, dynamic>;
      expect(
        SwagSource.parseMasterUrl(first),
        'https://public.swag.live/assets/aa11bb22cc33dd44ee55ff66/manifest.m3u8',
      );
      expect(SwagSource.parseMasterUrl(rows.last as Map<String, dynamic>), '');
    });

    test('search + home 走同一条流，HTTP 错误静默返回原因', () async {
      var calls = 0;
      final client = MockClient((request) async {
        calls++;
        expect(request.headers['Referer'], 'https://swag.live/');
        return http.Response(
          _fixture('swag.json'),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final source = SwagSource(client: client);
      final search = await source.search('台灣');
      expect(search.items.length, 1);
      expect(search.items.first.title, contains('台灣'));
      final home = await source.home();
      expect(home.items.length, 2);
      expect(calls, 2);

      final failing = SwagSource(
        client: MockClient((_) async => http.Response('', 403)),
      );
      final failed = await failing.home();
      expect(failed.items, isEmpty);
      expect(failed.error, contains('SWAG 暂不可用'));
    });
  });

  group('Shorties', () {
    test('从 JSON_SHORTIES 抽数组（跳过字符串里的括号）', () {
      final html = _fixture('shorties.html');
      final data = ShortiesSource.parseData(html);
      expect(data.length, 4);
      final items = ShortiesSource.parseListing(html);
      expect(items.length, 2);
      expect(items.every((v) => v.coverAspect < 1), isTrue);
      expect(items.first.id, 'shorties-ab123');
      expect(items.first.poster, 'https://cdn.phncdn.com/a.jpg');
      expect(items.map((v) => v.id), isNot(contains('shorties-ef789')));
    });

    test('播放直链只取 hls，按画质从高到低排；令牌只在源实例内存', () async {
      final html = _fixture('shorties.html');
      final medias = ShortiesSource.parseMedia(html, 'ab123');
      expect(medias.length, 2);
      expect(medias.first.quality, 720);
      expect(medias.first.url, contains('720.m3u8'));

      final client = MockClient((request) async {
        expect(request.url.path, '/shorties');
        expect(request.headers['Referer'], contains('pornhub.com'));
        return http.Response(html, 200);
      });
      final source = ShortiesSource(client: client);
      final result = await source.home();
      expect(result.items.length, 2);
      expect(source.sessionCount, 1);
      expect(source.tokenValue, isNotEmpty);
    });

    test('第二页使用首屏 cursor 和内存请求头令牌，实例互相隔离', () async {
      final client = MockClient((request) async {
        if (request.url.path == '/shorties') {
          return http.Response(_fixture('shorties.html'), 200);
        }
        expect(request.url.path, '/shorties/get');
        expect(request.url.queryParameters['seed'], '12345');
        expect(request.url.queryParameters['offset'], '20');
        expect(request.headers['X-Request-Token'], 'memory-only-token-abc');
        expect(request.url.queryParameters['orientation'], 'straight');
        return http.Response(
          jsonEncode({'videos': [], 'seed': 43, 'offset': 40, 'isEmpty': true}),
          200,
        );
      });
      final source = ShortiesSource(client: client);
      await source.home();
      final next = await source.home(page: 2);
      expect(next.error, isNull);
      expect(ShortiesSource(client: client).sessionCount, 0);
    });

    test('缺失 JSON 的验证页和非 HTTPS 媒体不会冒充成功', () async {
      expect(
        () => ShortiesSource.parseData('<title>Just a moment</title>'),
        throwsFormatException,
      );
      final html = _fixture('shorties.html')
          .replaceAll('https://video.phncdn.com/', 'javascript:');
      expect(ShortiesSource.parseMedia(html, 'ab123'), isEmpty);
    });

    test('翻页令牌只存在于实例内存，没有令牌时提示刷新不持久化', () async {
      final source = ShortiesSource(
        client: MockClient((_) async => http.Response('error', 403)),
      );
      final r = await source.nextPage();
      expect(r.items, isEmpty);
      expect(r.error, contains('刷新'));
      expect(source.sessionCount, 0);
    });
  });

  group('短视频流配额', () {
    test('口味/已看过滤后重新按显示分母限流，不因国产被过滤而超额', () {
      final items = [
        ...List.generate(20, (i) => _item('domestic', 'd$i')),
        ...List.generate(5, (i) => _item('redgifs', 'r$i')),
        _item('swag', 's1'),
        _item('shorties', 't1'),
      ];
      final result = SearchService.limitShortSourceShares(
        items.skip(18).toList(),
      );
      expect(
        result.where((v) => v.source == 'swag' || v.source == 'shorties'),
        isEmpty,
      );
    });

    test('不足整页和微小页面也按实际分母限量，不给保底一条破坏上限', () {
      for (final domesticCount in [0, 1, 10, 19, 30, 60]) {
        for (final size in [1, 10, 20, 30, 100]) {
          final result = SearchService.composeQuotaPage(
            bySource: {
              'domestic': List.generate(
                domesticCount,
                (i) => _item('domestic', 'd$i'),
              ),
              'swag': List.generate(20, (i) => _item('swag', 's$i')),
              'shorties': List.generate(20, (i) => _item('shorties', 't$i')),
              'redgifs': List.generate(20, (i) => _item('redgifs', 'r$i')),
            },
            sources: [
              _QuotaSource('domestic', domestic: true),
              _QuotaSource('swag'),
              _QuotaSource('shorties'),
              _QuotaSource('redgifs'),
            ],
            pageSize: size,
            domesticPercent: 70,
            foreignPercent: 30,
            rule34ForeignSharePercent: 40,
          );
          expect(result.length, lessThanOrEqualTo(size));
          if (result.isEmpty) continue;
          for (final id in ['swag', 'shorties']) {
            final n = result.where((v) => v.source == id).length;
            expect(n / result.length, lessThanOrEqualTo(0.05));
            if (n > 0) {
              expect(
                n,
                lessThan(result.where((v) => v.source == 'redgifs').length),
              );
            }
          }
          expect(
            result.where((v) => v.source == 'domestic').length / result.length,
            greaterThanOrEqualTo(0.7),
          );
        }
      }
    });

    test('默认每源 ≤5%，参数可调为 0；两个新源都小于 RedGifs', () {
      final bySource = <String, List<VideoItem>>{};
      bySource['domestic'] = List.generate(60, (i) => _item('domestic', 'd$i'));
      bySource['swag'] = List.generate(20, (i) => _item('swag', 's$i'));
      bySource['shorties'] = List.generate(20, (i) => _item('shorties', 't$i'));
      bySource['redgifs'] = List.generate(20, (i) => _item('redgifs', 'r$i'));
      final sources = [
        _QuotaSource('domestic', domestic: true),
        _QuotaSource('swag'),
        _QuotaSource('shorties'),
        _QuotaSource('redgifs'),
      ];
      final page = SearchService.composeQuotaPage(
        bySource: bySource,
        sources: sources,
        pageSize: 40,
        domesticPercent: 70,
        foreignPercent: 30,
        rule34ForeignSharePercent: 40,
      );
      expect(
        page.where((v) => v.source == 'swag').length,
        lessThanOrEqualTo(2),
      );
      expect(
        page.where((v) => v.source == 'shorties').length,
        lessThanOrEqualTo(2),
      );
      for (final id in ['swag', 'shorties']) {
        final count = page.where((v) => v.source == id).length;
        expect(count, greaterThan(0));
        expect(count / page.length, lessThanOrEqualTo(0.05));
        expect(
          count,
          lessThan(page.where((v) => v.source == 'redgifs').length),
        );
      }
      expect(
        page.where((v) => v.source == 'domestic').length / page.length,
        greaterThanOrEqualTo(0.7),
      );

      final zero = SearchService.composeQuotaPage(
        bySource: bySource,
        sources: sources,
        pageSize: 40,
        domesticPercent: 70,
        foreignPercent: 30,
        rule34ForeignSharePercent: 40,
        swagMaxPercent: 0,
        shortiesMaxPercent: 0,
      );
      expect(zero.where((v) => v.source == 'swag'), isEmpty);
      expect(zero.where((v) => v.source == 'shorties'), isEmpty);
    });
  });
}

class _QuotaSource extends Source {
  _QuotaSource(this.id, {this.domestic = false});
  @override
  final String id;
  final bool domestic;
  @override
  bool get isDomestic => domestic;
  @override
  String get name => id;
  @override
  Future<SourceResult> home({int page = 1}) async =>
      SourceResult(sourceId: id, sourceName: name);
  @override
  Future<SourceResult> search(String query) => home();
}
