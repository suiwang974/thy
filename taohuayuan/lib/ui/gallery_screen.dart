import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';

import '../data/gallery_sources.dart';
import '../models/gallery_item.dart';
import '../services/external_browser.dart';
import '../services/store.dart';
import '../services/gallery_preview.dart';
import 'widgets.dart';
import 'content_categories.dart';
import 'content_translation.dart';
import 'web_source_browser.dart';

const gallerySections = <(String, GalleryCategory, String)>[
  ('最新COS', GalleryCategory.photo, 'cosplay'),
  ('最新套图', GalleryCategory.photo, ''),
  ('本本推荐', GalleryCategory.doujin, ''),
  ('最新CG', GalleryCategory.cg, ''),
];

class GalleryHomeScreen extends StatefulWidget {
  const GalleryHomeScreen({super.key, this.store, this.sources});
  final Store? store;
  final List<GallerySource>? sources;
  @override
  State<GalleryHomeScreen> createState() => _GalleryHomeScreenState();
}

class _GalleryHomeScreenState extends State<GalleryHomeScreen> {
  final Map<String, List<(GallerySource, GalleryItem)>> _items = {};
  final Set<String> _loading = {};
  final Map<String, String> _errors = {};
  final Map<String, int?> _lastPages = {};
  Store? _store;
  List<GallerySource> get _sources => widget.sources ?? allGallerySources();

  @override
  void initState() {
    super.initState();
    _store = widget.store;
    if (_store == null) {
      unawaited(
        Store.load().then((store) {
          if (mounted) setState(() => _store = store);
        }),
      );
    }
    for (final section in gallerySections) {
      unawaited(_loadSection(section));
    }
  }

  Future<void> _loadSection((String, GalleryCategory, String) section) async {
    final (title, category, query) = section;
    setState(() {
      _loading.add(title);
      _errors.remove(title);
    });
    final sources = _sources
        .where((source) => source.category == category)
        .toList();
    final rows = <(GallerySource, GalleryItem)>[];
    var allTotalsKnown = sources.isNotEmpty;
    var lastPage = 1;
    await Future.wait(
      sources.map((source) async {
        try {
          final result =
              await (query.isEmpty ? source.home() : source.search(query))
                  .timeout(const Duration(seconds: 12));
          if (result.totalPages == null) {
            allTotalsKnown = false;
          } else if (result.totalPages! > lastPage) {
            lastPage = result.totalPages!;
          }
          rows.addAll(result.items.take(12).map((item) => (source, item)));
          if (mounted && rows.isNotEmpty) {
            setState(() => _items[title] = List.of(rows));
          }
        } catch (_) {
          allTotalsKnown = false;
          /* Another source may still supply this shelf. */
        }
      }),
    );
    if (!mounted) return;
    setState(() {
      _items[title] = rows;
      _lastPages[title] = allTotalsKnown ? lastPage : null;
      _loading.remove(title);
      if (rows.isEmpty) _errors[title] = '该分区暂时不可用，请重试';
    });
  }

