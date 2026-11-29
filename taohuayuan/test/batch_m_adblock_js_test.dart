import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/services/adblock_service.dart';

/// 批 M-4 · 广告 JS 注入补强：
/// ① 可见浏览器：广告容器按选择器直接从 DOM 里删掉（不只是藏起来），
///    指向广告域名的图片/视频/脚本元素也删掉（停掉在下的子资源），
///    第一方正文图不动；导航层拦截（isBlockedUrl）还在。
/// ② 隐藏嗅探页：HTML 拿到手之后删掉全部图片（图不重要），
///    video/audio/source 元素不动（嗅探要靠它们）。
/// 上限（写进报告）：webview_flutter 没有 shouldInterceptRequest，
/// 首屏 HTML 里内嵌的广告子资源在注入前可能已经发出去了，减量不是根治。
void main() {
  test('injectionJs 删广告容器和广告域名媒体元素', () {
    final svc = AdblockService.instance;
    svc.loadFromParsed(
      hosts: {'ads.example.com'},
      hotHosts: {'ads.example.com'},
      allowHosts: {},
      cosmetic: ['.ad-banner', '#pop-layer'],
    );
    final js = svc.injectionJs;
    // 广告容器按选择器删掉，不只是藏起来
    expect(js.contains('.ad-banner'), isTrue);
    expect(js.contains('#pop-layer'), isTrue);
    expect(js.contains('n.remove()'), isTrue);
    // 指向广告域名的图片/视频/脚本元素删掉（停掉在下的子资源）
    expect(js.contains('img[src]'), isTrue);
    expect(js.contains('video[src]'), isTrue);
    // 第一方豁免还在：isBlocked 里跳过本站域名
    expect(js.contains('location.hostname'), isTrue);
    // 导航层拦截还在：广告域名不让跳，站本身放行
    expect(svc.isBlockedUrl('https://ads.example.com/p.png'), isTrue);
    expect(svc.isBlockedUrl('https://www.xpicvid.org/v.jpg'), isFalse);
  });

  test('stripImagesJs 删全部图片、不动 video/audio/source 元素', () {
    const js = AdblockService.stripImagesJs;
    expect(js.contains("querySelectorAll('img"), isTrue);
    expect(js.contains('picture'), isTrue);
    expect(js.contains('poster'), isTrue);
    expect(js.contains('MutationObserver'), isTrue);
    // 不删 video/audio/source 元素本身（嗅探要靠它们找直链）
    expect(js.contains("querySelectorAll('video')"), isFalse);
    expect(js.contains("querySelectorAll('source')"), isFalse);
    expect(js.contains("querySelectorAll('audio')"), isFalse);
  });
}
