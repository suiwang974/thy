// 中文长按菜单（批次 D · 任务 11）。
//
// 系统 WebView 的长按菜单是英文的（只有 "Copy" 看得懂），改不了语言，
// 所以自己做一个：JS 抓长按处的链接/选中文字，通过 JavaScriptChannel 回 Dart，
// 弹中文 bottom sheet：复制链接 / 用默认浏览器打开 / 翻译本页 / 关闭。
// 调用方把 WebViewController 传进来，attach 里注入 JS + 注册 channel；
// 页面 dispose 时 detach（webview_flutter 没有移除 channel 的接口，
// 用同名 channel 覆盖 + 幂等注入，重复 attach 不会堆多个监听器）。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// 一次长按抓到的内容：link 有值时是链接，否则是选中文字。
class WebSelection {
  final String text;
  final String link;
  const WebSelection({this.text = '', this.link = ''});
  bool get hasLink => link.isNotEmpty;
  bool get hasText => text.isNotEmpty;
}

typedef OpenExternal = Future<void> Function(String url);
typedef TranslatePage = Future<void> Function();

/// 把中文长按菜单接到一个 WebViewController 上。
class WebSelectionMenu {
  WebSelectionMenu(this.controller, {this.onExternal, this.onTranslate});

  final WebViewController controller;
  final OpenExternal? onExternal;
  final TranslatePage? onTranslate;
  WebSelection? _last;
  bool _attached = false;

  static const channelName = 'TaohuayuanSelection';

  /// 注入长按捕获 JS + 注册回传通道（幂等，多次调用只生效一次）。
  Future<void> attach() async {
    if (_attached) return;
    _attached = true;
    await controller.addJavaScriptChannel(
      channelName,
      onMessageReceived: (JavaScriptMessage message) {
        try {
          final data = jsonDecode(message.message);
          if (data is Map) {
            _last = WebSelection(
              text: data['text'] is String ? data['text'] as String : '',
              link: data['link'] is String ? data['link'] as String : '',
            );
          }
        } catch (_) {
          _last = WebSelection(text: message.message);
        }
      },
    );
    await controller.runJavaScript(_captureJs);
  }

  /// 页面里长按或选中时把内容回传给 Dart。
  /// 用 touchstart/touchend 判长按（>450ms），并用 selectionchange 抓选中文字；
  /// 长按链接时取 href，否则取 selection。只回传，不改页面内容。
  static const String _captureJs = r'''(function(){
    if (window.__tyLongPress) return;
    window.__tyLongPress = true;
    function send(text, link){
      if (!window.TaohuayuanSelection) return;
      window.TaohuayuanSelection.postMessage(JSON.stringify({
        text: String(text || '').slice(0, 500),
        link: String(link || '').slice(0, 1000)
      }));
    }
    var sx=0, sy=0, timer=null, src=null;
    document.addEventListener('touchstart', function(e){
      if (e.touches.length !== 1) return;
      sx = e.touches[0].clientX; sy = e.touches[0].clientY;
      src = e.target;
      timer = setTimeout(function(){
        var a = src && src.closest ? src.closest('a') : null;
        var href = a ? a.href : '';
        var sel = String(window.getSelection() || '').trim();
        send(sel || (a ? a.textContent : ''), href);
        timer = null;
      }, 450);
    }, true);
    document.addEventListener('touchend', function(){
      if (timer) { clearTimeout(timer); timer = null; }
    }, true);
    document.addEventListener('touchmove', function(e){
      if (!timer || !e.touches.length) return;
      var dx = Math.abs(e.touches[0].clientX - sx);
      var dy = Math.abs(e.touches[0].clientY - sy);
      if (dx > 10 || dy > 10) { clearTimeout(timer); timer = null; }
    }, true);
    document.addEventListener('selectionchange', function(){
      var sel = String(window.getSelection() || '').trim();
      if (sel) send(sel, '');
    });
  })()''';

  /// 最近一次长按抓到的内容。
  WebSelection? get lastSelection => _last;

  /// 弹中文菜单；返回用户选的动作（null = 取消）。
  Future<String?> show(BuildContext context) {
    final selection = _last;
    return showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF1E1E26),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('选择操作', style: TextStyle(color: Colors.white, fontSize: 16)),
            ),
            if (selection != null && selection.hasText)
              ListTile(
                leading: const Icon(Icons.copy, color: Colors.white70),
                title: const Text('复制文字', style: TextStyle(color: Colors.white)),
                onTap: () => Navigator.pop(ctx, 'copy'),
              ),
            if (selection != null && selection.hasLink) ...[
              ListTile(
                leading: const Icon(Icons.link, color: Colors.white70),
                title: const Text('复制链接', style: TextStyle(color: Colors.white)),
                onTap: () => Navigator.pop(ctx, 'copy-link'),
              ),
              ListTile(
                leading: const Icon(Icons.open_in_browser, color: Colors.white70),
                title: const Text('用默认浏览器打开', style: TextStyle(color: Colors.white)),
                onTap: () => Navigator.pop(ctx, 'external'),
              ),
            ],
            ListTile(
              leading: const Icon(Icons.translate, color: Colors.pinkAccent),
              title: const Text('翻译本页', style: TextStyle(color: Colors.white)),
              onTap: () => Navigator.pop(ctx, 'translate'),
            ),
            // 批 Q-7：换翻译源（长按翻译按钮同款单子）——哪个源行、哪个不行、
            // 为什么不行都在单子里写清楚，点哪个就只用哪个翻。
            ListTile(
              leading: const Icon(Icons.tune, color: Colors.pinkAccent),
              title: const Text('换翻译源…', style: TextStyle(color: Colors.white)),
              onTap: () => Navigator.pop(ctx, 'translation-source'),
            ),
            // 批 Q-8：本源广告拦截开/关——某源反广告拦截、拦了不给看时，
            // 在这里关掉就能看（广告会出来，这是能播的代价）。
            ListTile(
              leading: const Icon(
                Icons.block,
                color: Colors.white70,
              ),
              title: const Text(
                '本源广告拦截开/关',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () => Navigator.pop(ctx, 'adblock-source'),
            ),
            ListTile(
              leading: const Icon(Icons.close, color: Colors.white70),
              title: const Text('关闭', style: TextStyle(color: Colors.white)),
              onTap: () => Navigator.pop(ctx, null),
            ),
          ],
        ),
      ),
    );
  }
}
