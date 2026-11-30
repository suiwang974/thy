import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:video_player/video_player.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/video_item.dart';
import '../playback/playback_context.dart';
import '../services/adblock_service.dart';
import '../services/browser_page_translator.dart';
import '../services/content_translation.dart';
import '../services/external_browser.dart';
import '../services/fullscreen_controls.dart';
import '../services/page_translator.dart';
import '../services/sniffer.dart';
import '../services/store.dart';
import '../services/stream_resolver.dart';
import '../services/shorts_preload.dart';
import '../services/video_controller_disposal.dart';
import '../services/playback_fallback.dart';
import '../services/official_player_layout.dart';
import '../sniffer/native_sniffer_bridge.dart';
import '../source/source_registry.dart';
import 'author_screen.dart';
import 'official_player_page.dart';
import 'translation_source_sheet.dart';
import 'content_translation.dart';
import 'download_button.dart';
import 'search_screen.dart' deferred as search_screen;
import 'web_source_browser.dart';
import 'web_selection_menu.dart';
import 'widgets.dart';

/// 播放页：点开直接在线播。
/// - 播放一律走直链、原生播（ExoPlayer，HLS/mp4 都行；niacg 的链带 Referer 头）；
/// - 广告是源站页面和播放器周围加的，视频文件本身没广告；直链播就没广告，
///   开源站页面才有广告；
/// - 直链拿不到 / 直链播不起来 / 直链是预览 → 自动切 App 内嵌官方播放器
///   （WebView，源站播放页在 App 里打开，不踢出到外部浏览器），
///   原因写在播放器上方，附“重试直链”按钮；有广告的站如实说，
///   没广告的（niacg、lianzu11）直接嵌官方播；
/// - 只有一套控制条 + 倍速选择；同列表内有上一段/下一段；
/// - 打开时预探上一段/下一段的直链，点播放不用等；
/// - 退出/切段时记看完比例（进推荐画像，已看完的不再推）；
/// - 右上角“不喜欢”会把这条的标签降权。
class PlayerScreen extends StatefulWidget {
  final VideoItem item;
  final List<VideoItem>? playlist; // 同一批的段列表（有就显示上一段/下一段）
  final Store store;
  final bool autoplay;
  final DetailExtras? initialExtras;
  // 本地文件路径（下载管理里点开已下载的视频）：有它就直接播本地文件，
  // 不解析直链、不走官方播放器、不显示画质/下载按钮。
  final String? localFilePath;
  const PlayerScreen({
    super.key,
    required this.item,
    this.playlist,
    required this.store,
    this.autoplay = true,
    this.initialExtras,
    this.localFilePath,
  });

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  VideoPlayerController? _controller;
  String? _error;
  bool _loading = true;
  bool _isFullscreen = false;
  double _speed = 1.0;
  late VideoItem _current;
  bool _liked = false;
  bool _showComments = false;
  final _preparationClock = clock.stopwatch();
  // 降权状态（持久保存）：点了图标要亮起，再点取消。之前只有动作、没有状态，
  // 点了图标不亮、再点也不会恢复，用户以为按钮坏了。
  bool _disliked = false;
  WebViewController? _webController;
  // 任务 10：官方播放器内嵌 WebView 的页内翻译（和内置浏览器共用 PageTranslator）。
  bool _webTranslateOn = true;
  bool _webTranslating = false;
  ContentTranslationQueue? _webTranslationQueue;
  String? _webQueueProvider;
  final TranslationAttemptTracker _webTranslationTracker =
      TranslationAttemptTracker();
  WebSelectionMenu? _webSelectionMenu;
  String? _webTranslationNote;
  // 画质档位（全屏分辨率菜单用）：当前在播的是哪一档。
  List<StreamVariant> _variants = [];
  String? _variantLabel;
  // 线路（批 K-8）：官方播放器里嗅到的多条直链（lianzu11 的线路1/2/3
  // 是同一部片在不同服务器上的几份），按质量排好序；播放器里点一下切。
  List<SniffedMedia> _lineCandidates = [];
  // 无画面看门狗：原生播放器播出声音但画面纹理一直没出帧时自动切官方播放器。
  Timer? _watchdog;
  Timer? _webDeadline;
  Timer? _embedPoll;
  bool _embedPolling = false;

  // 批 L-3：播中升级——官方播放器在播时，后台原生会话跑同一 pageUrl
  // 抓直链；抓到就先在隐藏原生控制器里试播，验过才切。
  // 一轮只跑一次（_upgradeRoundDone），失败/抓不到就锁官方
  //（_upgradeLocked），本次不再试。试播期间官方继续播、继续出声，
  // 试播控制器静音；切过去前官方页视频先暂停，只留一路声音。
  // 升级后官方 WebView 不销毁，暂停留在 _pausedWebController 里——
  // 原生失败回官方时直接复用它（还在原来进度上），不用重新加载。
  NativeSnifferBridge? _upgradeBridge;
  bool _upgrading = false;
  bool _upgradeLocked = false;
  bool _upgradeRoundDone = false;
  WebViewController? _pausedWebController;
  String? _pausedWebItemId;

  PlaybackFallback? _fallback;
  VideoPlayerController? _initializingController;
  bool _webLoading = false;
  int _webProgress = 0;

  /// 批 J-5：官方播放器页当前是不是强制横屏（旋转按钮切出来的）。
  bool _webLandscape = false;
  // 批 O-2：官方播放器页内视频是不是静音——站默认静音播，顶栏喇叭键
  // 显示当前态；点一下才改（用户点的，不进布局脚本，不破 K-5/I-6）。
  bool _webMuted = true;
  // 批 Q-1：官方播放器控制条（顶栏 + Q-4 底栏）自动隐藏——3 秒无操作淡出，
  // 点屏任意处再出现。复用 FullscreenControls（poke(isPlaying: true) 即 3 秒藏条）。
  late final FullscreenControls _webControls;
  // 批 Q-2：黑屏加载盖——WebView 盖住直到布局 JS 报 hasPlayer 真；10 秒兜底必揭盖。
  bool _webPlayerFound = false;
  Timer? _webPlayerPoll;
  // 批 Q-4：我们自己的底部 seek 条——只在 JS 摸到 video 时出现。
  Timer? _webPosPoll;
  bool _webVideoFound = false;
  bool _webVideoPaused = true;
  double _webVideoDuration = 0;
  double _webVideoPosition = 0;
  bool _webSeeking = false;
  bool _webOwnControlsOn = false;
  int _playGeneration = 0;
  String _loadingStep = '正在获取播放地址…';
  // 第 32 条：官方播放器页主框加载失败时的原因（不拿空白页充数）。
  String? _webError;
  // 批 K-5：官方播放器轮询里嗅到直链就切原生——已试过失败的地址不再切，
  // 避免切过去播不了又回来死循环。换一条视频时 _play 里清掉。
  String? _webSwitchedUrl;
  // 批 N-6b：这一页已经自动切过一次原生（的 pageUrl）。`_play` 每次都把
  // `_webSwitchedUrl` 置 null，单靠 URL 守卫防不住“官方→原生失败→回官方→
  // 再切”的循环；按页记一次，同一页永不再自动切。新片才重置（见 _play）。
  String? _webAutoSwitchedPage;
  // 批 K-5：20 秒后仍没找到播放器时的提示条（不要静默黑框）。
  bool _webNoPlayer = false;
  // 第 54 条：详情页附加信息（标签/点赞率/相关视频），打开后异步拉一次；
  // 拉不到就是空 extras，UI 写“未知”/“暂无”，不编数据。
  DetailExtras? _extras;
  // 第 43+44 条：全屏控制条自动隐藏（播的时候 3 秒无操作自动藏，点画面再出现）。
  late final FullscreenControls _fsControls;

  @override
  void initState() {
    _fsControls = FullscreenControls(
      onChanged: () {
        if (mounted) setState(() {});
      },
    );
    _webControls = FullscreenControls(
      onChanged: () {
        if (mounted) setState(() {});
      },
    );
    super.initState();
    _current = widget.item;
    ShortsPlaybackGate.setPlayerActive(true);
    StreamResolver.pauseHiddenRunners();
    _liked = widget.store.likedIds.contains(_current.id);
    _disliked = widget.store.isDisliked(_current);
    if (!widget.autoplay) {
      _loading = false;
      _extras = widget.initialExtras;
    } else if (widget.localFilePath != null) {
      _playLocal();
    } else {
      _play(_current);
      widget.store.addHistory(_current);
    }
  }

