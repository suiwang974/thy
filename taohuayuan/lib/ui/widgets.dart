import 'dart:async';
import 'dart:io';

import '../data/gallery_sources.dart';
import '../services/gallery_preview.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/gallery_item.dart';
import '../models/video_item.dart';
import '../services/cover_disk_cache.dart';
import '../services/external_browser.dart';
import '../services/store.dart';
import 'content_categories.dart';
import 'download_button.dart';
import 'content_translation.dart';
import 'web_source_browser.dart';

/// 视频卡片角标（niacg 的方括号小标签样式，如 [中字] / [1080p]）。
/// 纯函数，供单元测试直接验：有数据就出角标，没有就不编——
/// VideoItem 没有文件大小字段，永远不显示大小；没有宽高字段，
/// 竖屏角标出不来（不编）。规则：
/// - 分辨率有就出 [1080p] 这类（原样用 resolution 字段）；
/// - 标题/关键词含“中字/中文字幕/汉化”才出 [中字]。
List<String> videoCardBadges(VideoItem item) {
  final badges = <String>[];
  if (item.resolution.isNotEmpty) {
    badges.add('[${item.resolution}]');
  }
  final haystack = '${item.title} ${item.keywords.join(' ')}';
  if (haystack.contains('中字') ||
      haystack.contains('中文字幕') ||
      haystack.contains('汉化')) {
    badges.add('[中字]');
  }
  return badges;
}

/// 图集卡片角标：页数/图片数有就显示，没有就不编。
List<String> galleryCardBadges(GalleryItem item) {
  final badges = <String>[];
  if (item.pageCount > 0) badges.add('[${item.pageCount}页]');
  if (item.language.isNotEmpty) badges.add('[${item.language}]');
  return badges;
}

/// 封面图：网络图；没有封面就显示文字卡（标题 + 来源 + 时长），绝不丢掉这条。
class PosterThumb extends StatefulWidget {
  final VideoItem item;
  final double? height;
  final double? width;
  final BoxFit fit;

  /// 批 M-5 省流量：开时只下小图（thumbPoster），没小图显示占位、
  /// 点一下才下原图（点过后本卡片内记住，不用反复点）。
  final bool dataSaver;
  const PosterThumb({
    super.key,
    required this.item,
    this.height,
    this.width,
    this.fit = BoxFit.contain,
    this.dataSaver = false,
  });

  /// 封面来源分支（纯函数，供单元测试直接验分支判定，不用真的解码图片）：
  /// 'asset' 本地资源 / 'http' 远程地址 / 'file' 本地文件路径 / 'none' 无封面。
  static String posterKind(String poster) {
    if (poster.startsWith('assets/')) return 'asset';
    if (poster.startsWith('http')) return 'http';
    if (poster.startsWith('/')) return 'file';
    return 'none';
  }

  @override
  State<PosterThumb> createState() => _PosterThumbState();
}

class _PosterThumbState extends State<PosterThumb> {
  bool _showOriginal = false;

  @override
  void didUpdateWidget(covariant PosterThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 列表滚动复用时换了条目，点过原图的状态要清掉，别串到下一条。
    if (oldWidget.item != widget.item) _showOriginal = false;
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    // 批 M-1：卡片只下小图（有 thumbPoster 用小图，没有回落 poster）。
    // 批 M-5：省流量开时只用小图——没小图就先不下图，显示占位，
    // 点一下才下原图；点过后（_showOriginal）按正常走。
    final thumbOnly = widget.dataSaver && !_showOriginal;
    final poster = thumbOnly
        ? (item.thumbPoster.isNotEmpty ? item.thumbPoster : '')
        : item.cardPoster;
    final pixelWidth =
        ((widget.width ?? MediaQuery.sizeOf(context).width) *
                MediaQuery.devicePixelRatioOf(context))
            .round()
            .clamp(1, 4096);
    Widget child;
    final kind = PosterThumb.posterKind(poster);
    if (kind == 'asset') {
      child = Image.asset(
        poster,
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        errorBuilder: (_, _, _) => _textCard(context),
      );
    } else if (kind == 'http') {
      child = QualityImage(
        url: poster,
        cacheWidth: pixelWidth,
        fit: widget.fit,
        headers: {
          if ((item.referer ?? item.pageUrl ?? '').isNotEmpty)
            'Referer': item.referer ?? item.pageUrl!,
        },
      );
    } else if (kind == 'file') {
      child = Image.file(
        File(poster),
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        errorBuilder: (_, _, _) => _textCard(context),
      );
    } else if (thumbOnly && item.poster.isNotEmpty) {
      // 省流量、没小图、有原图地址：占位，点一下才下原图。
      // 里层 GestureDetector 吃掉这次点击，不触发外层卡片的打开详情。
      child = GestureDetector(
        onTap: () => setState(() => _showOriginal = true),
        child: _tapToLoadCard(context),
      );
    } else {
      child = _textCard(context);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: Container(
        width: widget.width,
        height: widget.height,
        color: const Color(0xFF2A2A35),
        child: child,
      ),
    );
  }

