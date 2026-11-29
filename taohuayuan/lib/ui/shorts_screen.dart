import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../data/sources.dart';
import '../models/video_item.dart';
import '../services/adblock_service.dart';
import '../services/fullscreen_controls.dart';
import '../services/recommend.dart';
import '../services/search_service.dart';
import '../services/shorts_preload.dart';
import '../services/playback_fallback.dart';
import '../services/video_controller_disposal.dart';
import '../services/shorts_feed.dart';
export '../services/shorts_feed.dart' show shortStreamSourceIds;
import '../services/store.dart';
import '../services/sniffer.dart';
import '../services/stream_resolver.dart';
import '../services/web_search.dart';
import 'author_screen.dart';
import 'download_button.dart';
import 'short_title.dart';
import 'web_source_browser.dart';

/// 短视频顶上的三个标签（第 48 条）：推荐 / 最新 / 最热门。
/// 各记各的位置，切过去再切回来接着刷，互不干扰。
enum ShortsTab { rec, newest, hottest }

double clampShortsZoom(double value) => value.clamp(1.0, 3.0).toDouble();

double toggleShortsZoom(double value) => value >= 1.5 ? 1.0 : 2.0;

/// 批 O-3：横屏刷里横片是不是 cover 铺满（纯函数，供单测）——
/// 只有横屏刷 + 横片才铺满；竖屏、竖片一律按比例居中。
bool shortsCoverFill({
  required bool feedLandscape,
  required double aspectRatio,
}) => feedLandscape && aspectRatio > 1.1;

const _shortsTabLabels = {
  ShortsTab.rec: '推荐',
  ShortsTab.newest: '最新',
  ShortsTab.hottest: '最热门',
};

/// 第 48 条：最新 = 发布时间倒序，没有发布时间的放后面（List.sort 是稳定的，
/// 同分段内保持原顺序）。
List<VideoItem> sortShortsByNewest(List<VideoItem> items) {
  final out = List<VideoItem>.of(items);
  out.sort((a, b) {
    final aHas = a.publishedAtMs > 0;
    final bHas = b.publishedAtMs > 0;
    if (aHas != bHas) return aHas ? -1 : 1;
    return b.publishedAtMs.compareTo(a.publishedAtMs);
  });
  return out;
}

/// 第 48 条：最热门 = 播放量倒序，没有播放量的放后面。
List<VideoItem> sortShortsByHottest(List<VideoItem> items) {
  final out = List<VideoItem>.of(items);
  out.sort((a, b) {
    final aHas = a.views > 0;
    final bHas = b.views > 0;
    if (aHas != bHas) return aHas ? -1 : 1;
    return b.views.compareTo(a.views);
  });
  return out;
}

/// 第 49 条：底部“短视频”栏的刷新控制器——main.dart 持有它，点栏时调 refresh()。
class ShortsRefreshController {
  VoidCallback? _onRefresh;
  void bind(VoidCallback cb) => _onRefresh = cb;
  void refresh() => _onRefresh?.call();
}

/// 第 49 条和第 46 条的分工（点栏到底刷不刷，就这一条规则说了算）：
/// - 已经在短视频栏时再点它 → 刷新，换一批新的（跟抖音一样）；
/// - 从别的栏切过来 → 只导航，不刷新——不然 46 条的续播位置永远看不到，
///   App 一打开短视频就在后台按续播位置加载好了，点进来就该接着刷。
/// App 启动永远落在推荐（_index = 0），用户只有点栏才能进短视频，
/// 所以“每次点栏都刷新”会把 46 条杀死；只有“已在栏内再点”才刷新，
/// 两条才同时活着。
bool shouldRefreshShortsOnTabTap({
  required int tappedIndex,
  required int currentIndex,
  required int shortsIndex,
}) => tappedIndex == shortsIndex && currentIndex == shortsIndex;

/// 短视频页：竖屏上下滑，滑到哪段就真播哪段的视频（不是只放封面图）。
/// 数据走已启用源的实时热门（没有本地目录）；滑到下一条前先预探它的直链。
/// 点一下放大横屏；再点一下暂停/继续。
/// - 超过 30 分钟的长片不进短视频流（2026-11-09 用户定）；
/// - 滑到底自动加载下一批（无限加载，不是 60 条就到底）；
/// - 默认静音自动播（打开 App 不许自动出声），点喇叭才出声，选择持久保存；
/// - 只有短视频栏可见、且这一段正显示时才播（App 一打开在推荐页时，
///   短视频在后台不许出声——之前 IndexedStack 五栏全建，短视频一加载就播）。
class ShortsScreen extends StatefulWidget {
  final Store store;
  final bool visible; // 短视频栏当前是不是显示的那一栏
  final ShortsRefreshController? refreshController; // 第 49 条：点栏刷新用
  // 第 55 条：搜索流模式——搜索页点进一个结果后竖滑只刷该搜索词的结果。
  // searchQuery 为空 = 正常模式（推荐/最新/最热门三标签）；
  // 非空 = 搜索流模式（不显示三标签、不轮换、不碰续播位置）。
  // searchItems 是搜索页的结果列表（第 1 页），searchStartIndex 是点中的那条
  // 在搜索流里的位置；webSearch 是搜索页的 WebView 搜索入口（翻页时
  // niacg/lianzu11/hanime 才能接着翻）。入口回调 onSearchTap 由 main.dart
  // 传（推 ShortsSearchScreen），避免 shorts_screen ↔ shorts_search_screen
  // 循环引用。
  final String? searchQuery;
  final List<VideoItem>? searchItems;
  final int searchStartIndex;
  final WebSearchHandler? webSearch;

  /// Optional source-specific page loader; the default uses enabled sources.
  final Future<List<VideoItem>> Function(String query, int page)?
  searchPageLoader;
  final VoidCallback? onSearchTap;
  const ShortsScreen({
    super.key,
    required this.store,
    this.visible = true,
    this.refreshController,
    this.searchQuery,
    this.searchItems,
    this.searchStartIndex = 0,
    this.webSearch,
    this.searchPageLoader,
    this.onSearchTap,
  });

  @override
  State<ShortsScreen> createState() => _ShortsScreenState();
}

/// Only dedicated vertical-short feeds enter the swipe stream. Unknown
/// duration is acceptable for these sources; known clips over three minutes
/// and all general-purpose video sources are excluded.
bool isShortForShorts(VideoItem v) => isVerticalShort(v);

/// Sort shorts by the existing taste score while keeping rule34 first stably.
/// rule34 置顶要“稳定”：按输入时的先后排，不跟 ranked 里被“试新”打乱的顺序走。
List<VideoItem> rankShortsForTaste(List<VideoItem> items, Store store) {
  return rankRecommendations(
    items,
    TasteProfile.fromStore(store),
  ).map((entry) => entry.item).toList();
}

/// 第 64 条：滑回来接着播——存过的进度只有同时满足下面两条才恢复：
/// 看过 3 秒以上（刚点开的不算）、且还没看到尾（剩 5 秒以上）。
/// 太短或已看到尾都从头播。返回要 seek 到的秒数，不恢复返回 null。
int? resumeSeekSeconds(int savedSec, int durationSec) {
  if (savedSec <= 3 || durationSec <= 0) return null;
  if (savedSec >= durationSec - 5) return null;
  return savedSec;
}

/// 第 55 条：搜索流 = 搜索结果里能进短视频的条目（30 分钟内或时长未知），
/// 按网格顺序、去重；超半小时的长片不进竖滑流（第 16 条的规矩），点它进详情页。
List<VideoItem> shortsSearchStream(List<VideoItem> items) {
  final seen = <String>{};
  return items.where((v) => isShortForShorts(v) && seen.add(v.id)).toList();
}

/// 第 55 条：网格里点中的那条在搜索流里的位置；点中的是长片时返回 -1
///（调用方改进详情页，不进竖滑流）；越界同样返回 -1。
int shortsSearchStartIndex(List<VideoItem> items, int tappedIndex) {
  if (tappedIndex < 0 || tappedIndex >= items.length) return -1;
  final target = items[tappedIndex];
  if (!isShortForShorts(target)) return -1;
  return shortsSearchStream(items).indexWhere((v) => v.id == target.id);
}

class _ShortsScreenState extends State<ShortsScreen> {
  /// 三个标签的列表（第 48 条）：推荐 = 底流原顺序；最新/最热门 = 各自排好序。
  /// 追加新批次时只在尾部接排好序的新批次，不整体重排——整体重排会让正在播
  /// 的那段换掉、从头开始播。
  List<VideoItem> _recItems = [];
  List<VideoItem> _newItems = [];
  List<VideoItem> _hotItems = [];

  /// 第 55 条：搜索流模式的列表——只刷该搜索词的结果，不混进推荐流；
  /// 超半小时的长片不进（第 16 条），只留能竖滑的。
  List<VideoItem> _searchItems = [];

  /// 第 55 条：搜索流翻页——第 1 页就是搜索页已出的结果，滑到底从第 2 页开始翻。
  int _searchPage = 2;

  /// 第 55 条：是不是搜索流模式（searchQuery 非空）。
  bool get _searchMode =>
      widget.searchItems != null ||
      widget.searchQuery != null && widget.searchQuery!.isNotEmpty;

  /// “最新”标签额外的新片：eporner API order=latest 真拉的，只进最新，
  /// 不污染推荐。
  List<VideoItem> _latestExtra = [];
  bool _latestLoaded = false;

