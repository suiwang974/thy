import 'dart:async';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../data/sources.dart';
import '../models/video_item.dart';
import '../services/recommend.dart';
import '../services/search_service.dart';
import '../services/store.dart';
import '../services/stream_resolver.dart';
import '../services/web_search.dart';
import '../services/home_sections.dart';
import '../services/shorts_feed.dart';
import 'player_screen.dart';
import 'shorts_screen.dart';
import 'gallery_screen.dart';
import 'search_screen.dart';
import 'widgets.dart';
import 'content_categories.dart';
import 'content_translation.dart';

/// 推荐页：首页。
/// - 数据全部走 8 个在线源的实时热门（没有本地目录）；
/// - 开 App 先读缓存立刻显示，后台再刷新；
/// - 猜你喜欢按推荐算法排（标签重合 + 作者加权 + 新鲜度 + 来源偏好，
///   同一作者太多降权，80% 口味 + 20% 试新），每条写明推荐理由；
/// - 关注的作者置顶：关注过的作者的新片排在前面。
class HomeScreen extends StatefulWidget {
  final Store store;
  final void Function(String author) onAuthorTap;
  final bool autoLoad;
  const HomeScreen({
    super.key,
    required this.store,
    required this.onAuthorTap,
    this.autoLoad = true,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<ScoredItem> _ranked = [];
  bool _loading = true;
  bool _refreshing = false;
  String? _error;
  late final WebViewController _webController;
  late final WebSearchRunner _webRunner;
  int _loadGeneration = 0;
  List<VideoItem> _shortItems = [];

  @override
  void initState() {
    super.initState();
    _webController = WebViewController();
    _webRunner = WebSearchRunner(_webController);
    StreamResolver.attachHiddenRunner(_webRunner);
    widget.store.proxyEnabledListenable.addListener(_onProxyChanged);
    // 批 P-4：「我的」页占比滑块松手就重拉一遍（新占比立刻生效）。
    widget.store.feedQuotasChanged.addListener(_onQuotasChanged);
    ShortsFeed.items.addListener(_onShortsChanged);
    _shortItems = ShortsFeed.items.value;
    if (widget.autoLoad) {
      unawaited(
        ShortsFeed.load(widget.store, rotation: widget.store.shortsRotation),
      );
      _load(coldStart: true);
    } else {
      _ranked = _rank(widget.store.loadFeedCache().$1);
      _shortItems = widget.store
          .loadFeedCache()
          .$1
          .where(isVerticalShort)
          .toList();
      _loading = false;
    }
  }

  void _onShortsChanged() {
    if (mounted) setState(() => _shortItems = ShortsFeed.items.value);
  }

  void _onProxyChanged() {
    final allowed = SearchService.networkAllowedSources(
      allSources(),
      proxyEnabled: widget.store.proxyEnabled,
    ).map((source) => source.id).toSet();
    setState(() {
      _ranked = _ranked
          .where((entry) => allowed.contains(entry.item.source))
          .toList();
    });
    _load(forceRefresh: true);
  }

  void _onQuotasChanged() {
    _load(forceRefresh: true);
  }

  @override
  void dispose() {
    ShortsFeed.items.removeListener(_onShortsChanged);
    StreamResolver.detachHiddenRunner(_webRunner);
    _webRunner.close();
    widget.store.proxyEnabledListenable.removeListener(_onProxyChanged);
    widget.store.feedQuotasChanged.removeListener(_onQuotasChanged);
    super.dispose();
  }

  List<ScoredItem> _rank(List<VideoItem> items) {
    return rankRecommendations(items, TasteProfile.fromStore(widget.store));
  }

  List<ScoredItem> _appendRanked(
    List<VideoItem> items, {
    bool replace = false,
  }) {
    final next = _rank(items);
    if (replace || _ranked.isEmpty) return next;
    final byId = {for (final entry in next) entry.item.id: entry};
    final retained = _ranked
        .where((entry) => byId.containsKey(entry.item.id))
        .toList();
    final seen = retained.map((entry) => entry.item.id).toSet();
    return [
      for (final entry in retained) byId[entry.item.id]!,
      ...next.where((entry) => seen.add(entry.item.id)),
    ];
  }

  Future<void> _load({bool forceRefresh = false, bool coldStart = false}) async {
    final generation = ++_loadGeneration;
    // 先读缓存：有就立刻显示，不用等网络。缓存里可能有已关掉的源的旧条目，
    // 显示前先按开关过滤掉，关掉的源一条都不许出现。
    if (!forceRefresh) {
      final (cached, _) = widget.store.loadFeedCache();
      final allowed = SearchService.networkAllowedSources(
        allSources(),
        proxyEnabled: widget.store.proxyEnabled,
      ).map((s) => s.id).toSet();
      final visible = cached
          .where(
            (v) =>
                !widget.store.disabledSources.contains(v.source) &&
                allowed.contains(v.source),
          )
          .toList();
      if (visible.isNotEmpty) {
        setState(() {
          _ranked = _rank(visible);
          _loading = false;
        });
      }
    }
    setState(() => _refreshing = true);
    // 下拉刷新要真换一批：轮换计数 +1 再取（换词、换页取新结果），
    // 不是重取同一批最热；计数存本地，下次打开接着轮。
    // 批 P-5：冷启动同样 +1——否则退出重进永远是同一批缓存
    //（2026-11-29 他真机反馈「退出两次还是这个页面」）。
    // 缓存仍先显示，首屏速度不变；新批在后台取、存缓存，下次打开即见。
    final advanceRotation = forceRefresh || coldStart;
    final rotation = advanceRotation
        ? widget.store.feedRotation + 1
        : widget.store.feedRotation;
    if (advanceRotation) {
      await widget.store.setFeedRotation(rotation);
    }
    final svc = SearchService(
      disabledSources: widget.store.disabledSources,
      webSearch: _webRunner,
    );
    var gotAny = false;
    final feed = await svc.homeFeed(
      rotation: rotation,
      // 批 P-1：一次拼 96 条（SearchService.homeFeedPageSize），不然推荐+3D区
      // 先吃光 30 条，国产/外国区经常空。
      pageSize: SearchService.homeFeedPageSize,
      // 批 M-3：首页刷新不再全量嗅探 webViewOnly 源（niacg/lianzu11/hanime），
      // 用户点进分区列表页（查看更多）时 HomeCategoryScreen 再嗅。
      includeWebViewSources: false,
      proxyEnabled: widget.store.proxyEnabled,
      domesticQuotaPercent: widget.store.domesticQuotaPercent,
      foreignQuotaPercent: widget.store.foreignQuotaPercent,
      rule34ForeignSharePercent: widget.store.rule34ForeignSharePercent,
      onSourceSkipped: (sourceId, reason) =>
          widget.store.recordSourceFailure(sourceId, reason),
      onResult: (partial) {
        if (!mounted || generation != _loadGeneration) return;
        final replace = forceRefresh && !gotAny;
        gotAny = true;
        setState(() {
          _ranked = _appendRanked(partial, replace: replace);
          _error = null;
          _loading = false;
        });
      },
      // 慢的源后台再试回来：去重后并进推荐流，重新排。
      onRetried: (completePage) {
        if (!mounted || generation != _loadGeneration || completePage.isEmpty) {
          return;
        }
        setState(() => _ranked = _appendRanked(completePage));
      },
    );
    if (!mounted || generation != _loadGeneration) return;
    if (feed.isNotEmpty) {
      await widget.store.saveFeedCache(feed);
      for (final source in feed.map((item) => item.source).toSet()) {
        await widget.store.clearSourceFailure(source);
      }
    }
    setState(() {
      _refreshing = false;
      _loading = false;
      if (!gotAny && _ranked.isEmpty) _error = '所有源都没回来，检查网络后下拉刷新再试';
    });
  }

  void _open(VideoItem item, {List<VideoItem>? playlist}) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) =>
            PlayerScreen(item: item, playlist: playlist, store: widget.store),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final playlist = _ranked
        .map((entry) => entry.item)
        .where((item) => !widget.store.disabledSources.contains(item.source))
        .toList();
    // 批 L-6：不重复开关开着时，观看历史里的 id 哪个区都不进（也不进
    // 查看更多）。关着时传空集，不过滤。开关状态存在 Store，重启还在。
    final excludeIds =
        widget.store.hideWatched ? widget.store.historyIds() : const <String>{};
    final displayed = homeDisplaySections(
      playlist,
      _shortItems,
      widget.store.disabledSources,
      excludeIds: excludeIds,
      // 批 Q-6：分区选源——每区只留选中的源（空 = 不过滤，全部）。
      onlySourcesBySection: {
        for (final title in homeSectionSources.keys)
          title: widget.store.sectionSourcesFor(title),
      },
    );
    final scored = {for (final entry in _ranked) entry.item.id: entry};
    List<ScoredItem> shelf(String title, {bool full = false}) {
      final items = full
          ? homeSectionItems(
              title,
              title == '短视频区' ? _shortItems : playlist,
              widget.store.disabledSources,
              excludeIds: excludeIds,
              onlySources: widget.store.sectionSourcesFor(title),
            )
          : displayed[title]!;
      return [
        for (final item in items)
          scored[item.id] ?? ScoredItem(item, 0, '竖屏短视频'),
      ];
    }

    return TranslationPage(
      enabled: widget.store.translateEnabled,
      onEnabledChanged: widget.store.setTranslateEnabled,
      child: RefreshIndicator(
        onRefresh: () => _load(forceRefresh: true),
        child: ListView(
          children: [
            Offstage(
              offstage: true,
              child: SizedBox(
                width: 1,
                height: 1,
                child: WebViewWidget(controller: _webController),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '桃花源',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 26,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  // 批 L-6：不重复开关——默认关，点一下开/关。
                  // 开着首页各区不再推观看历史里的条目；立刻重算分区，
                  // 不用重新拉网络。测试时大多只看几秒，先关着；
                  // 正经想看时再点开，之前扫过的就不再推了。
                  GestureDetector(
                    onTap: () async {
                      await widget.store.setHideWatched(
                        !widget.store.hideWatched,
                      );
                      if (mounted) setState(() {});
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: widget.store.hideWatched
                            ? Colors.pinkAccent.withValues(alpha: 0.2)
                            : const Color(0xFF2A2A35),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: widget.store.hideWatched
                              ? Colors.pinkAccent
                              : Colors.white24,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            widget.store.hideWatched
                                ? Icons.visibility_off
                                : Icons.visibility,
                            size: 16,
                            color: widget.store.hideWatched
                                ? Colors.pinkAccent
                                : Colors.white54,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '不重复',
                            style: TextStyle(
                              color: widget.store.hideWatched
                                  ? Colors.pinkAccent
                                  : Colors.white54,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  const TranslationControls(),
                ],
              ),
            ),
            // 搜索放推荐页顶部：点一下进搜索页。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: GestureDetector(
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => SearchScreen(store: widget.store),
                  ),
                ),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2A2A35),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Row(
                    children: [
                      Icon(Icons.search, color: Colors.white54, size: 20),
                      SizedBox(width: 8),
                      Text(
                        '搜作者名 / 足、足交、八重神子…',
                        style: TextStyle(color: Colors.white38, fontSize: 14),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // 图集入口（批次 C 任务 6）：本子 / 美图 / CG 三个分区在一个入口里，
            // 点进去再选源；放在搜索框下方，不占底栏。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: GestureDetector(
                onTap: () => Navigator.of(context).push(
                  // 批 O-4：把 Store 传进去，图库里的浏览器入口直接能用，
                  // 不用等 GalleryHomeScreen 异步 Store.load()。
                  MaterialPageRoute(
                    builder: (_) =>
                        GalleryHomeScreen(store: widget.store),
                  ),
                ),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2A2A35),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Row(
                    children: [
                      Icon(
                        Icons.photo_library,
                        color: Colors.pinkAccent,
                        size: 20,
                      ),
                      SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '图集',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text(
                              '本子 · 美图 · CG（nhentai / 绅士漫画 / 秀人网…）',
                              style: TextStyle(
                                color: Colors.white54,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.chevron_right, color: Colors.white54),
                    ],
                  ),
                ),
              ),
            ),
            if (_refreshing) const LinearProgressIndicator(),
            if (_error != null)
              Padding(padding: const EdgeInsets.all(16), child: Text(_error!)),
            for (final title in homeSectionSources.keys) ...[
              SectionTitle(
                title,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      key: ValueKey('home-more-$title'),
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => HomeCategoryScreen(
                            title: title,
                            items: shelf(title, full: true),
                            fetchPages: widget.autoLoad,
                            webSearch: _webRunner,
                            store: widget.store,
                            onOpen: (item, {playlist}) => _openSectionItem(
                              title,
                              item,
                              playlist ?? const [],
                            ),
                          ),
                        ),
                      ),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 30),
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text('查看更多…'),
                    ),
                  ],
                ),
              ),
              shelf(title).isEmpty
                  ? SizedBox(
                      height: 72,
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(_loading ? '正在加载…' : '该分区暂无内容'),
                        ),
                      ),
                    )
                  : _horizontalList(
                      shelf(title),
                      shelf(title).map((entry) => entry.item).toList(),
                      section: title,
                    ),
            ],
            // 批 N-8：主页分区之间太松垮，底留白 24 → 12。
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  void _openSectionItem(
    String section,
    VideoItem item,
    List<VideoItem> playlist,
  ) {
    if (section != '短视频区') {
      _open(item, playlist: playlist);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ShortsScreen(
          store: widget.store,
          searchItems: playlist,
          searchStartIndex: playlist.indexWhere((entry) => entry.id == item.id),
          searchQuery: '',
        ),
      ),
    );
  }

  Widget _horizontalList(
    List<ScoredItem> items,
    List<VideoItem> playlist, {
    String section = '推荐',
  }) {
    final cardWidth = ContentCardLayout.width(MediaQuery.sizeOf(context).width);
    return SizedBox(
      key: ValueKey('home-shelf-$section'),
      height: ContentCardLayout.videoHeight(context, cardWidth),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
          horizontal: ContentCardLayout.inset,
        ),
        itemCount: items.length,
        separatorBuilder: (_, _) =>
            const SizedBox(width: ContentCardLayout.gap),
        itemBuilder: (_, i) => SizedBox(
          width: cardWidth,
          child: VideoCard(
            item: items[i].item,
            reason: items[i].reason,
            store: widget.store,
            onTap: () => _openSectionItem(section, items[i].item, playlist),
          ),
        ),
      ),
    );
  }
}

