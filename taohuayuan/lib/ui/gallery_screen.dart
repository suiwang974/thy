// 图集入口 UI：首页三区（本子 / 美图 / CG）→ 源列表 → 画廊详情 → 看图页。
// 看图：PageView 左右滑 + InteractiveViewer 双指缩放，图片走原图直链。

import 'package:flutter/material.dart';

import '../data/gallery_sources.dart';
import '../models/gallery_item.dart';
import 'widgets.dart';

/// 图集首页：三个分区，一个入口。分区卡片点进去是该分区的源列表。
class GalleryHomeScreen extends StatelessWidget {
  const GalleryHomeScreen({super.key});

  static const _sections = [
    ('本子', GalleryCategory.doujin, '同人志、漫画：nhentai、绅士漫画、禁漫天堂、E-Hentai'),
    ('美图', GalleryCategory.photo, '写真、插画：秀人网、Danbooru、Gelbooru、yande.re'),
    ('CG', GalleryCategory.cg, 'CG 图集：nhentai、Gelbooru、yande.re'),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('图集')),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          for (final (title, category, desc) in _sections)
            _SectionCard(title: title, category: category, desc: desc),
          const SizedBox(height: 8),
          const Text(
            '哔咔漫画需要账号登录，本批不接。禁漫天堂直连被拦，待隐藏 WebView 管线（批次 E）。',
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  final String title;
  final GalleryCategory category;
  final String desc;
  const _SectionCard({
    required this.title,
    required this.category,
    required this.desc,
  });

  @override
  Widget build(BuildContext context) {
    final sources = gallerySourcesByCategory(category);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  GallerySourceListScreen(title: title, sources: sources),
            ),
          );
        },
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 4),
              Text(desc, style: const TextStyle(color: Colors.grey)),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final s in sources)
                    Chip(
                      label: Text(s.name),
                      visualDensity: VisualDensity.compact,
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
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
    return Scaffold(
      appBar: AppBar(title: Text(title)),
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
            subtitle: source.directCapable
                ? Text(source.homepage)
                : Text(source.statusNote,
                    style: const TextStyle(color: Colors.orange)),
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
    );
  }
}

/// 一个源的画廊列表：搜索框 + 画廊网格 + 下一页。
class GalleryListScreen extends StatefulWidget {
  final GallerySource source;
  const GalleryListScreen({super.key, required this.source});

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
          if (!widget.source.directCapable)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Text(
                widget.source.statusNote,
                style: const TextStyle(color: Colors.orange),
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
          item: item,
          onTap: () {
            Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => GalleryDetailScreen(
                  source: widget.source,
                  item: item,
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// 画廊详情：封面 + 标题 + 作者/页数/语言 + 标签 + 章节列表。
class GalleryDetailScreen extends StatefulWidget {
  final GallerySource source;
  final GalleryItem item;
  const GalleryDetailScreen({
    super.key,
    required this.source,
    required this.item,
  });

  @override
  State<GalleryDetailScreen> createState() => _GalleryDetailScreenState();
}

class _GalleryDetailScreenState extends State<GalleryDetailScreen> {
  GalleryDetail? _detail;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final detail = await widget.source.detail(widget.item.id);
      if (!mounted) return;
      setState(() {
        _detail = detail;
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

  @override
  Widget build(BuildContext context) {
    final item = _detail?.item ?? widget.item;
    return Scaffold(
      appBar: AppBar(title: const Text('画廊详情')),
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
              : ListView(
                  padding: const EdgeInsets.all(12),
                  children: [
                    if (item.cover.isNotEmpty)
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Image.network(
                          item.cover,
                          height: 280,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => const SizedBox(
                            height: 120,
                            child: Center(child: Icon(Icons.broken_image)),
                          ),
                        ),
                      ),
                    const SizedBox(height: 12),
                    Text(item.title,
                        style: Theme.of(context).textTheme.titleLarge),
                    if (item.subtitle.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(item.subtitle,
                          style: const TextStyle(color: Colors.grey)),
                    ],
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        if (item.author.isNotEmpty)
                          Chip(label: Text('作者：${item.author}')),
                        if (item.pageCountText.isNotEmpty)
                          Chip(label: Text(item.pageCountText)),
                        if (item.language.isNotEmpty)
                          Chip(label: Text(item.language)),
                        Chip(label: Text(widget.source.name)),
                      ],
                    ),
                    if (_detail?.description.isNotEmpty ?? false) ...[
                      const SizedBox(height: 8),
                      Text(_detail!.description),
                    ],
                    if (item.tags.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final tag in item.tags)
                            Chip(
                              label: Text(tag),
                              visualDensity: VisualDensity.compact,
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 16),
                    Text('章节', style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 8),
                    for (final chapter
                        in _detail?.chapters ??
                            [GalleryChapter(
                                id: '_', title: '全部', count: item.pageCount)])
                      ListTile(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                          side: BorderSide(color: Colors.grey.shade300),
                        ),
                        title: Text(chapter.title),
                        subtitle: chapter.count > 0
                            ? Text('${chapter.count} 张')
                            : null,
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => GalleryViewerScreen(
                                source: widget.source,
                                item: item,
                                chapter: chapter,
                              ),
                            ),
                          );
                        },
                      ),
                  ],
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
  const GalleryViewerScreen({
    super.key,
    required this.source,
    required this.item,
    required this.chapter,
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

  @override
  void initState() {
    super.initState();
    _pageController = PageController();
    _load();
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final pages =
          await widget.source.chapter(widget.item.id, widget.chapter.id);
      if (!mounted) return;
      setState(() {
        _pages = pages;
        _loading = false;
      });
      if (pages.isNotEmpty) _resolve(0);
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
        title: Text(
          pages == null || pages.isEmpty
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
                  : PageView.builder(
                      controller: _pageController,
                      itemCount: pages.length,
                      onPageChanged: (i) {
                        setState(() => _index = i);
                        _resolve(i);
                        _resolve(i + 1);
                      },
                      itemBuilder: (context, i) {
                        final url = _resolved[i] ?? pages[i].url;
                        return InteractiveViewer(
                          minScale: 0.5,
                          maxScale: 4,
                          child: Center(
                            child: Image.network(
                              url,
                              fit: BoxFit.contain,
                              loadingBuilder: (context, child, progress) {
                                if (progress == null) return child;
                                return const Center(
                                    child: CircularProgressIndicator());
                              },
                              errorBuilder: (_, _, _) => const Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.broken_image, size: 48),
                                  SizedBox(height: 8),
                                  Text('图片加载失败'),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
    );
  }
}
