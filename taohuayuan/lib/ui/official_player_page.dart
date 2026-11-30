import 'package:flutter/material.dart';

/// A whole page outside the detail-page aspect ratio. Controller ownership
/// stays in the detail state, preserving cookies, playback and translation.
///
/// 批 J-4：WebView 占满整个屏幕（包括状态栏区域），顶栏改成半透明浮层
/// 盖在网页上面，不再用 AppBar 把网页往下压——官方播放器要的就是铺满。
/// 批 J-5：加旋转按钮，手机横过来也能自动横屏。
/// 批 Q-1：顶栏 3 秒无操作自动淡出（AnimatedOpacity），点屏任意处再出现。
/// 显隐状态归父级（PlayerScreen 的 _webControls）管，这里只按
/// [controlsVisible] 画 + 把点屏事件报上去；Listener 只观察指针，
/// 不进手势竞技场、不抢 WebView 手势。
/// v33：顶栏和悬浮转屏键挪到 Listener 外面（同级）——点它们不再触发
/// Listener 的唤出：① 转屏键第一下不再被吃（v32 的 bug：手指按下时
/// Listener 先 poke → setState 重建 → 悬浮键从树里被拿掉 → 抬起时
/// 按钮不在了，点按取消）；② 转屏那一下不再重开 3 秒计时，转过去
/// 画面就是干净的。Listener 只包视频区，点视频区才切换显隐。
/// v33：Q-4 拆掉——自家底栏和“重试直链”都没了，站原生控制条自己管
/// 自己；顶栏剩返回/静音/重载/转屏。
class OfficialPlayerPage extends StatelessWidget {
  const OfficialPlayerPage({
    super.key,
    required this.child,
    required this.onBack,
    required this.onReload,
    required this.onToggleRotate,
    required this.onToggleMute,
    required this.isMuted,
    required this.isLandscape,
    required this.controlsVisible,
    required this.onPointerDown,
  });
  final Widget child;
  final VoidCallback onBack;
  final VoidCallback onReload;
  final VoidCallback onToggleRotate;
  // 批 O-2：站默认静音播、站内静音键常被浮层盖住点不到，顶栏给一颗
  // 一定能点的喇叭键（用户点的才改静音）。
  final VoidCallback onToggleMute;
  final bool isMuted;
  final bool isLandscape;
  final bool controlsVisible;
  final VoidCallback onPointerDown;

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
            child: SafeArea(
              top: false,
              bottom: false,
              child: Listener(
                // 批 Q-1：translucent——点空白处（没点中任何子 widget 的地方）
                // 也要算一次操作、唤出控制条。默认 deferToChild 时点空白处
                // 根本收不到指针事件，顶栏藏了就再也唤不出来（批 Q 回归教训）。
                // translucent 不抢手势，WebView 的手势照常走。
                // v33：Listener 只包视频区，不包顶栏/悬浮键——点栏里的按钮
                // 不触发切换，点视频区才切换。
                behavior: HitTestBehavior.translucent,
                onPointerDown: (_) => onPointerDown(),
                child: child,
              ),
            ),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              bottom: false,
              child: AnimatedOpacity(
                opacity: controlsVisible ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !controlsVisible,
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
                          key: const ValueKey('official-player-mute'),
                          tooltip: isMuted ? '取消静音' : '静音',
                          icon: Icon(
                            isMuted ? Icons.volume_off : Icons.volume_up,
                            color: Colors.white,
                          ),
                          onPressed: onToggleMute,
                        ),
                        IconButton(
                          key: const ValueKey('official-player-reload'),
                          tooltip: '刷新',
                          icon: const Icon(
                            Icons.refresh,
                            color: Colors.white,
                          ),
                          onPressed: onReload,
                        ),
                        // v32：顶栏藏了以后这颗键改由右上角悬浮键接替，
                        // 同一时刻树里只有一颗转屏键（key 不重复）。
                        if (controlsVisible)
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
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          // v32：顶栏 3 秒自藏后，转屏键常显在右上角、可点。
          // 之前整条顶栏一起淡出 + IgnorePointer，播起来 3 秒后按钮
          // 看不见也点不到，第一下点只够把顶栏唤出来，转不了屏。
          // v33：悬浮键挪到 Listener 外面（同级）——点它不再触发
          // Listener 的唤出，一点就转屏，顶栏也不跟着回来。
          if (!controlsVisible)
            Positioned(
              top: 0,
              right: 0,
              child: SafeArea(
                bottom: false,
                child: Container(
                  decoration: const BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.only(
                      bottomLeft: Radius.circular(8),
                    ),
                  ),
                  height: 44,
                  width: 44,
                  child: IconButton(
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
                ),
              ),
            ),
        ],
      ),
    ),
  );
}
