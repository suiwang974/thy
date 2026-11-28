import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/services/external_browser.dart';

void main() {
  group('任务 11 · 用默认浏览器打开', () {
    test('入口调用外部打开，参数是要打开的地址（mock 掉 launcher）', () async {
      Uri? captured;
      await openInDefaultBrowser(
        'https://rule34-videos.com/video/123',
        launch: (uri) async {
          captured = uri;
          return true;
        },
      );
      expect(captured, Uri.parse('https://rule34-videos.com/video/123'));
    });

    test('launcher 返回 false 时抛明确异常，不静默失败', () async {
      expect(
        () => openInDefaultBrowser(
          'https://example.com',
          launch: (uri) async => false,
        ),
        throwsA(isA<ExternalBrowserFailure>().having(
          (e) => e.message,
          'message',
          contains('默认浏览器'),
        )),
      );
    });

    test('非 http(s) 地址拒绝打开并说明原因', () async {
      var called = false;
      expect(
        () => openInDefaultBrowser(
          'about:blank',
          launch: (uri) async {
            called = true;
            return true;
          },
        ),
        throwsA(isA<ExternalBrowserFailure>()),
      );
      expect(called, isFalse);
    });

    test('平台通道异常转成明确提示', () async {
      expect(
        () => openInDefaultBrowser(
          'https://example.com',
          launch: (uri) async => throw StateError('no activity'),
        ),
        throwsA(isA<ExternalBrowserFailure>().having(
          (e) => e.message,
          'message',
          contains('no activity'),
        )),
      );
    });
  });
}