class HomeCategoryScreen extends StatefulWidget {
  const HomeCategoryScreen({
    super.key,
    required this.title,
    required this.items,
    required this.store,
    required this.onOpen,
    this.fetchPages = true,
    this.webSearch,
  });
  final String title;
  final List<ScoredItem> items;
  final Store store;
  final bool fetchPages;
  final WebSearchHandler? webSearch;
  final void Function(VideoItem, {List<VideoItem>? playlist}) onOpen;

  @override
  State<HomeCategoryScreen> createState() => _HomeCategoryScreenState();
}

class _HomeCategoryScreenState extends State<HomeCategoryScreen> {
  String _category = '全部';
  String _sort = '推荐';
  int _page = 1;
  static const _pageSize = 12;
  late List<ScoredItem> _items;
  bool _fetching = false;
  bool _hasMore = true;
  String? _fetchError;
  int _remotePage = 0;
  int _fetchGeneration = 0;
  String? _queryLoadedFor;

  @override
  void initState() {
    super.initState();
    _items = List.of(widget.items);
    _hasMore = widget.fetchPages;
    if (widget.fetchPages) unawaited(_fetchNext());
  }

  Future<void> _fetchNext({bool reset = false}) async {
    if (_fetching && !reset || !widget.fetchPages) return;
    final generation = ++_fetchGeneration;
    final page = reset ? 1 : _remotePage + 1;
    setState(() {
      _fetching = true;
      _fetchError = null;
    });
    final ids = homeSectionSources[widget.title];
    // v32：列表页内选源——只从选中的源拉（空 = 不过滤，全部）。
    final selected = widget.store.sectionSourcesFor(widget.title);
    final active =
        SearchService.networkAllowedSources(
              allSources(),
              proxyEnabled: widget.store.proxyEnabled,
            )
            .where(
              (source) =>
                  !widget.store.disabledSources.contains(source.id) &&
                  (selected.isEmpty || selected.contains(source.id)) &&
                  (widget.title == '推荐' ||
                      ids == null ||
                      ids.contains(source.id)),
            )
            .toList();
    final found = <VideoItem>[];
    if (widget.title == '短视频区' && _category == '全部') {
      found.addAll(
        await ShortsFeed.load(
          widget.store,
          rotation: widget.store.shortsRotation + page - 1,
        ),
      );
    } else {
      await Future.wait(
        active.map((source) async {
          try {
            SourceResult result;
            if (source.webViewOnly) {
              final handler = widget.webSearch;
              if (handler == null) return;
              result = _category == '全部' && handler is WebSearchRunner
                  ? await handler
                        .fetchFeed(source, page: page)
                        .timeout(const Duration(seconds: 12))
                  : await handler
                        .search(
                          source,
                          _category == '全部' ? '' : _category,
                          page: page,
                        )
                        .timeout(const Duration(seconds: 12));
            } else {
              result =
                  await (_category != '全部'
                          ? source.searchPage(_category, page)
                          : _sort == '最新'
                          ? source.latest(page: page)
                          : source.home(page: page))
                      .timeout(const Duration(seconds: 8));
            }
            if (result.error != null) {
              unawaited(
                widget.store.recordSourceFailure(source.id, result.error!),
              );
            }
            found.addAll(result.items);
          } catch (_) {
            unawaited(
              widget.store.recordSourceFailure(source.id, '分类列表加载超时，请重试'),
            );
          }
        }),
      );
    }
    if (!mounted || generation != _fetchGeneration) return;
    // v32：新拉到的条也按列表页内选中的源过滤。
    final visible = homeSectionItems(
      widget.title,
      found,
      widget.store.disabledSources,
      onlySources: selected,
    );
    final seen = reset
        ? <String>{}
        : _items.map((entry) => entry.item.id).toSet();
    final additions = [
      for (final item in visible)
        if (seen.add(item.id)) ScoredItem(item, 0, item.source),
    ];
    setState(() {
      _items = reset ? additions : [..._items, ...additions];
      _remotePage = page;
      _fetching = false;
      _hasMore = visible.isNotEmpty;
      _queryLoadedFor = _category;
      if (visible.isEmpty) _fetchError = '该页暂时没有更多内容，可重试或切换类别';
      if (reset) _page = 1;
    });
  }