  Widget _tapToLoadCard(BuildContext context) => Container(
    width: widget.width,
    height: widget.height,
    color: const Color(0xFF2A2A35),
    child: const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.image_outlined,
            color: Colors.white38,
            size: 20,
            semanticLabel: '暂无封面',
          ),
          SizedBox(height: 4),
          Text(
            '点一下加载原图',
            style: TextStyle(color: Colors.white38, fontSize: 11),
          ),
        ],
      ),
    ),
  );

  Widget _textCard(BuildContext context) => Container(
    width: widget.width,
    height: widget.height,
    color: const Color(0xFF2A2A35),
    child: const Center(
      child: Icon(
        Icons.image_outlined,
        color: Colors.white38,
        size: 20,
        semanticLabel: '暂无封面',
      ),
    ),
  );
}

/// Shared video card: tall high-resolution cover, corner text only,
/// then a two-line title with favorite, tags and compact metadata.
/// 批 J-1：封面从正方形改成 0.8 竖版，和图集卡片一致（当时三列）——
/// 预览图再放大一圈（119x119 → 119x149），标题区不加高。
/// 批 N-8：三列改两列（他 17:08 主页截图亲口定：预览图要大、布局紧凑）。
class VideoCard extends StatelessWidget {
  final VideoItem item;
  final VoidCallback onTap;
  final VoidCallback? onAuthorTap;
  final String? reason; // 推荐理由（有就显示，没有就显示作者/来源/时长）
  /// 长按菜单进内置浏览器要用的 Store（用户 2026-11-28 定：每个视频卡片
  /// 长按都能在内置浏览器打开）。
  final Store store;

  /// Author pages emphasize the source below the picture.
  final bool prominentSource;

  /// 任务 12：列表卡片标题显示译文（原文仍在 item.title，搜索/收藏全用原文）。
  final bool translateTitle;
  const VideoCard({
    super.key,
    required this.item,
    required this.onTap,
    required this.store,
    this.onAuthorTap,
    this.reason,
    this.prominentSource = false,
    this.translateTitle = true,
  });