  @override
  Widget build(BuildContext context) => _GalleryTranslationPage(
    enabled: _store?.translateEnabled ?? false,
    onEnabledChanged: (enabled) => _store?.setTranslateEnabled(enabled),
    child: Scaffold(
      // 批 L-7（补）：透明，让 main.dart 的 AppBackground 透出来——跟
      //「我的」页同款（profile_screen.dart 第 61 条）。不透明的话图库
      // 整页就是不透明深色，他的 DS娘背景图被盖住——就是他 2026-11-29
      // 20:23 那张截图的样子。卡片自带深色底，字不受影响。
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        title: const Text('图库'),
        actions: const [TranslationControls()],
      ),
      body: RefreshIndicator(
        onRefresh: () => Future.wait(gallerySections.map(_loadSection)),
        child: ListView(
          scrollCacheExtent: ScrollCacheExtent.pixels(
            MediaQuery.sizeOf(context).height,
          ),
          key: const PageStorageKey('gallery-home-scroll'),
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            for (final section in gallerySections) ...[
              SectionTitle(
                section.$1,
                trailing: TextButton(
                  key: ValueKey('gallery-more-${section.$1}'),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => GallerySectionScreen(
                        title: section.$1,
                        category: section.$2,
                        query: section.$3,
                        sources: _sources,
                        initialItems: _items[section.$1] ?? const [],
                        initialLastPage: _lastPages[section.$1],
                        store: _store,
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
              ),
              if ((_items[section.$1] ?? []).isEmpty)
                SizedBox(
                  height: 72,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: _loading.contains(section.$1)
                          ? const LinearProgressIndicator()
                          : Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    _errors[section.$1] ?? '暂无图集',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                TextButton(
                                  onPressed: () => _loadSection(section),
                                  child: const Text('重试'),
                                ),
                              ],
                            ),
                    ),
                  ),
                )
              else
                SizedBox(
                  height: ContentCardLayout.galleryHeight(
                    context,
                    ContentCardLayout.galleryWidth(
                      MediaQuery.sizeOf(context).width,
                    ),
                  ),
                  child: ListView.builder(
                    scrollCacheExtent: ScrollCacheExtent.pixels(
                      MediaQuery.sizeOf(context).width,
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: ContentCardLayout.inset,
                    ),
                    scrollDirection: Axis.horizontal,
                    itemCount: _items[section.$1]!.length,
                    itemBuilder: (context, index) {
                      final (source, item) = _items[section.$1]![index];
                      return SizedBox(
                        width:
                            ContentCardLayout.galleryWidth(
                              MediaQuery.sizeOf(context).width,
                            ) +
                            ContentCardLayout.gap,
                        child: Padding(
                          padding: const EdgeInsets.only(
                            right: ContentCardLayout.gap,
                          ),
                          child: GalleryCard(
                            item: item,
                            source: source,
                            store: _store,
                            onTap: () => _openOriginal(
                              context,
                              source,
                              item,
                              store: _store,
                            ),
                            onLongPress: () => _showGalleryItemMenu(
                              context,
                              item,
                              store: _store,
                              onSearchAuthor: item.author.isEmpty
                                  ? null
                                  : () => _openGalleryAuthor(
                                      context,
                                      source,
                                      item,
                                      store: _store,
                                    ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
            ],
            const SizedBox(height: 20),
          ],
        ),
      ),
    ),
  );
}

class GallerySectionScreen extends StatefulWidget {
  const GallerySectionScreen({
    super.key,
    required this.title,
    required this.category,
    this.query = '',
    this.initialItems = const [],
    this.initialLastPage,
    this.sources,
    this.store,
  });
  final String title;
  final GalleryCategory category;
  final String query;
  final List<(GallerySource, GalleryItem)> initialItems;
  final int? initialLastPage;
  final List<GallerySource>? sources;
  final Store? store;
  @override
  State<GallerySectionScreen> createState() => _GallerySectionScreenState();
}

class _GallerySectionScreenState extends State<GallerySectionScreen> {
  late List<(GallerySource, GalleryItem)> _items;

  /// 批 J-7：本本列表的下拉是选网址源，不是视频那 7 个类别——两个系统
  /// 不许共用一个。'全部源' = 本分区的全部源。
  static const _allSourcesLabel = '全部源';
  String _sourceName = _allSourcesLabel;
  String _sort = '最新';
  int _page = 1;
  int _generation = 0;
  bool _loading = false;
  bool _hasNext = false;
  int? _lastPage;
  String? _error;

  /// 本分区的源（按分区类别过滤，与视频源互不串）。
  List<GallerySource> get _sectionSources =>
      (widget.sources ?? allGallerySources())
          .where((source) => source.category == widget.category)
          .toList();

  List<String> get _sourceOptions => [
    _allSourcesLabel,
    for (final source in _sectionSources) source.name,
  ];

  @override
  void initState() {
    super.initState();
    _items = List.of(widget.initialItems);
    _lastPage = widget.initialLastPage;
    if (_items.isEmpty) {
      unawaited(_load());
    } else {
      _hasNext = true;
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    final sources = _sectionSources.where(
      (source) =>
          _sourceName == _allSourcesLabel || source.name == _sourceName,
    );
    final rows = <(GallerySource, GalleryItem)>[];
    var hasNext = false;
    var allTotalsKnown = sources.isNotEmpty;
    var lastPage = 1;
    await Future.wait(
      sources.map((source) async {
        try {
          final result =
              await (widget.query.isEmpty
                      ? source.home(page: _page)
                      : source.search(widget.query, page: _page))
                  .timeout(const Duration(seconds: 12));
          hasNext = hasNext || result.hasNext;
          if (result.totalPages == null) {
            allTotalsKnown = false;
          } else if (result.totalPages! > lastPage) {
            lastPage = result.totalPages!;
          }
          rows.addAll(result.items.map((item) => (source, item)));
          // 批 K-2：逐源增量上屏——哪个源先回来就先出卡片，不等最慢的源
          // （COS/美图/套图慢，就是 Future.wait 在等最慢的那个源）。
          if (mounted && generation == _generation && rows.isNotEmpty) {
            setState(() => _items = List.of(rows));
          }
        } catch (_) {
          allTotalsKnown = false;
          /* Surface one clear section error after all sources fail. */
        }
      }),
    );
    if (!mounted || generation != _generation) return;
    setState(() {
      _items = rows;
      _hasNext = hasNext;
      _lastPage = allTotalsKnown ? lastPage : null;
      _loading = false;
      if (rows.isEmpty) _error = '该页暂无内容，请重试或切换网址源';
    });
  }

  @override
  Widget build(BuildContext context) {
    final rows = List<(GallerySource, GalleryItem)>.of(_items);
    if (_sort == '标题') rows.sort((a, b) => a.$2.title.compareTo(b.$2.title));
    if (_sort == '页数') {
      rows.sort((a, b) => b.$2.pageCount.compareTo(a.$2.pageCount));
    }
    return _GalleryTranslationPage(
      enabled: widget.store?.translateEnabled,
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.title),
          actions: const [TranslationControls()],
        ),
        body: CustomScrollView(
          scrollCacheExtent: ScrollCacheExtent.pixels(
            MediaQuery.sizeOf(context).height,
          ),
          key: const PageStorageKey('gallery-section-scroll'),
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    Expanded(
                      child: CompactDropdown(
                        key: const ValueKey('gallery-source-filter'),
                        label: '网址源',
                        value: _sourceName,
                        options: _sourceOptions,
                        onChanged: (value) {
                          setState(() {
                            _sourceName = value;
                            _page = 1;
                            _lastPage = null;
                          });
                          _load();
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: CompactDropdown(
                        key: const ValueKey('gallery-sort-filter'),
                        label: '排序',
                        value: _sort,
                        options: const ['最新', '标题', '页数'],
                        onChanged: (value) => setState(() => _sort = value),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (_loading)
              const SliverToBoxAdapter(child: LinearProgressIndicator()),
            if (_error != null)
              SliverToBoxAdapter(
                child: Column(
                  children: [
                    Text(_error!),
                    TextButton(onPressed: _load, child: const Text('重试')),
                  ],
                ),
              ),
            SliverPadding(
              padding: const EdgeInsets.all(ContentCardLayout.inset),
              sliver: SliverGrid.builder(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: ContentCardLayout.galleryColumns(
                    MediaQuery.sizeOf(context).width,
                  ),
                  crossAxisSpacing: ContentCardLayout.gap,
                  mainAxisSpacing: 8,
                  mainAxisExtent: ContentCardLayout.galleryHeight(
                    context,
                    ContentCardLayout.galleryWidth(
                      MediaQuery.sizeOf(context).width,
                    ),
                  ),
                ),
                itemCount: rows.length,
                itemBuilder: (context, index) {
                  final (source, item) = rows[index];
                  return GalleryCard(
                    item: item,
                    source: source,
                    store: widget.store,
                    onTap: () => _openOriginal(
                      context,
                      source,
                      item,
                      store: widget.store,
                    ),
                    onLongPress: () => _showGalleryItemMenu(
                      context,
                      item,
                      store: widget.store,
                      onSearchAuthor: item.author.isEmpty
                          ? null
                          : () => _openGalleryAuthor(
                              context,
                              source,
                              item,
                              store: widget.store,
                            ),
                    ),
                  );
                },
              ),
            ),
            SliverToBoxAdapter(
              child: Wrap(
                alignment: WrapAlignment.center,
                children: [
                  for (
                    var page = ((_page - 1) ~/ 10) * 10 + 1;
                    page <= ((_page - 1) ~/ 10) * 10 + 10;
                    page++
                  )
                    TextButton(
                      onPressed: _loading || (page > _page && !_hasNext)
                          ? null
                          : () {
                              _page = page;
                              _load();
                            },
                      child: Text(
                        '$page',
                        style: TextStyle(
                          color: page == _page ? Colors.pinkAccent : null,
                        ),
                      ),
                    ),
                  TextButton(
                    onPressed: !_loading && _hasNext
                        ? () {
                            _page++;
                            _load();
                          }
                        : null,
                    child: const Text('下一页'),
                  ),
                  Tooltip(
                    message: _lastPage == null ? '源站未提供总页数' : '最后一页：$_lastPage',
                    child: TextButton(
                      onPressed:
                          !_loading && _lastPage != null && _page < _lastPage!
                          ? () {
                              _page = _lastPage!;
                              _load();
                            }
                          : null,
                      child: const Text('尾页'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void _openGalleryAuthor(
  BuildContext context,
  GallerySource source,
  GalleryItem item, {
  Store? store,
}) {
  Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => item.author.isEmpty
          ? GalleryDetailScreen(source: source, item: item, store: store)
          : GalleryAuthorScreen(
              source: source,
              item: item,
              store: store,
            ),
    ),
  );
}

class GalleryAuthorScreen extends StatefulWidget {
  const GalleryAuthorScreen({
    super.key,
    required this.source,
    required this.item,
    this.store,
  });
  final GallerySource source;
  final GalleryItem item;
  // 批 O-4：内置浏览器要 Store，往下传。
  final Store? store;
  @override
  State<GalleryAuthorScreen> createState() => _GalleryAuthorScreenState();
}

class _GalleryAuthorScreenState extends State<GalleryAuthorScreen> {
  late Future<GalleryResult> _result;
  @override
  void initState() {
    super.initState();
    _result = widget.source
        .search(widget.item.author)
        .timeout(const Duration(seconds: 12));
  }

  @override
  Widget build(BuildContext context) => _GalleryTranslationPage(
    child: Scaffold(
      appBar: AppBar(
        title: Text(widget.item.author),
        actions: const [TranslationControls()],
      ),
      body: CustomScrollView(
        scrollCacheExtent: ScrollCacheExtent.pixels(
          MediaQuery.sizeOf(context).height,
        ),
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TranslatedText(widget.item.title),
                  Text('作者：${widget.item.author}'),
                  TextButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => GalleryDetailScreen(
                          source: widget.source,
                          item: widget.item,
                          store: widget.store,
                        ),
                      ),
                    ),
                    child: const Text('查看此图详情'),
                  ),
                  const Text('作者相关图片'),
                ],
              ),
            ),
          ),
          FutureBuilder<GalleryResult>(
            future: _result,
            builder: (context, value) {
              if (value.connectionState == ConnectionState.waiting) {
                return const SliverToBoxAdapter(
                  child: LinearProgressIndicator(),
                );
              }
              if (value.hasError) {
                return SliverToBoxAdapter(
                  child: TextButton(
                    onPressed: () => setState(
                      () => _result = widget.source.search(widget.item.author),
                    ),
                    child: const Text('加载失败，重试'),
                  ),
                );
              }
              final items = value.data?.items ?? [];
              return SliverPadding(
                padding: const EdgeInsets.all(12),
                sliver: SliverGrid.builder(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount:
                        MediaQuery.sizeOf(context).shortestSide >= 600 ? 3 : 2,
                    crossAxisSpacing: 12,
                    mainAxisSpacing: 12,
                    childAspectRatio: 0.65,
                  ),
                  itemCount: items.length,
                  itemBuilder: (context, index) => GalleryCard(
                    item: items[index],
                    source: widget.source,
                    onTap: () => _openOriginal(
                      context,
                      widget.source,
                      items[index],
                      store: widget.store,
                    ),
                    onLongPress: () => _showGalleryItemMenu(
                      context,
                      items[index],
                      store: widget.store,
                      onSearchAuthor: items[index].author.isEmpty
                          ? null
                          : () => _openGalleryAuthor(
                              context,
                              widget.source,
                              items[index],
                              store: widget.store,
                            ),
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    ),
  );
}

/// 一个分区里的源列表。点源进画廊列表；直连不通的源显示原因，点进去也
/// 会在列表页显示同样的原因（不假装能用）。
class GallerySourceListScreen extends StatelessWidget {
  final String title;
  final List<GallerySource> sources;
  const GallerySourceListScreen({
    super.key,
    required this.title,
    required this.sources,
  });

  @override
  Widget build(BuildContext context) {
    return _GalleryTranslationPage(
      child: Scaffold(
        appBar: AppBar(
          title: Text(title),
          actions: const [TranslationControls()],
        ),
        body: ListView.separated(
          padding: const EdgeInsets.all(12),
          itemCount: sources.length,
          separatorBuilder: (_, _) => const SizedBox(height: 8),
          itemBuilder: (context, i) {
            final source = sources[i];
            return ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
                side: BorderSide(color: Colors.grey.shade300),
              ),
              title: Text(source.name),
              subtitle: Text(
                source.directCapable ? source.homepage : '该源暂时不可用',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => GalleryListScreen(source: source),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

/// 一个源的画廊列表：搜索框 + 画廊网格 + 下一页。
class GalleryListScreen extends StatefulWidget {
  final GallerySource source;
  final String initialQuery;
  // 批 O-4：内置浏览器要 Store，往下传。
  final Store? store;
  const GalleryListScreen({
    super.key,
    required this.source,
    this.initialQuery = '',
    this.store,
  });

  @override
  State<GalleryListScreen> createState() => _GalleryListScreenState();
}

class _GalleryListScreenState extends State<GalleryListScreen> {
  final _searchController = TextEditingController();
  List<GalleryItem> _items = [];
  String? _error;
  bool _loading = true;
  bool _hasNext = false;
  int _page = 1;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _query = widget.initialQuery;
    _searchController.text = _query;
    _load(reset: true);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load({bool reset = false}) async {
    if (reset) {
      setState(() {
        _loading = true;
        _error = null;
        _page = 1;
      });
    } else {
      setState(() => _loading = true);
    }
    try {
      final result = _query.isEmpty
          ? await widget.source.home(page: _page)
          : await widget.source.search(_query, page: _page);
      if (!mounted) return;
      setState(() {
        _items = reset ? result.items : [..._items, ...result.items];
        _hasNext = result.hasNext;
        _loading = false;
      });
    } on GalleryException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '加载失败：$e';
        _loading = false;
      });
    }
  }

  void _search(String query) {
    _query = query.trim();
    _load(reset: true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.source.name)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _searchController,
              decoration: InputDecoration(
                hintText: '搜索画廊…',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear),
                        onPressed: () {
                          _searchController.clear();
                          _search('');
                        },
                      ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                contentPadding: const EdgeInsets.symmetric(horizontal: 12),
              ),
              textInputAction: TextInputAction.search,
              onSubmitted: _search,
            ),
          ),
          Expanded(child: _buildBody()),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_loading && _items.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _items.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => _load(reset: true),
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return const Center(child: Text('没有找到画廊'));
    }
    return GridView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: 0.72,
      ),
      itemCount: _items.length + (_hasNext ? 1 : 0),
      itemBuilder: (context, i) {
        if (i >= _items.length) {
          return Center(
            child: _loading
                ? const CircularProgressIndicator()
                : FilledButton(
                    onPressed: () {
                      _page++;
                      _load();
                    },
                    child: const Text('下一页'),
                  ),
          );
        }
        final item = _items[i];
        return GalleryCard(
          source: widget.source,
          item: item,
          onTap: () => _openOriginal(
            context,
            widget.source,
            item,
            store: widget.store,
          ),
          onLongPress: () => _showGalleryItemMenu(
            context,
            item,
            store: widget.store,
            onSearchAuthor: item.author.isEmpty
                ? null
                : () => _search(item.author),
          ),
        );
      },
    );
  }
}

/// 批 O-4：图库浏览器动作（列表长按底部菜单 / 详情页 ⋮ / 看图页 ⋮ 共用）。
/// url 为空时没有可打开的地址；store 为空时不提供内置浏览器
///（WebSourceBrowser 必须传 Store）。
Future<void> _openGalleryUrl(
  BuildContext context,
  GalleryItem item,
  String action, {
  Store? store,
}) async {
  final url = item.url;
  if (action == 'browser') {
    if (url.isEmpty || store == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => WebSourceBrowser(
          title: item.title,
          url: url,
          sourceId: item.source,
          store: store,
        ),
      ),
    );
  } else if (action == 'external') {
    if (url.isEmpty) return;
    try {
      await openInDefaultBrowser(url);
    } on ExternalBrowserFailure catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('打不开默认浏览器：${e.message}')),
        );
      }
    }
  } else if (action == 'copy') {
    if (url.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已复制链接')));
    }
  }
}

/// 批 O-4：图库列表长按的底部菜单（照视频卡片长按菜单的样式）——
/// 在内置浏览器打开 / 用默认浏览器打开 / 复制链接；作者非空时再加
/// “搜这个作者”（保留长按搜作者的老行为）。
void _showGalleryItemMenu(
  BuildContext context,
  GalleryItem item, {
  Store? store,
  VoidCallback? onSearchAuthor,
}) {
  final url = item.url;
  // 什么都没有就别弹空菜单（没地址、没作者、没 Store 时）。
  if (url.isEmpty && onSearchAuthor == null) return;
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: const Color(0xFF1C1C22),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (url.isNotEmpty && store != null)
            ListTile(
              leading: const Icon(Icons.open_in_browser, color: Colors.white),
              title: const Text(
                '在内置浏览器打开',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () {
                Navigator.of(sheetContext).pop();
                unawaited(
                  _openGalleryUrl(context, item, 'browser', store: store),
                );
              },
            ),
          if (url.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.open_in_new, color: Colors.white),
              title: const Text(
                '用默认浏览器打开',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () {
                Navigator.of(sheetContext).pop();
                unawaited(_openGalleryUrl(context, item, 'external'));
              },
            ),
          if (url.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.link, color: Colors.white),
              title: const Text('复制链接', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.of(sheetContext).pop();
                unawaited(_openGalleryUrl(context, item, 'copy'));
              },
            ),
          if (onSearchAuthor != null)
            ListTile(
              leading: const Icon(Icons.person_search, color: Colors.white),
              title: const Text(
                '搜这个作者',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () {
                Navigator.of(sheetContext).pop();
                onSearchAuthor();
              },
            ),
        ],
      ),
    ),
  );
}

/// 批 O-4：详情页 / 看图页 AppBar ⋮ 菜单的项（和上面底部菜单同一套动作）。
List<PopupMenuEntry<String>> galleryBrowserPopupItems(
  GalleryItem item,
  Store? store,
) => [
  if (item.url.isNotEmpty && store != null)
    const PopupMenuItem(value: 'browser', child: Text('在内置浏览器打开')),
  if (item.url.isNotEmpty)
    const PopupMenuItem(value: 'external', child: Text('用默认浏览器打开')),
  if (item.url.isNotEmpty)
    const PopupMenuItem(value: 'copy', child: Text('复制链接')),
];

Future<void> _openOriginal(
  BuildContext context,
  GallerySource source,
  GalleryItem item, {
  Store? store,
}) async {
  await Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => GalleryViewerScreen(
        source: source,
        item: item,
        store: store,
        chapter: GalleryChapter(id: '_', title: '原图', count: item.pageCount),
        // 批 J-8：点进本本默认竖向下拉连续翻页，像看漫画一样。
        vertical: true,
      ),
    ),
  );
}

