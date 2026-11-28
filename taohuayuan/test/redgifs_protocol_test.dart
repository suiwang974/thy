import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taohuayuan/data/redgifs_api.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/search_service.dart';
import 'package:taohuayuan/source/source_registry.dart';

// Transport simulations for authorization/error behavior, not captured API
// fixtures. Real listing/detail parsing still requires captured site responses.
http.Response reply(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status);

class _QuotaSource extends Source {
  _QuotaSource(this.id, {this.isDomestic = false});
  @override
  final String id;
  @override
  final bool isDomestic;
  @override
  String get name => id;
  @override
  Future<SourceResult> home({int page = 1}) async =>
      SourceResult(sourceId: id, sourceName: name);
  @override
  Future<SourceResult> search(String query) => home();
}

void main() {
  test('401 后只重新授权一次，成功令牌由后续请求复用', () async {
    var auth = 0;
    final headers = <String?>[];
    final api = RedGifsApi(
      client: MockClient((request) async {
        if (request.url.path == '/v2/auth/temporary') {
          return reply({'token': 'test-memory-token-${++auth}'});
        }
        headers.add(request.headers['Authorization']);
        expect(request.headers['Referer'], RedGifsApi.referer);
        if (headers.length == 1) return reply({}, 401);
        return reply({'gifs': []});
      }),
    );
    expect(await api.listing(), isEmpty);
    expect(auth, 2);
    expect(headers, [
      'Bearer test-memory-token-1',
      'Bearer test-memory-token-2',
      'Bearer test-memory-token-2',
    ]);
  });

  test('连续 401 有限退出，不无限刷新授权', () async {
    var auth = 0;
    var calls = 0;
    final api = RedGifsApi(
      client: MockClient((request) async {
        if (request.url.path == '/v2/auth/temporary') {
          return reply({'token': 'test-memory-token-${++auth}'});
        }
        calls++;
        return reply({}, 401);
      }),
    );
    await expectLater(api.listing(), throwsStateError);
    expect(auth, 2);
    expect(calls, 2);
  });

  test('并发首次请求共享一次内存授权', () async {
    var auth = 0;
    final gate = Completer<void>();
    final api = RedGifsApi(
      client: MockClient((request) async {
        if (request.url.path == '/v2/auth/temporary') {
          auth++;
          await gate.future;
          return reply({'token': 'test-shared-memory-token'});
        }
        return reply({'gifs': []});
      }),
    );
    final first = api.listing();
    final second = api.listing(order: 'latest');
    gate.complete();
    await Future.wait([first, second]);
    expect(auth, 1);
  });

  test('授权失败后可再次发起，不遗留失败中的授权 Future', () async {
    var auth = 0;
    final api = RedGifsApi(
      client: MockClient((request) async {
        if (request.url.path == '/v2/auth/temporary') {
          if (++auth == 1) return reply({}, 503);
          return reply({'token': 'test-recovered-memory-token'});
        }
        return reply({'gifs': []});
      }),
    );
    await expectLater(api.listing(), throwsStateError);
    expect(await api.listing(), isEmpty);
    expect(auth, 2);
  });

  test('临时令牌不写偏好存储，新 API 实例独立重新授权', () async {
    SharedPreferences.setMockInitialValues({'existing': 'preserve'});
    final prefs = await SharedPreferences.getInstance();
    var auth = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/v2/auth/temporary') {
        return reply({'token': 'test-nonpersistent-token-${++auth}'});
      }
      return reply({'gifs': []});
    });
    final first = RedGifsApi(client: client);
    await first.listing();
    await first.listing();
    expect(auth, 1);
    await RedGifsApi(client: client).listing();
    expect(auth, 2);
    expect(prefs.getKeys(), {'existing'});
    expect(prefs.getString('existing'), 'preserve');
  });

  test('搜索始终加 3d/animation 范围，保持页码与排序', () async {
    final requests = <Uri>[];
    final api = RedGifsApi(
      client: MockClient((request) async {
        if (request.url.path == '/v2/auth/temporary') {
          return reply({'token': 'test-query-memory-token'});
        }
        requests.add(request.url);
        return reply({'gifs': []});
      }),
    );
    await api.listing(query: 'character', page: 3, order: 'latest');
    expect(requests.map((u) => u.queryParameters['search_text']), [
      '3d character',
      'animation character',
    ]);
    expect(
      requests.every(
        (u) =>
            u.path == '/v2/gifs/search' &&
            u.queryParameters['page'] == '3' &&
            u.queryParameters['order'] == 'latest',
      ),
      isTrue,
    );
    requests.clear();
    await api.listing();
    expect(requests.map((u) => u.queryParameters['search_text']), [
      '3d',
      'animation',
    ]);
  });

  test('无效页码、排序与视频编号在请求前拒绝', () async {
    var calls = 0;
    final api = RedGifsApi(
      client: MockClient((request) async {
        calls++;
        return reply({});
      }),
    );
    await expectLater(api.listing(page: 0), throwsArgumentError);
    await expectLater(api.listing(order: 'anything'), throwsArgumentError);
    await expectLater(api.video('../invalid'), throwsArgumentError);
    expect(calls, 0);
  });

  test('只接受严格小于 0.7 的有效竖屏宽高', () {
    expect(RedGifsApi.isPortrait(1080, 1920), isTrue);
    expect(RedGifsApi.isPortrait(699, 1000), isTrue);
    for (final size in [
      (700, 1000),
      (1920, 1080),
      (1080, 1080),
      (0, 1920),
      (1080, 0),
      (-1, 1920),
      (double.nan, 1920),
      (1080, double.infinity),
    ]) {
      expect(RedGifsApi.isPortrait(size.$1, size.$2), isFalse, reason: '$size');
    }
  });

  test('设备绑定错误返回可恢复源错误，响应正文不泄漏', () async {
    final source = RedGifsSource(
      api: RedGifsApi(
        client: MockClient(
          (request) async => request.url.path == '/v2/auth/temporary'
              ? reply({'token': 'test-device-memory-token'})
              : reply({'error': 'This token belongs to a different device'}),
        ),
      ),
    );
    final result = await source.home();
    expect(result.items, isEmpty);
    expect(result.error, contains('内置浏览器'));
    expect(result.error, isNot(contains('test-device-memory-token')));
    expect(source.webSearchUrl('character'), contains('animation'));
  });

  test('RedGifs 标为国外需代理并注册域名', () {
    final source = allSources().singleWhere((s) => s.id == 'redgifs');
    expect(source.isDomestic, isFalse);
    expect(source.requiresProxy, isTrue);
    expect(
      SearchService.networkAllowedSources([source], proxyEnabled: false),
      isEmpty,
    );
    expect(SourceRegistry.bindingForHost('www.redgifs.com')?.id, 'redgifs');
  });

  test('RedGifs 在完整/不足一页时均受国外30%且SWAG小于RedGifs约束', () {
    final sources = [
      _QuotaSource('domestic', isDomestic: true),
      _QuotaSource('swag'),
      RedGifsSource(),
    ];
    List<VideoItem> rows(String source, int count) => List.generate(
      count,
      (i) => VideoItem(id: '$source-$i', title: 'quota', source: source),
    );
    for (final pageSize in [30, 100]) {
      final result = SearchService.composeQuotaPage(
        bySource: {
          'domestic': rows('domestic', 30),
          'swag': rows('swag', 5),
          'redgifs': rows('redgifs', 20),
        },
        sources: sources,
        pageSize: pageSize,
        domesticPercent: 70,
        foreignPercent: 30,
        rule34ForeignSharePercent: 40,
      );
      final redgifs = result.where((v) => v.source == 'redgifs').length;
      final swag = result.where((v) => v.source == 'swag').length;
      expect(redgifs, greaterThan(0));
      expect(swag, lessThan(redgifs));
      expect(swag / result.length, lessThanOrEqualTo(0.05));
      expect((redgifs + swag) / result.length, lessThanOrEqualTo(0.3));
    }
    final result = SearchService.composeQuotaPage(
      bySource: {
        'domestic': rows('domestic', 30),
        'redgifs': rows('redgifs', 10),
      },
      sources: sources,
      pageSize: 30,
      domesticPercent: 70,
      foreignPercent: 30,
      rule34ForeignSharePercent: 40,
    );
    expect(result.any((v) => v.source == 'redgifs'), isTrue);
  });
}