  /// 批次 E：隐藏 WebView 管线失败的源 + 原因（“这个源没搜到，为什么”）。
  final Map<String, String> _sourceSkips = {};
  ShortsTab _tab = ShortsTab.rec;
  bool _loading = true;
  bool _loadingMore = false;
  bool _noMore = false;
  late final WebViewController _feedWebController;
  late final WebSearchRunner _feedWebRunner;
  int _emptyBatches = 0;
  // 第 66 条：真预加载器——提前给后面 1–2 条建播放器并 initialize，
  // 滑过去直接用现成的播（只解析地址不算预加载，v15 的教训）。
  final _preloader = ShortsPreloader();
  // 当前是第几段 + 是不是静音：所有段共用，换段不重置。
  final ValueNotifier<int> _currentPage = ValueNotifier<int>(0);
  PageController? _pageController;
  late final ValueNotifier<bool> _muted;
  // 第 49 条：流的代际——_load/_refresh 换一批就 +1，正在飞的 _loadMore /
  // _loadLatestExtra 回来时发现代际变了就丢弃，别把旧批次追加进新流里。
  int _feedGen = 0;
  bool _refreshing = false;
  bool _proxyRefreshPending = false;

  // 批 N-5：横屏刷态——整个短视频流横过来，上下滑继续换下一条，不用先缩回竖屏。
  // 方向锁是全局的，PageView 照常垂直滑动；退出时恢复竖屏。
  bool _feedLandscape = false;

  /// 批 N-5：进横屏刷（转横屏 + 沉浸，藏顶部标签栏）。
  Future<void> _enterFeedLandscape() async {
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (!mounted) return;
    setState(() => _feedLandscape = true);
  }

  /// 批 N-5：出横屏刷，回竖屏。
  Future<void> _exitFeedLandscape() async {
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    if (!mounted) return;
    setState(() => _feedLandscape = false);
  }

  @override
  void initState() {
    super.initState();
    _feedWebController = WebViewController();
    _feedWebRunner = WebSearchRunner(_feedWebController);
    if (!_searchMode) StreamResolver.attachHiddenRunner(_feedWebRunner);
    widget.store.proxyEnabledListenable.addListener(_onProxyChanged);
    widget.store.dataSaverListenable.addListener(_onDataSaverChanged);
    _preloader.dataSaver = widget.store.dataSaver;
    ShortsPlaybackGate.playerActive.addListener(_onPlayerGateChanged);
    _muted = ValueNotifier<bool>(widget.store.shortsMuted);
    if (!widget.visible || ShortsPlaybackGate.playerActive.value) {
      _preloader.suspend();
    }
    // 第 55 条：搜索流模式不绑点栏刷新（它不在底部栏里，刷新走搜索页重搜）。
    if (!_searchMode) widget.refreshController?.bind(_refresh);
    _load();
  }