  Future<void> _nextPage() async {
    final known = (_filtered.length / _pageSize).ceil().clamp(1, 9999);
    if (_page < known) {
      setState(() => _page++);
      return;
    }
    await _fetchNext();
    if (!mounted) return;
    final newKnown = (_filtered.length / _pageSize).ceil().clamp(1, 9999);
    if (_page < newKnown) setState(() => _page++);
  }

  /// v32：列表页内选源——选完立刻过滤当前列表并按新选择重拉。
  /// 注意 _items 不能在这里按选择删条目：删掉的条在改回“全部”时就回不来了
  ///（_fetchNext 不跑时没人会重新补）。显示过滤只靠 _filtered，
  /// 这里只翻回第 1 页、重拉时由 _fetchNext 按新选择取数。
  void _applySourceSelection() {
    setState(() {
      _page = 1;
    });
    if (widget.fetchPages) unawaited(_fetchNext(reset: true));
  }

  /// v32：选源弹窗（从首页分区标题旁挪进来，逻辑照旧）——
  /// 推荐可选全部源，其他分区只列该分区的源；全选/全不选 = 不过滤。
  Future<void> _pickSources() async {
    final title = widget.title;
    final byId = {for (final s in allSources()) s.id: s.name};
    // 候选条目：(显示名, 源 id 集合)。推荐按名字合并重复镜像
    //（hanime1/hanimeone 同名 Hanime，只出一行）；其他分区按分区名单。
    final entries = <({String label, Set<String> ids})>[];
    if (title == '推荐') {
      final byName = <String, Set<String>>{};
      for (final s in allSources()) {
        (byName[s.name] ??= {}).add(s.id);
      }
      for (final e in byName.entries) {
        entries.add((label: e.key, ids: e.value));
      }
    } else {
      for (final id in homeSectionSources[title] ?? <String>{}) {
        entries.add((label: byId[id] ?? id, ids: {id}));
      }
    }
    final allIds = entries.expand((e) => e.ids).toSet();
    var selected = widget.store.sectionSourcesFor(title);
    if (selected.isEmpty) selected = allIds;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  '$title · 选择源',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                subtitle: Text(
                  selected.length >= allIds.length
                      ? '当前：全部源'
                      : '当前：${selected.length} 个源',
                  style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 12,
                  ),
                ),
                trailing: TextButton(
                  onPressed: () async {
                    await widget.store.setSectionSources(title, {});
                    _applySourceSelection();
                    if (sheetContext.mounted) {
                      Navigator.of(sheetContext).pop();
                    }
                  },
                  child: const Text(
                    '全部',
                    style: TextStyle(color: Colors.pinkAccent),
                  ),
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final entry in entries)
                      CheckboxListTile(
                        title: Text(
                          entry.label,
                          style: const TextStyle(color: Colors.white),
                        ),
                        value: entry.ids.every(selected.contains),
                        activeColor: Colors.pinkAccent,
                        onChanged: (checked) async {
                          final next = Set<String>.from(selected);
                          if (checked == true) {
                            next.addAll(entry.ids);
                          } else {
                            next.removeAll(entry.ids);
                          }
                          final toSave =
                              next.length >= allIds.length || next.isEmpty
                              ? <String>{}
                              : next;
                          await widget.store.setSectionSources(title, toSave);
                          setSheetState(() {
                            selected = toSave.isEmpty ? allIds : toSave;
                          });
                          _applySourceSelection();
                        },
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  List<ScoredItem> get _filtered {
    // v32：列表页内选源——显示层也按选中的源过滤（空 = 不过滤，全部），
    // 这样选完立刻见效，不用等重拉。
    final selected = widget.store.sectionSourcesFor(widget.title);
    final values = _items
        .where(
          (entry) => !widget.store.disabledSources.contains(entry.item.source),
        )
        .where(
          (entry) =>
              selected.isEmpty || selected.contains(entry.item.source),
        )
        .where(
          (entry) =>
              _category == '全部' ||
              _queryLoadedFor == _category ||
              matchesContentCategory(_category, entry.item.keywords),
        )
        .toList();
    switch (_sort) {
      case '最新':
        values.sort(
          (a, b) => b.item.publishedAtMs.compareTo(a.item.publishedAtMs),
        );
      case '最多观看':
        values.sort((a, b) => b.item.views.compareTo(a.item.views));
    }
    return values;
  }

  @override
  Widget build(BuildContext context) {
    final values = _filtered;
    // v32：列表页顶部的选源入口——选中几个源就在按钮上显示个数。
    final selectedSources = widget.store.sectionSourcesFor(widget.title);
    final pageCount = (values.length / _pageSize).ceil().clamp(1, 9999);
    final page = _page.clamp(1, pageCount);
    final visible = values
        .skip((page - 1) * _pageSize)
        .take(_pageSize)
        .toList();
    return TranslationPage(
      enabled: widget.store.translateEnabled,
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.title),
          actions: const [TranslationControls()],
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Row(
                children: [
                  Expanded(
                    child: CompactDropdown(
                      key: const ValueKey('category-filter'),
                      label: '类别',
                      value: _category,
                      options: contentCategories,
                      onChanged: (value) {
                        setState(() {
                          _category = value;
                          _page = 1;
                          _queryLoadedFor = null;
                        });
                        if (widget.fetchPages) {
                          unawaited(_fetchNext(reset: true));
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: CompactDropdown(
                      key: const ValueKey('sort-filter'),
                      label: '排序',
                      value: _sort,
                      options: const ['推荐', '最新', '最多观看'],
                      onChanged: (value) => setState(() => _sort = value),
                    ),
                  ),
                  const SizedBox(width: 8),
                  // v32：选源入口挪进列表页——点开底部弹窗选源，选完直接过滤当前列表。
                  OutlinedButton(
                    key: const ValueKey('category-pick-sources'),
                    onPressed: _pickSources,
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      backgroundColor: const Color(0xFF24242D),
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: Colors.white24),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(
                      selectedSources.isEmpty
                          ? '选源'
                          : '选源 ${selectedSources.length}',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                ],
              ),
            ),
            if (_fetching) const LinearProgressIndicator(),
            if (_fetchError != null)
              Wrap(
                children: [
                  Text(_fetchError!),
                  TextButton(
                    onPressed: _fetching ? null : () => _fetchNext(),
                    child: const Text('重试'),
                  ),
                ],
              ),
            Expanded(
              child: GridView.builder(
                padding: const EdgeInsets.all(ContentCardLayout.inset),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: ContentCardLayout.columns(
                    MediaQuery.sizeOf(context).width,
                  ),
                  crossAxisSpacing: ContentCardLayout.gap,
                  mainAxisSpacing: 8,
                  mainAxisExtent: ContentCardLayout.videoHeight(
                    context,
                    ContentCardLayout.width(MediaQuery.sizeOf(context).width),
                  ),
                ),
                itemCount: visible.length,
                itemBuilder: (context, i) => VideoCard(
                  item: visible[i].item,
                  reason: visible[i].reason,
                  store: widget.store,
                  onTap: () => widget.onOpen(
                    visible[i].item,
                    playlist: values.map((entry) => entry.item).toList(),
                  ),
                ),
              ),
            ),
            if (values.isNotEmpty)
              _CategoryPagination(
                page: page,
                pageCount: pageCount,
                onPage: (value) => setState(() => _page = value),
                hasMore: _hasMore,
                onNext: _fetching ? null : _nextPage,
              ),
          ],
        ),
      ),
    );
  }
}

class _CategoryPagination extends StatelessWidget {
  const _CategoryPagination({
    required this.page,
    required this.pageCount,
    required this.onPage,
    this.hasMore = false,
    this.onNext,
  });
  final int page;
  final int pageCount;
  final ValueChanged<int> onPage;
  final bool hasMore;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    key: const ValueKey('pagination'),
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
    child: Row(
      children: [
        for (
          var number = ((page - 1) ~/ 10) * 10 + 1;
          number <= pageCount && number <= ((page - 1) ~/ 10 + 1) * 10;
          number++
        )
          TextButton(
            onPressed: () => onPage(number),
            child: Text(
              '$number',
              style: TextStyle(
                fontWeight: number == page
                    ? FontWeight.bold
                    : FontWeight.normal,
              ),
            ),
          ),
        TextButton(
          onPressed: page < pageCount
              ? () => onPage(page + 1)
              : hasMore
              ? onNext
              : null,
          child: const Text('下一页'),
        ),
        TextButton(
          onPressed: !hasMore && page < pageCount
              ? () => onPage(pageCount)
              : null,
          child: const Text('尾页'),
        ),
      ],
    ),
  );
}
