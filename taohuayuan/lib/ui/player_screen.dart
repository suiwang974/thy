import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/video_item.dart';
import '../services/adblock_service.dart';
import '../services/downloader.dart';
import '../services/browser_page_translator.dart';
import '../services/external_browser.dart';
import '../services/fullscreen_controls.dart';
import '../services/page_translator.dart';
import '../services/sniffer.dart';
import '../services/store.dart';
import '../services/stream_resolver.dart';
import '../services/shorts_preload.dart';
import '../services/video_controller_disposal.dart';
import '../services/playback_fallback.dart';
import 'author_screen.dart';
import 'content_translation.dart';
import 'download_button.dart';
import 'search_screen.dart' deferred as search_screen;
import 'sniff_sheet.dart';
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
  final TranslationAttemptTracker _webTranslationTracker =
      TranslationAttemptTracker();
  WebSelectionMenu? _webSelectionMenu;
  String? _webTranslationNote;
  // 画质档位（全屏分辨率菜单用）：当前在播的是哪一档。
  List<StreamVariant> _variants = [];
  String? _variantLabel;
  // 无画面看门狗：原生播放器播出声音但画面纹理一直没出帧时自动切官方播放器。
  Timer? _watchdog;
  Timer? _webDeadline;
  Timer? _embedPoll;
  bool _embedPolling = false;
  PlaybackFallback? _fallback;
  VideoPlayerController? _initializingController;
  bool _webLoading = false;
  int _webProgress = 0;
  int _playGeneration = 0;
  String _loadingStep = '正在获取播放地址…';
  // 第 33 条：官方播放器上方那排提示条改成一行瘦条，可关闭；
  // 关掉后留一个小 ⓘ 按钮可 reopen，每段视频重置关闭状态。
  bool _webBarDismissed = false;
  // 第 32 条：官方播放器页主框加载失败时的原因（不拿空白页充数）。
  String? _webError;
  // 第 34 条：官方播放器 WebView 里嗅到的媒体（和内置浏览器同一套嗅探）。
  List<SniffedMedia> _embedSniffed = [];
  String _embedPageTitle = '';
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
    setState(() {
      _loading = true;
      _loadingStep = '正在获取播放地址…';
      _error = null;
      _current = item;
      _liked = widget.store.likedIds.contains(item.id);
      _disliked = widget.store.isDisliked(item);
      _variants = [];
      _variantLabel = null;
      _webBarDismissed = false;
      _webError = null;
      _embedSniffed = [];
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
    _preparationClock
      ..reset()
      ..start();
    final generation = ++_playGeneration;
    VideoPlayerController? pending;
    var attached = false;
    final old = _controller;
    if (old == null || v.url == _currentStreamUrl) return;
    final pos = old.value.position;
    final wasPlaying = old.value.isPlaying;
    _watchdog?.cancel();
    _controller = null;
    setState(() => _loading = true);
    unawaited(disposeVideoController(old));
    if (!mounted || generation != _playGeneration) return;
    try {
      final c = pending = VideoPlayerController.networkUrl(
        Uri.parse(v.url),
        httpHeaders: v.headers,
      );
      _initializingController = c;
      await c.initialize().timeout(const Duration(seconds: 15));
      if (!mounted || generation != _playGeneration) return;
      attached = true;
      if (identical(_initializingController, c)) _initializingController = null;
      setState(() {
        _controller = c;
        _currentStreamUrl = v.url;
        _variantLabel = v.label;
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
      _embedOfficial('切画质失败：${_shortReason(e)}');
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
    final embed = _current.embedUrl;
    if (embed.isEmpty) {
      setState(() {
        _loading = false;
        _error = '$reason；没有可用的官方播放页';
      });
      return;
    }
    _webBarDismissed = false;
    _webError = null;
    _webTranslationNote = null;
    _webTranslationTracker.clearAll();
    _embedSniffed = [];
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
          await _sniffEmbed(wc);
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
          )) {
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
      ),
    );
    _webController = wc;
    final remaining = const Duration(seconds: 20) - _preparationClock.elapsed;
    _webDeadline = Timer(
      remaining <= Duration.zero
          ? Duration.zero
          : remaining < const Duration(seconds: 15)
          ? remaining
          : const Duration(seconds: 15),
      () {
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
        setState(() => _embedSniffed = result.items);
      }
    } catch (_) {
    } finally {
      _embedPolling = false;
    }
  }

  /// 任务 10：官方播放器内嵌 WebView 页内翻译——复用内置浏览器的
  /// BrowserPageTranslator（googleapis 优先 + 6 接口兜底链），不开第二套。
  /// 失败要在提示条写明“翻译失败，已保留原文”+原因，不一声不吭留英文。
  Future<void> _translateEmbed(WebViewController wc) async {
    if (!_webTranslateOn || _webTranslating) return;
    final url = (await wc.currentUrl()).toString();
    if (url.isEmpty || !RegExp(r'^https?://').hasMatch(url)) return;
    if (!_webTranslationTracker.shouldAttempt(url)) return;
    _webTranslating = true;
    try {
      final translator = BrowserPageTranslator(
        runJs: (js) => wc.runJavaScriptReturningResult(js),
        applyJs: (js) => wc.runJavaScript(js),
      );
      final written = await translator.translatePage();
      if (!mounted) return;
      setState(() {
        _webTranslationNote = written == 0
            ? '本页没找到可翻译文字，已保留原文'
            : '已翻译 $written 处文字';
      });
      _webTranslationTracker.markDone(url);
    } on BrowserTranslationFailure catch (e) {
      _webTranslationTracker.markFailed(url);
      if (mounted) {
        setState(() => _webTranslationNote = '翻译失败：${e.message}，已保留原文');
      }
    } catch (e) {
      _webTranslationTracker.markFailed(url);
      if (mounted) {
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
      if (!mounted || _webController == null) return;
      setState(() {
        _embedSniffed = r.items;
        _embedPageTitle = r.pageTitle;
        if (r.author.isNotEmpty && _current.author.isEmpty) {
          _current = _current.copyWith(author: r.author);
        }
      });
      // 视频可能是懒加载的：4 秒后再嗅一次。
      await Future.delayed(const Duration(seconds: 4));
      if (!mounted || _webController == null) return;
      final r2 = await Sniffer.sniff(wc, pageUrl: _current.pageUrl ?? '');
      if (!mounted || _webController == null) return;
      setState(() {
        _embedSniffed = r2.items;
        _embedPageTitle = r2.pageTitle;
        if (r2.author.isNotEmpty && _current.author.isEmpty) {
          _current = _current.copyWith(author: r2.author);
        }
      });
    } catch (_) {}
  }

  /// 第 40 条 + 第 53 条：手动嗅探（官方播放器里没出嗅探条时点一下）。
  /// 嗅不到不再写“列表页没有可播的视频”——这就是视频页，那句话本身是错的；
  /// 改成诊断文案（查了什么、为什么没嗅到）。
  Future<void> _sniffEmbedOnce() async {
    final wc = _webController;
    if (wc == null) return;
    try {
      final r = await Sniffer.sniff(wc, pageUrl: _current.pageUrl ?? '');
      if (!mounted || _webController == null) return;
      setState(() {
        _embedSniffed = r.items;
        _embedPageTitle = r.pageTitle;
        if (r.author.isNotEmpty && _current.author.isEmpty) {
          _current = _current.copyWith(author: r.author);
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 6),
          content: Text(
            r.items.isEmpty ? r.diagnosis.text : '嗅到 ${r.items.length} 个视频',
          ),
        ),
      );
    } catch (_) {}
  }

  /// 嗅到的清单里最适合播/下的那条：mp4 优先，其次 m3u8；blob 和下不了的不要。
  SniffedMedia? _bestSniffed(List<SniffedMedia> items) {
    for (final m in items) {
      if (m.kind == 'mp4' && m.downloadable) return m;
    }
    for (final m in items) {
      if (m.kind == 'm3u8' && m.downloadable) return m;
    }
    for (final m in items) {
      if (m.downloadable) return m;
    }
    return null;
  }

  /// 嗅到的直链直接播（不重新解析）：关掉官方播放器，用原生播放器播这条链。
  Future<void> _playSniffed(String url) async {
    _preparationClock
      ..reset()
      ..start();
    final generation = ++_playGeneration;
    VideoPlayerController? pending;
    var attached = false;
    await disposeVideoController(_controller);
    _controller = null;
    final web = _webController;
    _embedPoll?.cancel();
    _webDeadline?.cancel();
    if (web != null) {
      unawaited(
        web.loadRequest(Uri.parse('about:blank')).catchError((Object _) {}),
      );
    }
    _webController = null;
    _embedSniffed = [];
    _webError = null;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final c = pending = VideoPlayerController.networkUrl(
        Uri.parse(url),
        httpHeaders: {'Referer': _current.pageUrl ?? ''},
      );
      _initializingController = c;
      await c.initialize().timeout(const Duration(seconds: 15));
      if (!mounted || generation != _playGeneration) return;
      attached = true;
      if (identical(_initializingController, c)) _initializingController = null;
      setState(() {
        _controller = c;
        _currentStreamUrl = url;
        _loading = false;
      });
      _userPaused = false;
      await c.setPlaybackSpeed(_speed);
      await c.play().timeout(const Duration(seconds: 3));
      _startWatchdog(c);
    } catch (e) {
      if (!mounted || generation != _playGeneration) return;
      _embedOfficial('嗅到的地址播不起来：${_shortReason(e)}');
    } finally {
      if (identical(_initializingController, pending)) {
        _initializingController = null;
      }
      if (!attached) unawaited(disposeVideoController(pending));
    }
  }

  /// 广告拦截 JS 注入（第 26 条）：官方播放器页里也有广告，加载完注一次
  /// （fetch/XHR 覆盖 + 藏广告元素；导航层已有白名单在拦站外跳转）。
  Future<void> _injectAdblock(WebViewController wc) async {
    final svc = AdblockService.instance;
    if (!svc.isReady) return;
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

  /// 关掉官方播放器，回到报错界面（可以再重试直链或重新嵌官方）。
  void _closeWeb() {
    final web = _webController;
    _embedPoll?.cancel();
    _webDeadline?.cancel();
    if (web != null) {
      unawaited(
        web.loadRequest(Uri.parse('about:blank')).catchError((Object _) {}),
      );
    }
    _webController = null;
    setState(() {
      _loading = false;
      _error ??= '已关掉官方播放器';
    });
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
    _fallback?.cancel();
    _webDeadline?.cancel();
    disposeVideoController(_initializingController);
    _webController?.loadRequest(Uri.parse('about:blank'));
    ShortsPlaybackGate.setPlayerActive(false);
    StreamResolver.resumeHiddenRunners();
    _fsControls.dispose();
    _watchdog?.cancel();
    _recordProgress();
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    disposeVideoController(_controller);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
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

  Widget _buildVideoArea(VideoPlayerController? c) {
    // 内嵌官方播放器优先渲染（修死代码 bug：之前 _error 非空就永远走报错分支，
    // WebView 永远渲染不出来，点“在源站看”什么都没发生）。
    if (_webController != null && _webError != null) {
      return _failureCard(_webError!);
    }
    if (_webController != null) {
      final content = Column(
        children: [
          if (_webLoading)
            LinearProgressIndicator(
              value: _webProgress > 0 ? _webProgress / 100 : null,
            ),
          Expanded(
            child: GestureDetector(
              onLongPress: () async {
                final action = await _webSelectionMenu?.show(context);
                if (action == null || !mounted) return;
                final selection = _webSelectionMenu?.lastSelection;
                switch (action) {
                  case 'copy':
                  case 'copy-link':
                    final value = action == 'copy-link'
                        ? selection?.link
                        : selection?.text;
                    if (value != null && value.isNotEmpty) {
                      await Clipboard.setData(ClipboardData(text: value));
                    }
                  case 'external':
                    if (selection?.link case final link?) {
                      await _openExternal(link);
                    }
                  case 'translate':
                    _webTranslationTracker.clearAll();
                    if (_webController != null) {
                      await _translateEmbed(_webController!);
                    }
                }
              },
              child: WebViewWidget(controller: _webController!),
            ),
          ),
          // 任务 10：翻译状态/失败原因在这条里写明，关了就是关了。
          if (_webTranslationNote != null || !_webTranslateOn)
            Container(
              width: double.infinity,
              color: const Color(0xFF3A2A20),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _webTranslationNote ?? '内嵌页翻译已关（点右侧按钮打开）',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.amber, fontSize: 11),
                    ),
                  ),
                  IconButton(
                    icon: Icon(
                      Icons.translate,
                      color: _webTranslateOn
                          ? Colors.pinkAccent
                          : Colors.white70,
                      size: 18,
                    ),
                    tooltip: _webTranslateOn
                        ? '内嵌页翻译已开（点一下关）'
                        : '内嵌页翻译已关（点一下开）',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: () async {
                      setState(() => _webTranslateOn = !_webTranslateOn);
                      await widget.store.setTranslateEnabled(_webTranslateOn);
                      if (_webTranslateOn && _webController != null) {
                        _webTranslationTracker.clearAll();
                        await _translateEmbed(_webController!);
                      }
                    },
                  ),
                ],
              ),
            ),
          // 第 33 条：提示条改成一行瘦条（原因一行省略 + [重试直链] 小按钮 + ✕），
          // 可关闭；关掉后留一个小 ⓘ 按钮可 reopen，不挡视频。
          if (!_webBarDismissed)
            Container(
              width: double.infinity,
              color: const Color(0xFF2A2A35),
              padding: const EdgeInsets.only(
                left: 12,
                top: 2,
                bottom: 2,
                right: 4,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _error ?? '正在用源站官方播放器播',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _retryDirect,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('重试直链', style: TextStyle(fontSize: 12)),
                  ),
                  // 第 43 条：官方播放器也要能进/出全屏（之前这条路根本没有全屏键）。
                  IconButton(
                    icon: Icon(
                      _isFullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                      color: Colors.white70,
                      size: 18,
                    ),
                    tooltip: _isFullscreen ? '退出全屏' : '全屏',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: _toggleFullscreen,
                  ),
                  IconButton(
                    icon: const Icon(
                      Icons.close,
                      color: Colors.white70,
                      size: 18,
                    ),
                    tooltip: '收起提示',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: () => setState(() => _webBarDismissed = true),
                  ),
                ],
              ),
            )
          else
            Container(
              width: double.infinity,
              color: const Color(0xFF2A2A35),
              padding: const EdgeInsets.only(
                left: 12,
                top: 2,
                bottom: 2,
                right: 4,
              ),
              child: Row(
                children: [
                  TextButton.icon(
                    onPressed: () => setState(() => _webBarDismissed = false),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(
                      Icons.info_outline,
                      size: 14,
                      color: Colors.white54,
                    ),
                    label: const Text(
                      '官方播放器',
                      style: TextStyle(color: Colors.white54, fontSize: 12),
                    ),
                  ),
                  const Spacer(),
                  // 第 40 条：手动嗅探入口常驻（没出嗅探条时点一下，嗅不到就明说）。
                  TextButton(
                    onPressed: _sniffEmbedOnce,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('嗅探', style: TextStyle(fontSize: 12)),
                  ),
                  // 第 43 条：官方播放器也要能进/出全屏。
                  IconButton(
                    icon: Icon(
                      _isFullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                      color: Colors.white70,
                      size: 18,
                    ),
                    tooltip: _isFullscreen ? '退出全屏' : '全屏',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: _toggleFullscreen,
                  ),
                  TextButton(
                    onPressed: _closeWeb,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text(
                      '关掉官方播放器',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          // 第 32 条：官方播放器主框加载失败——写明原因，给重试/去浏览器看，
          // 不拿空白页充数。
          if (_webError != null)
            Container(
              width: double.infinity,
              color: const Color(0xFF3A1F1F),
              padding: const EdgeInsets.only(
                left: 12,
                top: 2,
                bottom: 2,
                right: 4,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _webError!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _retryDirect,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('重试直链', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => WebSourceBrowser(
                            title: _current.title,
                            url: _current.pageUrl ?? '',
                            sourceId: _current.source,
                            store: widget.store,
                          ),
                        ),
                      );
                    },
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('去浏览器看', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          // 第 34 条：官方播放器里嗅到的视频——瘦条（播/下载两个按钮）。
          if (_embedSniffed.isNotEmpty)
            Container(
              width: double.infinity,
              color: const Color(0xFF1F2A1F),
              padding: const EdgeInsets.only(
                left: 12,
                top: 2,
                bottom: 2,
                right: 4,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '嗅到 ${_embedSniffed.length} 个视频',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => SniffSheet.show(
                      context,
                      items: _embedSniffed,
                      pageTitle: _embedPageTitle.isEmpty
                          ? _current.title
                          : _embedPageTitle,
                      sourceId: _current.source,
                      pageUrl: _current.pageUrl ?? '',
                      store: widget.store,
                    ),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('查看', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton(
                    onPressed: () {
                      final best = _bestSniffed(_embedSniffed);
                      if (best != null) _playSniffed(best.url);
                    },
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('播', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton(
                    onPressed: () async {
                      final best = _bestSniffed(_embedSniffed);
                      if (best == null) return;
                      final messenger = ScaffoldMessenger.of(context);
                      await DownloadManager.instance.startDownloadFromUrl(
                        id: 'sniff-${best.url.hashCode.abs()}',
                        title: _current.title,
                        source: _current.source,
                        url: best.url,
                        headers: {'Referer': _current.pageUrl ?? ''},
                        durationSec: best.durationSec ?? 0,
                      );
                      if (!mounted) return;
                      messenger.showSnackBar(
                        const SnackBar(content: Text('开始下载，去「我的 · 下载管理」看进度')),
                      );
                    },
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('下载', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
        ],
      );
      // 第 43 条：官方播放器全屏——源站播放器自己可能没有控制条，
      // 全屏时叠加我们自己的退出键（右上角常显），底下瘦条（重试/嗅探/去浏览器看）就是控制入口。
      if (!_isFullscreen) return content;
      return Stack(
        children: [
          content,
          Positioned(
            top: 8,
            right: 8,
            child: Container(
              decoration: const BoxDecoration(
                color: Colors.black54,
                shape: BoxShape.circle,
              ),
              child: IconButton(
                icon: const Icon(Icons.fullscreen_exit, color: Colors.white),
                tooltip: '退出全屏',
                onPressed: _toggleFullscreen,
              ),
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
                        Text(
                          '${_fmt(c.value.position)} / ${_fmt(c.value.duration)}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                          ),
                        ),
                        const Spacer(),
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
                      child: QualityImage(url: v.poster),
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