  /// 长按菜单（用户 2026-11-28 定）：每个视频都能在内置浏览器打开，
  /// 也能用默认浏览器打开、复制链接；无网页地址时仍保留下载入口。
  void _showLongPressMenu(BuildContext context) {
    final pageUrl = item.pageUrl;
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
            DownloadButton(item: item, asMenuItem: true),
            if (pageUrl != null && pageUrl.isNotEmpty) ...[
              ListTile(
                leading: const Icon(Icons.open_in_browser, color: Colors.white),
                title: const Text(
                  '在内置浏览器打开',
                  style: TextStyle(color: Colors.white),
                ),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => WebSourceBrowser(
                        title: item.title,
                        url: pageUrl,
                        sourceId: item.source,
                        store: store,
                      ),
                    ),
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.open_in_new, color: Colors.white),
                title: const Text(
                  '用默认浏览器打开',
                  style: TextStyle(color: Colors.white),
                ),
                onTap: () async {
                  Navigator.of(sheetContext).pop();
                  try {
                    await openInDefaultBrowser(pageUrl);
                  } on ExternalBrowserFailure catch (e) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('打不开默认浏览器：${e.message}')),
                      );
                    }
                  }
                },
              ),
              ListTile(
                leading: const Icon(Icons.link, color: Colors.white),
                title: const Text(
                  '复制链接',
                  style: TextStyle(color: Colors.white),
                ),
                onTap: () async {
                  Navigator.of(sheetContext).pop();
                  await Clipboard.setData(ClipboardData(text: pageUrl));
                  if (context.mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(const SnackBar(content: Text('已复制链接')));
                  }
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      onLongPress: () => _showLongPressMenu(context),
      child: CardContents(
        children: [
          AspectRatio(
            key: const ValueKey('video-card-image'),
            aspectRatio: 0.8,
            child: Stack(
              children: [
                Positioned.fill(
                  child: PosterThumb(
                    item: item,
                    fit: BoxFit.cover,
                    // 批 M-5：省流量开时只下小图。
                    dataSaver: store.dataSaver,
                  ),
                ),
                if (videoCardBadges(item).isNotEmpty)
                  Positioned(
                    key: const ValueKey('video-card-badges'),
                    top: 4,
                    right: 4,
                    left: 4,
                    child: _CoverText(
                      videoCardBadges(item).join(' '),
                      textAlign: TextAlign.right,
                    ),
                  ),
                Positioned(
                  key: const ValueKey('video-card-likes'),
                  left: 4,
                  bottom: 4,
                  child: IgnorePointer(child: _ImageLikes(count: item.likes)),
                ),
                Positioned(
                  key: const ValueKey('video-card-duration'),
                  right: 4,
                  bottom: 4,
                  child: _CoverText(
                    item.durationText.isEmpty ? '时长未知' : item.durationText,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 3),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: translateTitle
                    ? TranslatedText(
                        item.title,
                        key: const ValueKey('video-card-title'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: _cardTitleStyle,
                      )
                    : Text(
                        item.title,
                        key: const ValueKey('video-card-title'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: _cardTitleStyle,
                      ),
              ),
              StatefulBuilder(
                builder: (context, setIconState) => _CardFavorite(
                  key: const ValueKey('video-card-favorite'),
                  selected: store.likedIds.contains(item.id),
                  onPressed: () async {
                    await store.toggleLike(item);
                    if (context.mounted) setIconState(() {});
                  },
                ),
              ),
            ],
          ),
          if (item.keywords.isNotEmpty) CardTags(tags: item.keywords),
          const SizedBox(height: 3),
          Row(
            children: [
              if (item.author.isNotEmpty)
                Flexible(
                  child: GestureDetector(
                    onTap: onAuthorTap,
                    child: Text(
                      '👤 ${item.author}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.amber, fontSize: 12),
                    ),
                  ),
                ),
              if (item.author.isNotEmpty) const SizedBox(width: 8),
              Expanded(
                child: Text(
                  reason ?? item.source,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: prominentSource
                        ? Colors.pinkAccent
                        : reason != null
                        ? Colors.pink.shade200
                        : Colors.white54,
                    fontSize: 11,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 顶部标题行。
class SectionTitle extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? trailing;
  const SectionTitle(this.title, {super.key, this.subtitle, this.trailing});

  @override
  Widget build(BuildContext context) {
    return Padding(
      // 批 N-8：分区标题上下留白收紧（6/3 → 4/2），主页别那么松垮。
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              ?trailing,
            ],
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 2),
            Text(
              subtitle!,
              style: const TextStyle(color: Colors.white54, fontSize: 12.5),
            ),
          ],
        ],
      ),
    );
  }
}

/// 一张图集卡片：封面占大头，标题一行，下面一行小字（作者/来源/页数）。
/// 右上角小字显示真实页数/语言；收藏与标题同一行。
/// 图集图片的 Referer：不少源站（wnacg、E-Hentai 等）会拦无 Referer 的
/// 盗链图片，封面和阅读器里的图都必须带上本站首页做 Referer（批 J-6）。
Map<String, String> galleryImageHeaders(GallerySource? source) {
  final homepage = source?.homepage ?? '';
  if (homepage.isEmpty) return const {};
  final base = homepage.endsWith('/') ? homepage : '$homepage/';
  return {'Referer': base};
}

class GalleryCard extends StatefulWidget {
  final GalleryItem item;
  final GallerySource? source;
  final Store? store;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  const GalleryCard({
    super.key,
    required this.item,
    required this.onTap,
    this.source,
    this.store,
    this.onLongPress,
  });
  @override
  State<GalleryCard> createState() => _GalleryCardState();
}

class _GalleryCardState extends State<GalleryCard> {
  Future<GalleryItem>? _preview;
  int _previewGeneration = 0;
  Store? _store;

  /// 批 J-6：解析出来的原图地址记在 state 里——列表刷新重建、
  /// 再次解析在途时，已经出过图的卡片不许再变回占位/重试。
  String _resolvedUrl = '';
  @override
  void initState() {
    super.initState();
    _store = widget.store;
    if (_store == null) {
      Store.load().then((value) {
        if (mounted) setState(() => _store = value);
      });
    }
    _resolve();
  }

  @override
  void didUpdateWidget(GalleryCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 批 J-6：按源+编号判断是不是同一条，不按对象身份——列表刷新
    // 重建对象时不许重解析（GalleryItem 已按源+编号实现 ==）。
    if (oldWidget.item.source != widget.item.source ||
        oldWidget.item.id != widget.item.id ||
        oldWidget.source != widget.source) {
      _resolve();
    }
  }

  void _resolve() {
    final generation = ++_previewGeneration;
    final source = widget.source;
    _resolvedUrl = '';
    if (widget.item.originalUrl.isNotEmpty) {
      _resolvedUrl = widget.item.originalUrl;
      _preview = Future.value(widget.item);
      return;
    }
    if (source == null) {
      _preview = null;
      return;
    }
    _preview = _loadWithRetry(source, widget.item, generation);
  }

  /// 封面原图解析失败自己先重试两次（1s、2s 退避），不要一失败就
  /// 停在“重试”按钮上；解析出来的原图地址记下来，后面重建也不丢图。
  Future<GalleryItem> _loadWithRetry(
    GallerySource source,
    GalleryItem item,
    int generation,
  ) async {
    var attempt = 0;
    while (true) {
      try {
        final resolved = await GalleryPreview.load(
          source,
          item,
          isActive: () => mounted && generation == _previewGeneration,
        );
        if (mounted && generation == _previewGeneration) {
          _resolvedUrl = resolved.originalUrl;
        }
        return resolved;
      } catch (_) {
        attempt++;
        if (attempt > 2) rethrow;
        await Future.delayed(Duration(seconds: attempt));
        if (!mounted || generation != _previewGeneration) {
          throw const GalleryPreviewCancelled();
        }
      }
    }
  }

  @override
  void dispose() {
    _previewGeneration++;
    GalleryPreview.releaseInactive();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final badges = galleryCardBadges(item);
    final favorite =
        _store?.galleryFavoriteIds.contains('${item.source}:${item.id}') ??
        false;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: CardContents(
        children: [
          AspectRatio(
            aspectRatio: 0.8,
            child: Stack(
              key: const ValueKey('gallery-card-image'),
              children: [
                Positioned.fill(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: FutureBuilder<GalleryItem>(
                      future: _preview,
                      builder: (context, result) {
                        final dataUrl = result.data?.originalUrl ?? '';
                        if (dataUrl.isNotEmpty) _resolvedUrl = dataUrl;
                        // 批 J-6：已经解析出过原图的卡片，重建/再次解析
                        // 在途时继续显示那张图，不许变回占位/重试。
                        final url = _resolvedUrl.isNotEmpty
                            ? _resolvedUrl
                            : dataUrl;
                        final placeholder = item.cover.isEmpty
                            ? const ColoredBox(color: Color(0xFF24242D))
                            : QualityImage(
                                key: const ValueKey(
                                  'gallery-preview-thumbnail',
                                ),
                                url: item.cover,
                                cacheWidth: 320,
                                fit: BoxFit.cover,
                                headers: galleryImageHeaders(widget.source),
                                placeholder: const ColoredBox(
                                  color: Color(0xFF24242D),
                                ),
                              );
                        if (url.isNotEmpty) {
                          return QualityImage(
                            key: const ValueKey('gallery-preview-original'),
                            url: url,
                            // 批 K-2：原图按卡片宽解码（两列宽 × DPR），不再按整屏
                            // 宽解码——大图解码是卡片慢的另一半原因。
                            cacheWidth:
                                (ContentCardLayout.galleryWidth(
                                          MediaQuery.sizeOf(context).width,
                                        ) *
                                        MediaQuery.devicePixelRatioOf(
                                          context,
                                        ))
                                    .round(),
                            headers: galleryImageHeaders(widget.source),
                            placeholder: placeholder,
                          );
                        }
                        return Stack(
                          fit: StackFit.expand,
                          children: [
                            placeholder,
                            if (result.connectionState !=
                                ConnectionState.waiting)
                              Center(
                                child: TextButton.icon(
                                  icon: const Icon(Icons.refresh, size: 16),
                                  label: const Text('重试'),
                                  onPressed: () => setState(_resolve),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
                if (badges.isNotEmpty)
                  Positioned(
                    top: 4,
                    right: 4,
                    left: 4,
                    child: _CoverText(
                      badges.join(' '),
                      textAlign: TextAlign.right,
                    ),
                  ),
                Positioned(
                  left: 4,
                  bottom: 4,
                  child: _ImageLikes(count: item.likes),
                ),
              ],
            ),
          ),
          const SizedBox(height: 3),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TranslatedText(
                  item.title,
                  key: const ValueKey('gallery-card-title'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: _cardTitleStyle,
                ),
              ),
              _CardFavorite(
                key: const ValueKey('gallery-card-favorite'),
                selected: favorite,
                onPressed: _store == null
                    ? null
                    : () async {
                        await _store!.toggleGalleryFavorite(
                          item.source,
                          item.id,
                        );
                        if (mounted) setState(() {});
                      },
              ),
            ],
          ),
          if (item.tags.isNotEmpty) CardTags(tags: item.tags),
          const SizedBox(height: 3),
          Text(
            [
              if (item.author.isNotEmpty) item.author,
              item.source,
              if (item.pageCountText.isNotEmpty) item.pageCountText,
            ].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white54, fontSize: 12),
          ),
        ],
      ),
    );
  }
}

/// Bounded cards give text its natural height and let the picture fit the rest.
/// This avoids overflow on portrait covers, translated titles and narrow phones.
class CardContents extends StatelessWidget {
  const CardContents({super.key, required this.children});
  final List<Widget> children;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (constraints.hasBoundedHeight)
          Flexible(child: children.first)
        else
          children.first,
        ...children.skip(1),
      ],
    ),
  );
}

class CardTags extends StatelessWidget {
  const CardTags({super.key, required this.tags});
  final List<String> tags;
  @override
  Widget build(BuildContext context) => SizedBox(
    height: 23 * MediaQuery.textScalerOf(context).scale(1),
    child: ListView(
      scrollDirection: Axis.horizontal,
      children: [
        for (final tag in tags.where((tag) => !isDurationLabel(tag)).take(4))
          Padding(
            padding: const EdgeInsets.only(right: 3, top: 2),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 100),
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              decoration: BoxDecoration(
                color: const Color(0xFF2A2A35),
                borderRadius: BorderRadius.circular(12),
              ),
              child: TranslatedText(
                tag,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 10),
              ),
            ),
          ),
      ],
    ),
  );
}

const _cardTitleStyle = TextStyle(
  color: Colors.white,
  fontSize: 12,
  height: 1.2,
  fontWeight: FontWeight.w600,
);

class _CardFavorite extends StatelessWidget {
  const _CardFavorite({super.key, required this.selected, this.onPressed});
  final bool selected;
  final VoidCallback? onPressed;
  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: selected ? '取消收藏' : '加入收藏夹',
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 24, height: 24),
    style: IconButton.styleFrom(
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    iconSize: 16,
    icon: Icon(
      selected ? Icons.favorite : Icons.favorite_border,
      color: selected ? Colors.pinkAccent : Colors.white70,
    ),
    onPressed: onPressed,
  );
}

class _CoverText extends StatelessWidget {
  const _CoverText(this.text, {this.textAlign});
  final String text;
  final TextAlign? textAlign;
  @override
  Widget build(BuildContext context) => Text(
    text,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    textAlign: textAlign,
    style: const TextStyle(
      color: Colors.white,
      fontSize: 9,
      shadows: [Shadow(color: Colors.black, blurRadius: 3)],
    ),
  );
}

class _ImageLikes extends StatelessWidget {
  const _ImageLikes({this.count = 0});
  final int count;
  @override
  Widget build(BuildContext context) =>
      _CoverText('❤ ${count > 0 ? count : '—'}');
}

/// One geometry for shelves and category grids; two complete phone columns.
abstract final class ContentCardLayout {
  static const inset = 10.0;
  static const gap = 6.0;
  // 批 N-8（2026-11-29 他 K40 截图亲口定）：主页太松垮、预览图要大、布局紧凑。
  // 视频卡片手机上 3 列 → 2 列（390 宽：卡宽 120 → 182，封面高 150 → 228）。
  // 宽屏（>=700）不动，仍按 160 一列排。图库本来就是 2 列，不动。
  static int columns(double width) => width >= 700 ? (width / 160).floor() : 2;
  static double width(double available) =>
      (available - inset * 2 - gap * (columns(available) - 1)) /
      columns(available);

  /// 批 K-1：图库改两列大图（他 13:14 发的参考截图：两列、图片占大头）。
  /// 批 N-8：视频卡片也改两列（他 17:08 发的主页截图：三列太松垮、预览图要大）。
  static int galleryColumns(double width) =>
      width >= 700 ? (width / 160).floor() : 2;
  static double galleryWidth(double available) =>
      (available - inset * 2 - gap * (galleryColumns(available) - 1)) /
      galleryColumns(available);
  static double videoHeight(BuildContext context, double width) =>
      width / 0.8 + 86 * MediaQuery.textScalerOf(context).scale(1);
  static double galleryHeight(BuildContext context, double width) =>
      width / 0.8 + 86 * MediaQuery.textScalerOf(context).scale(1);
}

class QualityImage extends StatefulWidget {
  const QualityImage({
    super.key,
    required this.url,
    this.cacheWidth,
    this.fit = BoxFit.contain,
    this.headers = const {},
    this.placeholder,
  });
  final String url;
  final int? cacheWidth;
  final BoxFit fit;
  final Map<String, String> headers;
  final Widget? placeholder;

  /// 本地 asset 图（批 L-7：图库“我的背景”）：`asset://` 前缀指 App 内置
  /// 图片，不走磁盘缓存/网络，直接 Image.asset。调用方传原图地址就行。
  static bool isAssetUrl(String url) => url.startsWith('asset://');
  static String assetPath(String url) => url.substring('asset://'.length);

  @override
  State<QualityImage> createState() => _QualityImageState();
}

class _QualityImageState extends State<QualityImage> {
  int _retry = 0;
  Timer? _deadline;
  Timer? _backoff;
  bool _timedOut = false;
  bool _retrying = false;
  bool _autoRetryScheduled = false;
  ImageProvider? _provider;

  /// 批 M-1：磁盘缓存命中的本地文件；_loading 时先显示占位，_useNetwork
  /// 为真时缓存不可用、走老路 NetworkImage。
  File? _file;
  bool _loading = true;
  bool _useNetwork = false;
  int _loadToken = 0;

  /// 批 J-2：失败先自己重试（最多 3 次、1s/2s/4s 退避），实在不行才
  /// 露出手动重试按钮——卡片图不能一失败就一直占位/一直挂着重试。
  static const _maxAutoRetries = 3;
  int _attempts = 0;

  @override
  void initState() {
    super.initState();
    // 批 L-7：asset 图不走缓存/网络/重试，直接显示，不启动定时器。
    if (QualityImage.isAssetUrl(widget.url)) {
      _loading = false;
      return;
    }
    _startDeadline();
    _load();
  }

  @override
  void didUpdateWidget(QualityImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.cacheWidth != widget.cacheWidth ||
        oldWidget.headers.toString() != widget.headers.toString()) {
      _backoff?.cancel();
      _deadline?.cancel();
      _timedOut = false;
      _attempts = 0;
      _autoRetryScheduled = false;
      _retry++;
      // 批 L-7：换成 asset 图就直接显示，不再下；换回网络图走老路。
      if (QualityImage.isAssetUrl(widget.url)) {
        _loading = false;
        return;
      }
      _startDeadline();
      _load();
    }
  }

  /// 批 M-1：先问磁盘缓存。命中直接读本地文件；服务可用但没下到按失败
  /// 走；缓存不可用（测试环境、权限问题）改走 NetworkImage 老路。
  Future<void> _load() async {
    final token = ++_loadToken;
    _loading = true;
    _file = null;
    _useNetwork = false;
    final fetch =
        await CoverDiskCache.instance.getFile(widget.url, widget.headers);
    if (!mounted || token != _loadToken) return;
    setState(() {
      _loading = false;
      if (fetch.serviceUp) {
        _file = fetch.file;
        if (fetch.file == null) _handleFailure();
      } else {
        _useNetwork = true;
      }
    });
  }

  /// 网络失败和磁盘取图失败共用的失败处理：12 秒期限和 errorBuilder 都走
  /// 这里——能重试就排退避重试，耗尽了就露手动重试按钮。
  /// 批 N-3：缓存分支耗尽时不直接露按钮，先改走 NetworkImage 再试一轮
  /// （NetworkImage 没 30 秒硬超时、且跟重定向，慢网下能慢慢下出来）；
  /// 网络那轮也耗尽才露按钮。
  void _handleFailure() {
    _deadline?.cancel();
    if (_attempts < _maxAutoRetries && !_autoRetryScheduled) {
      _autoRetryScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scheduleAutoRetry();
      });
    } else if (!_useNetwork && _file == null) {
      _useNetwork = true;
      _attempts = 0;
      _autoRetryScheduled = false;
      _timedOut = false;
      _startDeadline();
      // 从 _errorBuilder 触发时不在 setState 里，补一次重建才看得到切换。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    } else {
      _timedOut = true;
    }
  }

  void _startDeadline() {
    _deadline?.cancel();
    _deadline = Timer(const Duration(seconds: 12), _onTimeout);
  }

  void _onTimeout() {
    if (!mounted) return;
    if (_attempts < _maxAutoRetries) {
      _scheduleAutoRetry();
    } else if (!_useNetwork && _file == null) {
      // 批 N-3：同 _handleFailure，期限到时缓存分支也先回落网络再试一轮。
      setState(() {
        _useNetwork = true;
        _attempts = 0;
        _autoRetryScheduled = false;
        _timedOut = false;
        _startDeadline();
      });
    } else {
      setState(() => _timedOut = true);
    }
  }

  void _scheduleAutoRetry() {
    _attempts++;
    _timedOut = false;
    _autoRetryScheduled = false;
    final delay = Duration(seconds: 1 << (_attempts - 1));
    _backoff?.cancel();
    _backoff = Timer(delay, () {
      if (mounted) unawaited(_retryImage());
    });
  }

  /// 批 N-3：自动重试要认当前在走哪条路——缓存分支重跑 _load() 再下；
  /// 网络分支不回缓存，只重建 NetworkImage 再试（回缓存会跟网络轮
  /// 来回 ping-pong、永远露不出重试按钮）。
  Future<void> _retryImage() async {
    if (_retrying) return;
    _retrying = true;
    // Evict the exact resized provider, including headers, before re-fetching.
    // Evicting only NetworkImage leaves a failed ResizeImage cache entry alive.
    await _provider?.evict();
    // 批 M-1：磁盘坏文件不在这里删——evict 要走平台通道拿目录，在重试的
    // 关键路径上会多拖一拍；坏文件在 Image.file 报错时（_errorBuilder）
    // 就删，走到这里时已经没了。
    _retrying = false;
    if (!mounted) return;
    if (_useNetwork) {
      setState(() {
        _timedOut = false;
        _autoRetryScheduled = false;
        _retry++;
        _startDeadline();
      });
      return;
    }
    setState(() {
      _timedOut = false;
      _autoRetryScheduled = false;
      _retry++;
      _startDeadline();
    });
    unawaited(_load());
  }

  /// 批 N-3：手动重试从头开始——回到缓存分支、计数清零（自动重试不这么做，
  /// 它要认当前在走哪条路，见 _retryImage）。
  Future<void> _manualRetry() async {
    if (_retrying) return;
    _retrying = true;
    await _provider?.evict();
    _retrying = false;
    if (!mounted) return;
    setState(() {
      _timedOut = false;
      _autoRetryScheduled = false;
      _retry++;
      _useNetwork = false;
      _attempts = 0;
      _startDeadline();
    });
    unawaited(_load());
  }

  Widget _retryButton() => Center(
    child: TextButton.icon(
      key: const ValueKey('quality-image-retry'),
      onPressed: _manualRetry,
      icon: const Icon(Icons.refresh, size: 16),
      label: const Text('重试', style: TextStyle(fontSize: 11)),
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
        minimumSize: const Size(48, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    // 批 L-7：asset 图直接显示，不进加载/超时/重试那套。
    if (QualityImage.isAssetUrl(widget.url)) {
      return Image.asset(
        QualityImage.assetPath(widget.url),
        fit: widget.fit,
      );
    }
    final width =
        widget.cacheWidth ??
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round()
            .clamp(1, 4096);
    if (_timedOut) return _retryButton();
    if (_loading) return _spinner();
    final file = _file;
    if (file != null) {
      // 批 M-1：磁盘缓存命中，读本地文件，不再下。
      return Image.file(
        file,
        key: ValueKey('${widget.url}:$_retry'),
        cacheWidth: width,
        fit: widget.fit,
        frameBuilder: _frameBuilder,
        errorBuilder: _errorBuilder,
      );
    }
    if (!_useNetwork) {
      // 服务可用但这次没下到：不走 NetworkImage 再下一遍，等退避重试
      // （耗尽时上面已返回重试按钮）。
      return _spinner();
    }
    // 缓存不可用时走老路 NetworkImage。
    final provider = _provider = ResizeImage.resizeIfNeeded(
      width,
      null,
      NetworkImage(widget.url, headers: widget.headers),
    );
    return Image(
      image: provider,
      key: ValueKey('${widget.url}:$_retry'),
      fit: widget.fit,
      frameBuilder: _frameBuilder,
      errorBuilder: _errorBuilder,
    );
  }

  Widget _spinner() =>
      widget.placeholder ??
      const Center(
        child: SizedBox.square(
          dimension: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );

  Widget _frameBuilder(
    BuildContext context,
    Widget child,
    int? frame,
    bool synchronous,
  ) {
    if (frame != null || synchronous) _deadline?.cancel();
    return frame == null && !synchronous ? _spinner() : child;
  }

  Widget _errorBuilder(BuildContext context, Object error, StackTrace? stack) {
    // 批 M-1：本地文件坏了（解码失败）先把它从磁盘删掉，下次 _load 才会
    // 重新下；不删的话重试一直命中同一份坏文件。
    if (_file != null) {
      unawaited(CoverDiskCache.instance.evict(widget.url));
    }
    _handleFailure();
    return _timedOut ? _retryButton() : _spinner();
  }

  @override
  void dispose() {
    _deadline?.cancel();
    _backoff?.cancel();
    super.dispose();
  }
}
