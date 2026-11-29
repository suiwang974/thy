import 'package:flutter/material.dart';

/// A whole page outside the detail-page aspect ratio. Controller ownership
/// stays in the detail state, preserving cookies, playback and translation.
///
/// 批 J-4：WebView 占满整个屏幕（包括状态栏区域），顶栏改成半透明浮层
/// 盖在网页上面，不再用 AppBar 把网页往下压——官方播放器要的就是铺满。
/// 批 J-5：加旋转按钮，手机横过来也能自动横屏。
class OfficialPlayerPage extends StatelessWidget {
  const OfficialPlayerPage({
    super.key,
    required this.child,
    required this.onBack,
    required this.onReload,
    required this.onRetryDirect,
    required this.onToggleRotate,
    required this.isLandscape,
  });
  final Widget child;
  final VoidCallback onBack;
  final VoidCallback onReload;
  final VoidCallback onRetryDirect;
  final VoidCallback onToggleRotate;
  final bool isLandscape;

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) onBack();
    },
    child: Scaffold(
      key: const ValueKey('official-player-page'),
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(
            child: SafeArea(top: false, bottom: false, child: child),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              bottom: false,
              child: Container(
                color: Colors.black54,
                height: 44,
                child: Row(
                  children: [
                    IconButton(
                      key: const ValueKey('official-player-back'),
                      tooltip: '返回详情',
                      icon: const Icon(
                        Icons.arrow_back,
                        color: Colors.white,
                      ),
                      onPressed: onBack,
                    ),
                    const Spacer(),
                    IconButton(
                      key: const ValueKey('official-player-reload'),
                      tooltip: '刷新',
                      icon: const Icon(Icons.refresh, color: Colors.white),
                      onPressed: onReload,
                    ),
                    IconButton(
                      key: const ValueKey('official-player-rotate'),
                      tooltip: isLandscape ? '切回竖屏' : '横屏',
                      icon: Icon(
                        isLandscape
                            ? Icons.stay_current_portrait
                            : Icons.screen_rotation,
                        color: Colors.white,
                      ),
                      onPressed: onToggleRotate,
                    ),
                    TextButton(
                      key: const ValueKey('official-player-retry-direct'),
                      onPressed: onRetryDirect,
                      child: const Text(
                        '重试直链',
                        style: TextStyle(color: Colors.white),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