  @override
  void didUpdateWidget(ShortsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible != widget.visible) {
      if (!widget.visible || ShortsPlaybackGate.playerActive.value) {
        _preloader.suspend();
      } else {
        _preloader.resume();
        _continueNearEnd();
      }
    }
  }

  void _onPlayerGateChanged() {
    if (!widget.visible || ShortsPlaybackGate.playerActive.value) {
      _preloader.suspend();
    } else {
      _preloader.resume();
      _continueNearEnd();
    }
    if (mounted) setState(() {});
  }

  void _onDataSaverChanged() {
    // 批 M-5：省流量开关变了，预加载器跟着变（开=不预载）。
    _preloader.dataSaver = widget.store.dataSaver;
  }

  void _onProxyChanged() {
    final allowed = SearchService.networkAllowedSources(
      allSources(),
      proxyEnabled: widget.store.proxyEnabled,
    ).map((source) => source.id).toSet();
    if (_searchMode) {
      setState(
        () => _searchItems = _searchItems
            .where((item) => allowed.contains(item.source))
            .toList(),
      );
    } else {
      setState(() {
        _recItems = _recItems
            .where((item) => allowed.contains(item.source))
            .toList();
        _newItems = _newItems
            .where((item) => allowed.contains(item.source))
            .toList();
        _hotItems = _hotItems
            .where((item) => allowed.contains(item.source))
            .toList();
        _latestExtra = _latestExtra
            .where((item) => allowed.contains(item.source))
            .toList();
        if (_loading) _proxyRefreshPending = true;
      });
      unawaited(_refresh());
    }
  }

  @override
  void dispose() {
    StreamResolver.detachHiddenRunner(_feedWebRunner);
    _feedWebRunner.close();
    widget.store.proxyEnabledListenable.removeListener(_onProxyChanged);
    widget.store.dataSaverListenable.removeListener(_onDataSaverChanged);
    ShortsPlaybackGate.playerActive.removeListener(_onPlayerGateChanged);
    _preloader.dispose();
    _pageController?.dispose();
    _currentPage.dispose();
    _muted.dispose();
    super.dispose();
  }

  List<VideoItem> _itemsForTab(ShortsTab tab) {
    switch (tab) {
      case ShortsTab.rec:
        return _recItems;
      case ShortsTab.newest:
        return _newItems;
      case ShortsTab.hottest:
        return _hotItems;
    }
  }

  int _clampPos(int pos, int len) {
    if (len <= 0) return 0;
    if (pos < 0) return 0;
    if (pos >= len) return len - 1;
    return pos;
  }

  /// 第 46 条：每次打开（ShortsScreen 在 IndexedStack 里常驻，initState 只在
  /// App 启动时跑一次）轮换计数 +1，homeFeed 按它换词、换页取新一批；
  /// 位置从上次刷到的地方继续，不再每次从第 1 条开始。
  Future<void> _load() async {
    final proxyAtStart = widget.store.proxyEnabled;
    // 第 55 条：搜索流模式——直接用搜索页传过来的结果（只留能竖滑的），
    // 不轮换、不碰续播位置（推荐/最新/最热门的位置不能被搜索流污染）。
    if (_searchMode) {
      final allowed = SearchService.networkAllowedSources(
        allSources(),
        proxyEnabled: widget.store.proxyEnabled,
      ).map((s) => s.id).toSet();
      final stream = shortsSearchStream(widget.searchItems ?? const [])
          .where((v) => allowed.contains(v.source))
          .toList();
      final start = _clampPos(widget.searchStartIndex, stream.length);
      setState(() {
        _searchItems = stream;
        _loading = false;
        _currentPage.value = start;
        _pageController = PageController(initialPage: start);
      });
      if (stream.isNotEmpty) {
        // 第 66 条：真预加载——提前给后两条建播放器并 initialize，滑过去直接播。
        _preloader.precache(stream, start);
      }
      if (widget.visible && stream.length - start <= 3) {
        unawaited(_loadMore());
      }
      return;
    }
    _sourceSkips.clear();
    final rotation = widget.store.shortsRotation + 1;
    await widget.store.setShortsRotation(rotation);
    final feed = await ShortsFeed.load(widget.store, rotation: rotation);
    if (!mounted) return;
    if (proxyAtStart != widget.store.proxyEnabled) {
      unawaited(_load());
      return;
    }
    final base = rankShortsForTaste(
      feed.where(isShortForShorts).toList(),
      widget.store,
    );
    final start = _clampPos(
      widget.store.shortsPosition(ShortsTab.rec.name),
      base.length,
    );
    setState(() {
      _recItems = base;
      _newItems = sortShortsByNewest(base);
      _hotItems = sortShortsByHottest(base);
      _loading = false;
      _currentPage.value = start;
      _pageController = PageController(initialPage: start);
    });
    if (_proxyRefreshPending) {
      _proxyRefreshPending = false;
      unawaited(_refresh());
    }
    if (base.isNotEmpty) {
      // 第 66 条：真预加载——提前给后两条建播放器并 initialize，滑过去直接播。
      _preloader.precache(base, start);
    }
    if (base.length - start <= 3) unawaited(_loadMore());
  }

  /// 第 48 条：切标签——先把当前标签的位置存下来，再跳到新标签上次的位置；
  /// 各标签互不干扰。第一次进“最新”才拉 eporner 的真新片（只拉一次）。
  Future<void> _switchTab(ShortsTab tab) async {
    if (_searchMode || tab == _tab || _loading) return;
    await widget.store.setShortsPosition(_tab.name, _currentPage.value);
    if (tab == ShortsTab.newest && !_latestLoaded) {
      _latestLoaded = true;
      unawaited(_loadLatestExtra());
    }
    final items = _itemsForTab(tab);
    final start = _clampPos(
      widget.store.shortsPosition(tab.name),
      items.length,
    );
    setState(() {
      _tab = tab;
      _currentPage.value = start;
    });
    // 等这一帧按新列表建好再跳，不然页数对不上。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pageController?.jumpToPage(start);
    });
  }

  /// 第 49 条：用户主动点底部“短视频”栏（已在栏内再点）→ 换一批新的，
  /// 从第 1 条开始刷。跟 46 条分工：46 是打开 App 续播（不动位置），
  /// 49 是主动点才刷新；刷新后位置从 0 开始，之后随刷随存（下次打开接着续）。
  /// 刷不到新的（断网/源全挂）就留着上一批，不拿空白页充数。
  Future<void> _refresh() async {
    if (_searchMode) return;
    if (_loading || _refreshing) {
      _proxyRefreshPending = true;
      return;
    }
    final proxyAtStart = widget.store.proxyEnabled;
    _refreshing = true;
    final gen = ++_feedGen;
    _sourceSkips.clear();
    final rotation = widget.store.shortsRotation + 1;
    await widget.store.setShortsRotation(rotation);
    final feed = await ShortsFeed.load(widget.store, rotation: rotation);
    if (!mounted || gen != _feedGen) {
      _refreshing = false;
      return;
    }
    if (proxyAtStart != widget.store.proxyEnabled) {
      _refreshing = false;
      _proxyRefreshPending = false;
      unawaited(_refresh());
      return;
    }
    final base = rankShortsForTaste(
      feed.where(isShortForShorts).toList(),
      widget.store,
    );
    if (base.isEmpty) {
      _refreshing = false;
      if (_proxyRefreshPending) {
        _proxyRefreshPending = false;
        unawaited(_refresh());
        return;
      }
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('没刷到新的，还是上一批，检查网络后重试')));
      return;
    }
    // 第 66 条：流换了一批，旧的预加载全废（旧地址别留着）。
    _preloader.reset();
    setState(() {
      _recItems = base;
      _newItems = sortShortsByNewest(base);
      _hotItems = sortShortsByHottest(base);
      _latestExtra = [];
      _latestLoaded = false;
      _noMore = false;
      _emptyBatches = 0;
      _loadingMore = false;
      _currentPage.value = 0;
    });
    // 位置从 0 开始存，免得下次打开跳回旧位置；当前标签不变（在“最新”里点
    // 刷新就刷最新的），只把 eporner 新片重新拉一份。
    unawaited(widget.store.setShortsPosition(_tab.name, 0));
    if (_tab == ShortsTab.newest) {
      _latestLoaded = true;
      unawaited(_loadLatestExtra());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pageController?.jumpToPage(0);
    });
    _refreshing = false;
    if (_proxyRefreshPending) {
      _proxyRefreshPending = false;
      unawaited(_refresh());
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已换一批新的'), duration: Duration(seconds: 1)),
    );
    // 第 66 条：新流从第 1 条开始，真预加载后两条。
    _preloader.precache(base, 0);
    if (base.length <= 3) unawaited(_loadMore());
  }

  /// 第 48 条：“最新”标签的真新片：eporner API order=latest。
  /// 追加时只接排好序的新批次，不整体重排（正在播的那段不能换掉）。
  Future<void> _loadLatestExtra() async {
    final gen = _feedGen;
    try {
      final feed = await ShortsFeed.next(widget.store);
      if (!mounted || gen != _feedGen) return;
      final fresh = sortShortsByNewest(feed.where(isShortForShorts).toList());
      if (fresh.isEmpty) return;
      final seen = <String>{
        ..._recItems.map((v) => v.id),
        ..._latestExtra.map((v) => v.id),
      };
      final deduped = fresh.where((v) => seen.add(v.id)).toList();
      if (deduped.isEmpty) return;
      setState(() {
        _latestExtra = [..._latestExtra, ...deduped];
        _newItems = [..._newItems, ...sortShortsByNewest(deduped)];
      });
    } catch (_) {}
  }

  /// 沿每源自己的短视频分页续取，空源由其他源补给。
  /// 连续 3 批都没新短片才认到底；加载中不重复触发。
  /// 追加的批次内部各自排好序接在尾部，不整体重排正在播的列表。
  Future<void> _loadMore() async {
    if (_loadingMore || _noMore) return;
    // 第 55 条：搜索流滑到底——按同一个搜索词翻页（走已启用源、中文映射；
    // WebView 搜索入口从搜索页带过来，niacg/lianzu11/hanime 才能接着翻），
    // 追加的还是该搜索词的结果，不混推荐流。
    final query = widget.searchQuery?.trim() ?? '';
    final searching = _searchMode && query.isNotEmpty;
    setState(() => _loadingMore = true);
    final gen = _feedGen;
    try {
      final more = searching
          ? await (widget.searchPageLoader?.call(query, _searchPage) ??
                SearchService(
                  sources: shortVideoSources(),
                  disabledSources: widget.store.disabledSources,
                  webSearch: widget.webSearch,
                ).searchPage(
                  query,
                  _searchPage,
                  proxyEnabled: widget.store.proxyEnabled,
                  domesticQuotaPercent: widget.store.domesticQuotaPercent,
                  foreignQuotaPercent: widget.store.foreignQuotaPercent,
                  rule34ForeignSharePercent:
                      widget.store.rule34ForeignSharePercent,
                  applyFeedQuotas: false,
                ))
          : await ShortsFeed.next(widget.store);
      // 第 49 条：等回来的路上流被刷新换过一批了，旧批次直接丢，别追加进新流。
      if (!mounted || gen != _feedGen) {
        return;
      }
      if (searching) _searchPage++;
      final seen = <String>{
        ..._recItems.map((v) => v.id),
        ..._latestExtra.map((v) => v.id),
        if (_searchMode) ..._searchItems.map((v) => v.id),
      };
      final fresh = more
          .where((item) => isShortForShorts(item) && seen.add(item.id))
          .toList();
      setState(() {
        _loadingMore = false;
        if (fresh.isEmpty) {
          _emptyBatches++;
          if (_emptyBatches >= 3) _noMore = true;
        } else {
          _emptyBatches = 0;
          if (_searchMode) {
            _searchItems = [..._searchItems, ...fresh];
          } else {
            _recItems = [..._recItems, ...fresh];
            _newItems = [..._newItems, ...sortShortsByNewest(fresh)];
            _hotItems = [..._hotItems, ...sortShortsByHottest(fresh)];
          }
        }
      });
    } catch (_) {
      if (!mounted || gen != _feedGen) return;
      setState(() {
        _loadingMore = false;
        _emptyBatches++;
        if (_emptyBatches >= 3) _noMore = true;
      });
    }
    if (mounted && gen == _feedGen) {
      _preloader.precache(
        _searchMode ? _searchItems : _itemsForTab(_tab),
        _currentPage.value,
      );
    }
    // An empty filtered page must not require a swipe event to try the next.
    if (mounted && gen == _feedGen) _continueNearEnd();
  }

  void _continueNearEnd() {
    if (mounted &&
        widget.visible &&
        !ShortsPlaybackGate.playerActive.value &&
        !_loading &&
        !_loadingMore &&
        !_noMore &&
        (_searchMode ? _searchItems : _itemsForTab(_tab)).length -
                _currentPage.value <=
            3) {
      unawaited(_loadMore());
    }
  }

  void _retryMore() {
    setState(() {
      _noMore = false;
      _emptyBatches = 0;
    });
    unawaited(_loadMore());
  }

  @override
  Widget build(BuildContext context) =>
      Material(color: Colors.black, child: _buildContent(context));

  // Home/search open this screen as a route, while the bottom tab provides its
  // own Scaffold. Both entrances need Material for the player menus/buttons.
  Widget _buildContent(BuildContext context) {
    if (_loading) {
      return Stack(
        children: [
          const Center(
            child: CircularProgressIndicator(color: Colors.pinkAccent),
          ),
          if (!_searchMode)
            Offstage(
              offstage: true,
              child: SizedBox(
                width: 1,
                height: 1,
                child: WebViewWidget(controller: _feedWebController),
              ),
            ),
        ],
      );
    }
    final items = _searchMode ? _searchItems : _itemsForTab(_tab);
    if (items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('暂未加载到短视频', style: TextStyle(color: Colors.white70)),
            if (_loadingMore)
              const CircularProgressIndicator(strokeWidth: 2)
            else
              TextButton(
                onPressed: _searchMode ? _retryMore : _refresh,
                child: const Text('重试加载'),
              ),
          ],
        ),
      );
    }
    return Stack(
      children: [
        if (!_searchMode)
          Offstage(
            offstage: true,
            child: SizedBox(
              width: 1,
              height: 1,
              child: WebViewWidget(controller: _feedWebController),
            ),
          ),
        PageView.builder(
          controller: _pageController,
          scrollDirection: Axis.vertical,
          itemCount: items.length,
          onPageChanged: (i) {
            _currentPage.value = i;
            // 第 46 条：位置随刷随存，退出重进从这里继续。
            // 第 55 条：搜索流不存位置（它不是推荐/最新/最热门任一标签，
            // 退出搜索流再进还是从搜索页点进来，不续播）。
            if (!_searchMode) {
              unawaited(widget.store.setShortsPosition(_tab.name, i));
            }
            // 第 66 条：滑到第 i 段，真预加载第 i+1、i+2 段的播放器
            // （建好并 initialize，滑过去直接播，不用等）。
            _preloader.precache(items, i);
            // 快滑到底了，提前加载下一批。
            if (i >= items.length - 3) unawaited(_loadMore());
          },
          itemBuilder: (_, i) => _ShortPage(
            key: ValueKey(items[i].id),
            item: items[i],
            index: i,
            total: items.length,
            store: widget.store,
            tabVisible:
                widget.visible && !ShortsPlaybackGate.playerActive.value,
            currentPage: _currentPage,
            muted: _muted,
            preloader: _preloader,
            // 批 N-5：横屏刷态下放给条目（药丸进横屏刷、横屏态下药丸隐藏）。
            feedLandscape: _feedLandscape,
            onEnterFeedLandscape: _enterFeedLandscape,
            onNext: () {
              final next = _currentPage.value + 1;
              if (next >= items.length) {
                unawaited(_loadMore());
                return;
              }
              if (next < items.length) {
                _pageController?.animateToPage(
                  next,
                  duration: const Duration(milliseconds: 250),
                  curve: Curves.easeOut,
                );
              }
            },
          ),
        ),
        if (_loadingMore || _noMore)
          Positioned(
            bottom: 8,
            left: 12,
            child: SafeArea(
              child: _loadingMore
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : TextButton(
                      onPressed: _retryMore,
                      child: const Text('重试加载'),
                    ),
            ),
          ),
        // 批 N-5：横屏刷的退出按钮（右上角，和 _webLandscape 的退出按钮同款）。
        if (_feedLandscape)
          Positioned(
            top: 12,
            right: 12,
            child: Material(
              color: Colors.transparent,
              child: IconButton(
                key: const ValueKey('feed-landscape-exit'),
                icon: const Icon(Icons.close, color: Colors.white),
                tooltip: '退出横屏',
                onPressed: _exitFeedLandscape,
              ),
            ),
          ),
        // 第 48 条：顶上三个标签（推荐 / 最新 / 最热门），各记各的位置。
        // 批 N-5：横屏刷时藏掉（沉浸式刷，只留右上角退出）。
        if (!_feedLandscape)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
            child: Container(
              padding: const EdgeInsets.only(top: 6, bottom: 10),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.black54, Colors.transparent],
                ),
              ),
              // 第 55 条：搜索流模式顶上是“‹ 搜索：词”，点 ‹ 回搜索结果页；
              // 正常模式是三个标签 + 右边一个小放大镜（只要图标，不要输入框、不要文字）。
              child: _searchMode
                  ? _searchHeader()
                  : Row(
                      children: [
                        Expanded(
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: ShortsTab.values.map((t) {
                              final selected = t == _tab;
                              return GestureDetector(
                                onTap: () => _switchTab(t),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 4,
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        _shortsTabLabels[t]!,
                                        style: TextStyle(
                                          color: selected
                                              ? Colors.white
                                              : Colors.white60,
                                          fontSize: selected ? 17 : 15,
                                          fontWeight: selected
                                              ? FontWeight.bold
                                              : FontWeight.normal,
                                        ),
                                      ),
                                      const SizedBox(height: 3),
                                      Container(
                                        width: 20,
                                        height: 3,
                                        decoration: BoxDecoration(
                                          color: selected
                                              ? Colors.pinkAccent
                                              : Colors.transparent,
                                          borderRadius: BorderRadius.circular(
                                            2,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                        ),
                        // 第 55 条：短视频栏顶上的搜索入口——只要一个小放大镜图标，
                        // 不要输入框、不要文字；点一下打开搜索页，搜索框在搜索页里。
                        IconButton(
                          icon: const Icon(
                            Icons.search,
                            color: Colors.white,
                            size: 22,
                          ),
                          tooltip: '搜索',
                          onPressed: () => widget.onSearchTap?.call(),
                        ),
                      ],
                    ),
            ),
          ),
        ),
      ],
    );
  }

  /// 第 55 条：搜索流顶栏——‹ 回搜索结果页 + 当前搜索词（只显示，不可编辑；
  /// 要换词回搜索页搜）。系统返回键同样回搜索结果页（路由 pop）。
  Widget _searchHeader() {
    return Row(
      children: [
        IconButton(
          icon: const Icon(Icons.chevron_left, color: Colors.white, size: 28),
          tooltip: '回搜索结果',
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        Expanded(
          child: Text(
            '搜索：${widget.searchQuery}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        const SizedBox(width: 48),
      ],
    );
  }
}

class _ShortPage extends StatefulWidget {
  final VideoItem item;
  final int index;
  final int total;
  final Store store;
  final bool tabVisible;
  final ValueNotifier<int> currentPage;
  final ValueNotifier<bool> muted;
  // 批 N-5：feed 级横屏刷态——药丸点一下进横屏刷，横屏态下药丸不再出现。
  final bool feedLandscape;
  final VoidCallback? onEnterFeedLandscape;
  // 第 66 条：真预加载器——_init 先拿它建好的播放器，滑过去直接播。
  final ShortsPreloader preloader;
  final VoidCallback? onNext;
  const _ShortPage({
    super.key,
    required this.item,
    required this.index,
    required this.total,
    required this.store,
    required this.tabVisible,
    required this.currentPage,
    required this.muted,
    required this.preloader,
    this.feedLandscape = false,
    this.onEnterFeedLandscape,
    this.onNext,
  });

  @override
  State<_ShortPage> createState() => _ShortPageState();
}

class _ShortPageState extends State<_ShortPage>
    with AutomaticKeepAliveClientMixin {
  VideoPlayerController? _controller;
  // 全屏对话框通过这个 notifier 拿当前播放器：切画质会重建播放器，
  // 对话框靠 notifier 跟着换，不会拿着旧的（已释放的）播。
  final ValueNotifier<VideoPlayerController?> _controllerNotifier =
      ValueNotifier<VideoPlayerController?>(null);
  WebViewController? _webController;
  String? _error;
  bool _webLoading = false;
  Timer? _embedPoll;
  bool _embedPolling = false;
  ResolvedStream? _capturedStream;
  int _webProgress = 0;
  bool _webFailed = false;
  // 批 K-4：网页版短视频的横屏态——_fullscreen 里没有 VideoPlayerController
  // 进不了全屏对话框时，改为整页横屏（转横屏 + 沉浸 + 藏信息层）。
  bool _webLandscape = false;
  Timer? _webDeadline;
  Timer? _nativeWatchdog;
  PlaybackFallback? _fallback;
  bool _initializing = false;
  final _preparationClock = clock.stopwatch();

  bool _liked = false;
  late VideoItem _displayItem; // 预探补全后的条目（封面/时长补上了就用补全版）
  bool _muted = true;
  double _speed = 1.0;
  List<StreamVariant> _variants = [];
  String? _variantLabel;
  String? _currentStreamUrl;

  /// 当前播放器对应的直链（批次 C 任务 8：页面销毁时把播放器还回池子，
  /// 要连 stream 一起还；切画质后这里跟着换成新档位的直链）。
  ResolvedStream? _currentStream;
  // 第 47 条：作者补过没有（只补一次，没补上不反复拉同一条）。
  bool _authorTried = false;
  bool _resolvingAuthor = false;
  bool _authorFailed = false;
  double _zoom = 1.0;
  double _scaleStartZoom = 1.0;
  // 批 O-3：横屏刷时信息层默认藏着，点一下画面唤出、再点藏起。
  bool _feedOverlaysVisible = false;
  // 第 64 条：上一次是不是当前这段——从当前变非当前时把进度存下来。
  bool _wasCurrent = false;

  // 第 64/65 条：前后各留两段保活——滑走再回来不用重建、直接接着播；
  // 提前建好的两段已经把直链解析 + 播放器初始化完了，滑过去直接播。
  // PageView.builder 没有 cacheExtent 参数（这版 Flutter 不认），
  // 所以用 AutomaticKeepAliveClientMixin 做有界保活：离当前超过两段的
  // 才放掉，放掉的那段靠 _saveProgress + 恢复进度接住。
  @override
  bool get wantKeepAlive =>
      (widget.currentPage.value - widget.index).abs() <= 2;

  bool get _isCurrent => widget.currentPage.value == widget.index;
  // 批 O-3：横屏刷时信息层是不是可见——默认藏着，点画面才唤出；
  // 非横屏刷时永远可见（沿用老逻辑）。
  bool get _feedOverlaysShown =>
      !widget.feedLandscape || _feedOverlaysVisible;
  bool get _shouldPlay =>
      widget.tabVisible && _isCurrent && !ShortsPlaybackGate.playerActive.value;

  @override
  void initState() {
    super.initState();
    _displayItem = widget.item;
    _liked = widget.store.likedIds.contains(widget.item.id);
    _muted = widget.muted.value;
    _wasCurrent = _isCurrent;
    widget.currentPage.addListener(_onPageChanged);
    widget.muted.addListener(_onMutedChanged);
    _init();
  }

  @override
  void didUpdateWidget(covariant _ShortPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 切栏（推荐 <-> 短视频）时重判播不播：短视频栏不可见时一律暂停。
    if (oldWidget.tabVisible != widget.tabVisible) _applyPlayState();
    // 批 O-3：刚进横屏刷时信息层复位为藏着。
    if (!oldWidget.feedLandscape && widget.feedLandscape) {
      _feedOverlaysVisible = false;
    }
  }

  void _onPageChanged() {
    // 第 64 条：离当前页的距离变了，重新算保不保活。
    updateKeepAlive();
    // 第 64 条：刚滑走（从当前变非当前）时把播到几秒存下来，滑回来接着播。
    final wasCurrent = _wasCurrent;
    _wasCurrent = _isCurrent;
    if (!wasCurrent && _isCurrent && _zoom != 1.0) {
      setState(() => _zoom = 1.0);
    }
    // 批 O-3：滑到下一条时横屏刷的信息层复位为藏着。
    if (!wasCurrent && _isCurrent && widget.feedLandscape && _feedOverlaysVisible) {
      setState(() => _feedOverlaysVisible = false);
    }
    if (wasCurrent && !_isCurrent) _saveProgress();
    _applyPlayState();
    // 第 47 条：轮到这一段了，没作者就去视频页补一个（只补一次）。
    if (_isCurrent) unawaited(_maybeResolveAuthor());
  }

  /// 第 64 条：把当前播到几秒存下来（视频 id → 秒数），滑回来接着播。
  /// 用已有的观看记录（recordWatch）：位置和比例都记，续播和“看完”都受益。
  /// 控制器还没初始化好、或只看了 3 秒以内，不存。
  void _saveProgress() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    final posSec = c.value.position.inSeconds;
    if (posSec <= 3) return;
    final durSec = c.value.duration.inSeconds;
    final item = durSec > 0
        ? _displayItem.copyWith(durationSec: durSec)
        : _displayItem;
    unawaited(widget.store.recordWatch(item, posSec));
  }

  /// 第 47 条：当前这段没作者时，拉视频页补一个（eporner 的作者只能这么拿：
  /// API 里没有上传者字段，embed 页里也没有，只有视频页有 vit-uploader）。
  /// 补上了头像列立刻变作者；没补上记下来，本页不再反复拉。
  Future<void> _maybeResolveAuthor() async {
    if (_authorTried || _displayItem.author.isNotEmpty || _resolvingAuthor) {
      return;
    }
    _authorTried = true;
    setState(() => _resolvingAuthor = true);
    final updated = await StreamResolver.resolveAuthor(widget.item);
    if (!mounted) return;
    setState(() {
      _resolvingAuthor = false;
      _displayItem = updated;
      if (updated.author.isEmpty) _authorFailed = true;
    });
  }

  void _onMutedChanged() {
    final m = widget.muted.value;
    if (m != _muted) setState(() => _muted = m);
    _controller?.setVolume(m ? 0 : 1);
  }

  /// 只有“短视频栏可见 + 这一段正显示”才播，其他情况暂停。
  /// PageView 会提前建下一条（_init 照常跑、直链照常解析），但没轮到它就不出声。
  void _applyPlayState() {
    if (!_shouldPlay) {
      _saveProgress();
      _fallback?.cancel();
      _nativeWatchdog?.cancel();
      _webDeadline?.cancel();
      _embedPoll?.cancel();
      _initializing = false;
      final c = _controller;
      final stream = _currentStream;
      _controller = null;
      _controllerNotifier.value = null;
      if (c != null && stream != null) {
        widget.preloader.release(widget.item, PreloadedShort(c, stream));
      }
      final web = _webController;
      _webController = null;
      if (!ShortsPlaybackGate.playerActive.value) {
        StreamResolver.resumeHiddenRunners();
      }
      if (web != null) {
        unawaited(
          web.loadRequest(Uri.parse('about:blank')).catchError((Object _) {}),
        );
      }
      if (mounted) setState(() {});
      return;
    }
    final c = _controller;
    if (c != null && c.value.isInitialized) {
      c.setVolume(_muted ? 0 : 1);
      c.play();
    } else if (!_initializing && _webController == null) {
      _init();
    }
  }

  Future<void> _toggleMute() async {
    final m = !widget.muted.value;
    widget.muted.value = m;
    await widget.store.setShortsMuted(m);
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  void dispose() {
    // 第 64 条：页面销毁前也存一次进度（滑远了被 PageView 回收时用）。
    _fallback?.cancel();
    _nativeWatchdog?.cancel();
    _webDeadline?.cancel();
    _embedPoll?.cancel();
    // 批 K-4：网页版横屏时滑走了，方向锁要还回来，不然下一条也被锁横屏。
    if (_webLandscape) {
      unawaited(
        SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]),
      );
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    if (_webController != null && !ShortsPlaybackGate.playerActive.value) {
      StreamResolver.resumeHiddenRunners();
    }
    _webController?.loadRequest(Uri.parse('about:blank'));
    _saveProgress();
    widget.currentPage.removeListener(_onPageChanged);
    widget.muted.removeListener(_onMutedChanged);
    _controllerNotifier.dispose();
    // 批次 C 任务 8：播放器还回池子（留最近 2 段，滑回来直接播），
    // 不要直接 dispose；没有直链（官方播放器在播）就直接关掉。
    final c = _controller;
    final stream = _currentStream;
    if (c != null && stream != null) {
      widget.preloader.release(widget.item, PreloadedShort(c, stream));
    } else {
      disposeVideoController(c);
    }
    super.dispose();
  }

  /// 第 66 条：先拿预加载好的播放器（已 initialize、只等接手），
  /// 滑过去直接播；没有现成的（刚进流、滑得太快、预加载失败）就现建一个，
  /// 和以前一样。预加载失败返回 null 时走官方播放器兜底。
  Future<void> _init() async {
    if (!_shouldPlay || _initializing) return;
    _initializing = true;
    _preparationClock
      ..reset()
      ..start();
    _displayItem = StreamResolver.enrich(widget.item);
    final flow = _fallback = PlaybackFallback();
    bool active(PlaybackLease lease) =>
        mounted && _shouldPlay && identical(_fallback, flow) && lease.isActive;
    Future<bool> attach(PreloadedShort? prepared, PlaybackLease lease) async {
      if (prepared == null) return false;
      final c = prepared.controller;
      var attached = false;
      var released = false;
      void release() {
        if (released || attached) return;
        released = true;
        unawaited(disposeVideoController(c));
      }

      lease.onCancel(release);
      try {
        if (!active(lease)) return false;
        final actualSec = c.value.duration.inSeconds;
        if (StreamResolver.isPreviewDuration(
          listedSec: _displayItem.durationSec,
          actualSec: actualSec,
        )) {
          return false;
        }
        await c.setVolume(_muted ? 0 : 1);
        await c.setPlaybackSpeed(_speed);
        final resume = resumeSeekSeconds(
          widget.store.watchPosition(widget.item.id),
          actualSec,
        );
        if (resume != null) await c.seekTo(Duration(seconds: resume));
        if (!active(lease)) return false;
        await c.play();
        if (!active(lease)) return false;
        setState(() {
          _controller = c;
          _controllerNotifier.value = c;
          _currentStream = prepared.stream;
          _currentStreamUrl = prepared.stream.url;
          _error = null;
        });
        attached = true;
        StreamResolver.resumeHiddenRunners();
        _startNativeWatchdog(c);
        unawaited(_loadVariants());
        return true;
      } finally {
        lease.removeOnCancel(release);
        if (!attached) release();
      }
    }

    await flow.run(
      direct: (refresh, lease) async {
        if (refresh) {
          StreamResolver.clearCacheFor(widget.item.id);
          widget.preloader.drop(widget.item.id);
        }
        final prepared = refresh
            ? await ShortsPreloader.buildCurrent(
                widget.item,
                isActive: () => active(lease),
                lease: lease,
                forceRefresh: true,
              )
            : await widget.preloader.take(widget.item, lease: lease);
        return attach(prepared, lease);
      },
      hidden: (lease) async {
        final stream = await StreamResolver.resolveViaHidden(
          widget.item,
          lease: lease,
        );
        if (stream == null || !active(lease)) return false;
        return attach(
          await ShortsPreloader.buildStream(
            stream,
            isActive: () => active(lease),
            lease: lease,
          ),
          lease,
        );
      },
      onStage: (stage) {
        if (mounted && _shouldPlay && identical(_fallback, flow)) {
          setState(() {});
        }
      },
      official: (reason) {
        if (mounted && _shouldPlay && identical(_fallback, flow)) {
          _embedOfficial(reason);
        }
      },
    );
    if (identical(_fallback, flow)) _initializing = false;
  }

  void _startNativeWatchdog(VideoPlayerController c) {
    _nativeWatchdog?.cancel();
    final start = c.value.position;
    _nativeWatchdog = Timer(const Duration(seconds: 5), () {
      if (!mounted || !_shouldPlay || !identical(_controller, c)) return;
      final value = c.value;
      if (value.hasError ||
          value.size.isEmpty ||
          (value.isPlaying && value.position <= start)) {
        _embedOfficial('原生播放器缓冲未出画面，已切换官方播放器');
      }
    });
  }

  /// 当前条目的画质档位（全屏分辨率菜单用）。
  Future<void> _loadVariants() async {
    final vs = await StreamResolver.variantsFor(_displayItem);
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

  /// 切画质档位：记下当前位置/倍速/静音，换新地址重建播放器，回到原位置继续播。
  Future<void> _switchVariant(StreamVariant v) async {
    final old = _controller;
    if (old == null || v.url == _currentStreamUrl) return;
    final pos = old.value.position;
    final wasPlaying = old.value.isPlaying;
    final playback = _fallback;
    final lease = PlaybackLease();
    bool active() =>
        mounted &&
        _shouldPlay &&
        _webController == null &&
        identical(_fallback, playback);
    _nativeWatchdog?.cancel();
    _preparationClock
      ..reset()
      ..start();
    _initializing = true;
    setState(() {
      _controller = null;
      _controllerNotifier.value = null;
    });
    unawaited(disposeVideoController(old));
    PreloadedShort? prepared;
    var attached = false;
    try {
      prepared =
          await ShortsPreloader.buildStream(
            ResolvedStream(v.url, v.headers),
            isActive: active,
            lease: lease,
          ).timeout(
            const Duration(seconds: 12),
            onTimeout: () {
              lease.cancel();
              return null;
            },
          );
      if (!active()) return;
      if (prepared == null) throw StateError('播放器初始化失败或超时');
      final c = prepared.controller;
      await c.setVolume(_muted ? 0 : 1).timeout(const Duration(seconds: 2));
      await c.setPlaybackSpeed(_speed).timeout(const Duration(seconds: 2));
      await c.seekTo(pos).timeout(const Duration(seconds: 2));
      if (!active()) return;
      if (wasPlaying) await c.play().timeout(const Duration(seconds: 2));
      if (!active()) return;
      setState(() {
        _controller = c;
        _controllerNotifier.value = c;
        _currentStreamUrl = v.url;
        _currentStream = ResolvedStream(v.url, v.headers);
        _variantLabel = v.label;
      });
      attached = true;
      _startNativeWatchdog(c);
    } catch (_) {
      if (!active()) return;
      _embedOfficial('切画质失败，用官方播放器看');
    } finally {
      lease.cancel();
      if (!attached && prepared != null) {
        unawaited(disposeVideoController(prepared.controller));
      }
      if (identical(_fallback, playback)) _initializing = false;
    }
  }

  /// 内嵌官方播放器（WebView 兜底）：源站播放页在 App 里打开，不踢出到外部浏览器。
  /// 原因写在顶部横幅，附“重试直链”按钮。
  /// 注意：短视频默认静音——WebView 里的站内播放器也按静音处理（JS 把 video 静音），
  /// 不然官方播放器那段会在后台出声。
  void _embedOfficial(String reason) {
    if (!_shouldPlay) return;
    if (!_initializing &&
        _preparationClock.elapsed >= const Duration(seconds: 20)) {
      _preparationClock
        ..reset()
        ..start();
    }
    _fallback?.cancel();
    _nativeWatchdog?.cancel();
    StreamResolver.pauseHiddenRunners();
    _webDeadline?.cancel();
    _embedPoll?.cancel();
    _capturedStream = null;
    final native = _controller;
    _controller = null;
    _controllerNotifier.value = null;
    if (native != null) unawaited(disposeVideoController(native));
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
    final embed = _displayItem.embedUrl;
    if (embed.isEmpty) {
      setState(() {
        _webFailed = true;
        _error = '$reason；没有可用的官方播放页';
      });
      return;
    }
    // 控制器先声明出来，再挂回调：回调里要调 _muteWebVideo(wc)，
    // 写成级联 (..setNavigationDelegate) 会在声明完成前引用 wc，编译不过。
    final wc = WebViewController();
    wc.setJavaScriptMode(JavaScriptMode.unrestricted);
    wc.setNavigationDelegate(
      NavigationDelegate(
        onPageStarted: (_) {
          if (mounted && identical(_webController, wc)) {
            setState(() => _webLoading = true);
          }
        },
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
            _webFailed = false;
          });
          _embedPoll?.cancel();
          _embedPoll = Timer.periodic(
            const Duration(seconds: 3),
            (_) => _pollEmbed(wc),
          );
          if (_muted) {
            await _muteWebVideo(wc);
            await Future.delayed(const Duration(seconds: 4));
            if (mounted) await _muteWebVideo(wc);
          }
          // 广告拦截 JS 注入（第 26 条）：官方播放器页里也有广告。
          // 批 Q-8：总开关关了就不注。
          final svc = AdblockService.instance;
          if (svc.isReady && svc.globalEnabled) {
            try {
              await wc.runJavaScript(svc.injectionJs);
            } catch (_) {}
          }
        },
        onWebResourceError: (error) {
          if (error.isForMainFrame == true &&
              mounted &&
              identical(_webController, wc)) {
            _webDeadline?.cancel();
            setState(() {
              _webLoading = false;
              _webFailed = true;
              _error = '官方播放器网络失败：${error.description}';
            });
          }
        },
        onNavigationRequest: (req) {
          if (AdblockService.instance.isBlockedUrl(
            req.url,
            firstPartyHost: Uri.tryParse(embed)?.host ?? '',
          )) {
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
      ),
    );
    setState(() {
      _webController = wc;
      _error = reason;
      _webLoading = true;
      _webFailed = false;
      _webProgress = 0;
    });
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
            _webFailed = true;
            _error = '官方播放器网络加载超时';
          });
        }
      },
    );
    unawaited(
      wc.loadRequest(Uri.parse(embed)).catchError((Object error) {
        if (mounted && identical(_webController, wc)) {
          setState(() {
            _webLoading = false;
            _webFailed = true;
            _error = '官方播放器网络失败：$error';
          });
        }
      }),
    );
  }

  Future<void> _pollEmbed(WebViewController web) async {
    if (!mounted ||
        !_shouldPlay ||
        _embedPolling ||
        !identical(web, _webController)) {
      return;
    }
    _embedPolling = true;
    try {
      final result = await Sniffer.sniff(
        web,
        pageUrl: _displayItem.pageUrl ?? '',
      ).timeout(const Duration(seconds: 3));
      final media = result.items
          .where(
            (media) =>
                media.downloadable &&
                const {'mp4', 'm3u8', 'webm'}.contains(media.kind),
          )
          .firstOrNull;
      if (media != null && mounted && identical(web, _webController)) {
        setState(
          () => _capturedStream = ResolvedStream(media.url, {
            'Referer': _displayItem.pageUrl ?? '',
          }),
        );
      }
    } catch (_) {
    } finally {
      _embedPolling = false;
    }
  }

  Future<void> _playCaptured() async {
    final stream = _capturedStream;
    final web = _webController;
    if (stream == null || web == null || !_shouldPlay) return;
    await web
        .runJavaScript(
          'document.querySelectorAll("video,audio").forEach(function(v){v.pause();})',
        )
        .catchError((Object _) {});
    final prepared = await ShortsPreloader.buildStream(
      stream,
      isActive: () => mounted && _shouldPlay && identical(web, _webController),
    );
    if (prepared == null) {
      if (mounted && identical(web, _webController)) {
        setState(() => _error = '原生播放未成功，继续用官方播放器');
      }
      return;
    }
    if (!mounted || !_shouldPlay || !identical(web, _webController)) {
      await disposeVideoController(prepared.controller);
      return;
    }
    _embedPoll?.cancel();
    _webDeadline?.cancel();
    setState(() {
      _controller = prepared.controller;
      _controllerNotifier.value = prepared.controller;
      _currentStream = stream;
      _currentStreamUrl = stream.url;
      _webController = null;
      _error = null;
    });
    unawaited(
      web.loadRequest(Uri.parse('about:blank')).catchError((Object _) {}),
    );
    await prepared.controller.setVolume(_muted ? 0 : 1);
    await prepared.controller.play();
    StreamResolver.resumeHiddenRunners();
    _startNativeWatchdog(prepared.controller);
  }

  /// 把 WebView 里所有 video/audio 静音（短视频默认静音的规矩，官方播放器那段也算）。
  Future<void> _muteWebVideo(WebViewController wc) async {
    try {
      await wc.runJavaScript(
        "document.querySelectorAll('video,audio').forEach(function(e){e.muted=true;e.volume=0;});",
      );
    } catch (_) {}
  }

  /// 重试直链：清掉解析缓存，关掉官方播放器，重新解析播。
  Future<void> _retryDirect() async {
    _fallback?.cancel();
    _nativeWatchdog?.cancel();
    _webDeadline?.cancel();
    _embedPoll?.cancel();
    _initializing = false;
    StreamResolver.clearCacheFor(widget.item.id);
    // 第 66 条：旧地址可能已过期/被限流，预加载里的那份也一起废掉，别再拿它播。
    widget.preloader.drop(widget.item.id);
    final web = _webController;
    _webController = null;
    if (web != null) {
      unawaited(
        web.loadRequest(Uri.parse('about:blank')).catchError((Object _) {}),
      );
    }
    _error = null;
    if (_controller != null) unawaited(disposeVideoController(_controller!));
    _controller = null;
    _currentStream = null;
    _controllerNotifier.value = null;
    setState(() {});
    await _init();
  }

  Future<void> _fullscreen() async {
    if (_controller == null && _webController == null) return;
    if (_webController != null) {
      // 批 K-4：网页版短视频没有 VideoPlayerController，进不了
      // _FullscreenShorts 对话框——之前这里直接 return，全屏按钮是死的
      // （他 13:14 的短视频截图就是这个情况）。改为整页横屏：转横屏 +
      // 沉浸，藏掉信息层，留一颗退出按钮；站内播放器自己在横屏里铺开。
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      if (!mounted) return;
      setState(() => _webLandscape = true);
      return;
    }
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (!mounted) return;
    await showDialog(
      context: context,
      barrierDismissible: true,
      builder: (_) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: _FullscreenShorts(
          controllerNotifier: _controllerNotifier,
          item: _displayItem,
          speed: _speed,
          onSpeedChanged: (v) async {
            setState(() => _speed = v);
            await _controller?.setPlaybackSpeed(v);
          },
          mutedNotifier: widget.muted,
          variants: _variants,
          variantLabel: _variantLabel,
          onVariantSelected: _switchVariant,
        ),
      ),
    );
    // 批 N-5：横屏刷态下关对话框回横屏，不回竖屏。
    if (widget.feedLandscape) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      return;
    }
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  /// 批 K-4：网页版短视频横屏的退出（和 _fullscreen 的网页分支配对）。
  Future<void> _exitWebLandscape() async {
    // 批 N-5：横屏刷态下退出单条网页横屏，回横屏不回竖屏。
    if (widget.feedLandscape) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (!mounted) return;
    setState(() => _webLandscape = false);
  }

  void _openAuthor(String author) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AuthorScreen(author: author, store: widget.store),
      ),
    );
  }

  /// 第 47 条：右侧栏作者头像 + 关注（TikTok 那样），一直显示；
  /// 有作者：头像圆圈 + 名字 + 关注，点头像进作者页。
  /// 没作者：显示来源首字母 + 来源名 + “找作者”，点一下去视频页抠发布者
  /// （eporner 的作者只能这么拿）；抠到了立刻变作者，抠不到显示“没找到”。
  Widget _authorAvatarButton() {
    final author = _displayItem.author;
    final known = author.isNotEmpty;
    final followed = known && widget.store.followedAuthors.contains(author);
    final label = known ? author : _displayItem.source;
    return Column(
      children: [
        GestureDetector(
          onTap: () async {
            if (known) {
              _openAuthor(author);
              return;
            }
            if (_resolvingAuthor) return;
            if (_authorFailed) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('这个源站没给作者信息，去详情页或源站看')),
              );
              return;
            }
            await _maybeResolveAuthor();
            if (mounted && _displayItem.author.isNotEmpty) {
              _openAuthor(_displayItem.author);
            }
          },
          child: Column(
            children: [
              CircleAvatar(
                radius: 22,
                backgroundColor: known ? Colors.pinkAccent : Colors.white24,
                // 第 58 条：真头像 > 当前这条视频的封面 > 首字母圆圈；
                // 作者未知时 avatarOrCover 是 ''，照旧画来源首字母。
                backgroundImage: _displayItem.avatarOrCover.isNotEmpty
                    ? NetworkImage(_displayItem.avatarOrCover)
                    : null,
                child: _displayItem.avatarOrCover.isEmpty
                    ? Text(
                        known
                            ? author[0].toUpperCase()
                            : label[0].toUpperCase(),
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      )
                    : null,
              ),
              const SizedBox(height: 4),
              SizedBox(
                width: 64,
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontSize: 11),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 4),
        GestureDetector(
          onTap: () async {
            if (known) {
              await widget.store.toggleFollow(author);
              if (mounted) setState(() {});
              return;
            }
            if (_resolvingAuthor || _authorFailed) return;
            await _maybeResolveAuthor();
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: followed ? Colors.white24 : Colors.pinkAccent,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              known
                  ? (followed ? '已关注' : '+ 关注')
                  : (_resolvingAuthor
                        ? '找找…'
                        : (_authorFailed ? '没找到' : '找作者')),
              style: const TextStyle(color: Colors.white, fontSize: 11),
            ),
          ),
        ),
      ],
    );
  }

  /// 批 O-3：横屏刷里的视频布局——横片用 cover 铺满全屏（和 _FullscreenShorts
  /// 同款、和放大观看一样），无黑边、无左镂空；竖片仍按比例居中。
  /// cover 之上再套现有 _zoom，双击/双指放大照常用。
  Widget _videoWidget(VideoPlayerController c) {
    if (shortsCoverFill(
      feedLandscape: widget.feedLandscape,
      aspectRatio: c.value.aspectRatio,
    )) {
      return SizedBox.expand(
        child: Transform.scale(
          scale: _zoom,
          child: FittedBox(
            fit: BoxFit.cover,
            child: SizedBox(
              width: c.value.size.width,
              height: c.value.size.height,
              child: VideoPlayer(c),
            ),
          ),
        ),
      );
    }
    return Center(
      child: Transform.scale(
        scale: _zoom,
        child: AspectRatio(
          aspectRatio: c.value.aspectRatio,
          child: VideoPlayer(c),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAliveClientMixin 要求调 super.build。
    final c = _controller;
    return Container(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            // 批 O-3：横屏刷时点一下画面唤出/藏起信息层；竖屏点画面什么都不做。
            onTap: () {
              if (widget.feedLandscape) {
                setState(
                  () => _feedOverlaysVisible = !_feedOverlaysVisible,
                );
              }
            },
            // 双击在原尺寸与 2x 放大间切换；播放由独立控制按钮管理。
            onDoubleTap: () {
              setState(() => _zoom = toggleShortsZoom(_zoom));
            },
            onScaleStart: (_) => _scaleStartZoom = _zoom,
            onScaleUpdate: (details) => setState(
              () => _zoom = clampShortsZoom(_scaleStartZoom * details.scale),
            ),
            child: _webController != null && !_webFailed
                ? Stack(
                    children: [
                      Positioned.fill(
                        child: WebViewWidget(controller: _webController!),
                      ),
                      if (_webLoading)
                        LinearProgressIndicator(
                          value: _webProgress > 0 ? _webProgress / 100 : null,
                        ),
                    ],
                  )
                : c != null && c.value.isInitialized
                ? _videoWidget(c)
                : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _error!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 15,
                            ),
                          ),
                          const SizedBox(height: 16),
                          Wrap(
                            alignment: WrapAlignment.center,
                            children: [
                              ElevatedButton(
                                onPressed: _retryDirect,
                                child: const Text('重试直链'),
                              ),
                              const SizedBox(width: 8),
                              OutlinedButton(
                                onPressed: () => _embedOfficial('已切换到源站官方播放器'),
                                child: const Text('重试官方播放器'),
                              ),
                              TextButton(
                                onPressed: () {
                                  Navigator.of(context).push(
                                    MaterialPageRoute(
                                      builder: (_) => WebSourceBrowser(
                                        title: _displayItem.title,
                                        url: _displayItem.pageUrl ?? '',
                                        sourceId: _displayItem.source,
                                        store: widget.store,
                                      ),
                                    ),
                                  );
                                },
                                child: const Text('在浏览器打开'),
                              ),
                              TextButton(
                                onPressed: widget.onNext,
                                child: const Text('下一条'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  )
                : const Center(
                    child: CircularProgressIndicator(color: Colors.pinkAccent),
                  ),
          ),
          // 批 O-3：横屏刷时这条横幅也默认藏着（点画面唤出），别压画面。
          if (_webController != null && _feedOverlaysShown)
            Positioned(
              left: 12,
              right: 12,
              top: 12,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _error ?? '正在用源站官方播放器播',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                      ),
                    ),
                    if (_webLoading) ...[
                      const SizedBox(height: 6),
                      const LinearProgressIndicator(color: Colors.pinkAccent),
                    ],
                    if (_capturedStream != null)
                      TextButton(
                        onPressed: _playCaptured,
                        child: const Text('回原生播放'),
                      ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        ElevatedButton(
                          onPressed: _retryDirect,
                          child: const Text('重试直链'),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: () {
                            final web = _webController;
                            _embedPoll?.cancel();
                            _webDeadline?.cancel();
                            if (web != null) {
                              unawaited(
                                web
                                    .loadRequest(Uri.parse('about:blank'))
                                    .catchError((Object _) {}),
                              );
                            }
                            setState(() {
                              _webController = null;
                              _error = '已关掉官方播放器，可重试直链或滑走';
                            });
                            StreamResolver.resumeHiddenRunners();
                          },
                          child: const Text('关掉官方播放器'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          // 批 O-3：横屏刷时暂停大图标也跟着信息层一起藏。
          if (c != null &&
              !c.value.isPlaying &&
              _webController == null &&
              _feedOverlaysShown)
            const Center(
              child: Icon(
                Icons.play_circle_fill,
                color: Colors.white70,
                size: 80,
              ),
            ),
          // 竖屏控制条（2026-11-09 用户反馈：竖屏也要进度条、倍速、分辨率，
          // 之前只有全屏才有）：进度条可拖、时间、倍速、分辨率菜单。
          // 只在直链原生播时显示；官方播放器（WebView）时不显示（控不了站内播放器）。
          // AnimatedBuilder 跟着播放器状态重建，时间和播放/暂停图标才实时更新。
          // 批 O-3：横屏刷时底部控制条也默认藏着（点画面唤出），别压画面。
          if (c != null &&
              c.value.isInitialized &&
              _webController == null &&
              _feedOverlaysShown)
            Positioned(
              left: 12,
              right: 12,
              bottom: 8,
              child: AnimatedBuilder(
                animation: c,
                builder: (_, _) => Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 2,
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.transparent, Colors.black87],
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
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
                              c.value.isPlaying
                                  ? Icons.pause
                                  : Icons.play_arrow,
                              color: Colors.white,
                            ),
                            onPressed: () {
                              if (c.value.isPlaying) {
                                c.pause();
                              } else {
                                c.play();
                              }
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
                          PopupMenuButton<double>(
                            tooltip: '倍速',
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              child: Text(
                                '${_speed}x',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            onSelected: (v) async {
                              setState(() => _speed = v);
                              await _controller?.setPlaybackSpeed(v);
                            },
                            itemBuilder: (_) => [0.5, 1.0, 1.25, 1.5, 2.0]
                                .map(
                                  (s) => PopupMenuItem<double>(
                                    value: s,
                                    child: Text(
                                      '${s}x${s == _speed ? ' ✓' : ''}',
                                    ),
                                  ),
                                )
                                .toList(),
                          ),
                          if (_variants.length > 1)
                            PopupMenuButton<StreamVariant>(
                              tooltip: '分辨率',
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                                child: Text(
                                  _variantLabel ?? '画质',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                              onSelected: (v) async {
                                setState(() => _variantLabel = v.label);
                                await _switchVariant(v);
                              },
                              itemBuilder: (_) => _variants
                                  .map(
                                    (v) => PopupMenuItem<StreamVariant>(
                                      value: v,
                                      child: Text(
                                        '${v.label}${v.label == _variantLabel ? ' ✓' : ''}',
                                      ),
                                    ),
                                  )
                                  .toList(),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          // 批 O-3：横屏刷时标题/作者/计数信息层默认藏着（点画面唤出）。
          if (!_webLandscape && _feedOverlaysShown)
            Positioned(
              left: 12,
              right: 70,
              bottom: 76,
              child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ShortTitle(
                  title: _displayItem.title,
                  autoTranslate:
                      widget.store.translateEnabled &&
                      _isCurrent &&
                      widget.tabVisible,
                ),
                const SizedBox(height: 6),
                // 第 42 条：作者名可点（进作者页）；没作者时显示来源名。
                GestureDetector(
                  onTap: _displayItem.author.isEmpty
                      ? null
                      : () => _openAuthor(_displayItem.author),
                  child: Text(
                    '${_displayItem.author.isEmpty ? _displayItem.source : '👤 ${_displayItem.author}'}${_displayItem.durationText.isEmpty ? ' · 时长未知' : ' · ${_displayItem.durationText}'}',
                    // 批 K-4：作者行最多 2 行截断——rule34 的作者字段是二十多
                    // 个名字的长串，不截断直接占半屏（他 13:14 原话“介绍什么鬼啊？
                    // 这么长一串”）。
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 13,
                      decoration: _displayItem.author.isEmpty
                          ? null
                          : TextDecoration.underline,
                    ),
                  ),
                ),
                Text(
                  '第 ${widget.index + 1} / ${widget.total} 条',
                  style: const TextStyle(color: Colors.white54, fontSize: 12),
                ),
              ],
            ),
          ),
          // 批 K-4：横片（16:9 这类）在竖屏里永远铺不满，出“横屏看”药丸
          // 直达横屏全屏；竖片不显示。Hentai-Park 的法子是流里只进竖片，
          // 咱们流里混了横片，只能靠横着播解决。
          // 批 N-5：药丸现在进的是横屏刷（整个流横过来、上下滑继续换条），
          // 不再是单条全屏对话框；横屏态下药丸不再出现。
          if (c != null &&
              c.value.isInitialized &&
              c.value.aspectRatio > 1.1 &&
              _webController == null &&
              !_webLandscape &&
              !widget.feedLandscape)
            Positioned(
              left: 0,
              right: 0,
              bottom: 220,
              child: Center(
                child: GestureDetector(
                  onTap:
                      widget.onEnterFeedLandscape ?? _fullscreen,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.white38),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.screen_rotation,
                          color: Colors.white,
                          size: 16,
                        ),
                        SizedBox(width: 6),
                        Text(
                          '横屏看',
                          style: TextStyle(color: Colors.white, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          // 批 K-4：网页版短视频横屏时的退出按钮（信息层已藏掉）。
          if (_webLandscape)
            Positioned(
              top: 12,
              right: 12,
              child: Material(
                color: Colors.transparent,
                child: IconButton(
                  key: const ValueKey('web-landscape-exit'),
                  icon: const Icon(Icons.close, color: Colors.white),
                  tooltip: '退出横屏',
                  onPressed: _exitWebLandscape,
                ),
              ),
            ),
          // 批 O-3：横屏刷时右侧按钮列也默认藏着（点画面唤出）。
          if (!_webLandscape && _feedOverlaysShown)
            Positioned(
              right: 12,
              bottom: 76,
              child: Column(
                children: [
                  // 第 47 条：作者头像 + 关注一直显示（没作者时显示来源 + “找作者”）。
                _authorAvatarButton(),
                const SizedBox(height: 8),
                IconButton(
                  icon: const Icon(
                    Icons.zoom_in,
                    color: Colors.white,
                    size: 30,
                  ),
                  // 批 N-4：放大镜是切换，不是单向放大——点一下 2 倍，再点一下还原。
                  tooltip: _zoom >= 1.5 ? '还原原尺寸' : '去黑边（2倍）',
                  onPressed: () => setState(() => _zoom = toggleShortsZoom(_zoom)),
                ),
                const SizedBox(height: 8),
                IconButton(
                  icon: Icon(
                    _liked ? Icons.favorite : Icons.favorite_border,
                    color: _liked ? Colors.red : Colors.white,
                    size: 30,
                  ),
                  onPressed: () async {
                    await widget.store.toggleLike(widget.item);
                    setState(() => _liked = !_liked);
                  },
                ),
                const SizedBox(height: 8),
                // 喇叭：默认静音（打开 App 不许自动出声），点一下才出声，选择持久保存。
                IconButton(
                  icon: Icon(
                    _muted ? Icons.volume_off : Icons.volume_up,
                    color: Colors.white,
                    size: 30,
                  ),
                  tooltip: _muted ? '点一下出声' : '静音',
                  onPressed: _toggleMute,
                ),
                const SizedBox(height: 8),
                IconButton(
                  icon: const Icon(
                    Icons.fullscreen,
                    color: Colors.white,
                    size: 30,
                  ),
                  onPressed: _fullscreen,
                ),
                const SizedBox(height: 8),
                // 在浏览器打开（用户 2026-11-19 定）：短视频流加一个入口，复用详情页
                // 第 52 条逻辑——点一下进这条视频的源站页；没有源站页时不显示。
                if ((widget.item.pageUrl ?? '').isNotEmpty)
                  IconButton(
                    icon: const Icon(
                      Icons.open_in_browser,
                      color: Colors.white,
                      size: 30,
                    ),
                    tooltip: '在浏览器打开源站页面',
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => WebSourceBrowser(
                            title: widget.item.title,
                            url: widget.item.pageUrl ?? '',
                            sourceId: widget.item.source,
                            store: widget.store,
                          ),
                        ),
                      );
                    },
                  ),
                const SizedBox(height: 8),
                // 下载入口（第 27 条）：短视频点一下就开始下。
                // 第 30 条：22px，跟旁边点赞/静音/全屏图标收齐，别挡画面。
                DownloadButton(item: widget.item, size: 22),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 横屏放大播：同一份播放器（切画质会重建，对话框靠 notifier 跟着换），不重新加载。
/// - 点视频区 = 暂停/继续（之前点哪里都直接退出，是点一下就回竖屏的根因）；
/// - 只有右上角 ✕ 和系统返回才退出；
/// - 底部控制条：播放/暂停、进度条（可拖）、时间、倍速、分辨率、喇叭。
/// - 是 StatefulWidget：播的状态变化就重建，之前 StatelessWidget 永远不重建，
///   画面看起来像“全是停止的”。
class _FullscreenShorts extends StatefulWidget {
  final ValueNotifier<VideoPlayerController?> controllerNotifier;
  final VideoItem item;
  final double speed;
  final ValueChanged<double> onSpeedChanged;
  final ValueNotifier<bool> mutedNotifier;
  final List<StreamVariant> variants;
  final String? variantLabel;
  final Future<void> Function(StreamVariant) onVariantSelected;
  const _FullscreenShorts({
    required this.controllerNotifier,
    required this.item,
    required this.speed,
    required this.onSpeedChanged,
    required this.mutedNotifier,
    required this.variants,
    required this.variantLabel,
    required this.onVariantSelected,
  });

  @override
  State<_FullscreenShorts> createState() => _FullscreenShortsState();
}

class _FullscreenShortsState extends State<_FullscreenShorts> {
  VideoPlayerController? _c;
  double _speed = 1.0;
  double _zoom = 1.0;
  double _scaleStartZoom = 1.0;
  String? _label;
  // 第 44 条：全屏控制条 3 秒无操作自动隐藏，点画面再出现。
  late final FullscreenControls _fsControls;

  @override
  void initState() {
    super.initState();
    _fsControls = FullscreenControls(
      onChanged: () {
        if (mounted) setState(() {});
      },
    );
    _speed = widget.speed;
    _label = widget.variantLabel;
    _c = widget.controllerNotifier.value;
    _c?.addListener(_onTick);
    widget.controllerNotifier.addListener(_onControllerChanged);
    widget.mutedNotifier.addListener(_onTick);
    // 第 44 条：进全屏控制条先出现，播的时候开始 3 秒计时。
    _fsControls.poke(isPlaying: _c?.value.isPlaying ?? false);
  }

  void _onControllerChanged() {
    _c?.removeListener(_onTick);
    _c = widget.controllerNotifier.value;
    _c?.addListener(_onTick);
    if (mounted) setState(() {});
    // 第 44 条：短视频切到下一条，全屏控制条重新计时。
    _fsControls.poke(isPlaying: _c?.value.isPlaying ?? false);
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _fsControls.dispose();
    _c?.removeListener(_onTick);
    widget.controllerNotifier.removeListener(_onControllerChanged);
    widget.mutedNotifier.removeListener(_onTick);
    super.dispose();
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    final muted = widget.mutedNotifier.value;
    return Container(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 双击视频区 = 1x/2x 缩放，单击只唤出控制条（播的时候重新计时 3 秒），
          // 退出只走右上角 ✕ 和系统返回；点画面绝不触发放大。
          GestureDetector(
            onTap: () {
              if (c == null) return;
              setState(() => _fsControls.poke(isPlaying: c.value.isPlaying));
            },
            onDoubleTap: () {
              setState(() {
                _zoom = toggleShortsZoom(_zoom);
                _fsControls.poke(isPlaying: c?.value.isPlaying ?? false);
              });
            },
            onScaleStart: (_) => _scaleStartZoom = _zoom,
            onScaleUpdate: (details) => setState(() {
              _zoom = clampShortsZoom(_scaleStartZoom * details.scale);
              _fsControls.poke(isPlaying: c?.value.isPlaying ?? false);
            }),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Container(color: Colors.black),
                if (c != null && c.value.isInitialized)
                  c.value.aspectRatio > 1.1
                      // 批 K-4：横屏全屏里横片用 cover 铺满（裁掉上下边），
                      // 不再留侧边黑条；竖片仍按比例居中。
                      ? Positioned.fill(
                          child: Transform.scale(
                            scale: _zoom,
                            child: FittedBox(
                              fit: BoxFit.cover,
                              child: SizedBox(
                                width: c.value.size.width,
                                height: c.value.size.height,
                                child: VideoPlayer(c),
                              ),
                            ),
                          ),
                        )
                      : Center(
                          child: Transform.scale(
                            scale: _zoom,
                            child: AspectRatio(
                              aspectRatio: c.value.aspectRatio,
                              child: VideoPlayer(c),
                            ),
                          ),
                        )
                else
                  const Center(
                    child: CircularProgressIndicator(color: Colors.pinkAccent),
                  ),
              ],
            ),
          ),
          if (c != null && !c.value.isPlaying)
            const Center(
              child: Icon(
                Icons.play_circle_fill,
                color: Colors.white70,
                size: 80,
              ),
            ),
          Positioned(
            left: 16,
            right: 16,
            top: 12,
            child: AnimatedOpacity(
              // 第 44 条：顶栏和底栏一起藏，3 秒无操作自动隐藏，点画面再出现。
              opacity: _fsControls.visible ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 200),
              child: IgnorePointer(
                ignoring: !_fsControls.visible,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.zoom_in, color: Colors.white),
                      // 批 N-4：同主播——放大镜是切换，点一下 2 倍，再点一下还原。
                      tooltip: _zoom >= 1.5 ? '还原原尺寸' : '去黑边（2倍）',
                      onPressed: () => setState(() => _zoom = toggleShortsZoom(_zoom)),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white),
                      tooltip: '退出全屏',
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (c != null)
            Positioned(
              left: 16,
              right: 16,
              bottom: 12,
              child: AnimatedOpacity(
                opacity: _fsControls.visible ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_fsControls.visible,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.transparent, Colors.black87],
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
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
                                c.value.isPlaying
                                    ? Icons.pause
                                    : Icons.play_arrow,
                                color: Colors.white,
                              ),
                              onPressed: () {
                                final wasPlaying = c.value.isPlaying;
                                if (wasPlaying) {
                                  c.pause();
                                } else {
                                  c.play();
                                }
                                setState(
                                  () =>
                                      _fsControls.poke(isPlaying: !wasPlaying),
                                );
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
                            IconButton(
                              icon: Icon(
                                muted ? Icons.volume_off : Icons.volume_up,
                                color: Colors.white,
                              ),
                              tooltip: muted ? '点一下出声' : '静音',
                              onPressed: () {
                                widget.mutedNotifier.value = !muted;
                                setState(
                                  () => _fsControls.poke(
                                    isPlaying: c.value.isPlaying,
                                  ),
                                );
                              },
                            ),
                            // 倍速。
                            PopupMenuButton<double>(
                              tooltip: '倍速',
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                                child: Text(
                                  '${_speed}x',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                              onSelected: (v) {
                                setState(() {
                                  _speed = v;
                                  _fsControls.poke(
                                    isPlaying: c.value.isPlaying,
                                  );
                                });
                                // ValueChanged<double> 返回 void，不能 await；
                                // 父级回调里自己会调 setPlaybackSpeed。
                                widget.onSpeedChanged(v);
                              },
                              itemBuilder: (_) => [0.5, 1.0, 1.25, 1.5, 2.0]
                                  .map(
                                    (s) => PopupMenuItem<double>(
                                      value: s,
                                      child: Text(
                                        '${s}x${s == _speed ? ' ✓' : ''}',
                                      ),
                                    ),
                                  )
                                  .toList(),
                            ),
                            // 分辨率：多档才显示，当前档标 ✓。
                            if (widget.variants.length > 1)
                              PopupMenuButton<StreamVariant>(
                                tooltip: '分辨率',
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  child: Text(
                                    _label ?? '画质',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                                onSelected: (v) async {
                                  setState(() {
                                    _label = v.label;
                                    _fsControls.poke(
                                      isPlaying: c.value.isPlaying,
                                    );
                                  });
                                  await widget.onVariantSelected(v);
                                },
                                itemBuilder: (_) => widget.variants
                                    .map(
                                      (v) => PopupMenuItem<StreamVariant>(
                                        value: v,
                                        child: Text(
                                          '${v.label}${v.label == _label ? ' ✓' : ''}',
                                        ),
                                      ),
                                    )
                                    .toList(),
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
      ),
    );
  }
}