/// 画廊详情：封面 + 标题 + 作者/页数/语言 + 标签 + 章节列表。
class GalleryDetailScreen extends StatefulWidget {
  final GallerySource source;
  final GalleryItem item;
  // 批 O-4：内置浏览器要 Store。
  final Store? store;
  const GalleryDetailScreen({
    super.key,
    required this.source,
    required this.item,
    this.store,
  });

  @override
  State<GalleryDetailScreen> createState() => _GalleryDetailScreenState();
}

class _GalleryDetailScreenState extends State<GalleryDetailScreen> {
  GalleryDetail? _detail;
  Future<GalleryItem>? _preview;
  List<Future<String>> _thumbnails = [];
  String? _error;
  bool _loading = true;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _preview = GalleryPreview.load(widget.source, widget.item);
    });
    // The preview Future is handled by FutureBuilder after the detail fetch.
    _preview!.ignore();
    try {
      final detail = await widget.source
          .detail(widget.item.id)
          .timeout(const Duration(seconds: 12));
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loading = false;
      });
      final chapterId = detail.chapters.isEmpty
          ? '_'
          : detail.chapters.first.id;
      final pages = await widget.source
          .chapter(widget.item.id, chapterId)
          .timeout(const Duration(seconds: 12));
      if (!mounted) return;
      setState(
        () => _thumbnails = pages
            .take(8)
            .map(
              (page) => widget.source
                  .resolvePage(page)
                  .timeout(const Duration(seconds: 8)),
            )
            .toList(),
      );
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '图集暂时加载失败，请重试';
        });
      }
    }
  }

  void _read(bool vertical) {
    final item = _detail?.item ?? widget.item;
    final chapter =
        _detail?.chapters.firstOrNull ??
        GalleryChapter(id: '_', title: '原图', count: item.pageCount);
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => GalleryViewerScreen(
          source: widget.source,
          item: item,
          chapter: chapter,
          vertical: vertical,
          store: widget.store,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final item = _detail?.item ?? widget.item;
    return _GalleryTranslationPage(
      child: Scaffold(
        appBar: AppBar(
          title: const Text('图集详情'),
          // 批 O-4：详情页 ⋮ 菜单——内置浏览器 / 默认浏览器 / 复制链接。
          actions: [
            if (item.url.isNotEmpty)
              PopupMenuButton<String>(
                key: const ValueKey('gallery-detail-browser-menu'),
                icon: const Icon(Icons.more_vert),
                tooltip: '在浏览器中打开',
                itemBuilder: (_) =>
                    galleryBrowserPopupItems(item, widget.store),
                onSelected: (value) => unawaited(
                  _openGalleryUrl(
                    context,
                    item,
                    value,
                    store: widget.store,
                  ),
                ),
              ),
            const TranslationControls(),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            if (_loading) const LinearProgressIndicator(),
            AspectRatio(
              aspectRatio: 1,
              child: GestureDetector(
                // 批 J-8：点封面也默认下拉阅读，和卡片点进去一致。
                onTap: () => _read(true),
                child: FutureBuilder<GalleryItem>(
                  future: _preview,
                  builder: (context, result) {
                    if (result.hasData) {
                      return QualityImage(
                        url: result.data!.originalUrl,
                        headers: galleryImageHeaders(widget.source),
                      );
                    }
                    if (result.hasError) {
                      return Center(
                        child: TextButton(
                          onPressed: _load,
                          child: const Text('高清预览加载失败，重试'),
                        ),
                      );
                    }
                    return const Center(child: CircularProgressIndicator());
                  },
                ),
              ),
            ),
            if (_thumbnails.isNotEmpty)
              SizedBox(
                height: 76,
                child: ListView.builder(
                  scrollDirection: Axis.horizontal,
                  itemCount: _thumbnails.length,
                  itemBuilder: (context, index) => SizedBox(
                    width: 76,
                    child: FutureBuilder<String>(
                      future: _thumbnails[index],
                      builder: (context, result) => result.hasData
                          ? GestureDetector(
                              onTap: () => Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => GalleryViewerScreen(
                                    source: widget.source,
                                    item: item,
                                    chapter:
                                        _detail?.chapters.firstOrNull ??
                                        const GalleryChapter(
                                          id: '_',
                                          title: '原图',
                                        ),
                                    initialIndex: index,
                                    vertical: true,
                                    store: widget.store,
                                  ),
                                ),
                              ),
                              child: QualityImage(
                                url: result.data!,
                                headers: galleryImageHeaders(widget.source),
                              ),
                            )
                          : const Icon(Icons.photo),
                    ),
                  ),
                ),
              ),
            const SizedBox(height: 12),
            TranslatedText(
              item.title,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            if (item.subtitle.isNotEmpty) TranslatedText(item.subtitle),
            if (_error != null) Text(_error!),
            TextButton(
              onPressed: () => _openGalleryAuthor(
                context,
                widget.source,
                item,
                store: widget.store,
              ),
              child: Text('作者：${item.author.isEmpty ? '未知' : item.author}'),
            ),
            Text('图集编号：${item.id}'),
            Text(
              '上架日期：${item.publishedAtMs > 0 ? DateTime.fromMillisecondsSinceEpoch(item.publishedAtMs).toIso8601String().split('T').first : '未知'}',
            ),
            Text('观看数：${item.views > 0 ? item.views : '未知'}'),
            Text('喜欢数：${item.likes > 0 ? item.likes : '未知'}'),
            if (_detail?.description.isNotEmpty ?? false)
              TranslatedText(_detail!.description),
            Wrap(
              spacing: 6,
              children: [
                for (final tag in item.tags) Chip(label: TranslatedText(tag)),
              ],
            ),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed: () => _read(true),
                  child: const Text('下拉阅读'),
                ),
                OutlinedButton(
                  onPressed: () => _read(false),
                  child: const Text('分页阅读'),
                ),
                TextButton(onPressed: _load, child: const Text('刷新')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 看图页：PageView 左右滑 + InteractiveViewer 双指缩放，图片走原图直链。
/// e-hentai 的页是单图页链接，看图时 resolvePage 解析成直链。
class GalleryViewerScreen extends StatefulWidget {
  final GallerySource source;
  final GalleryItem item;
  final GalleryChapter chapter;
  final int initialIndex;
  final bool vertical;
  // 批 O-4：内置浏览器要 Store。
  final Store? store;
  const GalleryViewerScreen({
    super.key,
    required this.source,
    required this.item,
    required this.chapter,
    this.initialIndex = 0,
    this.vertical = false,
    this.store,
  });

  @override
  State<GalleryViewerScreen> createState() => _GalleryViewerScreenState();
}

class _GalleryViewerScreenState extends State<GalleryViewerScreen> {
  List<GalleryPage>? _pages;
  String? _error;
  bool _loading = true;
  final _resolved = <int, String>{};
  final _resolving = <int>{};
  late final PageController _pageController;
  int _index = 0;

  /// 批 J-8：下拉/分页可在看图页里随时切换，默认下拉。
  late bool _vertical;

  @override
  void initState() {
    super.initState();
    _vertical = widget.vertical;
    _index = widget.initialIndex;
    _pageController = PageController(initialPage: _index);
    _load();
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final detail = await widget.source
          .detail(widget.item.id)
          .timeout(const Duration(seconds: 12));
      final chapterId = widget.chapter.id == '_' && detail.chapters.isNotEmpty
          ? detail.chapters.first.id
          : widget.chapter.id;
      final pages = await widget.source
          .chapter(widget.item.id, chapterId)
          .timeout(const Duration(seconds: 12));
      if (!mounted) return;
      setState(() {
        _pages = pages;
        _loading = false;
      });
      if (pages.isNotEmpty) _resolve(_index.clamp(0, pages.length - 1));
    } on GalleryException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '加载失败：$e';
        _loading = false;
      });
    }
  }

  Future<void> _resolve(int index) async {
    final pages = _pages;
    if (pages == null || index < 0 || index >= pages.length) return;
    if (_resolved.containsKey(index) || _resolving.contains(index)) return;
    _resolving.add(index);
    try {
      final url = await widget.source.resolvePage(pages[index]);
      if (!mounted) return;
      setState(() => _resolved[index] = url);
    } catch (_) {
      if (!mounted) return;
      setState(() => _resolved[index] = pages[index].url);
    } finally {
      _resolving.remove(index);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = _pages;
    return Scaffold(
      appBar: AppBar(
        actions: [
          IconButton(
            key: const ValueKey('gallery-viewer-mode'),
            tooltip: _vertical ? '切换为分页阅读' : '切换为下拉阅读',
            icon: Icon(_vertical ? Icons.view_column : Icons.view_stream),
            onPressed: () => setState(() => _vertical = !_vertical),
          ),
          IconButton(
            tooltip: '作者与图集详情',
            icon: const Icon(Icons.person),
            onPressed: () => _openGalleryAuthor(
              context,
              widget.source,
              widget.item,
              store: widget.store,
            ),
          ),
          IconButton(
            tooltip: '图集信息',
            icon: const Icon(Icons.info_outline),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => GalleryDetailScreen(
                  source: widget.source,
                  item: widget.item,
                  store: widget.store,
                ),
              ),
            ),
          ),
          // 批 O-4：看图页 ⋮ 菜单——内置浏览器 / 默认浏览器 / 复制链接。
          if (widget.item.url.isNotEmpty)
            PopupMenuButton<String>(
              key: const ValueKey('gallery-viewer-browser-menu'),
              icon: const Icon(Icons.more_vert),
              tooltip: '在浏览器中打开',
              itemBuilder: (_) =>
                  galleryBrowserPopupItems(widget.item, widget.store),
              onSelected: (value) => unawaited(
                _openGalleryUrl(
                  context,
                  widget.item,
                  value,
                  store: widget.store,
                ),
              ),
            ),
        ],
        title: Text(
          _vertical || pages == null || pages.isEmpty
              ? widget.item.title
              : '${_index + 1} / ${pages.length}',
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_error!, textAlign: TextAlign.center),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () {
                        setState(() => _loading = true);
                        _load();
                      },
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            )
          : pages == null || pages.isEmpty
          ? const Center(child: Text('这一章没有图片'))
          : _vertical
          ? ListView.builder(
              itemCount: pages.length,
              itemBuilder: (context, i) {
                if (!_resolved.containsKey(i) && !_resolving.contains(i)) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _resolve(i);
                  });
                }
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: _pageImage(context, i, pages),
                );
              },
            )
          : PageView.builder(
              controller: _pageController,
              itemCount: pages.length,
              onPageChanged: (i) {
                setState(() => _index = i);
                _resolve(i);
                _resolve(i + 1);
              },
              itemBuilder: (context, i) => _pageImage(context, i, pages),
            ),
    );
  }

  Widget _pageImage(BuildContext context, int i, List<GalleryPage> pages) {
    final url = _resolved[i] ?? pages[i].url;
    return InteractiveViewer(
      minScale: 0.5,
      maxScale: 4,
      child: Center(
        // 批 J-6：阅读器里的图也要带本站 Referer，不然 wnacg 这类站
        // 直接拦图、点进去一片“图片加载失败”。
        child: QualityImage(
          key: ValueKey('gallery-$i-${_resolved[i] ?? url}'),
          url: url,
          headers: galleryImageHeaders(widget.source),
          fit: BoxFit.contain,
        ),
      ),
    );
  }
}

class _GalleryTranslationPage extends StatefulWidget {
  const _GalleryTranslationPage({
    required this.child,
    this.enabled,
    this.onEnabledChanged,
  });
  final Widget child;
  final bool? enabled;
  final ValueChanged<bool>? onEnabledChanged;
  @override
  State<_GalleryTranslationPage> createState() =>
      _GalleryTranslationPageState();
}

class _GalleryTranslationPageState extends State<_GalleryTranslationPage> {
  late final Future<Store> _settings = Store.load();
  @override
  Widget build(BuildContext context) => FutureBuilder<Store>(
    future: _settings,
    builder: (context, settings) => TranslationPage(
      enabled: widget.enabled ?? settings.data?.translateEnabled ?? false,
      onEnabledChanged: (enabled) {
        settings.data?.setTranslateEnabled(enabled);
        widget.onEnabledChanged?.call(enabled);
      },
      child: widget.child,
    ),
  );
}