  /// 播本地已下载的文件（下载管理点开）：直接 VideoPlayerController.file，
  /// 不解析直链、不核时长、不嵌官方播放器。
  Future<void> _playLocal() async {
    final generation = ++_playGeneration;
    VideoPlayerController? pending;
    var attached = false;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final c = pending = VideoPlayerController.file(
        File(widget.localFilePath!),
      );
      _initializingController = c;
      await c.initialize().timeout(const Duration(seconds: 15));
      if (!mounted || generation != _playGeneration) return;
      attached = true;
      if (identical(_initializingController, c)) _initializingController = null;
      setState(() {
        _controller = c;
        _loading = false;
      });
      final resume = widget.store.watchPosition(_current.id);
      final total = c.value.duration.inSeconds;
      if (resume > 10 && total - resume > 10) {
        await c.seekTo(Duration(seconds: resume));
      }
      await c.setPlaybackSpeed(_speed);
      await c.play().timeout(const Duration(seconds: 3));
    } catch (e) {
      if (!mounted || generation != _playGeneration) return;
      setState(() {
        _loading = false;
        _error = '本地文件打不开了，可能已被删掉：${_shortReason(e)}';
      });
    } finally {
      if (identical(_initializingController, pending)) {
        _initializingController = null;
      }
      if (!attached) unawaited(disposeVideoController(pending));
    }
  }

  void _recordProgress() {
    final c = _controller;
    if (c != null && c.value.isInitialized && c.value.duration.inSeconds > 0) {
      unawaited(widget.store.recordWatch(_current, c.value.position.inSeconds));
    }
  }

  Future<void> _play(VideoItem item) async {
    final generation = ++_playGeneration;
    _preparationClock
      ..reset()
      ..start();
    _fallback?.cancel();
    _watchdog?.cancel();
    _webDeadline?.cancel();
    // 离开官方播放器就停轮询（轮询只在官方页里跑；切线路/重试直链
    // 也是离开，漏了会每 3 秒空转一次）。批 Q-2/Q-4 的两个轮询也停。
    _embedPoll?.cancel();
    _webPlayerPoll?.cancel();
    _webPosPoll?.cancel();
    _webControls.reset();
    _recordProgress();
    item = StreamResolver.enrich(item);
    final previous = _controller;
    final pending = _initializingController;
    final web = _webController;
    _controller = null;
    _initializingController = null;
    _webController = null;
    if (previous != null) unawaited(disposeVideoController(previous));
    if (pending != null) unawaited(disposeVideoController(pending));
    if (web != null) {
      unawaited(
        web.loadRequest(Uri.parse('about:blank')).catchError((Object _) {}),
      );
    }
    // 换片才清空线路（新片的嗅探从头来）；自动切（同条换地址）不走这
    // 里——_pollEmbed 刚记下的线路表不能被 _play 清掉。
    final isNewVideo = item.id != _current.id;
    // 批 L-3：每次 _play 都是一次新的播放尝试，升级状态清掉——进
    // 官方页后重新给一轮机会（重试/切线路后页重嵌了，值得再试一次）。
    // 换片才丢掉升级留下的已暂停官方页（旧片的页，留着也没用）；
    // 同条重试/自动切不动它（回官方复用还要用）。
    _upgradeLocked = false;
    _upgradeRoundDone = false;
    if (isNewVideo) {
      final paused = _pausedWebController;
      _pausedWebController = null;
      _pausedWebItemId = null;
      if (paused != null) {
        unawaited(
          paused
              .loadRequest(Uri.parse('about:blank'))
              .catchError((Object _) {}),
        );
      }
    }
    setState(() {
      _loading = true;
      _loadingStep = '正在获取播放地址…';
      _error = null;
      _current = item;
      _liked = widget.store.likedIds.contains(item.id);
      _disliked = widget.store.isDisliked(item);
      _variants = [];
      _variantLabel = null;
      if (isNewVideo) _lineCandidates = [];
      _webError = null;
      _webSwitchedUrl = null;
      if (isNewVideo) _webAutoSwitchedPage = null;
      _webNoPlayer = false;
      _extras = null;
    });
    unawaited(_loadExtras(item));
    final flow = _fallback = PlaybackFallback();
    await flow.run(
      direct: (refresh, lease) async {
        if (refresh) StreamResolver.clearCacheFor(item.id);
        final stream = await StreamResolver.resolve(
          item,
          includeHiddenCapture: false,
          forceRefresh: refresh,
        );
        if (stream == null) {
          flow.noteFailure(StreamResolver.lastFailureReason ?? '直链解析失败');
        }
        if (stream == null ||
            !mounted ||
            generation != _playGeneration ||
            !lease.isActive) {
          return false;
        }
        final played = await _initializeStream(item, stream, generation, lease);
        if (!played) {
          flow.noteFailure(StreamResolver.lastFailureReason ?? '原生播放器初始化失败');
        }
        return played;
      },
      hidden: (lease) async {
        final stream = await StreamResolver.resolveViaHidden(
          item,
          lease: lease,
        );
        if (stream == null ||
            !mounted ||
            generation != _playGeneration ||
            !lease.isActive) {
          return false;
        }
        return _initializeStream(item, stream, generation, lease);
      },
      onStage: (stage) {
        if (!mounted || generation != _playGeneration) return;
        setState(() {
          _loadingStep = switch (stage) {
            PlaybackStage.direct => '正在获取播放地址…',
            PlaybackStage.refresh => '正在刷新播放地址重试…',
            PlaybackStage.hidden => '正在嗅取源站视频…',
            PlaybackStage.official => '正在打开官方播放器…',
            _ => _loadingStep,
          };
        });
      },
      official: (reason) {
        if (mounted && generation == _playGeneration) _embedOfficial(reason);
      },
    );
  }

  Future<bool> _initializeStream(
    VideoItem item,
    ResolvedStream stream,
    int generation,
    PlaybackLease lease,
  ) async {
    if (stream.isPreview) {
      StreamResolver.lastFailureReason = '直链只有预览';
      return false;
    }
    final c = VideoPlayerController.networkUrl(
      Uri.parse(stream.url),
      httpHeaders: stream.headers,
    );
    final oldPending = _initializingController;
    _initializingController = c;
    if (oldPending != null) unawaited(disposeVideoController(oldPending));
    bool active() => mounted && generation == _playGeneration && lease.isActive;
    var attached = false;
    var released = false;
    void release() {
      if (released || attached) return;
      released = true;
      unawaited(disposeVideoController(c));
    }

    lease.onCancel(release);
    try {
      setState(() => _loadingStep = '正在初始化原生播放器…');
      await c.initialize().timeout(const Duration(seconds: 15));
      if (!active()) return false;
      final actualSec = c.value.duration.inSeconds;
      var enriched = StreamResolver.enrich(item);
      var listedSec = enriched.durationSec;
      if (actualSec > 0 &&
          listedSec > 0 &&
          (listedSec > actualSec * 4 || actualSec > listedSec * 4)) {
        listedSec = actualSec;
        enriched = enriched.copyWith(durationSec: actualSec);
      }
      if (StreamResolver.isPreviewDuration(
        listedSec: listedSec,
        actualSec: actualSec,
      )) {
        return false;
      }
      final resume = widget.store.watchPosition(item.id);
      if (resume > 10 && actualSec - resume > 10) {
        await c.seekTo(Duration(seconds: resume));
      }
      await c.setPlaybackSpeed(_speed);
      if (!active()) return false;
      await c.play().timeout(const Duration(seconds: 3));
      if (!active()) return false;
      setState(() {
        _current = enriched;
        _controller = c;
        _currentStreamUrl = stream.url;
        _loading = false;
      });
      attached = true;
      _userPaused = false;
      _fsControls.poke(isPlaying: true);
      _startWatchdog(c);
      unawaited(_loadVariants());
      return true;
    } catch (error) {
      StreamResolver.lastFailureReason = error is TimeoutException
          ? '播放器初始化超时'
          : '播放器初始化失败：${_shortReason(error)}';
      return false;
    } finally {
      lease.removeOnCancel(release);
      if (identical(_initializingController, c)) _initializingController = null;
      if (!attached) release();
    }
  }

  /// 原生播放后 5 秒检查轨道尺寸和进度；持续缓冲没有进度也要切官方页。
  /// 用户主动暂停时不触发兜底。
  /// 灰框（widget 抛错）查不出来，靠结构回退 + 常驻逃生按钮自救。
  bool _userPaused = false; // 用户自己点的暂停：看门狗不许把“用户暂停”当卡死。

  void _startWatchdog(VideoPlayerController c) {
    _watchdog?.cancel();
    final startPosition = c.value.position;
    _watchdog = Timer(const Duration(seconds: 5), () {
      if (!mounted || _controller != c || _webController != null) return;
      final v = c.value;
      if (v.hasError || v.size.width <= 0 || v.size.height <= 0) {
        _embedOfficial('原生播放器出不来画面（只有声音），已切官方播放器');
        return;
      }
      // 批 Q-5：5 秒时位置往前走了、有画面尺寸 = 原生真播出来了，
      // 记一次直链覆盖（静态解析器或钩子都算，本地文件不走这里）。
      if (v.position > startPosition) {
        unawaited(widget.store.recordDirectLinkPlayed(_current.source));
      }
      if (!_userPaused &&
          v.position <= startPosition &&
          v.duration.inSeconds > 0) {
        _embedOfficial('原生播放器连续缓冲未出画面，已切官方播放器');
      }
    });
  }

  /// 当前条目的画质档位（全屏分辨率菜单用）；当前在播的那一档标出来。
  Future<void> _loadVariants() async {
    final vs = await StreamResolver.variantsFor(_current);
    if (!mounted) return;
    String? current;
    for (final v in vs) {
      if (v.url == _currentStreamUrl) current = v.label;
    }
    setState(() {
      _variants = vs;
      _variantLabel = current;
    });
  }

  // 当前在播的直链地址（切档位时用来标出当前档；resolve 时记下来）。
  String? _currentStreamUrl;

  /// 切画质档位：不断流重进——记下当前位置/倍速，换新地址重建播放器，
  /// 回到原位置继续播。同一档不重复切。
  Future<void> _switchVariant(StreamVariant v) async {
    await _switchStream(
      url: v.url,
      headers: v.headers,
      failureLabel: '切画质失败',
      variantLabel: v.label,
    );
  }

  /// 切线路（批 K-8）：和切画质同一套不断流重进，失败回官方播放器
  /// （轮询会再嗅到最好的那条自动切回来）。同一条不重复切。
  Future<void> _switchLine(SniffedMedia m) async {
    final host = Uri.tryParse(_current.pageUrl ?? '')?.host ?? '';
    await _switchStream(
      url: m.url,
      headers: host.isEmpty ? const {} : {'Referer': 'https://$host/'},
      failureLabel: '切线路失败',
    );
  }

  /// 换地址重建播放器（切画质/切线路共用）：记位置/倍速，重建后回到
  /// 原位置继续播；失败回官方播放器。
  Future<void> _switchStream({
    required String url,
    required Map<String, String> headers,
    required String failureLabel,
    String? variantLabel,
  }) async {
    _preparationClock
      ..reset()
      ..start();
    final generation = ++_playGeneration;
    VideoPlayerController? pending;
    var attached = false;
    final old = _controller;
    if (old == null || url == _currentStreamUrl) return;
    final pos = old.value.position;
    final wasPlaying = old.value.isPlaying;
    _watchdog?.cancel();
    _controller = null;
    setState(() => _loading = true);
    unawaited(disposeVideoController(old));
    if (!mounted || generation != _playGeneration) return;
    try {
      final c = pending = VideoPlayerController.networkUrl(
        Uri.parse(url),
        httpHeaders: headers,
      );
      _initializingController = c;
      await c.initialize().timeout(const Duration(seconds: 15));
      if (!mounted || generation != _playGeneration) return;
      attached = true;
      if (identical(_initializingController, c)) _initializingController = null;
      setState(() {
        _controller = c;
        _currentStreamUrl = url;
        if (variantLabel != null) _variantLabel = variantLabel;
        _loading = false;
      });
      await c.seekTo(pos).timeout(const Duration(seconds: 3));
      await c.setPlaybackSpeed(_speed);
      if (wasPlaying) await c.play();
      _startWatchdog(c);
      // 第 44 条：切档也是操作，控制条重新计时（播的时候 3 秒后才藏）。
      _fsControls.poke(isPlaying: wasPlaying);
    } catch (e) {
      if (!mounted || generation != _playGeneration) return;
      _embedOfficial('$failureLabel：${_shortReason(e)}');
    } finally {
      if (identical(_initializingController, pending)) {
        _initializingController = null;
      }
      if (!attached) unawaited(disposeVideoController(pending));
    }
  }

  /// 内嵌官方播放器（WebView 兜底）：源站播放页在 App 里打开，
  /// 不踢出到外部浏览器；有广告的源站页面里有广告（写清楚），
  /// niacg/lianzu11 官方站本身没广告。
  /// 注意之前这里有个死代码 bug：_error 非空时 _buildVideoArea 永远走报错分支，
  /// WebView 永远渲染不出来，点“在源站看”什么都没发生。
  /// 现在 _webController 优先渲染（见 _buildVideoArea），_error 只当原因横幅。
  /// 第 32 条：embedUrl 只嵌视频播放器本身（embed 播放页），不嵌整个网站——
  /// 见 VideoItem.embedUrl（pornhub/xhamster/xvideos 各走官方 embed 页）。
  void _embedOfficial(String reason) {
    if (!_loading && _preparationClock.elapsed >= const Duration(seconds: 20)) {
      _preparationClock
        ..reset()
        ..start();
    }
    if (_isFullscreen) {
      _isFullscreen = false;
      _fsControls.reset();
      unawaited(
        SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]),
      );
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    _fallback?.cancel();
    StreamResolver.pauseHiddenRunners();
    _watchdog?.cancel();
    _webDeadline?.cancel();
    _embedPoll?.cancel();
    final native = _controller;
    final pending = _initializingController;
    _controller = null;
    _initializingController = null;
    if (native != null) unawaited(disposeVideoController(native));
    if (pending != null) unawaited(disposeVideoController(pending));
    final previousWeb = _webController;
    _webController = null;
    if (previousWeb != null) {
      unawaited(
        previousWeb
            .runJavaScript(
              'window.stop();document.querySelectorAll("video,audio").forEach(function(v){v.pause();})',
            )
            .catchError((Object _) {}),
      );
      unawaited(
        previousWeb
            .loadRequest(Uri.parse('about:blank'))
            .catchError((Object _) {}),
      );
    }
    // 批 L-3：升级后留下的已暂停官方页还在、还是这条、且没有在播的
    // 官方页——直接复用，不重嵌。页还在原来进度上暂停着，比重新加
    // 载强；原生失败回官方时走这里。升级轮次重置一次（试播成功过、
    // 后来原生播失败的，再给一轮机会抓别的候选；试播本身失败的
    // _upgradeLocked 仍锁着，不会再试）。
    if (previousWeb == null &&
        _pausedWebController != null &&
        _pausedWebItemId == _current.id) {
      final paused = _pausedWebController!;
      _pausedWebController = null;
      _pausedWebItemId = null;
      _webController = paused;
      _upgradeRoundDone = false;
      _embedPoll?.cancel();
      _embedPoll = Timer.periodic(
        const Duration(seconds: 3),
        (_) => _pollEmbed(paused),
      );
      _webLandscape = false;
      // 批 Q-3：复用的已暂停官方页也是锁竖屏（不许一歪就横屏）；
      // 批 Q-2：页里早有播放器，不盖黑屏。
      _webPlayerFound = true;
      _webControls.reset();
      _webControls.poke(isPlaying: true);
      unawaited(
        SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]),
      );
      setState(() {
        _webLoading = false;
        _loading = false;
        _error = reason;
      });
      return;
    }
    final embed = _current.embedUrl;
    if (embed.isEmpty) {
      setState(() {
        _loading = false;
        _error = '$reason；没有可用的官方播放页';
      });
      return;
    }
    _webError = null;
    _webTranslationNote = null;
    _webTranslationTracker.clearAll();
    // 控制器先声明出来，再挂回调：回调里要调 _injectAdblock(wc)，
    // 写成级联 (..setNavigationDelegate) 会在声明完成前引用 wc，编译不过。
    final wc = WebViewController();
    wc.setJavaScriptMode(JavaScriptMode.unrestricted);
    _webTranslateOn = widget.store.translateEnabled;
    _webSelectionMenu = WebSelectionMenu(
      wc,
      onTranslate: () async {
        _webTranslationTracker.clearAll();
        await _translateEmbed(wc);
      },
    );
    wc.setNavigationDelegate(
      NavigationDelegate(
        onProgress: (progress) {
          if (mounted && identical(_webController, wc)) {
            setState(() => _webProgress = progress);
          }
        },
        onPageFinished: (_) async {
          if (!mounted || !identical(_webController, wc)) return;
          _webDeadline?.cancel();
          setState(() {
            _webLoading = false;
            _webError = null;
          });
          _embedPoll?.cancel();
          _embedPoll = Timer.periodic(
            const Duration(seconds: 3),
            (_) => _pollEmbed(wc),
          );
          await _webSelectionMenu?.attach();
          await _injectAdblock(wc);
          if (!mounted || !identical(_webController, wc)) return;
          await wc
              .runJavaScript(officialPlayerLayoutJs)
              .catchError((Object _) {});
          if (!mounted || !identical(_webController, wc)) return;
          // 批 Q-3：注入后先按当前方向同步一次（开局竖屏，不拉满）。
          await _syncWebLandscape(wc);
          _startWebPlayerPoll(wc);
          _startWebPosPoll(wc);
          await _sniffEmbed(wc);
          // 批 K-5：20 秒后查一次有没有播放器——一直没出现就别让用户
          // 对着黑框干等，显示“没找到视频播放器”提示条。
          unawaited(
            Future.delayed(const Duration(seconds: 20), () async {
              if (!mounted ||
                  !identical(_webController, wc) ||
                  _webLoading) {
                return;
              }
              try {
                final raw = await wc.runJavaScriptReturningResult(
                  'window.__thyOfficialLayout ? (window.__thyOfficialLayout.hasPlayer ? window.__thyOfficialLayout.hasPlayer() : true) : true',
                );
                if (mounted &&
                    identical(_webController, wc) &&
                    raw.toString() == 'false') {
                  setState(() => _webNoPlayer = true);
                }
              } catch (_) {}
            }),
          );
          // 任务 10：官方播放器内嵌页面也要翻中文（rule34 那页的根因）。
          await _translateEmbed(wc);
        },
        onWebResourceError: (error) {
          // 第 32 条：主框加载失败别拿空白页充数——写明原因，给重试/去浏览器看。
          if (error.isForMainFrame == true &&
              mounted &&
              identical(_webController, wc)) {
            _webDeadline?.cancel();
            setState(() {
              _webLoading = false;
              _webError = '官方播放器网络失败：${_shortReason(error.description)}';
            });
          }
        },
        onNavigationRequest: (req) {
          // 官方播放器页内跳转放行；点到站外广告/下载链接时拦住，别把人带走。
          final host = Uri.tryParse(embed)?.host ?? '';
          if (AdblockService.instance.isBlockedUrl(
            req.url,
            firstPartyHost: host,
            // 批 Q-8：本源关了过滤就不拦导航。
            sourceId: _current.source,
          )) {
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
      ),
    );
    _webController = wc;
    // 批 Q-3：开官方播放器默认锁竖屏（手机一歪不自动横屏；横屏只由
    // 他点顶栏旋转键触发）。批 J-5 的“允许横屏”至此作废。
    _webLandscape = false;
    _webPlayerFound = false;
    _webControls.reset();
    _webControls.poke(isPlaying: true);
    unawaited(
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]),
    );
    // 批 J-3：官方播放器加载至少给 8 秒（慢网下直链尝试吃掉预算后，
    // WebView 只剩两三秒就报超时、灰框转圈看着像打不开）；最多 15 秒，
    // 20 秒总预算不变（H-1：双端都卡住时 20 秒内一定出报错卡片）。
    final remaining = const Duration(seconds: 20) - _preparationClock.elapsed;
    final window = remaining < const Duration(seconds: 8)
        ? const Duration(seconds: 8)
        : remaining < const Duration(seconds: 15)
        ? remaining
        : const Duration(seconds: 15);
    _webDeadline = Timer(window, () {
        if (mounted && identical(_webController, wc) && _webLoading) {
          setState(() {
            _webLoading = false;
            _webError = '官方播放器网络加载超时';
          });
        }
      },
    );
    setState(() {
      _webLoading = true;
      _webProgress = 0;
      _loading = false;
      _error = reason;
    });
    unawaited(
      wc.loadRequest(Uri.parse(embed)).catchError((Object error) {
        if (mounted && identical(_webController, wc)) {
          setState(() {
            _webLoading = false;
            _webError = '官方播放器网络失败：${_shortReason(error)}';
          });
        }
      }),
    );
  }

  /// 批 Q-1：点屏/点底栏键都算一次操作——控制条重新出现并重新计时 3 秒。
  /// 注意 FullscreenControls.poke 只改 flag、不回调 onChanged，
  /// 这里必须自己 setState，否则顶栏/底栏重建不了（批 Q 回归教训）。
  void _pokeWebControls() {
    _webControls.poke(isPlaying: true);
    if (mounted) setState(() {});
  }

  /// 批 Q-3：把当前横/竖屏状态同步给布局 JS（横屏才拉满 100vh）。
  /// v32：同步完再跑一次 focus()——布局 JS 的拉满（祖先宽度、root 宽）
  /// 只在 focus 里按横竖屏开关算，横屏后不等下一秒轮询、45 秒窗口过了
  /// 也能立刻生效；竖屏同理立刻还原自然尺寸。
  Future<void> _syncWebLandscape(WebViewController wc) async {
    try {
      await wc.runJavaScript(
        'window.__thyOfficialLayout && window.__thyOfficialLayout.setLandscape '
        '? window.__thyOfficialLayout.setLandscape(${_webLandscape ? 'true' : 'false'}) : 0',
      );
      await wc.runJavaScript(
        'window.__thyOfficialLayout && window.__thyOfficialLayout.focus '
        '? window.__thyOfficialLayout.focus() : 0',
      );
    } catch (_) {}
  }

  /// 批 Q-2：黑屏加载盖的轮询——每秒查一次布局 JS 的 hasPlayer()，
  /// 报真就揭盖；10 轮（约 10 秒）兜底必揭盖（慢站别把他困在黑屏），
  /// 没找到就顺带立起 _webNoPlayer 横幅。盖子只盖视觉，WebView 在下面照常加载。
  /// 按轮次计（不用 DateTime 差值——假时间测试里 DateTime 是真时间，
  /// 差值永远到不了 10 秒）。
  void _startWebPlayerPoll(WebViewController wc) {
    _webPlayerPoll?.cancel();
    var attempts = 0;
    _webPlayerPoll = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (!mounted || !identical(_webController, wc)) {
        _webPlayerPoll?.cancel();
        return;
      }
      var found = false;
      try {
        final raw = await wc
            .runJavaScriptReturningResult(
              'window.__thyOfficialLayout && window.__thyOfficialLayout.hasPlayer ? window.__thyOfficialLayout.hasPlayer() : true',
            )
            .timeout(const Duration(seconds: 2));
        found = raw.toString() == 'true';
      } catch (_) {
        found = false;
      }
      if (!mounted || !identical(_webController, wc)) return;
      attempts++;
      if (found || attempts >= 10) {
        _webPlayerPoll?.cancel();
        setState(() {
          _webPlayerFound = true;
          if (!found) _webNoPlayer = true;
        });
      }
    });
  }

  /// 批 Q-4：找页面里的 video（三级：document → #mse → 递归穿 open shadow root），
  /// 返回 JSON：{found, duration, currentTime, paused}。
  /// 注意：这是 Dart 侧内联 JS（用户点的才跑），不是布局脚本——
  /// 布局脚本的 .play()/.muted = 禁字面量约束不管这里。
  static const _webVideoProbeJs =
      r'''(function(){
    function findVideo(root){
      if(!root || !root.querySelector) return null;
      var v = root.querySelector('video');
      if(v) return v;
      var mse = root.querySelector('#mse');
      if(mse){ var mv = mse.querySelector('video'); if(mv) return mv; }
      var els = root.querySelectorAll('*');
      for(var i=0;i<els.length;i++){
        var sr = els[i].shadowRoot;
        if(sr){ var sv = findVideo(sr); if(sv) return sv; }
      }
      return null;
    }
    var v = findVideo(document);
    if(!v) return '{"found":false}';
    return JSON.stringify({found:true,
      duration: isFinite(v.duration)?v.duration:0,
      currentTime: isFinite(v.currentTime)?v.currentTime:0,
      paused: v.paused});
  })()''';

  /// 批 Q-4：用户点的播放/暂停（只在用户点我们底栏的键时跑）。
  static const _webVideoToggleJs =
      r'''(function(){
    function findVideo(root){
      if(!root || !root.querySelector) return null;
      var v = root.querySelector('video');
      if(v) return v;
      var mse = root.querySelector('#mse');
      if(mse){ var mv = mse.querySelector('video'); if(mv) return mv; }
      var els = root.querySelectorAll('*');
      for(var i=0;i<els.length;i++){
        var sr = els[i].shadowRoot;
        if(sr){ var sv = findVideo(sr); if(sv) return sv; }
      }
      return null;
    }
    var v = findVideo(document);
    if(!v) return 'none';
    if(v.paused){ v.play(); } else { v.pause(); }
    return v.paused ? 'paused' : 'playing';
  })()''';

  /// 批 Q-4：我们的条激活时藏站内控制条（防“两个进度条”）——
  /// 已知播放器的控制条用 CSS 藏，裸 video 摘 controls（记标记以便还原）。
  /// v32：名单从 4 种扩到常见播放器 + 通用 control-bar 子串——
  /// 自绘播放器的控制条 class 五花八门，只认 4 种不够，那个健身视频的
  /// 站内条（带倍速）就是这么漏网的。具体是哪种还得等链接对页确认，
  /// 先把常见的兜进来；通用子串只认带 control-bar/controlbar 的
  /// （名字本身就是“控制条”，不至于误伤包 video 的外层容器）。
  /// v32 逐源确认（2026-11-30，20 个源全过一遍，见 impl-batch-v32-report.md）：
  /// 13 个已有名单盖住（eporner vjs、rule34videos plyr、91hub xg、pornhub/shorties
  /// controlBar、niacg dplayer、lianzu11/hentaihaven art、hanime1/one plyr、
  /// iwara/kfan2 vjs、xhamster 的 control-bar——浏览器报的 player-controls 是它
  /// 猜的，实查 xplayer.js 里控制条 class 就是 "control-bar"，通用子串已盖）；
  /// xvideos 自研播放器控制条是 .buttons-bar（左/右两组）+ .progress-bar-container
  ///（播放器 JS 里 createElt 的原文，player-controls 在 JS 里 0 处、是浏览器猜错的），
  /// 这两条新加进名单。redgifs/tikporn/swag 直播没有底部控制条、不用藏；
  /// soop 的小底条 class 在播放器 JS/CSS 里找不到、spankbang 被拦、popkontv 要登录，
  /// 这 3 个未确认、没补猜测选择器。
  static const _webOwnControlsJs =
      r'''(function(){
    if(!document.getElementById('thy-own-controls-style')){
      var s = document.createElement('style');
      s.id = 'thy-own-controls-style';
      s.textContent = '[data-thy-own-controls="1"] .vjs-control-bar,' +
        '[data-thy-own-controls="1"] .plyr__controls,' +
        '[data-thy-own-controls="1"] .dplayer-controller,' +
        '[data-thy-own-controls="1"] .jw-controls,' +
        '[data-thy-own-controls="1"] .shaka-controls-container,' +
        '[data-thy-own-controls="1"] .mejs-controls,' +
        '[data-thy-own-controls="1"] .fluid_controls,' +
        '[data-thy-own-controls="1"] .clappr-controls,' +
        '[data-thy-own-controls="1"] .art-controls,' +
        '[data-thy-own-controls="1"] .xgplayer-controls,' +
        '[data-thy-own-controls="1"] .buttons-bar,' +
        '[data-thy-own-controls="1"] .progress-bar-container,' +
        '[data-thy-own-controls="1"] [class*="control-bar" i],' +
        '[data-thy-own-controls="1"] [class*="controls-bar" i],' +
        '[data-thy-own-controls="1"] [class*="controlbar" i]{display:none!important}';
      (document.head||document.documentElement).appendChild(s);
    }
    document.documentElement.setAttribute('data-thy-own-controls','1');
    var vs = document.querySelectorAll('video');
    for(var i=0;i<vs.length;i++){
      var v = vs[i];
      if(v.hasAttribute('controls') &&
          !v.closest('.video-js,.plyr,.dplayer,.jwplayer,' +
            '.shaka-video-container,.mejs-container,.fluid_video_wrapper,' +
            '.clappr,.art-video-player,.xgplayer')){
        v.setAttribute('data-thy-had-controls','1');
        v.removeAttribute('controls');
      }
    }
  })()''';

  /// 批 Q-4：还回站内控制条（离开官方页 / video 丢了时）。
  static const _webRestoreControlsJs =
      r'''(function(){
    document.documentElement.removeAttribute('data-thy-own-controls');
    var vs = document.querySelectorAll('video[data-thy-had-controls]');
    for(var i=0;i<vs.length;i++){
      vs[i].setAttribute('controls','');
      vs[i].removeAttribute('data-thy-had-controls');
    }
  })()''';

  /// 批 Q-4：500ms 位置轮询。video 出现了才出我们的底栏；拖动 Slider 时
  /// 暂停轮询，别跟拇指打架。setState 只在值真的变了时触发（半秒一格），
  /// 别每 500ms 无脑重建整个播放页。
  void _startWebPosPoll(WebViewController wc) {
    _webPosPoll?.cancel();
    _webPosPoll = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _pollWebVideo(wc),
    );
  }

  Future<void> _pollWebVideo(WebViewController wc) async {
    if (!mounted || !identical(_webController, wc) || _webSeeking) return;
    try {
      final raw = await wc
          .runJavaScriptReturningResult(_webVideoProbeJs)
          .timeout(const Duration(seconds: 2));
      if (!mounted || !identical(_webController, wc) || _webSeeking) return;
      final parsed = _parseWebVideoProbe(raw);
      if (parsed == null) return;
      final found = parsed['found'] as bool? ?? false;
      if (!found) {
        if (_webVideoFound || _webOwnControlsOn) {
          _webOwnControlsOn = false;
          unawaited(
            wc.runJavaScript(_webRestoreControlsJs).catchError((Object _) {}),
          );
          setState(() => _webVideoFound = false);
        }
        return;
      }
      final duration = (parsed['duration'] as num?)?.toDouble() ?? 0;
      final position = (parsed['currentTime'] as num?)?.toDouble() ?? 0;
      final paused = parsed['paused'] as bool? ?? true;
      if (!_webOwnControlsOn) {
        _webOwnControlsOn = true;
        unawaited(
          wc.runJavaScript(_webOwnControlsJs).catchError((Object _) {}),
        );
      }
      final positionChanged =
          (_webVideoPosition - position).abs() >= 0.5 ||
          (_webVideoDuration - duration).abs() >= 0.5;
      if (!_webVideoFound ||
          _webVideoPaused != paused ||
          positionChanged) {
        setState(() {
          _webVideoFound = true;
          _webVideoPaused = paused;
          _webVideoDuration = duration;
          _webVideoPosition = position;
        });
      } else {
        _webVideoFound = true;
      }
    } catch (_) {
      // WebView 刚关掉之类，静默失败，下轮再试。
    }
  }

  /// 批 Q-4：解析 probe 返回（webview_flutter 可能套 1–2 层 JSON 字符串）。
  static Map<String, Object?>? _parseWebVideoProbe(Object? raw) {
    try {
      Object? data = raw;
      if (data is String) {
        data = jsonDecode(data);
        if (data is String) data = jsonDecode(data);
      }
      if (data is! Map) return null;
      return Map<String, Object?>.from(data);
    } catch (_) {
      return null;
    }
  }

  /// 批 Q-4：用户拖 Slider 松手后跳进度（只在用户松手时跑）。
  Future<void> _seekWebVideo(double seconds) async {
    final web = _webController;
    if (web == null) return;
    try {
      await web.runJavaScript(
        '(function(){'
        'var v=document.querySelector("#mse video")||document.querySelector("video");'
        'if(!v) return; v.currentTime = $seconds;'
        '})()',
      );
    } catch (_) {}
  }

  /// 批 Q-4：用户点我们底栏的播放/暂停键。
  Future<void> _toggleWebVideo() async {
    final web = _webController;
    if (web == null) return;
    try {
      final result = await web.runJavaScriptReturningResult(_webVideoToggleJs);
      if (!mounted) return;
      if (result == 'paused') {
        setState(() => _webVideoPaused = true);
      } else if (result == 'playing') {
        setState(() => _webVideoPaused = false);
      }
    } catch (_) {}
  }

  String _fmtWebTime(double seconds) {
    if (!seconds.isFinite || seconds < 0) seconds = 0;
    final total = seconds.round();
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  /// 批 Q-4：我们自己的底部控制条（播放/暂停 + 可拖 Slider + 当前/总时长）。
  Widget _webBottomBar() {
    final max = _webVideoDuration > 0 ? _webVideoDuration : 1.0;
    final value = _webVideoPosition.clamp(0.0, max);
    return Container(
      key: const ValueKey('official-bottom-bar'),
      color: Colors.black54,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Row(
        children: [
          IconButton(
            key: const ValueKey('official-web-play-pause'),
            tooltip: _webVideoPaused ? '播放' : '暂停',
            icon: Icon(
              _webVideoPaused ? Icons.play_arrow : Icons.pause,
              color: Colors.white,
            ),
            onPressed: () {
              _pokeWebControls();
              unawaited(_toggleWebVideo());
            },
          ),
          Expanded(
            child: Slider(
              key: const ValueKey('official-web-seek'),
              value: value,
              max: max,
              activeColor: Colors.pinkAccent,
              inactiveColor: Colors.white24,
              onChanged: (v) {
                _pokeWebControls();
                setState(() {
                  _webSeeking = true;
                  _webVideoPosition = v;
                });
              },
              onChangeEnd: (v) {
                setState(() => _webSeeking = false);
                unawaited(_seekWebVideo(v));
              },
            ),
          ),
          Text(
            '${_fmtWebTime(_webVideoPosition)} / ${_fmtWebTime(_webVideoDuration)}',
            style: const TextStyle(color: Colors.white, fontSize: 12),
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  Future<void> _pollEmbed(WebViewController web) async {
    if (!mounted ||
        _embedPolling ||
        !identical(_webController, web) ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    _embedPolling = true;
    try {
      final result = await Sniffer.sniff(
        web,
        pageUrl: _current.pageUrl ?? '',
      ).timeout(const Duration(seconds: 3));
      if (mounted && identical(_webController, web)) {
        if (result.author.isNotEmpty && _current.author.isEmpty) {
          setState(() => _current = _current.copyWith(author: result.author));
        }
        // 批 K-8：把嗅到的全部可播直链记下来当“线路”（lianzu11 的
        // 线路1/2/3 就是同一部片在不同服务器上的几份）；按质量排
        // 好序，新的排后面（已有的不重复记）。自动切走后这张表还在，
        // 播放器里点一下就能换线。
        final lines = SniffedMedia.linesOf(result.items);
        if (lines.isNotEmpty) {
          final seen = _lineCandidates.map((m) => m.url).toSet();
          final fresh = lines.where((m) => !seen.contains(m.url)).toList();
          if (fresh.isNotEmpty) {
            setState(() => _lineCandidates = [..._lineCandidates, ...fresh]);
          }
        }
        // 批 N-6b：官方播放器里嗅到可播直链才切回原生（Hentai-Park
        // 的法子：候选线路挨个试，单条失败不直接报错）。只切 mp4/webm；
        // m3u8/ts/blob 不自动切（原生常播不了，切过去就闪回），留在
        // `_lineCandidates` 里给用户手动点线路；同一页只自动切一次。
        final best = SniffedMedia.bestOf(result.items);
        if (SniffedMedia.shouldAutoSwitch(
          best,
          currentStreamUrl: _currentStreamUrl,
          switchedUrl: _webSwitchedUrl,
          switchedPage: _webAutoSwitchedPage,
          pageUrl: _current.pageUrl,
        )) {
          _webSwitchedUrl = best!.url;
          _webAutoSwitchedPage = _current.pageUrl;
          _embedPoll?.cancel();
          _webDeadline?.cancel();
          final wc2 = _webController;
          _webController = null;
          if (wc2 != null) {
            unawaited(
              wc2.loadRequest(Uri.parse('about:blank')).catchError((_) {}),
            );
          }
          if (!mounted) return;
          final host = Uri.tryParse(_current.pageUrl ?? '')?.host ?? '';
          final next = _current.copyWith(
            streamUrl: best.url,
            referer: host.isEmpty ? null : 'https://$host/',
          );
          await _play(next);
          return;
        }
        // 批 L-3：N-6b 没切（m3u8 之类它不自动切），但官方页确实在出
        // 线路——跑一轮原生桥：网络拦截能抓到 Dart 嗅探看不到的清单/
        // 分片入口，试播验过再切。一轮只跑一次，失败就锁官方。
        if (!_upgradeLocked && !_upgradeRoundDone && !_upgrading) {
          unawaited(_runUpgradeRound());
        }
      }
    } catch (_) {
    } finally {
      _embedPolling = false;
    }
  }

  /// 批 L-3：一轮原生桥升级。后台会话跑同一 pageUrl，最多等 10 秒；
  /// 抓到候选就试播验证，验过切原生；抓不到/验不过就锁官方。
  /// 会话只活这一轮，不长期挂着——原生 WebView 允许自动播放，
  /// 长期挂着可能从隐藏页里漏出声音；一轮 ≤10 秒 + 试播时间，
  /// 暴露面有限。Dart 嗅探已在出线路时才触发本轮（页面确实在播），
  /// 不是无意义空转。
  Future<void> _runUpgradeRound() async {
    if (_upgrading || _upgradeLocked || _upgradeRoundDone) return;
    final page = _current.pageUrl;
    final webAtStart = _webController;
    if (page == null || page.isEmpty || webAtStart == null) return;
    final itemId = _current.id;
    _upgrading = true;
    _upgradeRoundDone = true;
    final bridge = _upgradeBridge = NativeSnifferBridge();
    var started = false;
    try {
      try {
        started = await bridge.startSession(
          page,
          SourceRegistry.bindingFor(_current.source),
        );
      } catch (_) {
        started = false;
      }
      if (!started) {
        _upgradeLocked = true;
        return;
      }
      final client = http.Client();
      try {
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (mounted &&
            identical(_webController, webAtStart) &&
            _current.id == itemId &&
            DateTime.now().isBefore(deadline)) {
          final ctx = await bridge.pickBestContext(
            contentId: itemId,
            refreshEntry: page,
            manifestKind: (url, headers) =>
                PlaybackContext.fetchManifestKind(client, url, headers),
          );
          if (ctx != null) {
            await _tryUpgrade(ctx, webAtStart, itemId);
            return;
          }
          await Future.delayed(const Duration(seconds: 1));
        }
        _upgradeLocked = true;
      } finally {
        client.close();
      }
    } catch (_) {
      _upgradeLocked = true;
    } finally {
      _upgrading = false;
      try {
        await bridge.stopSession();
      } catch (_) {}
      if (identical(_upgradeBridge, bridge)) _upgradeBridge = null;
    }
  }

  /// 批 L-3：试播验证 + 切换。隐藏控制器静音试播：初始化 → 时长
  /// 对得上同一片 → 有画面尺寸 → 回到官方当前进度 → 播 2 秒位置往
  /// 前走（真出帧，不是 STATE_READY）→ 官方页视频先暂停（只留一路
  /// 声音）→ 试播控制器接管，官方 WebView 留下已暂停的样子，失败可恢复。
  /// 任何一步不通过就锁官方，本次不再试。
  Future<void> _tryUpgrade(
    PlaybackContext ctx,
    WebViewController webAtStart,
    String itemId,
  ) async {
    bool stillOfficial() =>
        mounted &&
        identical(_webController, webAtStart) &&
        _current.id == itemId &&
        !_upgradeLocked;
    VideoPlayerController? trial;
    try {
      // ① 官方当前进度：读不到（iframe 嵌套等）就不升级，锁官方。
      final pos = await _readOfficialPosition(webAtStart);
      if (pos == null || !stillOfficial()) {
        _upgradeLocked = true;
        return;
      }
      // ② 试播：静音。
      trial = VideoPlayerController.networkUrl(
        Uri.parse(ctx.entryUrl),
        httpHeaders: ctx.headers,
      );
      await trial.initialize().timeout(const Duration(seconds: 15));
      if (!stillOfficial()) return;
      final actualSec = trial.value.duration.inSeconds;
      final listedSec = _current.durationSec;
      if (actualSec > 0 &&
          listedSec > 0 &&
          (listedSec > actualSec * 4 || actualSec > listedSec * 4)) {
        _upgradeLocked = true;
        return;
      }
      if (StreamResolver.isPreviewDuration(
        listedSec: listedSec,
        actualSec: actualSec,
      )) {
        _upgradeLocked = true;
        return;
      }
      if (trial.value.size.width <= 0 || trial.value.size.height <= 0) {
        _upgradeLocked = true;
        return;
      }
      // ③ 回到官方进度，静音播 2 秒，看位置往前走（真出帧）。
      if (pos.inSeconds > 0 && actualSec - pos.inSeconds > 2) {
        await trial.seekTo(pos).timeout(const Duration(seconds: 3));
      }
      if (!stillOfficial()) return;
      await trial.setVolume(0);
      await trial.setPlaybackSpeed(_speed);
      await trial.play().timeout(const Duration(seconds: 3));
      final startPos = trial.value.position;
      await Future.delayed(const Duration(seconds: 2));
      if (!stillOfficial()) return;
      if (trial.value.position <= startPos) {
        _upgradeLocked = true;
        return;
      }
      // ④ 切：官方页视频先暂停（只留一路声音），试播控制器接管。
      // 官方 WebView 不销毁（不 load about:blank），暂停留在
      // _pausedWebController 里；原生失败回官方时直接复用它。
      await webAtStart
          .runJavaScript(
            'document.querySelectorAll("video,audio").forEach(function(v){v.pause();})',
          )
          .catchError((Object _) {});
      if (!stillOfficial()) return;
      await trial.setVolume(_webMuted ? 0 : 1);
      final c = trial;
      trial = null;
      _pausedWebController = webAtStart;
      _pausedWebItemId = itemId;
      _embedPoll?.cancel();
      _webDeadline?.cancel();
      final enriched = actualSec > 0
          ? _current.copyWith(durationSec: actualSec)
          : _current;
      setState(() {
        _current = enriched;
        _webController = null;
        _controller = c;
        _currentStreamUrl = ctx.entryUrl;
        _loading = false;
      });
      // 断点记下来：万一原生失败回官方，之后重试直链能从这里续播。
      unawaited(
        widget.store.recordWatch(enriched, c.value.position.inSeconds),
      );
      _userPaused = false;
      _fsControls.poke(isPlaying: true);
      _startWatchdog(c);
      unawaited(_loadVariants());
    } catch (_) {
      _upgradeLocked = true;
    } finally {
      if (trial != null) unawaited(disposeVideoController(trial));
    }
  }

  /// 批 L-3：读官方页 video 当前进度。嵌 iframe 读不到就返回 null
  ///（调用方锁官方，不升级）。
  Future<Duration?> _readOfficialPosition(WebViewController web) async {
    try {
      final raw = await web
          .runJavaScriptReturningResult(
            '(function(){var v=document.querySelector("video");'
            'if(!v||!isFinite(v.currentTime))return -1;'
            'return Math.floor(v.currentTime);})()',
          )
          .timeout(const Duration(seconds: 3));
      final sec = int.tryParse(raw.toString());
      if (sec == null || sec < 0) return null;
      return Duration(seconds: sec);
    } catch (_) {
      return null;
    }
  }

  /// 任务 10：官方播放器内嵌 WebView 页内翻译——复用内置浏览器的
  /// BrowserPageTranslator（现成队列 + 6 接口兜底链），不开第二套。
  /// 失败要在提示条写明“翻译失败，已保留原文”+原因，不一声不吭留英文。
  Future<void> _translateEmbed(WebViewController wc) async {
    if (!_webTranslateOn || _webTranslating) return;
    final url = (await wc.currentUrl()).toString();
    if (url.isEmpty || !RegExp(r'^https?://').hasMatch(url)) return;
    if (!_webTranslationTracker.shouldAttempt(url)) return;
    if (!mounted || !identical(_webController, wc)) return;
    _webTranslating = true;
    setState(() => _webTranslationNote = '正在翻译…');
    try {
      final provider = widget.store.preferredTranslationProvider;
      if (_webTranslationQueue == null || _webQueueProvider != provider) {
        _webTranslationQueue = BrowserPageTranslator.createQueue(
          onlyProvider: provider,
        );
        _webQueueProvider = provider;
      }
      final translator = BrowserPageTranslator(
        runJs: (js) => wc.runJavaScriptReturningResult(js),
        applyJs: (js) => wc.runJavaScript(js),
        onlyProvider: provider,
        queue: _webTranslationQueue,
        onProgress: (done, total) {
          if (mounted && identical(_webController, wc)) {
            setState(() => _webTranslationNote = '正在翻译… $done/$total');
          }
        },
      );
      final written = await translator.translatePage();
      if (!mounted || !identical(_webController, wc)) return;
      setState(() {
        _webTranslationNote = written == 0
            ? '本页没有找到可翻译的文字，已保留原文'
            : '已翻译 $written 处文字'
              '${translator.truncated ? '；仅翻译了前 2000 段' : ''}';
      });
      if (written > 0) _webTranslationTracker.markDone(url);
    } on BrowserTranslationFailure catch (e) {
      _webTranslationTracker.markFailed(url);
      if (mounted && identical(_webController, wc)) {
        setState(() => _webTranslationNote = '翻译失败：${e.message}，已保留原文');
      }
    } catch (e) {
      _webTranslationTracker.markFailed(url);
      if (mounted && identical(_webController, wc)) {
        setState(() => _webTranslationNote = '翻译失败：$e，已保留原文');
      }
    } finally {
      _webTranslating = false;
    }
  }

  /// 任务 11：用系统默认浏览器（1DM）打开当前页，失败写明原因。
  Future<void> _openExternal(String url) async {
    try {
      await openInDefaultBrowser(url);
    } on ExternalBrowserFailure catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('无法用默认浏览器打开：${e.message}')));
    }
  }

  /// 官方播放器 WebView 里嗅视频（第 34 条）：和内置浏览器同一套嗅探，
  /// 嗅到就出瘦条（播/下载），嗅不到不打扰。
  /// 第 42 条：页面里抠到的作者也顺带补上（eporner/lianzu11/hanime 这类
  /// HTTP 拿不到作者的源，在 WebView 里打开视频页时靠它补）。
  Future<void> _sniffEmbed(WebViewController wc) async {
    try {
      final r = await Sniffer.sniff(wc, pageUrl: _current.pageUrl ?? '');
      if (!mounted || !identical(_webController, wc)) return;
      setState(() {
        if (r.author.isNotEmpty && _current.author.isEmpty) {
          _current = _current.copyWith(author: r.author);
        }
      });
      // 视频可能是懒加载的：4 秒后再嗅一次。
      await Future.delayed(const Duration(seconds: 4));
      if (!mounted || !identical(_webController, wc)) return;
      final r2 = await Sniffer.sniff(wc, pageUrl: _current.pageUrl ?? '');
      if (!mounted || !identical(_webController, wc)) return;
      setState(() {
        if (r2.author.isNotEmpty && _current.author.isEmpty) {
          _current = _current.copyWith(author: r2.author);
        }
      });
    } catch (_) {}
  }

  /// 广告拦截 JS 注入（第 26 条）：官方播放器页里也有广告，加载完注一次
  /// （fetch/XHR 覆盖 + 藏广告元素；导航层已有白名单在拦站外跳转）。
  Future<void> _injectAdblock(WebViewController wc) async {
    final svc = AdblockService.instance;
    if (!svc.isReady) return;
    // 批 Q-8：总开关关了、或本源关了过滤，就不注拦截 JS。
    if (!svc.globalEnabled) return;
    if (!svc.isVideoSourceEnabled(_current.source)) return;
    try {
      await wc.runJavaScript(svc.injectionJs);
    } catch (_) {}
  }

  /// 重试直链：清掉解析缓存（直链地址可能已过期），关掉官方播放器，重新解析播。
  Future<void> _retryDirect() async {
    if (widget.localFilePath != null) {
      await _playLocal();
      return;
    }
    StreamResolver.clearCacheFor(_current.id);
    await _play(_current);
  }

  Future<void> _showOfficialSelection() async {
    final action = await _webSelectionMenu?.show(context);
    if (action == null || !mounted) return;
    final selection = _webSelectionMenu?.lastSelection;
    switch (action) {
      case 'copy':
      case 'copy-link':
        final value = action == 'copy-link' ? selection?.link : selection?.text;
        if (value != null && value.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: value));
        }
      case 'external':
        if (selection?.link case final link?) await _openExternal(link);
      case 'translate':
        _webTranslationTracker.clearAll();
        if (_webController != null) await _translateEmbed(_webController!);
      case 'translation-source':
        // 批 Q-7：官方播放器里也能换翻译源（选完马上重翻本页）。
        final picked = await TranslationSourceSheet.show(
          context,
          widget.store,
        );
        if (!picked || !mounted) return;
        _webTranslationTracker.clearAll();
        if (_webController != null) await _translateEmbed(_webController!);
      case 'adblock-source':
        // 批 Q-8：本源广告拦截开/关——关掉后重嵌官方页（不注拦截 JS、不拦导航），
        // 该源的广告会出来，这是它能播的代价。
        final svc = AdblockService.instance;
        final nowOn = !svc.isVideoSourceEnabled(_current.source);
        await svc.setVideoSourceEnabled(_current.source, nowOn);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              nowOn ? '已打开本源的广告拦截' : '已关掉本源的广告拦截（广告会出来）',
            ),
          ),
        );
        _embedOfficial('已切换本源广告拦截，正在重新打开官方播放器');
    }
  }

  /// 关掉官方播放器，回到报错界面（可以再重试直链或重新嵌官方）。
  void _closeWeb() {
    final web = _webController;
    _embedPoll?.cancel();
    _webPlayerPoll?.cancel();
    _webPosPoll?.cancel();
    _webDeadline?.cancel();
    _webControls.reset();
    _webPlayerFound = false;
    _webVideoFound = false;
    if (_webOwnControlsOn && web != null) {
      _webOwnControlsOn = false;
      unawaited(
        web.runJavaScript(_webRestoreControlsJs).catchError((Object _) {}),
      );
    }
    if (web != null) {
      unawaited(
        web.loadRequest(Uri.parse('about:blank')).catchError((Object _) {}),
      );
    }
    if (web != null) {
      unawaited(
        web
            .runJavaScript(
              'window.stop();document.querySelectorAll("video,audio").forEach(function(v){v.pause();})',
            )
            .catchError((Object _) {}),
      );
    }
    _webController = null;
    _webLandscape = false;
    unawaited(
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]),
    );
    setState(() {
      _loading = false;
      _webError = null;
      _error = '官方播放器已关闭';
    });
  }

  /// 批 J-5：官方播放器页的旋转按钮——强制横屏/竖屏各一次，
  /// 系统自动旋转关着也能转。批 Q-3：横屏只由他点这颗键触发，
  /// 切完把方向同步给布局 JS（横屏才拉满 100vh）。
  Future<void> _toggleWebOrientation() async {
    final landscape = !_webLandscape;
    await SystemChrome.setPreferredOrientations(
      landscape
          ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
          : [DeviceOrientation.portraitUp],
    );
    if (mounted) setState(() => _webLandscape = landscape);
    final web = _webController;
    if (web != null) await _syncWebLandscape(web);
  }

  /// 批 O-2：官方播放器顶栏的喇叭键——站默认静音播，站内静音键又常被
  /// 浮层盖住点不到，这里给一条一定能点的路。只在用户点的时候跑这段
  /// 内联 JS（读第一个 video 的实际 muted 状态翻转），不写进布局脚本，
  /// 不破 K-5/I-6“布局脚本不改静音”的断言；页里没 video 时提示一句。
  Future<void> _toggleWebMute() async {
    final web = _webController;
    if (web == null) return;
    try {
      final result = await web.runJavaScriptReturningResult(
        "(function(){var vs=document.querySelectorAll('video');"
        "if(!vs.length)return 'none';"
        "var m=!vs[0].muted;"
        "vs.forEach(function(v){v.muted=m;});"
        "return m?'muted':'unmuted';})()",
      );
      if (!mounted) return;
      if (result == 'muted') {
        setState(() => _webMuted = true);
      } else if (result == 'unmuted') {
        setState(() => _webMuted = false);
      } else {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('这个页面里还没找到视频')));
      }
    } catch (_) {
      // WebView 刚关掉之类，静默失败，不弹错。
    }
  }

  /// 播放器报错的简短原因（PlatformException 的 message 太长，截到一行）。
  String _shortReason(Object e) {
    final s = e.toString().replaceAll(RegExp(r'\s+'), ' ');
    return s.length > 90 ? '${s.substring(0, 90)}…' : s;
  }

  /// 第 42 条：作者行——头像（第 58 条：真头像 > 作品封面 > 首字母圆圈，
  /// 用 avatarOrCover）+ 名字 + 关注。
  /// 点头像/名字进作者页，列他发布的所有视频。
  Widget _authorRow() {
    final author = _current.author;
    final followed = widget.store.followedAuthors.contains(author);
    return Row(
      children: [
        GestureDetector(
          onTap: () => _openAuthor(author),
          child: CircleAvatar(
            radius: 18,
            backgroundColor: Colors.pinkAccent,
            backgroundImage: _current.avatarOrCover.isNotEmpty
                ? NetworkImage(_current.avatarOrCover)
                : null,
            child: _current.avatarOrCover.isEmpty
                ? Text(
                    author.isNotEmpty ? author[0].toUpperCase() : '?',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  )
                : null,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: GestureDetector(
            onTap: () => _openAuthor(author),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  author,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                // 第 54 条：作者视频数（Hanime 卡片写“90 个视频”）。
                // 源站视频页没给这个数时写“视频数未知”，不要编。
                // 2026-11-09 实测：xvideos/pornhub/eporner/r34 视频页都没有，
                // v10 里全是未知，等以后从作者页/站内接口补。
                if (_extras != null)
                  Text(
                    _current.authorVideoCount > 0
                        ? '${_current.authorVideoCount} 个视频'
                        : '视频数未知',
                    style: const TextStyle(color: Colors.white54, fontSize: 12),
                  ),
              ],
            ),
          ),
        ),
        TextButton(
          onPressed: () async {
            await widget.store.toggleFollow(author);
            if (mounted) setState(() {});
          },
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(
            followed ? '已关注 ✓' : '+ 关注',
            style: const TextStyle(color: Colors.pinkAccent, fontSize: 14),
          ),
        ),
      ],
    );
  }

  void _openAuthor(String author) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AuthorScreen(author: author, store: widget.store),
      ),
    );
  }

  /// 第 54 条：详情页附加信息（标签/相关视频）。切段了就丢弃旧结果，
  /// 别把上一段的相关视频贴到这一段下面。
  Future<void> _loadExtras(VideoItem item) async {
    final ex = await StreamResolver.detailExtras(item);
    if (!mounted || _current.id != item.id) return;
    setState(() => _extras = ex);
  }

  /// 第 54 条：点标签进搜索（搜这个标签；用 pushReplacement 换掉播放页，
  /// 返回时回到打开播放页之前的地方，不在返回栈里叠播放页）。
  /// search_screen 和 player_screen 互相引用，用 deferred import 避开循环引用。
  Future<void> _openTag(String tag) async {
    await search_screen.loadLibrary();
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) =>
            search_screen.SearchScreen(store: widget.store, initialQuery: tag),
      ),
    );
  }

  /// 观看数格式化：187200 -> 18.7万；969 -> 969；0 -> ''（未知不显示数字）。
  static String _formatViews(int v) {
    if (v <= 0) return '';
    if (v >= 10000) return '${(v / 10000).toStringAsFixed(1)}万次';
    return '$v次';
  }

  void _playNext(int delta) {
    final list = widget.playlist;
    if (list == null || list.isEmpty) return;
    final idx = list.indexWhere((v) => v.id == _current.id);
    final next = idx + delta;
    if (next >= 0 && next < list.length) _play(list[next]);
  }

  Future<void> _toggleFullscreen() async {
    if (_isFullscreen) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    if (!mounted) return;
    setState(() {
      _isFullscreen = !_isFullscreen;
      // 第 43+44 条：进全屏控制条先出现、播的时候开始 3 秒计时；出全屏恢复常显。
      if (_isFullscreen) {
        _fsControls.poke(isPlaying: _controller?.value.isPlaying ?? false);
      } else {
        _fsControls.reset();
      }
    });
  }

  @override
  void dispose() {
    _playGeneration++;
    _embedPoll?.cancel();
    _webPlayerPoll?.cancel();
    _webPosPoll?.cancel();
    _fallback?.cancel();
    _webDeadline?.cancel();
    // 批 L-3：播中升级轮在跑的话停掉它用的原生会话（轮里自己的
    // finally 也会停，这里是双保险，别让隐藏页在页面关了以后还响）。
    unawaited(_upgradeBridge?.stopSession().catchError((Object _) {}));
    _pausedWebController?.loadRequest(Uri.parse('about:blank'));
    disposeVideoController(_initializingController);
    _webController?.loadRequest(Uri.parse('about:blank'));
    ShortsPlaybackGate.setPlayerActive(false);
    StreamResolver.resumeHiddenRunners();
    _fsControls.dispose();
    _webControls.dispose();
    _watchdog?.cancel();
    _recordProgress();
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    disposeVideoController(_controller);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_webController != null) {
      return TranslationPage(
        enabled: widget.store.translateEnabled,
        onEnabledChanged: widget.store.setTranslateEnabled,
        child: OfficialPlayerPage(
          onBack: _closeWeb,
          onReload: () {
            _preparationClock
              ..reset()
              ..start();
            _embedOfficial('正在刷新官方播放器');
          },
          onRetryDirect: _retryDirect,
          onToggleRotate: _toggleWebOrientation,
          onToggleMute: _toggleWebMute,
          isMuted: _webMuted,
          isLandscape: _webLandscape,
          // 批 Q-1：顶栏 3 秒无操作自藏，点屏任意处再出现。
          controlsVisible: _webControls.visible,
          onPointerDown: _pokeWebControls,
          // 批 Q-4：摸到 video 才给底栏，没摸到传 null（不做假条）。
          bottomBar: _webVideoFound ? _webBottomBar() : null,
          child: _buildVideoArea(null),
        ),
      );
    }
    final c = _controller;
    // 第 43 条：全屏时系统返回先退全屏，不直接退出播放页。
    return TranslationPage(
      enabled: widget.store.translateEnabled,
      onEnabledChanged: widget.store.setTranslateEnabled,
      child: PopScope(
        canPop: !_isFullscreen,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _isFullscreen) _toggleFullscreen();
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          appBar: _isFullscreen
              ? null
              : AppBar(
                  backgroundColor: Colors.black,
                  iconTheme: const IconThemeData(color: Colors.white),
                  title: Text(
                    _current.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 15),
                  ),
                  actions: [
                    if (widget.localFilePath == null)
                      DownloadButton(item: _current),
                    PopupMenuButton<String>(
                      onSelected: (action) async {
                        if (action == 'browser') {
                          await Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => WebSourceBrowser(
                                title: _current.title,
                                url: _current.pageUrl ?? '',
                                sourceId: _current.source,
                                store: widget.store,
                              ),
                            ),
                          );
                        } else if (action == 'external') {
                          await _openExternal(_current.pageUrl ?? '');
                        } else if (action == 'dislike') {
                          final value = await widget.store.toggleDislike(
                            _current,
                          );
                          if (mounted) setState(() => _disliked = value);
                        }
                      },
                      itemBuilder: (_) => [
                        if ((_current.pageUrl ?? '').isNotEmpty)
                          const PopupMenuItem(
                            value: 'browser',
                            child: Text('在内置浏览器打开'),
                          ),
                        if ((_current.pageUrl ?? '').isNotEmpty)
                          const PopupMenuItem(
                            value: 'external',
                            child: Text('用默认浏览器打开'),
                          ),
                        PopupMenuItem(
                          value: 'dislike',
                          child: Text(_disliked ? '取消不喜欢' : '不喜欢这类推荐'),
                        ),
                      ],
                    ),
                  ],
                ),
          // 第 43 条：全屏时视频区直接占满屏幕——之前套的 16:9 外框在横屏下
          // 比屏幕高，底部控制条被裁到屏外（截图里只有大播放键、没有控制条
          // 就是这么来的），视频本身也被裁成放大裁切的样子。
          body: _isFullscreen
              ? _buildVideoArea(c)
              : SingleChildScrollView(
                  key: const PageStorageKey('player-page-scroll'),
                  child: Column(
                    children: [
                      AspectRatio(
                        key: const ValueKey('player-video'),
                        aspectRatio: 16 / 9,
                        child: ColoredBox(
                          color: Colors.black,
                          child: _buildVideoArea(c),
                        ),
                      ),
                      _buildInfo(),
                    ],
                  ),
                ),
        ),
      ),
    );
  }

  /// 批 Q-2：黑屏加载盖可见——官方页在，但播放器还没确认出来、也没报错。
  bool get _webCoverVisible =>
      _webController != null && !_webPlayerFound && _webError == null;

  Widget _buildVideoArea(VideoPlayerController? c) {
    if (_webController != null) {
      return Column(
        children: [
          // 批 K-5：20 秒了还没找到播放器——别让用户对着黑框干等，
          // 明说这是原站页面，给“用浏览器打开”。
          if (_webNoPlayer && !_webLoading && _webError == null)
            Container(
              width: double.infinity,
              color: const Color(0xFF3A2A1A),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '没找到视频播放器，正在显示原站页面',
                      style: TextStyle(color: Colors.amber, fontSize: 12),
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      final url = _current.pageUrl ?? _current.embedUrl;
                      if (url.isEmpty) return;
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => WebSourceBrowser(
                            title: _current.title,
                            url: url,
                            sourceId: _current.source,
                            store: widget.store,
                          ),
                        ),
                      );
                    },
                    child: const Text('用浏览器打开'),
                  ),
                ],
              ),
            ),
          Expanded(
            child: _webError != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(_webError!, textAlign: TextAlign.center),
                          const SizedBox(height: 12),
                          FilledButton(
                            key: const ValueKey('official-web-retry'),
                            onPressed: () {
                              _preparationClock
                                ..reset()
                                ..start();
                              _embedOfficial('正在重试官方播放器');
                            },
                            child: const Text('重试官方播放器'),
                          ),
                          TextButton(
                            onPressed: _retryDirect,
                            child: const Text('重试直链'),
                          ),
                        ],
                      ),
                    ),
                  )
                : Stack(
                    children: [
                      GestureDetector(
                        onLongPress: _showOfficialSelection,
                        child: Semantics(
                          label: _webTranslationNote,
                          child: WebViewWidget(controller: _webController!),
                        ),
                      ),
                      // 批 Q-2：黑屏加载盖——盖住整站页面，直到布局 JS 报
                      // hasPlayer 真（或 10 秒兜底），才淡入播放器。
                      if (_webCoverVisible)
                        Positioned.fill(
                          child: ColoredBox(
                            color: Colors.black,
                            child: Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const CircularProgressIndicator(
                                    color: Colors.pinkAccent,
                                  ),
                                  const SizedBox(height: 12),
                                  Text(
                                    '正在打开播放器… $_webProgress%',
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: 13,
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
        ],
      );
    }
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(color: Colors.pinkAccent),
            const SizedBox(height: 10),
            Text(_loadingStep, style: const TextStyle(color: Colors.white70)),
          ],
        ),
      );
    }
    if (_error != null) return _failureCard(_error!);
    if (c == null || !c.value.isInitialized) {
      return const Center(
        child: Text('播放器还没准备好', style: TextStyle(color: Colors.white54)),
      );
    }
    // 尺寸异常时不建 Stack：宽/高为 0 或非法时，VideoPlayer/AspectRatio
    // 在真机布局里可能炸掉整块视频区（灰框的根因就是视频区 widget 抛错），
    // 直接显示“还没准备好”，等下一帧状态正常了再建。
    if (c.value.size.width <= 0 || c.value.size.height <= 0) {
      return const Center(
        child: Text('播放器还没准备好', style: TextStyle(color: Colors.white54)),
      );
    }
    final ar = c.value.aspectRatio;
    final safeAr = ar.isFinite && ar > 0 ? ar : 16 / 9;
    return Stack(
      alignment: Alignment.center,
      children: [
        // 画面：v3 在这台手机上能播的结构——AspectRatio 直接当第一个子项，
        // 不包 Center、不设 StackFit.expand（v5 那套没修好灰框，反而是
        // v3 这套在真机上验证过）。竖屏视频按比例居中，左右留黑边；
        // 控制条是 Stack 的直接子项，钉在 16:9 框底部。
        AspectRatio(aspectRatio: safeAr, child: VideoPlayer(c)),
        GestureDetector(
          // 双击切换暂停/继续；单击只唤出控制条（播的时候重新计时 3 秒），绝不触发放大/全屏切换。
          onTap: () {
            setState(() => _fsControls.poke(isPlaying: c.value.isPlaying));
          },
          onDoubleTap: () {
            final wasPlaying = c.value.isPlaying;
            setState(() {
              if (wasPlaying) {
                _userPaused = true;
                c.pause();
              } else {
                _userPaused = false;
                c.play();
              }
              _fsControls.poke(isPlaying: !wasPlaying);
            });
          },
          child: Container(color: Colors.transparent),
        ),
        if (!c.value.isPlaying)
          const Icon(Icons.play_circle_fill, color: Colors.white70, size: 72),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: AnimatedOpacity(
            // 第 44 条：全屏播的时候 3 秒无操作自动藏控制条；竖屏常显。
            opacity: (!_isFullscreen || _fsControls.visible) ? 1.0 : 0.0,
            duration: const Duration(milliseconds: 200),
            child: IgnorePointer(
              ignoring: _isFullscreen && !_fsControls.visible,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Colors.black87],
                  ),
                ),
                child: Column(
                  children: [
                    VideoProgressIndicator(
                      c,
                      allowScrubbing: true,
                      colors: const VideoProgressColors(
                        playedColor: Colors.pinkAccent,
                        bufferedColor: Colors.white30,
                        backgroundColor: Colors.white24,
                      ),
                    ),
                    Row(
                      children: [
                        IconButton(
                          icon: Icon(
                            c.value.isPlaying ? Icons.pause : Icons.play_arrow,
                            color: Colors.white,
                          ),
                          onPressed: () {
                            final wasPlaying = c.value.isPlaying;
                            setState(() {
                              if (wasPlaying) {
                                _userPaused = true;
                                c.pause();
                              } else {
                                _userPaused = false;
                                c.play();
                              }
                              _fsControls.poke(isPlaying: !wasPlaying);
                            });
                          },
                        ),
                        // 时间：窄屏/大字体时允许收（批 K-8 加了线路按钮后控制
                        // 条变满了；不收会在 390 屏上溢出 27px）。
                        Flexible(
                          child: Text(
                            '${_fmt(c.value.position)} / ${_fmt(c.value.duration)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        const Spacer(),
                        // 线路（批 K-8）：嗅到的多条直链，两条以上才显示。
                        _lineButton(),
                        // 画质：多档才显示，当前档标 ✓。切档不断流重进（记位置、倍速）。
                        _qualityButton(),
                        _speedButton(),
                        IconButton(
                          icon: Icon(
                            _isFullscreen
                                ? Icons.fullscreen_exit
                                : Icons.fullscreen,
                            color: Colors.white,
                          ),
                          tooltip: _isFullscreen ? '退出全屏' : '全屏',
                          onPressed: _toggleFullscreen,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _failureCard(String reason) => Center(
    child: SingleChildScrollView(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              reason,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
            ),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 6,
              children: [
                TextButton(onPressed: _retryDirect, child: const Text('重试直链')),
                TextButton(
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: const Text('返回'),
                ),
                TextButton(
                  onPressed: () => _openExternal(_current.pageUrl ?? ''),
                  child: const Text('在浏览器打开'),
                ),
                TextButton(
                  onPressed: () => _playNext(1),
                  child: const Text('下一条'),
                ),
                if (_webError != null)
                  TextButton(
                    onPressed: () => _embedOfficial('正在重试官方播放器'),
                    child: const Text('重试官方播放器'),
                  ),
              ],
            ),
          ],
        ),
      ),
    ),
  );

  /// 线路菜单（批 K-8）：官方播放器里嗅到的多条直链就是线路（lianzu11
  /// 的线路1/2/3 是同一部片在不同服务器上的几份）；两条以上才显示，
  /// 当前在播的那条标 ✓，点别的线不断流重进（和切画质同一套）。
  /// 线路菜单（批 K-8）：官方播放器里嗅到的多条直链就是线路（lianzu11
  /// 的线路1/2/3 是同一部片在不同服务器上的几份）；两条以上才显示，
  /// 当前在播的那条标 ✓，点别的线不断流重进（和切画质同一套）。
  ///
  /// 2026-11-29 实测：PopupMenuButton 在这块视频区里弹出的菜单会跑到
  /// 屏幕左边外面去（390 屏上第二条菜单项中心 x=-5，点不到），是
  /// PopupMenu 在 AspectRatio+Stack 视频区里的定位问题。改成底部
  /// 弹出菜单：整宽在屏内、手指好点，手机上也更顺眼。
  Widget _lineButton() {
    if (_lineCandidates.length < 2) return const SizedBox.shrink();
    final currentIndex =
        _lineCandidates.indexWhere((m) => m.url == _currentStreamUrl);
    return InkWell(
      onTap: () {
        final candidates = List<SniffedMedia>.of(_lineCandidates);
        final currentUrl = _currentStreamUrl;
        showModalBottomSheet<void>(
          context: context,
          builder: (sheetContext) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: Text(
                    '切换线路',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                  ),
                ),
                for (var i = 0; i < candidates.length; i++)
                  ListTile(
                    key: ValueKey('player-line-$i'),
                    title: Text(
                      '线路${i + 1}'
                      '${candidates[i].url == currentUrl ? ' ✓' : ''}'
                      '${candidates[i].resolution != null && candidates[i].resolution!.isNotEmpty ? ' · ${candidates[i].resolution}' : ''}',
                    ),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      _switchLine(candidates[i]);
                    },
                  ),
              ],
            ),
          ),
        );
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Text(
          currentIndex >= 0 ? '线路${currentIndex + 1}' : '线路',
          style: const TextStyle(color: Colors.white, fontSize: 12),
        ),
      ),
    );
  }

  /// 画质菜单：当前档标 ✓，点别的档不断流重进。
  Widget _qualityButton() {
    final label =
        _variantLabel ??
        (_current.resolution.isNotEmpty
            ? _current.resolution
            : (_controller?.value.size.height ?? 0) > 0
            ? '${_controller!.value.size.height.round()}p'
            : '画质未知');
    return PopupMenuButton<StreamVariant>(
      tooltip: '分辨率',
      onSelected: _switchVariant,
      itemBuilder: (_) => _variants
          .map(
            (v) => PopupMenuItem<StreamVariant>(
              value: v,
              child: Text('${v.label}${v.label == _variantLabel ? ' ✓' : ''}'),
            ),
          )
          .toList(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Text(
          label,
          style: const TextStyle(color: Colors.white, fontSize: 12),
        ),
      ),
    );
  }

  Widget _speedButton() {
    const speeds = [0.5, 1.0, 1.25, 1.5, 2.0];
    return PopupMenuButton<double>(
      tooltip: '播放设置 · 倍速 ${_speed}x',
      icon: const Icon(Icons.settings, color: Colors.white),
      onSelected: (v) async {
        setState(() {
          _speed = v;
          // 第 44 条：调倍速也是操作，控制条重新计时。
          _fsControls.poke(isPlaying: _controller?.value.isPlaying ?? false);
        });
        await _controller?.setPlaybackSpeed(v);
      },
      itemBuilder: (_) => speeds
          .map(
            (s) => PopupMenuItem<double>(
              value: s,
              child: Text('${s}x${s == _speed ? ' ✓' : ''}'),
            ),
          )
          .toList(),
    );
  }

  Widget _buildInfo() {
    final list = widget.playlist ?? const <VideoItem>[];
    final idx = list.indexWhere((item) => item.id == _current.id);
    final cached = widget.store.loadFeedCache().$1;
    final seen = <String>{_current.id};
    final related = (_extras?.related.isNotEmpty ?? false)
        ? _extras!.related
        : [...list, ...cached]
              .where(
                (item) =>
                    seen.add(item.id) &&
                    (item.source == _current.source ||
                        item.author.isNotEmpty &&
                            item.author == _current.author ||
                        item.keywords.any(_current.keywords.contains)),
              )
              .take(18)
              .toList();
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        key: const ValueKey('player-info'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TranslatedText(
            _current.title,
            key: const ValueKey('player-title'),
            style: const TextStyle(fontSize: 19, fontWeight: FontWeight.bold),
          ),
          const TranslationControls(),
          TranslatedText(
            _current.description.isEmpty ? '暂无简介' : _current.description,
            key: const ValueKey('player-description'),
          ),
          const SizedBox(height: 10),
          if (_current.author.isNotEmpty) _authorRow() else const Text('作者未知'),
          const SizedBox(height: 8),
          Text('车号：${_current.batch.isEmpty ? _current.id : _current.batch}'),
          Text(
            '查看数：${_current.views > 0 ? _formatViews(_current.views) : '未知'}',
          ),
          FilledButton.icon(
            key: const ValueKey('player-favorite'),
            icon: Icon(_liked ? Icons.bookmark : Icons.bookmark_border),
            label: Text(_liked ? '已加入收藏夹' : '加入收藏夹'),
            onPressed: () async {
              await widget.store.toggleLike(_current);
              if (mounted) {
                setState(
                  () => _liked = widget.store.likedIds.contains(_current.id),
                );
              }
            },
          ),
          if (_detailTags().isNotEmpty)
            Wrap(
              spacing: 6,
              children: [
                for (final tag in _detailTags())
                  ActionChip(
                    label: TranslatedText(tag),
                    onPressed: () => _openTag(tag),
                  ),
              ],
            ),
          if (list.length > 1)
            Row(
              children: [
                TextButton(
                  onPressed: idx > 0 ? () => _playNext(-1) : null,
                  child: const Text('上一条'),
                ),
                Text('第 ${idx < 0 ? 1 : idx + 1} / ${list.length} 条'),
                TextButton(
                  onPressed: idx >= 0 && idx < list.length - 1
                      ? () => _playNext(1)
                      : null,
                  child: const Text('下一条'),
                ),
              ],
            ),
          if (widget.localFilePath == null)
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: () => _embedOfficial('已切换到官方播放器'),
                  child: const Text('没画面？用官方播放器'),
                ),
                TextButton(onPressed: _retryDirect, child: const Text('重试直链')),
              ],
            ),
          const SizedBox(height: 16),
          const Text(
            '相关影片',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
          ),
          SizedBox(
            key: const ValueKey('player-related-row'),
            height: 112,
            child: related.isEmpty
                ? const Center(child: Text('暂无相关影片'))
                : ListView.builder(
                    scrollDirection: Axis.horizontal,
                    itemCount: related.length,
                    itemBuilder: (context, index) => SizedBox(
                      width: 310,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: _relatedRow(related[index]),
                      ),
                    ),
                  ),
          ),
          Row(
            key: const ValueKey('player-related-tabs'),
            children: [
              TextButton(
                onPressed: () => setState(() => _showComments = false),
                child: Text(
                  '相关影片',
                  style: TextStyle(
                    color: !_showComments ? Colors.pinkAccent : Colors.white70,
                  ),
                ),
              ),
              TextButton(
                onPressed: () => setState(() => _showComments = true),
                child: Text(
                  '评论',
                  style: TextStyle(
                    color: _showComments ? Colors.pinkAccent : Colors.white70,
                  ),
                ),
              ),
            ],
          ),
          if (_showComments)
            const Padding(padding: EdgeInsets.all(24), child: Text('暂无评论'))
          else
            GridView.builder(
              key: const ValueKey('player-related-grid'),
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                crossAxisSpacing: 8,
                mainAxisSpacing: 12,
                mainAxisExtent: 205,
              ),
              itemCount: related.length,
              itemBuilder: (context, index) => VideoCard(
                item: related[index],
                store: widget.store,
                onTap: () => _play(related[index]),
              ),
            ),
        ],
      ),
    );
  }

  /// 第 54 条：详情页要显示的标签——视频页抠的优先，没有就用搜索时带的
  /// keywords（eporner 的 keywords 就是标签）；keywords 里混进的时长
  /// 字符串（r34 搜索把时长写进 keywords）不要。
  List<String> _detailTags() {
    final ex = _extras;
    if (ex != null && ex.tags.isNotEmpty) return ex.tags;
    return _current.keywords.where((k) {
      final t = k.trim();
      return t.isNotEmpty && !RegExp(r'^\d+:\d+$').hasMatch(t);
    }).toList();
  }

  /// 第 54 条：相关视频一行（封面 + 标题 + 时长/观看数/点赞率 + 作者，
  /// 点进详情）。拿不到的字段不显示数字、不编。
  Widget _relatedRow(VideoItem v) {
    final meta = <String>[];
    if (v.durationText.isNotEmpty) meta.add(v.durationText);
    final views = _formatViews(v.views);
    if (views.isNotEmpty) meta.add(views);
    if (v.likeRate > 0) meta.add('点赞 ${v.likeRate}%');
    return InkWell(
      onTap: () => _play(v),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 112,
              height: 63,
              child: v.poster.isEmpty
                  ? Container(
                      color: const Color(0xFF2A2A35),
                      child: const Icon(
                        Icons.play_arrow,
                        color: Colors.white54,
                      ),
                    )
                  : ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: PosterThumb(
                        item: v,
                        width: 112,
                        height: 63,
                        dataSaver: widget.store.dataSaver,
                      ),
                    ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TranslatedText(
                    v.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    meta.isEmpty ? '时长/观看数未知' : meta.join(' · '),
                    style: const TextStyle(color: Colors.white54, fontSize: 12),
                  ),
                  if (v.author.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      v.author,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}
