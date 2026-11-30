import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:webview_flutter/webview_flutter.dart';

import '../data/sources.dart';
import '../models/video_item.dart';
import '../search/global_search.dart';
import '../search/search_history.dart';
import '../services/adblock_service.dart';
import '../services/downloader.dart';
import '../services/sniffer.dart';
import '../transfer/hls_playlist.dart';
import '../transfer/mp4_probe.dart';
import '../services/store.dart';
import '../services/shorts_preload.dart';
import '../services/translator.dart';
import '../services/page_translator.dart';
import '../services/browser_page_translator.dart';
import '../services/content_translation.dart';
import '../services/external_browser.dart';
import 'web_selection_menu.dart';
import 'translation_source_sheet.dart';
import '../sniffer/native_sniffer_bridge.dart';
import '../source/source_registry.dart';
import '../source/source_session_policy.dart';
import 'player_screen.dart';
import 'sniff_sheet.dart';

/// 批 K-3：只调 viewport、不动站页结构——站还是原来的站，只是按手机
/// 宽度排版。很多聚合站的 viewport 是按桌面写的，不改它页面永远
/// 缩成一小条、字小得看不清（他说的“没优化成原网站那种感觉”）。
const browserViewportJs =
    "(() => { var m = document.querySelector('meta[name=\"viewport\"]'); if (!m) { m = document.createElement('meta'); m.setAttribute('name', 'viewport'); (document.head || document.documentElement).appendChild(m); } m.setAttribute('content', 'width=device-width, initial-scale=1, viewport-fit=cover'); })();";

/// 内置浏览器（要过验证的源站都在这里打开：Hanime1 / HanimeOne、Niacg、Lianzu11，
/// 以及搜索页里某个源失败时点状态条进来的其他源）：
/// App 的纯 HTTP 请求会被 Cloudflare / WAF 拦，真浏览器带 JS，验证能过；
/// 在视频页里嗅到 <video> 直链就弹出“用播放器播”，切原生播放器。
/// 没验过的地方（2026-11-09，VM 下两站都 403，没见过真页）：
/// 嗅到的直链格式、视频页结构都没跑通过；嗅不到直链时这里就只当浏览器用，
/// 用户照样能在站里看（页面有广告的站会写清楚，没广告的 niacg/lianzu11 也写清楚）。
/// 返回规矩（2026-11-09 用户定死，第 18 条）：跟真浏览器一样——
/// 上面那个退出按钮（AppBar 左边那个）随时直接退出；系统返回键走 WebView
/// 历史回退（有上一页就回上一页，到第一页再按才退出）；不另加花样。
/// 镜像自动切（2026-11-09 用户反馈，第 20 条）：Hanime1 / HanimeOne 是同一站
/// 的两个镜像域名，内容一样；hanime1.me 常被验证拦住、hanimeone.me 能进。
/// 打开 hanime1.me 就先切到 hanimeone.me；加载失败或撞上 Cloudflare 验证页
/// 时自动切另一个镜像，两个都试过了才停手（不死循环）。
class WebSourceBrowser extends StatefulWidget {
  final String title;
  final String url;
  final String sourceId;
  final Store store;
  const WebSourceBrowser({
    super.key,
    required this.title,
    required this.url,
    required this.sourceId,
    required this.store,
  });

  @override
  State<WebSourceBrowser> createState() => _WebSourceBrowserState();
}

class _WebSourceBrowserState extends State<WebSourceBrowser> {
  late final WebViewController _controller;
  String _currentUrl = '';
  String _pageTitle = '';
  String? _translatedPageTitle;
  String _pagePoster = '';
  // 第 34 条：嗅到的媒体清单（DOM + performance + HTML 三路），
  // 不再是只认 mp4 的单个地址。
  List<SniffedMedia> _sniffed = [];
  bool _loading = true;
  String _mirrorNote = '';
  // 第 35 条：翻译开关（默认开，跟着 Store 走；AppBar 按钮可随时切回原文）。
  bool _translateOn = true;
  // 页内翻译尝试记录：同一地址翻成功或失败后不再自动重翻，手动点翻译按钮才重试。
  final _translationTracker = TranslationAttemptTracker();
  // 正在翻页中（防 onPageFinished 重复触发并发翻译）。
  bool _translating = false;
  ContentTranslationQueue? _browserTranslationQueue;
  String? _browserQueueProvider;
  int _translationGeneration = 0;
  // 任务 11：中文长按菜单（替代系统 WebView 的英文菜单）。
  late final WebSelectionMenu _selectionMenu;
  // 退出按钮按下的标记：PopScope 平时拦住所有返回（让系统返回键走 WebView 历史），
  // 只有退出按钮按下时才放行、直接退出。
  bool _forceExit = false;
  // 镜像已试过的域名：每个镜像只试一次，两个都试过了就不再切（不死循环）。
  final _triedHosts = <String>{};
  // 广告拦截计数（第 26 条）：导航层拦掉的广告跳转数，底部显示。
  // 第 53 条：嗅探诊断（上次嗅的结果：查了什么、为什么没嗅到）。
  SniffDiagnosis _lastDiagnosis = const SniffDiagnosis();
  // 第 53 条：每 3 秒轮询 performance 攒下来的候选地址——webview_flutter
  // 没有 onLoadResource 回调，拿不到请求发出的实时通知，轮询是唯一能
  // “持续监听”新请求的办法。用户点了播放、分片开始拉流后，
  // 下一次轮询就能把 .m3u8/.ts 攒下来，手动嗅探时直接用，不用等加载时机。
  Timer? _pollTimer;
  final _accumulated = <String>{};
  // 实现 5 全局搜索：地址栏 + 引擎切换 + 历史 + 引擎打不开时的回退。
  final _addressController = TextEditingController();
  final _addressFocus = FocusNode();
  SearchHistory? _history;
  late SearchEngine _engine;
  // 当前正在尝试的搜索（引擎回退状态）；不在搜索页时为 null。
  SearchEngineFallback? _searchFallback;
  // 正在加载的搜索页地址（回退时判断本次报错是不是该页的依据）。
  String? _searchUrl;
  // 最近一次搜索词（全部引擎打不开时“重试”用）。
  String? _lastSearchQuery;
  // 全部引擎都打不开时显示“搜索不可用”横幅。
  bool _searchUnavailable = false;
  // 当前页的源身份：已知源用绑定 id，未知站记 'web'（下载任务的来源标签）。
  late String _sourceId;
  // 实现 6 回滚开关：当前源整源下线时为 true，嗅探停掉、只当浏览器用。
  bool _sniffDisabled = false;
  // 集成：原生无头会话的桥（可见浏览器不动，旧 Dart 嗅探当保底）。
  final _bridge = NativeSnifferBridge();
  // 原生候选转成的展示条目（与旧嗅探的 _sniffed 合并展示，原生在前）。
  List<SniffedMedia> _nativeSniffed = [];
  // 已拉过播放列表富化的原生 m3u8 地址（按去 # 后的地址记，只富化一次）。
  final _enrichedNativeUrls = <String>{};
  // 原生富化失败重试计数（按去 # 后的地址记；超过 3 次就放弃，不无限重试）。
  final _nativeEnrichAttempts = <String, int>{};
  // 富化成功的结果缓存（key = _stripFragment(url)，即去 # 后的地址）。
  // 桥每轮轮询返回的都是一组全新的裸条目（无任何元数据），以前直接覆盖
  // _nativeSniffed，富化结果最多活 3 秒就被洗掉。这里缓存一份富化后的条目，
  // 轮询每轮拿回裸条目后重新合并回去，富化结果不再被轮询洗掉。
  final Map<String, SniffedMedia> _nativeMetaCache = {};
  // 富化互斥：多轮 unawaited 富化并发跑会互相覆盖，同一时刻只跑一轮。
  bool _enrichingHls = false;
  bool _enrichingMp4 = false;
  // 轮询攒下来的 video 元素实测元数据（地址归一化后记，供下次嗅探时传入）。
  final _pollDomMeta = <String, DomVideoMeta>{};
  // 拉播放列表用的 UA（与 Sniffer._ua 一致）。
  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  // 上次发给原生会话的地址（去 # 后比较，防同一页反复 navigate）。
  String _nativeUrl = '';

