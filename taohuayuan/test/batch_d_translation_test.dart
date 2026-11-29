import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:taohuayuan/services/browser_page_translator.dart';
import 'package:taohuayuan/services/page_translator.dart';
import 'package:taohuayuan/services/content_translation.dart';

void main() {
  setUp(PageTranslator.resetProviderHealthForTesting);
  group('任务 10 · 浏览器页内翻译做实', () {
    test('googleapis gtx 端点：URL 带 client=gtx/sl=auto/tl/dt=t，解析译文', () async {
      Uri? captured;
      final mock = MockClient((request) async {
        captured = request.url;
        return http.Response(
          '[[["你好","Hello",null,null,10]],null,"en",null,null,null,null,[]]',
          200,
          headers: const {'content-type': 'application/json'},
        );
      });
      final result = await BrowserPageTranslator.translateViaGoogleApis(
        'Hello',
        client: mock,
      );
      expect(result, '你好');
      expect(captured!.host, 'translate.googleapis.com');
      expect(captured!.path, '/translate_a/single');
      expect(captured!.queryParameters['client'], 'gtx');
      expect(captured!.queryParameters['sl'], 'auto');
      expect(captured!.queryParameters['dt'], 't');
    });

    test('googleapis 失败抛带原因的异常', () async {
      final mock = MockClient((request) async => http.Response('oops', 503));
      expect(
        () =>
            BrowserPageTranslator.translateViaGoogleApis('Hello', client: mock),
        throwsA(
          isA<BrowserTranslationFailure>().having(
            (e) => e.message,
            'message',
            contains('503'),
          ),
        ),
      );
    });

    test('parseCollectedNodes 支持套一层/两层 JSON 字符串', () {
      final nodes = [
        {'id': 'pt-1-0', 'text': 'Hello'},
      ];
      expect(
        BrowserPageTranslator.parseCollectedNodes(jsonEncode(nodes)).length,
        1,
      );
      expect(
        BrowserPageTranslator.parseCollectedNodes(jsonEncode(jsonEncode(nodes)))
            .length,
        1,
      );
      // 直接 List 也认
      expect(
        BrowserPageTranslator.parseCollectedNodes(nodes).first.text,
        'Hello',
      );
    });

    test('translatePage 抽节点 → 翻 → 写回 JS；失败带原因，不静默', () async {
      // 批 L-8：首选 Bilibili（国内直连通），Google 不通也不再先烧 4 秒。
      final mock = MockClient((request) async {
        if (request.url.host == 'index-translate.bilibili.com') {
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': '视频标题'},
                },
              ],
            }),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        return http.Response('blocked', 403);
      });
      final applied = <String>[];
      final translator = BrowserPageTranslator(
        runJs: (js) async => jsonEncode([
          {'id': 'pt-1-0', 'text': 'Video title'},
        ]),
        applyJs: (js) async {
          applied.add(js);
        },
        client: mock,
      );
      final written = await translator.translatePage();
      expect(written, 1);
      expect(applied, hasLength(1));
      expect(applied.first, contains('视频标题'));
      expect(applied.first, contains('pt-1-0'));
    });

    test('全部接口失败时抛 BrowserTranslationFailure，含原因', () async {
      final mock = MockClient((request) async => http.Response('fail', 500));
      final translator = BrowserPageTranslator(
        runJs: (js) async => jsonEncode([
          {'id': 'pt-1-0', 'text': 'Video title'},
        ]),
        applyJs: (js) async {},
        client: mock,
      );
      expect(
        () => translator.translatePage(),
        throwsA(isA<BrowserTranslationFailure>()),
      );
    });
  });

  group('任务 12 · 显示层翻译队列 + 缓存 + 限流', () {
    test('429 后整队清空 + 30 秒冷却', () async {
      final queue = ContentTranslationQueue(
        translate: (text, target, client) async {
          throw StateError('HTTP 429 Too Many Requests');
        },
      );
      // 塞满队列（并发 2，其余排队）
      final futures = <Future<String?>>[];
      for (var i = 0; i < 10; i++) {
        futures.add(queue.request('text $i', 'zh-CN'));
      }
      await Future.wait(futures);
      expect(queue.rateLimited, isTrue);
      expect(queue.queued, 0);
      // 冷却期内新请求直接返回 null（保留原文）
      expect(await queue.request('another text', 'zh-CN'), isNull);
      // 30 秒后才恢复（这里不真等 30 秒，只验状态）
      expect(queue.rateLimited, isTrue);
    });

    test('失败不缓存，保留原文（返回 null）', () async {
      final queue = ContentTranslationQueue(
        translate: (text, target, client) async => null,
      );
      expect(await queue.request('Hello world', 'zh-CN'), isNull);
      expect(queue.cacheSize, 0);
      expect(queue.cached('Hello world', 'zh-CN'), isNull);
    });

    test('译文只存在队列里，不写回数据模型（纯 String 输入）', () async {
      const original = 'Prier La Pucelle Tactics';
      final queue = ContentTranslationQueue(
        translate: (text, target, client) async => '普里尔战术',
      );
      final translated = await queue.request(original, 'zh-CN');
      expect(translated, '普里尔战术');
      // 原字符串不变（Dart String 不可变，证明没写回）
      expect(original, 'Prier La Pucelle Tactics');
      expect(queue.cached(original, 'zh-CN'), '普里尔战术');
    });

    test('长文按 400 rune 切段，拼接后与原文完全一致', () {
      final text = List<String>.filled(1000, 'A').join();
      final chunks = translationChunks(text);
      expect(chunks.length, 3); // 400 + 400 + 200
      expect(chunks.every((c) => c.length <= 1000), isTrue);
      expect(chunks.join(), text);
      // emoji（代理对）也不切坏
      final emoji = '😀' * 450;
      expect(translationChunks(emoji).join(), emoji);
    });

    test('超长单段（>1000 字）直接返回 null，不静默截断', () async {
      final queue = ContentTranslationQueue();
      final long = 'x' * 1001;
      expect(await queue.request(long, 'zh-CN'), isNull);
    });

    test('独立机器值不翻', () {
      expect(isTranslatableContent('https://rule34-videos.com'), isFalse);
      expect(isTranslatableContent('user@example.com'), isFalse);
      expect(isTranslatableContent('12345'), isFalse);
      expect(isTranslatableContent('Video title'), isTrue);
    });

    test('目标语言归一化', () {
      expect(normalizeContentTarget('zh-CN'), 'zh-CN');
      expect(normalizeContentTarget('zh_TW'), 'zh-TW');
      expect(normalizeContentTarget('en-US'), 'en');
    });

    test('缓存命中不重复请求', () async {
      var calls = 0;
      final queue = ContentTranslationQueue(
        translate: (text, target, client) async {
          calls++;
          return '译文';
        },
      );
      await queue.request('Hello', 'zh-CN');
      expect(await queue.request('Hello', 'zh-CN'), '译文');
      expect(calls, 1);
    });
  });
}
