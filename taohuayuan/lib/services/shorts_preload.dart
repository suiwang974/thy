import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'package:video_player/video_player.dart';

import '../models/video_item.dart';
import 'playback_fallback.dart';
import 'video_controller_disposal.dart';
import 'stream_resolver.dart';

/// Playback screen owns scarce device decoder/WebView resources while visible.
class ShortsPlaybackGate {
  static final ValueNotifier<bool> playerActive = ValueNotifier(false);
  static void setPlayerActive(bool value) => playerActive.value = value;
}

/// 第 66 条：真预加载——提前给后面 1–2 条建播放器并 initialize，
/// 滑过去直接用现成的播，不用等 initialize。
/// 只解析地址不算预加载（v15 的教训）：`StreamResolver.prefetch` 只把
/// 直链地址解析进缓存，滑过去后 `_init` 仍要现做
/// `VideoPlayerController.networkUrl(...).initialize()`（打开流、拉头、
/// 缓冲前几秒），慢网下这一步就是转圈圈。initialize 才是慢的那一步，
/// 所以预加载必须把 initialize 也提前做完。
/// 预建的播放器只缓冲不播放（静音、循环待命）；滑远及时释放，省内存和流量。
/// 注意：签名直链的源（eporner/pornhub/xhamster）解析结果不进缓存，
/// resolve 本身也要现算——预加载把解析和 initialize 一起提前做了。
///
/// 批次 C 任务 8：有界播放池（抄 Hentai-Park
/// short_video_playback.dart 的思路，Dart 版）：
/// - 当前视频优先：take() 永远能拿到一个（没有现成的就现建兜底，不饿死）；
/// - 后台最多两个并发：一次只预建往后 1 条（批 M-2：原来 2 条，每条都
///   要先把头几秒缓冲好，划得越多下得越多）；
/// - 预加载 1 + 保留最近 1：滑回来直接播，不用重建；
/// - 池子硬上限 2 个播放器实例：在建 + 已备好 + 最近看过的，总共不超 2；
///   已取消但还没关掉的（在建的 future 还没跑完）也算进去——
///   快速滑动时不无限建播放器。

/// 要提前建播放器的下标：当前往后 1、2 条（越界的不要）。
/// 供单元测试直接验。
List<int> preloadIndices(int current, int total, {int ahead = 2}) {
  final out = <int>[];
  for (var k = 1; k <= ahead; k++) {
    if (current + k < total) out.add(current + k);
  }
  return out;
}

/// 预加载窗口：当前 ±2 段以内才留着，滑远了就释放。
/// 和第 64 条的保活窗口同一半径：页面本身在 ±2 内保活，
/// 预加载的播放器只给还没建页面的那两段准备。
/// 供单元测试直接验。
bool keepPreloaded(int index, int current, {int radius = 2}) =>
    (index - current).abs() <= radius;

/// 预加载好的一段：播放器已 initialize，只等被页面接手。
/// stream 是解析出来的直链（页面拿它当当前地址、切画质用）。
class PreloadedShort {
  final VideoPlayerController controller;
  final ResolvedStream stream;
  const PreloadedShort(this.controller, this.stream);
}

/// 建一个预加载播放器：解析直链 -> 建播放器 -> initialize -> 静音循环待命。
/// 解析不到 / 是预览 / 初始化失败返回 null，页面走老路（官方播放器兜底）。
typedef ShortControllerBuilder = Future<PreloadedShort?> Function(
  VideoItem item,
);

class _PreloadEntry {
  final Future<PreloadedShort?> future;
  final PlaybackLease lease;

  /// 页面已接手（take 等过这个 future）：建好直接归页面，别进缓存、别释放。
  bool taken = false;

  /// 已废弃（retry/换流时调 drop/reset）：建好也直接释放。
  bool dropped = false;
  _PreloadEntry(this.future, this.lease);
}

class ShortsPreloader {
  ShortsPreloader({this.builder});

  /// 池子硬上限：播放器实例总数（在建 + 已备好 + 最近看过的）不超 2。
  /// 批 M-2：原来 4 个同时备着、每条都要先把头几秒缓冲好，划得越多
  /// 下得越多；收成 2 个（正在播的 + 往后 1 条）。
  static const int maxPooledControllers = 2;

  /// 一次预建往后几条（后台最多两个并发）。
  /// 批 M-2：2→1，只备下一条；省流量开时为 0（见 ShortsPreloader）。
  static const int preloadAhead = 1;

  /// 批 M-5 省流量：开时不预载（precache 里 ahead 视为 0），滑过去现建。
  /// 由 ShortsScreen 跟着 Store.dataSaver 同步；默认关。
  bool dataSaver = false;

  /// 保留最近看过几条（滑回来直接播，不用重建）。
  /// 批 M-2：2→1。
  static const int keepRecent = 1;