  bool _immersive = false;

  void _injectViewport() {
    unawaited(
      _controller.runJavaScript(browserViewportJs).catchError((Object _) {}),
    );
  }

  /// 批 K-3：自有沉浸全屏——站里自己的全屏按钮在 WebView 里会卡死
  /// （webview_flutter 的全屏视频走插件层，站的代码修不了），
  /// 用咱们自己的：藏 chrome、横屏、沉浸，再点回来。
  Future<void> _toggleImmersive() async {
    final next = !_immersive;
    if (next) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (!mounted) return;
    setState(() => _immersive = next);
  }

  @override
  void initState() {
    super.initState();
    _currentUrl = widget.url;
    _translateOn = widget.store.translateEnabled;
    _sourceId = widget.sourceId;
    _engine = widget.store.preferredSearchEngine;
    _addressController.text = widget.url;
    // 搜索历史异步加载（读本地存储；没加载完之前提交照常导航，记历史时跳过）。
    SearchHistory.load().then((h) {
      if (mounted) setState(() => _history = h);
    });
    // The selection menu reads its controller during construction; initialize
    // the controller first so opening any source browser is safe.
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted);
    _selectionMenu = WebSelectionMenu(
      _controller,
      onExternal: (url) => _openExternal(url),
      onTranslate: () async {
        // 手动点翻译：清掉尝试记录再翻（按钮就是重试入口）。
        _clearPageTranslation();
        await _maybeTranslate();
      },
    );
    _controller.setNavigationDelegate(
      NavigationDelegate(
        onPageStarted: (url) {
          _clearPageTranslation(url);
          if (mounted) setState(() => _loading = true);
          // 尽早注入拦截 JS（fetch/XHR 覆盖越早越好；页面还没准备好时会抛错，
          // 忽略，等 onPageFinished 再注一次）。
          unawaited(_injectAdblock().catchError((_) {}));
          // 批 K-3：viewport 和拦截一起尽早注。
          _injectViewport();
        },
        onPageFinished: (_) async {
          if (!mounted) return;
          setState(() => _loading = false);
          await _selectionMenu.attach();
          await _injectAdblock();
          _injectViewport();
          await _sniffVideo();
          // 视频可能是懒加载的：4 秒后再嗅一次。
          await Future.delayed(const Duration(seconds: 4));
          if (mounted) await _sniffVideo();
          // 第 35 条：默认翻译成中文（页内翻译；失败不重翻、不跳转）。
          if (mounted) await _maybeTranslate();
        },
        // 广告拦截第一层（第 26 条）：顶层跳转到广告域名直接不让跳
        // （弹窗/跳转广告就是这么来的）。第一方（当前站自己的域名）
        // 永远放行——种子里有 ||xvideos.com^$third-party 这类规则，
        // 不加第一方豁免会把站本身拦掉。
        onNavigationRequest: (req) {
          final url = req.url;
          if (url.startsWith('about:blank') || url.startsWith('data:')) {
            return NavigationDecision.navigate;
          }
          final firstParty = Uri.tryParse(_currentUrl)?.host ?? '';
          if (AdblockService.instance.isBlockedUrl(
            url,
            firstPartyHost: firstParty,
            // 批 Q-8：本源关了过滤就不拦导航。
            sourceId: _sourceId,
          )) {
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
        onWebResourceError: (error) {
          // 实现 5：搜索页打不开，按首选引擎顺序换下一个；全部打不开就降级——
          // 打开首条历史地址 + 显示“搜索不可用”横幅（带重试）。
          if (error.isForMainFrame == true &&
              _searchFallback != null &&
              error.url != null &&
              error.url == _searchUrl) {
            final next = _searchFallback!.advance();
            if (next != null) {
              _searchUrl = next;
              _controller.loadRequest(Uri.parse(next));
              return;
            }
            _searchFallback = null;
            _searchUrl = null;
            if (mounted) setState(() => _searchUnavailable = true);
            final first = _history?.firstUrl;
            if (first != null && first != _currentUrl) {
              _controller.loadRequest(Uri.parse(first));
            }
            return;
          }
          // 主页面加载失败（断网、被拦、证书错）：是 hanime 镜像就自动切另一个。
          if (error.isForMainFrame == true) _tryMirror(_currentUrl);
        },
        onUrlChange: (change) {
          final u = change.url;
          if (u != null && u.isNotEmpty) {
            if (u != _currentUrl) _clearPageTranslation(u);
            _currentUrl = u;
            _sniffed = [];
            _pagePoster = '';
            _accumulated.clear();
            _lastDiagnosis = const SniffDiagnosis();
            // 地址栏跟随当前地址（正在输入时不抢）。
            if (!_addressFocus.hasFocus && _addressController.text != u) {
              _addressController.text = u;
            }
            // 离开搜索引擎结果页：搜索回退状态清掉，横幅收起。
            if (!_isSearchEngineUrl(u)) {
              _searchFallback = null;
              _searchUrl = null;
              _lastSearchQuery = null;
              if (_searchUnavailable) _searchUnavailable = false;
            }
            // 当前页的源身份：已知源用绑定 id；翻译代理页不改身份；未知站记 'web'。
            final host = Uri.tryParse(u)?.host ?? '';
            final binding = SourceRegistry.bindingForHost(host);
            if (binding != null) {
              _sourceId = binding.id;
            } else if (!Translator.isTranslatedUrl(u) &&
                !Translator.isBingTranslatedUrl(u)) {
              _sourceId = 'web';
            }
            // 实现 6 回滚开关：整源下线就不嗅探（会话启动/每次导航时热读取）。
            final disabled = !sniffEnabledFor(binding);
            if (disabled != _sniffDisabled && mounted) {
              setState(() {
                _sniffDisabled = disabled;
                if (disabled) {
                  _sniffed = [];
                  _nativeSniffed = [];
                  _accumulated.clear();
                }
              });
            } else {
              _sniffDisabled = disabled;
            }
            // 集成：跟导航走原生会话（翻译代理页不跟，原生会话留在原文页继续收候选；
            // 回滚停用时 navigateTo 内部会停会话；同一地址去 # 后相同就不反复发）。
            if (!Translator.isTranslatedUrl(u) &&
                !Translator.isBingTranslatedUrl(u)) {
              final stripped = _stripFragment(u);
              if (stripped != _nativeUrl) {
                _nativeUrl = stripped;
                _nativeSniffed = [];
                _enrichedNativeUrls.clear();
                _nativeMetaCache.clear();
                unawaited(_bridge.navigateTo(u, binding));
              }
            }
          }
        },
      ),
    );
    // Hanime1 镜像常被验证拦住：要开 hanime1.me 就直接先切到能进的 hanimeone.me，
    // 不让用户对着验证页发懵；hanimeone.me 打不开时 _tryMirror 再切回来。
    final initialHost = Uri.tryParse(widget.url)?.host ?? '';
    _triedHosts.add(initialHost);
    final initialLoadUrl = initialHost == 'hanime1.me'
        ? HanimeSource.mirrorUrl(widget.url)
        : widget.url;
    if (initialHost == 'hanime1.me') {
      final mirror = initialLoadUrl;
      _triedHosts.add(Uri.parse(mirror).host);
      _mirrorNote = '已切换镜像：hanimeone.me';
      _controller.loadRequest(Uri.parse(mirror));
    } else {
      _controller.loadRequest(Uri.parse(widget.url));
    }
    // 集成：原生无头会话并行跑同一地址（可见浏览器不动，旧嗅探当保底）。
    // 会话起不来也不炸浏览器（桥内部吞错）；翻译代理页不跟（onUrlChange 里拦）。
    _nativeUrl = _stripFragment(initialLoadUrl);
    unawaited(
      _bridge.startSession(
        initialLoadUrl,
        SourceRegistry.bindingForHost(Uri.tryParse(initialLoadUrl)?.host ?? ''),
      ),
    );
    ShortsPlaybackGate.playerActive.addListener(_onPlaybackGate);
    // 第 53 条：轮询 performance 攒候选地址（3 秒一次，轻量 JS，不扫 HTML）。
    _pollTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => _pollSniff(),
    );
    // 批 K-3：进浏览器放开四个方向——之前看过视频/短视频后全 App 被锁
    // 竖屏，浏览器也跟着转不了（他 13:14 “为什么无法横屏观看”）。
    // 退出时 dispose 还回竖屏。
    unawaited(
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]),
    );
  }

  void _onPlaybackGate() {
    if (ShortsPlaybackGate.playerActive.value) {
      unawaited(_bridge.stopSession());
      _pollTimer?.cancel();
      unawaited(
        _controller
            .runJavaScript(
              'window.stop();document.querySelectorAll("video,audio").forEach(function(v){v.pause();})',
            )
            .catchError((Object _) {}),
      );
    } else {
      unawaited(
        _bridge.startSession(
          _currentUrl,
          SourceRegistry.bindingForHost(Uri.tryParse(_currentUrl)?.host ?? ''),
        ),
      );
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(
        const Duration(seconds: 3),
        (_) => _pollSniff(),
      );
    }
  }

  @override
  void dispose() {
    // 批 K-3：退出浏览器把方向锁还回竖屏，不影响别的页面。
    unawaited(
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]),
    );
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    ShortsPlaybackGate.playerActive.removeListener(_onPlaybackGate);
    _pollTimer?.cancel();
    // 集成：浏览器关掉就销毁原生会话（MainActivity 侧只停实例、不取消 scope，
    // 下次再开浏览器还能起新会话）。
    unawaited(_bridge.dispose());
    _addressController.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  /// 第 53 条：轮询一次 performance + video 地址，攒进候选集。
  /// 失败（页面正在跳转/JS 还没准备好）就跳过，不打扰浏览。
  /// 实现 6：回滚停用时不轮询。
  /// 集成：顺手拉一次原生候选进仓库，合并展示（原生在前、按地址去重）。
  Future<void> _pollSniff() async {
    if (!mounted || _sniffDisabled) return;
    try {
      final raw = await _controller.runJavaScriptReturningResult(
        Sniffer.pollJs,
      );
      final decoded = jsonDecode(raw.toString()) as Map<String, dynamic>;
      var changed = false;
      for (final v in (decoded['videos'] as List?) ?? []) {
        final vm = v as Map;
        final src = (vm['src'] ?? '').toString();
        if (src.isNotEmpty && _accumulated.add(src)) changed = true;
        final vw = (vm['videoWidth'] as num?)?.toInt() ?? 0;
        final vh = (vm['videoHeight'] as num?)?.toInt() ?? 0;
        final dur = (vm['duration'] as num?)?.toDouble() ?? 0;
        if (vw > 0 && vh > 0) {
          _pollDomMeta[Sniffer.normalizeUrl(src)] = DomVideoMeta(
            resolution: '${vw}x$vh',
            durationSec: dur > 0 && dur.isFinite ? dur.round() : null,
          );
        }
      }
      for (final r in (decoded['resources'] as List?) ?? []) {
        final u = r.toString();
        if (u.isNotEmpty && _accumulated.add(u)) changed = true;
      }
      if (changed && mounted) {
        // 只攒下来，不在这里跑完整嗅探：完整嗅探要拉播放列表、探大小，
        // 视频播着的时候每几秒来一次太费流量。攒下来的地址在用户点
        // 嗅探按钮 / 页面加载嗅探时一起用，不用等加载时机。
      }
    } catch (_) {}
    if (_bridge.isRunning && mounted) {
      await _bridge.pollCandidates();
      if (mounted) {
        // 桥返回的是全新裸条目，先拿裸条目，再用 _nativeMetaCache 逐条合并
        // （只补空字段），否则富化结果会被下一轮轮询覆盖掉。
        final merged = _bridge.sniffedMedia.map((m) {
          final cached = _nativeMetaCache[_stripFragment(m.url)];
          return cached == null ? m : _fillFromDart(m, cached);
        }).toList();
        setState(() => _nativeSniffed = merged);
      }
    }
    unawaited(_enrichNativeHls());
    unawaited(_enrichNativeMp4());
  }

  /// 撞上验证页/加载失败时切另一个镜像（只切没试过的，两个都试过了就停）。
  void _tryMirror(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    if (!HanimeSource.isHanimeHost(host)) return;
    final mirror = HanimeSource.mirrorUrl(url);
    final mirrorHost = Uri.parse(mirror).host;
    if (_triedHosts.contains(mirrorHost)) return;
    _triedHosts.add(mirrorHost);
    if (!mounted) return;
    setState(() => _mirrorNote = '$host 加载失败，已切换镜像：$mirrorHost');
    _controller.loadRequest(Uri.parse(mirror));
  }

  // ---------- 实现 5：全局搜索（地址栏 + 引擎 + 历史 + 回退） ----------

  /// 首选引擎在前，其余按默认顺序补齐（引擎打不开时的回退顺序）。
  List<SearchEngine> _engineOrder() {
    final order = <SearchEngine>[_engine];
    for (final e in GlobalSearch.defaultEngineOrder) {
      if (e != _engine) order.add(e);
    }
    return order;
  }

  /// 地址栏提交：解析输入并导航；搜索词记入历史。
  /// sniffOnly 的源（niacg/lianzu11/hanime1/hanimeone）不走 HTTP 搜索——
  /// 这里本来就不做 HTTP 搜索，只导航；输域名直接打开后由浏览器内嗅探发现视频。
  Future<void> _goToAddress(String input) async {
    final resolved = GlobalSearch.resolve(
      input,
      engine: _engine,
      isKnownHost: (host) => SourceRegistry.bindingForHost(host) != null,
    );
    if (resolved == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('输入为空')));
      return;
    }
    final history = _history;
    if (history != null) {
      await history.add(input.trim(), resolved.url);
      if (mounted) setState(() {});
    }
    _navigateTo(resolved);
  }

  /// 统一导航入口（地址栏提交、历史点选都走这里）。
  /// 只决定“加载哪个页面”，不产出候选、不解析 playlist；嗅探由浏览器已有的
  /// 嗅探管线在页面加载时自动跑（搜索结果页也一样）。
  void _navigateTo(ResolvedNavigation resolved) {
    if (resolved.isSearch) {
      _searchFallback = SearchEngineFallback(
        resolved.query!,
        order: _engineOrder(),
      );
      _searchUrl = resolved.url;
      _lastSearchQuery = resolved.query;
    } else {
      _searchFallback = null;
      _searchUrl = null;
      _lastSearchQuery = null;
    }
    setState(() => _searchUnavailable = false);
    _controller.loadRequest(Uri.parse(resolved.url));
  }

  /// 切换默认引擎（持久保存）。正在看搜索页就用新引擎重搜一次。
  Future<void> _switchEngine(SearchEngine engine) async {
    if (engine == _engine) return;
    setState(() => _engine = engine);
    await widget.store.setPreferredSearchEngine(engine);
    final query = _lastSearchQuery;
    if (query != null && mounted) {
      final fallback = SearchEngineFallback(query, order: _engineOrder());
      _searchFallback = fallback;
      _searchUrl = fallback.firstUrl();
      setState(() => _searchUnavailable = false);
      await _controller.loadRequest(Uri.parse(fallback.firstUrl()));
    }
  }

  /// “搜索不可用”横幅里的重试：用首选引擎重搜一次。
  Future<void> _retrySearch() async {
    final query = _lastSearchQuery;
    if (query == null) {
      setState(() => _searchUnavailable = false);
      return;
    }
    final fallback = SearchEngineFallback(query, order: _engineOrder());
    _searchFallback = fallback;
    _searchUrl = fallback.firstUrl();
    setState(() => _searchUnavailable = false);
    await _controller.loadRequest(Uri.parse(fallback.firstUrl()));
  }

  /// 是否搜索引擎的结果页地址（Bing/Google 搜 /search，DuckDuckGo 用 /?q=）。
  bool _isSearchEngineUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    switch (uri.host) {
      case 'www.bing.com':
      case 'www.google.com':
        return uri.path == '/search';
      case 'duckduckgo.com':
      case 'www.duckduckgo.com':
        return uri.path == '/' || uri.path.isEmpty;
      default:
        return false;
    }
  }

  /// 搜索历史 bottom sheet：点一条打开，左滑删一条，右上角一键清空。
  void _showHistorySheet() {
    final history = _history;
    if (history == null) return;
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1A1A22),
      builder: (sheetContext) {
        final entries = history.entries;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: const Text(
                  '搜索历史',
                  style: TextStyle(color: Colors.white),
                ),
                trailing: TextButton(
                  onPressed: () async {
                    await history.clear();
                    if (!mounted) return;
                    setState(() {});
                    if (sheetContext.mounted) {
                      Navigator.of(sheetContext).pop();
                    }
                  },
                  child: const Text('清空'),
                ),
              ),
              if (entries.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text(
                    '还没有搜索历史',
                    style: TextStyle(color: Colors.white54),
                  ),
                )
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: entries.length,
                    itemBuilder: (_, i) {
                      final e = entries[i];
                      return Dismissible(
                        key: ValueKey(e.url),
                        direction: DismissDirection.endToStart,
                        background: Container(
                          color: Colors.red,
                          alignment: Alignment.centerRight,
                          padding: const EdgeInsets.only(right: 16),
                          child: const Icon(Icons.delete, color: Colors.white),
                        ),
                        onDismissed: (_) async {
                          await history.remove(e.url);
                          if (mounted) setState(() {});
                        },
                        child: ListTile(
                          title: Text(
                            e.label,
                            style: const TextStyle(color: Colors.white),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            e.url,
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 12,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () async {
                            await history.add(e.label, e.url);
                            if (sheetContext.mounted) {
                              Navigator.of(sheetContext).pop();
                            }
                            await _controller.loadRequest(Uri.parse(e.url));
                          },
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// 广告拦截第二层（第 26 条）：JS 注入——fetch/XHR 发往广告域名直接 abort、
  /// window.open 弹窗拦截、按 ## 选择器藏广告元素。规则没准备好时不注。
  /// 上限见 AdblockService 类注释：webview_flutter 没有 shouldInterceptRequest，
  /// 首屏 HTML 里内嵌的广告子资源在注入前可能已经发出去了，拦不干净。
  Future<void> _injectAdblock() async {
    final svc = AdblockService.instance;
    if (!svc.isReady) return;
    // 批 Q-8：总开关关了、或本源关了过滤，就不注拦截 JS（该源的广告会出来，
    // 这是它能播的代价）。
    if (!svc.globalEnabled) return;
    if (!svc.isVideoSourceEnabled(_sourceId)) return;
    try {
      await _controller.runJavaScript(svc.injectionJs);
    } catch (_) {}
  }

  /// 嗅视频（第 34 条 + 第 53 条两段式）：DOM + performance 网络请求 +
  /// HTML 正则三路，m3u8/blob/ts 都认，不再是只认 mp4。
  /// 轮询攒下来的候选地址一起传进去（视频播了一会儿才拉流的也能嗅到）。
  /// 顺带看页面标题是不是 Cloudflare 验证页（Just a moment / Attention
  /// Required）：是的话，hanime 镜像自动切另一个。
  /// 实现 6：回滚停用时不嗅探。
  /// 集成：顺手刷新一次原生候选（原生会话在后台并行收，手动点雷达时也要看到）。
  Future<void> _sniffVideo() async {
    if (_sniffDisabled) return;
    try {
      final r = await Sniffer.sniff(
        _controller,
        pageUrl: _currentUrl,
        extraCandidates: _accumulated.toList(),
        extraDomMeta: _pollDomMeta,
      );
      if (!mounted) return;
      setState(() {
        _pageTitle = r.pageTitle;
        _pagePoster = r.pagePoster;
        _sniffed = r.items;
        _lastDiagnosis = r.diagnosis;
      });
      final t = r.pageTitle.toLowerCase();
      if (t.contains('just a moment') || t.contains('attention required')) {
        _tryMirror(_currentUrl);
      }
    } catch (_) {
      // 嗅不到就不弹条，不打扰浏览。
    }
    if (_bridge.isRunning && mounted) {
      await _bridge.pollCandidates();
      if (mounted) {
        // 桥返回的是全新裸条目，先拿裸条目，再用 _nativeMetaCache 逐条合并
        // （只补空字段），否则富化结果会被下一轮轮询覆盖掉。
        final merged = _bridge.sniffedMedia.map((m) {
          final cached = _nativeMetaCache[_stripFragment(m.url)];
          return cached == null ? m : _fillFromDart(m, cached);
        }).toList();
        setState(() => _nativeSniffed = merged);
      }
    }
    unawaited(_enrichNativeHls());
    unawaited(_enrichNativeMp4());
  }

  /// 把同地址 Dart 条目的元数据抄到原生条目上（只补空项，不覆盖已有的）。
  static SniffedMedia _fillFromDart(SniffedMedia cur, SniffedMedia dart) {
    return cur.copyWith(
      sizeBytes: cur.sizeBytes ?? dart.sizeBytes,
      resolution: cur.resolution ?? dart.resolution,
      durationSec: cur.durationSec ?? dart.durationSec,
      bandwidth: cur.bandwidth ?? dart.bandwidth,
      estimatedSizeBytes: cur.estimatedSizeBytes ?? dart.estimatedSizeBytes,
      metaNote: cur.metaNote ?? dart.metaNote,
      segmentCount: cur.segmentCount > 0 ? cur.segmentCount : dart.segmentCount,
    );
  }

  /// 两条元数据有没有实质差别（富化后变了才 setState，别每轮都刷新）。
  static bool _metaDiffers(SniffedMedia a, SniffedMedia b) {
    return a.sizeBytes != b.sizeBytes ||
        a.resolution != b.resolution ||
        a.durationSec != b.durationSec ||
        a.bandwidth != b.bandwidth ||
        a.estimatedSizeBytes != b.estimatedSizeBytes ||
        a.metaNote != b.metaNote ||
        a.segmentCount != b.segmentCount;
  }

  /// 最多试 3 次；3 次都拿不到就把原因写到条目上，别永远未知。
  /// 失败就留空（显示“未知”），不抛错、不挡展示。
  Future<void> _enrichNativeHls() async {
    if (_enrichingHls) return;
    _enrichingHls = true;
    try {
      if (_nativeSniffed.isEmpty) return;
      final dartByUrl = <String, SniffedMedia>{};
      for (final d in _sniffed) {
        dartByUrl[_stripFragment(d.url)] = d;
      }
      final next = <SniffedMedia>[];
      var changed = false;
      for (final m in _nativeSniffed) {
        if (m.kind != 'm3u8') {
          next.add(m);
          continue;
        }
        final key = _stripFragment(m.url);
        var cur = m;
        final dart = dartByUrl[key];
        if (dart != null) {
          final filled = _fillFromDart(cur, dart);
          if (_metaDiffers(filled, cur)) changed = true;
          cur = filled;
          _nativeMetaCache[key] = cur;
        }
        if (cur.resolution != null || cur.durationSec != null) {
          next.add(cur);
          continue;
        }
        if (_enrichedNativeUrls.contains(key)) {
          next.add(cur);
          continue;
        }
        final attempts = (_nativeEnrichAttempts[key] ?? 0) + 1;
        _nativeEnrichAttempts[key] = attempts;
        if (attempts > 3) {
          // 给过 3 次机会还拿不到：记成已富化，原因写到条目上，别永远未知。
          _enrichedNativeUrls.add(key);
          final failed = cur.copyWith(metaNote: cur.metaNote ?? '播放列表拉取失败');
          if (_metaDiffers(failed, cur)) changed = true;
          _nativeMetaCache[key] = failed;
          next.add(failed);
          continue;
        }
        final fetched = await _fetchHlsMeta(cur);
        if (fetched != null) {
          _enrichedNativeUrls.add(key);
          _nativeMetaCache[key] = fetched;
          if (_metaDiffers(fetched, cur)) changed = true;
          next.add(fetched);
        } else {
          next.add(cur);
        }
      }
      if (changed && mounted) {
        setState(() => _nativeSniffed = next);
      }
    } catch (_) {
      // 富化失败静默忽略，不影响展示。
    } finally {
      _enrichingHls = false;
    }
  }

  /// 原生 mp4/webm/mov 缺大小时富化：先抄同地址 Dart 条目，没有再 HEAD
  /// 探一次 Content-Length。按地址缓存，只富化一次；失败留空，不挡展示。
  Future<void> _enrichNativeMp4() async {
    if (_enrichingMp4) return;
    _enrichingMp4 = true;
    try {
      if (_nativeSniffed.isEmpty) return;
      final dartByUrl = <String, SniffedMedia>{};
      for (final d in _sniffed) {
        dartByUrl[_stripFragment(d.url)] = d;
      }
      final next = <SniffedMedia>[];
      var changed = false;
      for (final m in _nativeSniffed) {
        if (m.kind != 'mp4' && m.kind != 'webm' && m.kind != 'mov') {
          next.add(m);
          continue;
        }
        final key = _stripFragment(m.url);
        var cur = m;
        final dart = dartByUrl[key];
        if (dart != null) {
          final filled = _fillFromDart(cur, dart);
          if (_metaDiffers(filled, cur)) changed = true;
          cur = filled;
          _nativeMetaCache[key] = cur;
        }
        if (cur.sizeBytes != null) {
          next.add(cur);
          continue;
        }
        if (_enrichedNativeUrls.contains(key)) {
          next.add(cur);
          continue;
        }
        final attempts = (_nativeEnrichAttempts[key] ?? 0) + 1;
        _nativeEnrichAttempts[key] = attempts;
        if (attempts > 3) {
          _enrichedNativeUrls.add(key);
          next.add(cur);
          continue;
        }
        // 用原生侧记到的真实请求头（含 Referer/UA/Cookie 上下文）；
        // Sniffer.probeHeadSize 内部是 {'User-Agent': _ua, ...headers}，
        // 这里直接传 _headersFor 的结果，别在外面再拼 UA。
        final size = await Sniffer.probeHeadSize(m.url, _headersFor(m.url));
        if (size != null) {
          _enrichedNativeUrls.add(key);
          final sized = cur.copyWith(sizeBytes: size);
          var withMeta = sized;
          if (withMeta.durationSec == null || withMeta.resolution == null) {
            final moov = await Mp4Probe.probe(m.url, _headersFor(m.url));
            if (moov != null) {
              withMeta = withMeta.copyWith(
                durationSec: withMeta.durationSec ?? moov.durationSec,
                resolution: withMeta.resolution ?? moov.resolution,
              );
            }
          }
          if (_metaDiffers(withMeta, cur)) changed = true;
          _nativeMetaCache[key] = withMeta;
          next.add(withMeta);
        } else {
          next.add(cur);
        }
      }
      if (changed && mounted) {
        setState(() => _nativeSniffed = next);
      }
    } catch (_) {
      // 富化失败静默忽略，不影响展示。
    } finally {
      _enrichingMp4 = false;
    }
  }

  /// 拉一次播放列表，用共享解析拿分辨率/码率/时长/预估大小；拿不到返回 null。
  Future<SniffedMedia?> _fetchHlsMeta(SniffedMedia m) async {
    try {
      // 原生头里若有 User-Agent 则以原生为准，否则用 _ua；
      // _headersFor 永远返回非空 Map（缺 Referer 时补当前页）。
      final headers = {'User-Agent': _ua, ..._headersFor(m.url)};
      final res = await http
          .get(Uri.parse(m.url), headers: headers)
          .timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return null;
      final body = utf8.decode(res.bodyBytes);
      final meta = await HlsPlaylist.resolveVariantMeta(
        masterBody: body,
        masterUrl: m.url,
        fetch: (u) async {
          final r = await http
              .get(Uri.parse(u), headers: headers)
              .timeout(const Duration(seconds: 8));
          if (r.statusCode != 200) throw StateError('HTTP ${r.statusCode}');
          return utf8.decode(r.bodyBytes);
        },
      );
      final durationSec = meta.durationSec ?? m.durationSec;
      final estimatedSizeBytes =
          (meta.bandwidth != null && durationSec != null && durationSec > 0)
          ? meta.bandwidth! ~/ 8 * durationSec
          : m.estimatedSizeBytes;
      return m.copyWith(
        resolution: meta.resolution ?? m.resolution,
        bandwidth: meta.bandwidth ?? m.bandwidth,
        estimatedSizeBytes: estimatedSizeBytes ?? m.estimatedSizeBytes,
        durationSec: durationSec,
        segmentCount: meta.segmentCount > 0
            ? meta.segmentCount
            : m.segmentCount,
        metaNote: meta.metaNote ?? m.metaNote,
      );
    } catch (_) {
      return null;
    }
  }

  /// 合并展示：原生候选在前（有真实请求头、六路全开），旧嗅探去重后在后。
  /// 按地址去重（小写、去 # 后缀），同一地址只留原生那条。
  /// 原生条目缺元数据时，用同地址 Dart 条目的元数据补全（copyWith）。
  List<SniffedMedia> _mergedSniffed() {
    final out = <SniffedMedia>[];
    final nativeUrls = <String>{};
    for (final m in _nativeSniffed) {
      final key = _stripFragment(m.url);
      nativeUrls.add(key);
      if ((m.kind == 'm3u8' ||
              m.kind == 'mp4' ||
              m.kind == 'webm' ||
              m.kind == 'mov') &&
          m.resolution == null &&
          m.durationSec == null &&
          m.sizeBytes == null) {
        SniffedMedia? dartMeta;
        for (final d in _sniffed) {
          if (_stripFragment(d.url) == key &&
              (d.resolution != null ||
                  d.durationSec != null ||
                  d.sizeBytes != null ||
                  d.estimatedSizeBytes != null)) {
            dartMeta = d;
            break;
          }
        }
        if (dartMeta != null) {
          out.add(
            m.copyWith(
              resolution: dartMeta.resolution ?? m.resolution,
              bandwidth: dartMeta.bandwidth ?? m.bandwidth,
              estimatedSizeBytes:
                  dartMeta.estimatedSizeBytes ?? m.estimatedSizeBytes,
              durationSec: dartMeta.durationSec ?? m.durationSec,
              sizeBytes: dartMeta.sizeBytes ?? m.sizeBytes,
              metaNote: dartMeta.metaNote ?? m.metaNote,
              segmentCount: dartMeta.segmentCount > 0
                  ? dartMeta.segmentCount
                  : m.segmentCount,
            ),
          );
          continue;
        }
      }
      out.add(m);
    }
    for (final m in _sniffed) {
      if (!nativeUrls.contains(_stripFragment(m.url))) out.add(m);
    }
    return out;
  }

  /// 去 # 后缀并小写（地址去重比较用）。
  static String _stripFragment(String url) {
    final l = url.toLowerCase();
    final h = l.indexOf('#');
    return h == -1 ? l : l.substring(0, h);
  }

  /// 批次 D 任务 11：用系统默认浏览器打开当前页（用户手机上是 1DM）。
  /// 只加入口，不强制跳出：内嵌播放器照常在 App 里。失败写明原因。
  Future<void> _openExternal(String url) async {
    try {
      await openInDefaultBrowser(url);
    } on ExternalBrowserFailure catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('无法用默认浏览器打开：${e.message}')));
    }
  }

  /// 长按 WebView：弹中文菜单（复制链接 / 默认浏览器打开 / 翻译本页）。
  Future<void> _showSelectionMenu() async {
    final action = await _selectionMenu.show(context);
    if (action == null || !mounted) return;
    final selection = _selectionMenu.lastSelection;
    switch (action) {
      case 'copy':
      case 'copy-link':
        final value = action == 'copy-link' ? selection?.link : selection?.text;
        if (value != null && value.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: value));
          if (mounted) {
            ScaffoldMessenger.of(context)
                .showSnackBar(const SnackBar(content: Text('已复制')));
          }
        }
      case 'external':
        if (selection?.link case final link?) await _openExternal(link);
      case 'translate':
        await _toggleTranslate();
      case 'translation-source':
        await _showTranslationSourceSheet();
      case 'adblock-source':
        // 批 Q-8：本源广告拦截开/关——关掉后刷新本页（不注拦截 JS、不拦导航），
        // 该源的广告会出来，这是它能播的代价。
        final svc = AdblockService.instance;
        final nowOn = !svc.isVideoSourceEnabled(_sourceId);
        await svc.setVideoSourceEnabled(_sourceId, nowOn);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              nowOn ? '已打开本源的广告拦截' : '已关掉本源的广告拦截（广告会出来）',
            ),
          ),
        );
        await _controller.reload();
    }
  }

  void _clearPageTranslation([String? url]) {
    _translationTracker.clear(url ?? _currentUrl);
    _translationGeneration++;
    if (mounted && _translatedPageTitle != null) {
      setState(() => _translatedPageTitle = null);
    }
  }

  /// 第 35 条 + 批次 D 任务 10：页内翻译——开关开着、当前页还没翻过，
  /// 就把可见文字翻成中文，不经过 translate.goog 整页代理。
  /// 用共享 [BrowserPageTranslator]：国内网络优先的 6 接口兜底链
  ///（Bilibili 首选，批 L-8）。
  /// 同一地址翻成功或失败后都不再自动重翻，手动点翻译按钮才重试。
  Future<void> _maybeTranslate() async {
    if (!_translateOn || _translating) return;
    final url = _currentUrl;
    if (url.isEmpty || !Translator.isTranslatableUrl(url)) return;
    if (!_translationTracker.shouldAttempt(url)) return;
    final generation = _translationGeneration;
    bool active() => mounted && _translateOn && _currentUrl == url &&
        _translationGeneration == generation;
    void snack(String message) {
      if (!active()) return;
      ScaffoldMessenger.of(context)
        ..removeCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }

    _translating = true;
    snack('正在翻译…');
    try {
      final provider = widget.store.preferredTranslationProvider;
      if (_browserTranslationQueue == null || _browserQueueProvider != provider) {
        _browserTranslationQueue = BrowserPageTranslator.createQueue(
          onlyProvider: provider,
        );
        _browserQueueProvider = provider;
      }
      final translator = BrowserPageTranslator(
        runJs: (js) => _controller.runJavaScriptReturningResult(js),
        applyJs: (js) async {
          if (!active()) throw StateError('页面已切换');
          await _controller.runJavaScript(js);
        },
        onlyProvider: provider,
        queue: _browserTranslationQueue,
        onProgress: (done, total) => snack('正在翻译… $done/$total'),
      );
      final written = await translator.translatePage();
      if (!active()) return;
      if (written == 0) {
        snack('本页没有找到可翻译的文字，已保留原文');
        return;
      }
      _translationTracker.markDone(url);
      snack('已翻译 $written 处文字'
          '${translator.truncated ? '；仅翻译了前 2000 段' : ''}');
      // document.title 与 Flutter AppBar 各自写回，共用队列/缓存。
      final title = _cleanPageTitle;
      final chinese = RegExp(r'[\u4e00-\u9fff]').allMatches(title).length;
      if (RegExp(r'[A-Za-z]').hasMatch(title) &&
          isTranslatableContent(title) && chinese / title.length < 0.3) {
        final translated = await translator.translateTitle(title);
        if (active() && translated != null) {
          setState(() => _translatedPageTitle = translated);
        }
      }
    } on BrowserTranslationFailure catch (e) {
      if (!active()) return;
      _translationTracker.markFailed(url);
      snack('翻译失败：${e.message}，已保留原文');
    } catch (e) {
      if (!active()) return;
      _translationTracker.markFailed(url);
      snack('翻译失败：$e，已保留原文');
    } finally {
      _translating = false;
    }
  }

  /// AppBar 翻译按钮：开/关翻译（选择持久保存到 Store）。
  /// 开：清掉当前地址的尝试记录，马上翻一次；关：刷新回原文（页内翻译不改地址）。
  Future<void> _toggleTranslate() async {
    final on = !_translateOn;
    setState(() => _translateOn = on);
    await widget.store.setTranslateEnabled(on);
    if (!mounted) return;
    _clearPageTranslation();
    if (on) {
      await _maybeTranslate();
    } else {
      await _controller.reload();
    }
  }

  /// 批 Q-7：长按 AppBar 翻译按钮换翻译源——单子里哪个源行、哪个不行、
  /// 为什么不行都写清楚，点哪个就只用哪个翻，选完马上重翻本页。
  Future<void> _showTranslationSourceSheet() async {
    final picked = await TranslationSourceSheet.show(context, widget.store);
    if (!picked || !mounted) return;
    _clearPageTranslation();
    await _maybeTranslate();
  }

  String get _cleanPageTitle {
    var t = VideoItem.repairMojibake(_pageTitle);
    t = t.replaceAll(
      RegExp(r'\s*[-|]\s*(Hanime1|HanimeOne).*$', caseSensitive: false),
      '',
    );
    return t.trim().isEmpty ? widget.title : t.trim();
  }

  Future<void> _openInPlayer(String url) async {
    // referer 从当前页面的 host 取（之前写死 hanime1/hanimeone.me，
    // 其他源的视频页用这个 referer 会错）。
    final host = Uri.tryParse(_currentUrl)?.host ?? '';
    final item = VideoItem(
      id: '$_sourceId-$_currentUrl',
      title: _cleanPageTitle,
      source: _sourceId,
      pageUrl: _currentUrl,
      streamUrl: url,
      referer: host.isEmpty ? '' : 'https://$host/',
    );
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerScreen(item: item, store: widget.store),
      ),
    );
  }

  /// 嗅到的清单里质量最好的那条（分辨率/码率/大小优先）；blob 和下不了的不要。
  /// 走合并清单（原生候选在前）。
  SniffedMedia? _bestSniffed() {
    return SniffedMedia.bestOf(_mergedSniffed());
  }

  /// 某条目的下载请求头：原生候选走原生侧记到的真实请求头
  /// （含 Referer/UA/Cookie 上下文，403 恢复靠它）；旧嗅探的条目
  /// 沿用原来的 pageUrl 当 Referer。
  /// 注意：原生侧没记到 Referer 时也要补上当前页地址——只靠 ?? 兜底
  /// 是不够的，原生侧返回空 Map（非 null）时 ?? 根本触发不了。
  Map<String, String> _headersFor(String url) {
    final fromBridge = _bridge.headersFor(url);
    final out = <String, String>{...?fromBridge};
    out.putIfAbsent('Referer', () => _currentUrl);
    return out;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 平时拦住所有返回：系统返回键走 WebView 历史；退出按钮按下时才放行。
      canPop: _forceExit,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        // NavigatorState 在 await 之前取出来：await 之后再用 context 会触发 lint，
        // 拿已经取到的 navigator.pop() 就没这个问题。
        final navigator = Navigator.of(context);
        // 系统返回键：有上一页就回上一页；到第一页了再按才退出（真浏览器就是这样）。
        if (await _controller.canGoBack()) {
          await _controller.goBack();
          return;
        }
        if (!mounted) return;
        setState(() => _forceExit = true);
        navigator.pop();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: _immersive ? null : AppBar(
          backgroundColor: Colors.black,
          iconTheme: const IconThemeData(color: Colors.white),
          // 上面这个退出按钮：随时直接退出，不走 WebView 历史。
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            tooltip: '退出浏览器',
            onPressed: () {
              setState(() => _forceExit = true);
              Navigator.of(context).pop();
            },
          ),
          title: Text(
            _translatedPageTitle ?? _cleanPageTitle,
            style: const TextStyle(color: Colors.white, fontSize: 15),
          ),
          actions: [
            IconButton(
              icon: const Icon(Icons.arrow_forward, color: Colors.white),
              tooltip: '前进',
              onPressed: () async {
                if (await _controller.canGoForward()) {
                  await _controller.goForward();
                }
              },
            ),
            IconButton(
              icon: const Icon(Icons.home, color: Colors.white),
              tooltip: '回首页',
              onPressed: () async {
                await _controller.loadRequest(Uri.parse(widget.url));
              },
            ),
            // 第 35 条 + 任务 10：翻译按钮（默认开，翻成中文；点一下切回原文）。
            // 颜色 + tooltip + 角标三处都明确当前状态，关了就是关了、开了就是开了。
            // 批 Q-7：长按出换源单子（点哪个只用哪个翻，方便逐个测）。
            GestureDetector(
              onLongPress: _showTranslationSourceSheet,
              child: IconButton(
                icon: Badge(
                  isLabelVisible: _translateOn,
                  backgroundColor: Colors.pinkAccent,
                  child: Icon(
                    Icons.translate,
                    color: _translateOn ? Colors.pinkAccent : Colors.white70,
                  ),
                ),
                tooltip: _translateOn
                    ? '翻译成中文（已开，点一下切回原文；长按换翻译源）'
                    : '翻译成中文（已关，点一下打开；长按换翻译源）',
                onPressed: _toggleTranslate,
              ),
            ),
            // 任务 11：用系统默认浏览器（1DM）打开当前页；只加入口，不强制跳出。
            IconButton(
              icon: const Icon(Icons.launch, color: Colors.white),
              tooltip: '用默认浏览器打开',
              onPressed: () => _openExternal(_currentUrl),
            ),
            IconButton(
              icon: const Icon(Icons.refresh, color: Colors.white),
              tooltip: '刷新并重新嗅探',
              onPressed: () async {
                await _controller.reload();
                await Future.delayed(const Duration(seconds: 2));
                await _sniffVideo();
              },
            ),
            // 批 K-3：自有沉浸全屏——站里自己的全屏按钮会卡死，点这个：
            // 藏 AppBar/地址栏/嗅探条、横屏、沉浸，再点回来。
            IconButton(
              icon: const Icon(Icons.fullscreen, color: Colors.white),
              tooltip: '全屏（横屏）',
              onPressed: _toggleImmersive,
            ),
            // 第 40 条 + 第 53 条：手动嗅探入口常驻（页里有视频却没出嗅探条时点一下）。
            // 嗅不到不再写“列表页没有可播的视频”——这就是视频页，那句话本身是错的；
            // 改成诊断文案（查了什么、为什么没嗅到）。播放器在跨域 iframe 里时，
            // 给“打开播放页”动作：直接进 iframe 里的播放页再嗅一次。
            IconButton(
              icon: const Icon(Icons.radar, color: Colors.white),
              tooltip: '嗅探本页视频',
              onPressed: () async {
                await _sniffVideo();
                if (!context.mounted) return;
                final items = _mergedSniffed();
                if (items.isEmpty) {
                  final playerUrl = _lastDiagnosis.playerIframeUrl;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(_lastDiagnosis.text),
                      duration: const Duration(seconds: 6),
                      action: playerUrl == null
                          ? null
                          : SnackBarAction(
                              label: '打开播放页',
                              onPressed: () async {
                                _accumulated.clear();
                                await _controller.loadRequest(
                                  Uri.parse(playerUrl),
                                );
                              },
                            ),
                    ),
                  );
                } else {
                  SniffSheet.show(
                    context,
                    items: items,
                    pageTitle: _cleanPageTitle,
                    sourceId: _sourceId,
                    pageUrl: _currentUrl,
                    store: widget.store,
                    pagePoster: _pagePoster,
                    headersFor: _headersFor,
                  );
                }
              },
            ),
            // 实现 6：回滚开关——一键停用/恢复当前源的嗅探（整源下线）。
            // 未知站（不在 10 源里）没有绑定，嗅探常开，不可停用。
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert, color: Colors.white),
              tooltip: '更多',
              onSelected: (value) async {
                if (value != 'toggle-sniff') return;
                final b = SourceRegistry.bindingForHost(
                  Uri.tryParse(_currentUrl)?.host ?? '',
                );
                if (b == null) return;
                if (b.enabled) {
                  SourceRegistry.disable(b.id);
                } else {
                  SourceRegistry.enable(b.id);
                }
                if (!mounted) return;
                final nowDisabled = !sniffEnabledFor(
                  SourceRegistry.bindingFor(b.id),
                );
                setState(() {
                  _sniffDisabled = nowDisabled;
                  if (nowDisabled) {
                    _sniffed = [];
                    _nativeSniffed = [];
                    _accumulated.clear();
                  }
                });
                // 集成：停用就停原生会话，恢复就按当前地址重起（走同一套回滚开关）。
                // messenger 在 await 之前取出来：await 之后再用 context 会触发 lint。
                final messenger = ScaffoldMessenger.of(context);
                if (nowDisabled) {
                  await _bridge.stopSession();
                } else {
                  await _bridge.startSession(
                    _currentUrl,
                    SourceRegistry.bindingForHost(
                      Uri.tryParse(_currentUrl)?.host ?? '',
                    ),
                  );
                }
                messenger.showSnackBar(
                  SnackBar(
                    content: Text(
                      nowDisabled
                          ? '已停用${b.displayName}的嗅探（回滚）'
                          : '已恢复${b.displayName}的嗅探',
                    ),
                  ),
                );
                if (!nowDisabled) await _sniffVideo();
              },
              itemBuilder: (_) {
                final b = SourceRegistry.bindingForHost(
                  Uri.tryParse(_currentUrl)?.host ?? '',
                );
                if (b == null) {
                  return const [
                    PopupMenuItem(
                      value: 'none',
                      enabled: false,
                      child: Text('未知站：嗅探常开'),
                    ),
                  ];
                }
                return [
                  PopupMenuItem(
                    value: 'toggle-sniff',
                    child: Text(b.enabled ? '停用该源嗅探（回滚）' : '恢复该源嗅探'),
                  ),
                ];
              },
            ),
          ],
        ),
        body: Stack(
          fit: StackFit.expand,
          children: [
            Column(
              children: [
                // 实现 5：地址栏——输网址直接打开，输词走搜索引擎出结果（像 1DM+ 那样）。
                // 批 K-3：沉浸全屏时藏掉地址栏（和 AppBar 一起）。
                if (!_immersive)
                  Container(
                    color: const Color(0xFF1A1A22),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.history, color: Colors.white70),
                    tooltip: '搜索历史',
                    onPressed: _showHistorySheet,
                  ),
                  Expanded(
                    child: TextField(
                      controller: _addressController,
                      focusNode: _addressFocus,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: '搜索或输入网址',
                        hintStyle: const TextStyle(color: Colors.white38),
                        filled: true,
                        fillColor: const Color(0xFF2A2A35),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      textInputAction: TextInputAction.go,
                      onSubmitted: (value) {
                        _addressFocus.unfocus();
                        _goToAddress(value);
                      },
                    ),
                  ),
                  PopupMenuButton<SearchEngine>(
                    tooltip: '搜索引擎（当前：${_engine.displayName}）',
                    onSelected: _switchEngine,
                    itemBuilder: (_) => SearchEngine.values
                        .map(
                          (e) => PopupMenuItem(
                            value: e,
                            child: Row(
                              children: [
                                if (e == _engine)
                                  const Icon(Icons.check, size: 16),
                                if (e == _engine) const SizedBox(width: 6),
                                Text(e.displayName),
                              ],
                            ),
                          ),
                        )
                        .toList(),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 8,
                      ),
                      child: Text(
                        _engine.displayName,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // 实现 5：全部引擎都打不开时的横幅（已降级打开首条历史地址）。
            if (_searchUnavailable && !_immersive)
              Container(
                width: double.infinity,
                color: const Color(0xFF3A2A1A),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '搜索不可用：搜索引擎都打不开',
                        style: TextStyle(color: Colors.amber, fontSize: 12),
                      ),
                    ),
                    TextButton(
                      onPressed: _retrySearch,
                      child: const Text('重试'),
                    ),
                    IconButton(
                      icon: const Icon(
                        Icons.close,
                        color: Colors.amber,
                        size: 18,
                      ),
                      tooltip: '关闭',
                      onPressed: () =>
                          setState(() => _searchUnavailable = false),
                    ),
                  ],
                ),
              ),
            // 实现 6：回滚停用横幅——该源嗅探已停，只当浏览器用。
            if (_sniffDisabled && !_immersive)
              Container(
                width: double.infinity,
                color: const Color(0xFF3A2A2A),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: const Text(
                  '该源嗅探已停用（回滚开关），只当浏览器用',
                  style: TextStyle(color: Colors.orange, fontSize: 12),
                ),
              ),
            if (_loading)
              const LinearProgressIndicator(color: Colors.pinkAccent),
            if (_mirrorNote.isNotEmpty && !_immersive)
              Container(
                width: double.infinity,
                color: const Color(0xFF2A2A35),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: Text(
                  _mirrorNote,
                  style: const TextStyle(color: Colors.amber, fontSize: 12),
                ),
              ),
            // 任务 11：长按 WebView 弹中文菜单（系统英文菜单改不了语言）。
            Expanded(
              child: GestureDetector(
                onLongPress: _showSelectionMenu,
                child: WebViewWidget(controller: _controller),
              ),
            ),
            // 第 34 条：嗅到视频就弹出瘦条（播/下载两个按钮）。
            // 只有 blob、没找到底层地址时只显示条目说明（清单里写明下不了）。
            // 集成：条数与清单走合并清单（原生候选在前）；下载用原生真实请求头。
            if (_mergedSniffed().isNotEmpty && !_immersive)
              Container(
                width: double.infinity,
                color: const Color(0xFF1F2A1F),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '嗅到 ${_mergedSniffed().length} 个视频${_bestSniffed() == null ? '（浏览器内播放，拿不到地址）' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () => SniffSheet.show(
                        context,
                        items: _mergedSniffed(),
                        pageTitle: _cleanPageTitle,
                        sourceId: _sourceId,
                        pageUrl: _currentUrl,
                        store: widget.store,
                        pagePoster: _pagePoster,
                        headersFor: _headersFor,
                      ),
                      child: const Text('查看'),
                    ),
                    if (_bestSniffed() != null) ...[
                      TextButton(
                        onPressed: () => _openInPlayer(_bestSniffed()!.url),
                        child: const Text('播'),
                      ),
                      IconButton(
                        icon: const Icon(Icons.download, color: Colors.white),
                        tooltip: '下载嗅到的视频',
                        onPressed: () async {
                          final best = _bestSniffed();
                          if (best == null) return;
                          final messenger = ScaffoldMessenger.of(context);
                          await DownloadManager.instance.startDownloadFromUrl(
                            id: 'sniff-${best.url.hashCode.abs()}',
                            title: _cleanPageTitle,
                            source: _sourceId,
                            url: best.url,
                            headers: _headersFor(best.url),
                            poster: _pagePoster,
                            durationSec: best.durationSec ?? 0,
                          );
                          if (!mounted) return;
                          messenger.showSnackBar(
                            const SnackBar(
                              content: Text('开始下载，去「我的 · 下载管理」看进度'),
                            ),
                          );
                        },
                      ),
                    ],
                  ],
                ),
              ),
              ],
            ),
            // 批 K-3：沉浸全屏的退出按钮（AppBar 已藏掉，这是唯一出口）。
            if (_immersive)
              Positioned(
                top: 12,
                right: 12,
                child: Material(
                  color: Colors.black54,
                  shape: const CircleBorder(),
                  child: IconButton(
                    key: const ValueKey('browser-immersive-exit'),
                    icon: const Icon(Icons.close, color: Colors.white),
                    tooltip: '退出全屏',
                    onPressed: _toggleImmersive,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