  final ShortControllerBuilder? builder;
  Future<PreloadedShort?> _build(VideoItem item, PlaybackLease lease) async {
    final customBuilder = builder;
    final built = customBuilder == null
        ? await buildCurrent(item, lease: lease)
        : await customBuilder(item);
    if (!lease.isActive || _suspended) {
      if (built != null) unawaited(disposeVideoController(built.controller));
      return null;
    }
    return built;
  }

  bool _suspended = false;
  void suspend() {
    _suspended = true;
    reset();
  }

  void resume() {
    _suspended = false;
  }

  final Map<String, _PreloadEntry> _building = {};
  final Map<String, PreloadedShort> _ready = {};

  /// 最近看过的（页面 dispose 时还回来的），按放入顺序排，老的在前；
  /// 满了就把最老的那段关掉。滑回来直接播。
  final LinkedHashMap<String, PreloadedShort> _recent = LinkedHashMap();
  Set<String> _windowIds = {};

  /// 池子里现在有几个播放器实例（在建 + 已备好 + 最近看过的，
  /// 含已取消但还没关掉的）。永不超 maxPooledControllers。
  int get pooledControllerCount =>
      _building.length + _ready.length + _recent.length;

  /// 预加载当前往后 1–2 条（不 await，fire-and-forget）；
  /// 窗口外的现成播放器释放掉。滑到新位置、刷新、切标签时都调一次。
  /// 池子满了（4 个）就跳过新建——当前条目走 take() 现建兜底，不饿死。
  void precache(List<VideoItem> items, int current) {
    if (_suspended) return;
    // 批 M-5：省流量开时 ahead=0，一条都不预建。
    final ahead = dataSaver ? 0 : preloadAhead;
    _windowIds = {
      for (final i in preloadIndices(
        current,
        items.length,
        ahead: ahead,
      ))
        items[i].id,
    };
    // 窗口外的备好播放器释放掉。
    for (final id in _ready.keys.toList()) {
      if (!_windowIds.contains(id)) {
        final gone = _ready.remove(id);
        if (gone != null) unawaited(disposeVideoController(gone.controller));
      }
    }
    // 滑远的“最近看过”也释放（窗口是 ±2，往前两段以外就不要了）。
    for (final id in _recent.keys.toList()) {
      final index = items.indexWhere((v) => v.id == id);
      if (index < 0 || !keepPreloaded(index, current)) {
        final gone = _recent.remove(id);
        if (gone != null) unawaited(disposeVideoController(gone.controller));
      }
    }
    for (final i in preloadIndices(
      current,
      items.length,
      ahead: ahead,
    )) {
      final item = items[i];
      if (_ready.containsKey(item.id) ||
          _building.containsKey(item.id) ||
          _recent.containsKey(item.id)) {
        continue;
      }
      // 池子满了就不新建（已取消但还没关掉的在建播放器也算数）。
      if (pooledControllerCount >= maxPooledControllers) continue;
      final lease = PlaybackLease();
      final entry = _PreloadEntry(_build(item, lease), lease);
      _building[item.id] = entry;
      unawaited(
        entry.future.then((built) {
          if (identical(_building[item.id], entry)) _building.remove(item.id);
          if (built == null) return;
          // 已被页面接手：所有权归页面，不进缓存、不释放。
          if (entry.taken) return;
          // 已废弃、或建好的时候已经滑远了：直接释放，别留着占内存和流量。
          if (entry.dropped || !_windowIds.contains(item.id)) {
            unawaited(disposeVideoController(built.controller));
            return;
          }
          _ready[item.id] = built;
        }),
      );
    }
  }

  /// 页面 _init 时调：有现成的直接接手（所有权转给页面，从缓存里拿掉）；
  /// 最近看过的也能直接接手（滑回来接着播）；
  /// 正在建的等它建好（和预加载共用同一个 Future，不重复建）；
  /// 都没有就现建一个（兜底，和以前一样）。
  Future<PreloadedShort?> take(VideoItem item, {PlaybackLease? lease}) async {
    if (_suspended) return null;
    final ready = _ready.remove(item.id);
    if (ready != null) return ready;
    final recent = _recent.remove(item.id);
    if (recent != null) return recent;
    final entry = _building.remove(item.id);
    if (entry != null) {
      entry.taken = true;
      final cancel = entry.lease.cancel;
      lease?.onCancel(cancel);
      try {
        final built = await entry.future;
        if (lease != null && !lease.isActive) {
          if (built != null) {
            unawaited(disposeVideoController(built.controller));
          }
          return null;
        }
        return built;
      } finally {
        lease?.removeOnCancel(cancel);
      }
    }
    return _build(item, lease ?? PlaybackLease());
  }

  /// 页面滑远/销毁时把播放器还回来（不要直接 dispose）：
  /// 留在“最近看过”里，滑回来直接播。满 1 段就把最老的那段关掉；
  /// 池子满了也先关最老的，池子总数永不超 2。
  /// 页面重试直链（流已过期）时别调这个，调 drop()。
  void release(VideoItem item, PreloadedShort short) {
    if (_suspended) {
      unawaited(disposeVideoController(short.controller));
      return;
    }
    if (_ready.containsKey(item.id) || _recent.containsKey(item.id)) {
      // 池子里已经有一份了（重复还），多的这份直接关掉。
      unawaited(disposeVideoController(short.controller));
      return;
    }
    // 还回来之前先停播，别让它在后台继续出声。
    unawaited(short.controller.pause());
    _recent[item.id] = short;
    // 最近看过最多留 1 段，多的关掉最老的。
    while (_recent.length > keepRecent) {
      final oldest = _recent.keys.first;
      final gone = _recent.remove(oldest);
      if (gone != null) unawaited(disposeVideoController(gone.controller));
    }
    // 池子总数硬上限 2：还回来后超了，就关最老的“最近看过”。
    while (pooledControllerCount > maxPooledControllers && _recent.isNotEmpty) {
      final oldest = _recent.keys.first;
      final gone = _recent.remove(oldest);
      if (gone != null) unawaited(disposeVideoController(gone.controller));
    }
  }

  /// 废弃某条的预加载（重试直链时调：旧地址可能已过期/被限流，别再拿它播）。
  void drop(String itemId) {
    final ready = _ready.remove(itemId);
    if (ready != null) unawaited(disposeVideoController(ready.controller));
    final recent = _recent.remove(itemId);
    if (recent != null) unawaited(disposeVideoController(recent.controller));
    final entry = _building[itemId];
    if (entry != null) {
      entry.dropped = true;
      entry.lease.cancel();
    }
  }

  /// 流换了一批（点栏刷新）：旧的预加载全废，新流按新位置重新预加载。
  /// 在建的也标记废弃，建好直接释放；已被页面接手的不动（归页面所有）。
  void reset() {
    for (final p in _ready.values) {
      unawaited(disposeVideoController(p.controller));
    }
    _ready.clear();
    for (final p in _recent.values) {
      unawaited(disposeVideoController(p.controller));
    }
    _recent.clear();
    for (final e in _building.values) {
      e.dropped = true;
      e.lease.cancel();
    }
    _windowIds = {};
  }

  /// 现成（已 initialize、等接手）的有几段（测试/调试用）。
  int get readyCount => _ready.length;

  /// 最近看过（还回来留着的）有几段（测试/调试用）。
  int get recentCount => _recent.length;

  void dispose() {
    _suspended = true;
    for (final p in _ready.values) {
      unawaited(disposeVideoController(p.controller));
    }
    _ready.clear();
    for (final p in _recent.values) {
      unawaited(disposeVideoController(p.controller));
    }
    _recent.clear();
    for (final e in _building.values) {
      e.dropped = true;
      e.lease.cancel();
    }
    _building.clear();
    _windowIds = {};
  }

  /// 默认建造：解析直链 -> 建播放器 -> initialize -> 静音循环待命。
  static Future<PreloadedShort?> buildCurrent(
    VideoItem item, {
    bool Function()? isActive,
    PlaybackLease? lease,
    bool forceRefresh = false,
  }) async {
    bool active() => (lease?.isActive ?? true) && (isActive?.call() ?? true);
    if (ShortsPlaybackGate.playerActive.value || !active()) {
      return null;
    }
    ResolvedStream? stream;
    try {
      stream = await StreamResolver.resolve(
        item,
        includeHiddenCapture: false,
        forceRefresh: forceRefresh,
      ).timeout(const Duration(seconds: 20));
    } catch (_) {
      return null;
    }
    if (stream == null ||
        stream.isPreview ||
        ShortsPlaybackGate.playerActive.value ||
        !active()) {
      return null;
    }
    return buildStream(stream, isActive: active, lease: lease);
  }

  static Future<PreloadedShort?> buildStream(
    ResolvedStream stream, {
    bool Function()? isActive,
    PlaybackLease? lease,
  }) async {
    bool active() => (lease?.isActive ?? true) && (isActive?.call() ?? true);
    if (ShortsPlaybackGate.playerActive.value || !active()) {
      return null;
    }
    final c = VideoPlayerController.networkUrl(
      Uri.parse(stream.url),
      httpHeaders: stream.headers,
    );
    var released = false;
    void release() {
      if (!released) {
        released = true;
        unawaited(disposeVideoController(c));
      }
    }

    void onGate() {
      if (ShortsPlaybackGate.playerActive.value) release();
    }

    ShortsPlaybackGate.playerActive.addListener(onGate);
    lease?.onCancel(release);
    try {
      await c.initialize().timeout(const Duration(seconds: 15));
      if (released || ShortsPlaybackGate.playerActive.value || !active()) {
        release();
        return null;
      }
      await c.setLooping(true);
      await c.setVolume(0);
      if (released || !active()) {
        release();
        return null;
      }
      return PreloadedShort(c, stream);
    } catch (_) {
      release();
      return null;
    } finally {
      lease?.removeOnCancel(release);
      ShortsPlaybackGate.playerActive.removeListener(onGate);
    }
  }
}
