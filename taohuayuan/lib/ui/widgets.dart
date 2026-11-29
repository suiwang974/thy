import 'dart:io';

import '../data/gallery_sources.dart';
import '../services/gallery_preview.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/gallery_item.dart';
import '../models/video_item.dart';
import '../services/external_browser.dart';
import '../services/store.dart';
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
class PosterThumb extends StatelessWidget {
  final VideoItem item;
  final double? height;
  final double? width;
  const PosterThumb({super.key, required this.item, this.height, this.width});

  /// 封面来源分支（纯函数，供单元测试直接验分支判定，不用真的解码图片）：
  /// 'asset' 本地资源 / 'http' 远程地址 / 'file' 本地文件路径 / 'none' 无封面。
  static String posterKind(String poster) {
    if (poster.startsWith('assets/')) return 'asset';
    if (poster.startsWith('http')) return 'http';
    if (poster.startsWith('/')) return 'file';
    return 'none';
  }

  @override
  Widget build(BuildContext context) {
    final poster = item.poster;
    final pixelWidth =
        ((width ?? MediaQuery.sizeOf(context).width) *
                MediaQuery.devicePixelRatioOf(context))
            .round()
            .clamp(1, 4096);
    Widget child;
    final kind = posterKind(poster);
    if (kind == 'asset') {
      child = Image.asset(
        poster,
        width: width,
        height: height,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => _textCard(context),
      );
    } else if (kind == 'http') {
      child = QualityImage(url: poster, cacheWidth: pixelWidth);
    } else if (kind == 'file') {
      child = Image.file(
        File(poster),
        width: width,
        height: height,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => _textCard(context),
      );
    } else {
      child = _textCard(context);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: Container(
        width: width,
        height: height,
        color: const Color(0xFF2A2A35),
        child: child,
      ),
    );
  }

  Widget _textCard(BuildContext context) => Container(
    width: width,
    height: height,
    color: const Color(0xFF2A2A35),
    child: const Center(
      child: Icon(
        Icons.play_circle_outline,
        color: Colors.white38,
        size: 20,
        semanticLabel: '暂无封面',
      ),
    ),
  );
}

/// 一张视频卡片：图片占大头，标题只一行放下面，
/// 再一行小字（推荐理由，没有理由时是作者/来源/时长），不要大段文字抢位置。
/// 推荐流里图片面积要大于文字面积：图片 16:9，文字最多两行小字。
class VideoCard extends StatelessWidget {
  final VideoItem item;
  final VoidCallback onTap;
  final VoidCallback? onAuthorTap;
  final String? reason; // 推荐理由（有就显示，没有就显示作者/来源/时长）
  /// 长按菜单进内置浏览器要用的 Store（用户 2026-11-28 定：每个视频卡片
  /// 长按都能在内置浏览器打开）。
  final Store store;

  /// 任务 9：作者页把来源标得更显眼——封面左上角一个粉色实心角标，
  /// 不再只靠第二行小字（其他页面默认 false，保持原来的样子）。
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
  /// 也能用默认浏览器打开、复制链接。没有源站链接（pageUrl 为空）就不弹菜单。
  void _showLongPressMenu(BuildContext context) {
    final pageUrl = item.pageUrl;
    if (pageUrl == null || pageUrl.isEmpty) return;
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
              title: const Text('复制链接', style: TextStyle(color: Colors.white)),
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
            aspectRatio: item.coverAspect.isFinite && item.coverAspect > 0
                ? item.coverAspect
                : 16 / 9,
            child: Stack(
              children: [
                Positioned.fill(child: PosterThumb(item: item)),
                // 任务 7 + 任务 9 合并：左上角纵向排布——上面是作者页的粉色来源角标
                // （prominentSource 才出），下面是方括号元数据角标（有数据才出）。
                if ((prominentSource && item.source.isNotEmpty) ||
                    videoCardBadges(item).isNotEmpty)
                  Positioned(
                    key: const ValueKey('video-card-badges'),
                    right: 6,
                    top: 6,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (prominentSource && item.source.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.pinkAccent,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              item.source,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        if (videoCardBadges(item).isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Wrap(
                              spacing: 4,
                              children: [
                                for (final badge in videoCardBadges(item))
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.black87,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      badge,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 11,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                // 第 45 条：时长 chip 一直显示——有就显示时长，没有就标“时长未知”，
                // 别让用户以为这条没时长就是坏的；时长未知的不过滤，照常能播。
                Positioned(
                  left: 6,
                  bottom: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black87,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      item.durationText.isEmpty ? '时长未知' : item.durationText,
                      style: const TextStyle(color: Colors.white, fontSize: 11),
                    ),
                  ),
                ),
                const Positioned(
                  left: 6,
                  bottom: 28,
                  child: IgnorePointer(child: _ImageLikes()),
                ),
                // 下载入口（第 27 条：每个视频都要有，点一下就开始下；
                // 点它不进播放页——IconButton 的手势赢了外层卡片的 onTap）。
                // 第 30 条：放封面右下角的小图标（16px + shrinkWrap），
                // 不要中间一个大圆圈挡画面；时长 chip 让位到左下角。
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      StatefulBuilder(
                        builder: (context, setIconState) => Container(
                          decoration: const BoxDecoration(
                            color: Colors.black87,
                            shape: BoxShape.circle,
                          ),
                          padding: const EdgeInsets.all(2),
                          child: IconButton(
                            key: const ValueKey('video-card-favorite'),
                            constraints: const BoxConstraints.tightFor(
                              width: 22,
                              height: 22,
                            ),
                            padding: EdgeInsets.zero,
                            iconSize: 16,
                            icon: Icon(
                              store.likedIds.contains(item.id)
                                  ? Icons.favorite
                                  : Icons.favorite_border,
                              color: store.likedIds.contains(item.id)
                                  ? Colors.redAccent
                                  : Colors.white,
                            ),
                            tooltip: '加入收藏夹',
                            onPressed: () async {
                              await store.toggleLike(item);
                              setIconState(() {});
                            },
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Container(
                        decoration: const BoxDecoration(
                          color: Colors.black87,
                          shape: BoxShape.circle,
                        ),
                        padding: const EdgeInsets.all(2),
                        child: DownloadButton(item: item, size: 16),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          // 标题最多两行：一条标题中途截断看着像源站标题被砍了（2026-11-09
          // 用户反馈“Foot...j”中间被截掉——其实那是 eporner 源标题本身就
          // 叫这个名字，但 App 自己也不许再截标题）；两行还放不下的才截。
          if (translateTitle)
            TranslatedText(
              item.title,
              key: const ValueKey('video-card-title'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            )
          else
            Text(
              item.title,
              key: const ValueKey('video-card-title'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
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
                  reason ??
                      '${item.source}${item.durationText.isEmpty ? ' · 时长未知' : ' · ${item.durationText}'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: reason != null
                        ? Colors.pink.shade200
                        : Colors.white54,
                    fontSize: 12,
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
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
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
                    fontSize: 18,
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
/// 角标和 VideoCard 同款方括号样式，贴封面左上角；页数/语言有才显示。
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
  Store? _store;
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
    if (oldWidget.item != widget.item || oldWidget.source != widget.source) {
      _resolve();
    }
  }

  void _resolve() {
    final source = widget.source;
    _preview = widget.item.originalUrl.isNotEmpty
        ? Future.value(widget.item)
        : source == null
        ? null
        : GalleryPreview.load(source, widget.item);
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
                        final url = result.data?.originalUrl ?? '';
                        if (url.isNotEmpty) return QualityImage(url: url);
                        if (result.connectionState == ConnectionState.waiting) {
                          return const Center(
                            child: CircularProgressIndicator(),
                          );
                        }
                        return Center(
                          child: TextButton.icon(
                            icon: const Icon(Icons.refresh),
                            label: const Text('加载高清预览'),
                            onPressed: () => setState(_resolve),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                if (badges.isNotEmpty)
                  Positioned(
                    right: 6,
                    top: 6,
                    child: Wrap(
                      spacing: 4,
                      children: [
                        for (final badge in badges)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black87,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              badge,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                Positioned(
                  left: 6,
                  bottom: 6,
                  child: _ImageLikes(count: item.likes),
                ),
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: IconButton(
                    key: const ValueKey('gallery-card-favorite'),
                    tooltip: '加入收藏夹',
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.black87,
                    ),
                    icon: Icon(
                      favorite ? Icons.bookmark : Icons.bookmark_border,
                      color: favorite ? Colors.pinkAccent : Colors.white,
                    ),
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
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          TranslatedText(
            item.title,
            key: const ValueKey('gallery-card-title'),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
            ),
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
    height: 42,
    child: ListView(
      scrollDirection: Axis.horizontal,
      children: [
        for (final tag in tags.take(4))
          Padding(
            padding: const EdgeInsets.only(right: 4, top: 3),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 100),
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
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

class _ImageLikes extends StatelessWidget {
  const _ImageLikes({this.count = 0});
  final int count;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
    decoration: BoxDecoration(
      color: Colors.black87,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Text(
      '❤ ${count > 0 ? count : '—'}',
      style: const TextStyle(color: Colors.white, fontSize: 10),
    ),
  );
}

class QualityImage extends StatefulWidget {
  const QualityImage({super.key, required this.url, this.cacheWidth});
  final String url;
  final int? cacheWidth;
  @override
  State<QualityImage> createState() => _QualityImageState();
}

class _QualityImageState extends State<QualityImage> {
  int _retry = 0;
  @override
  Widget build(BuildContext context) => Image.network(
    widget.url,
    key: ValueKey('${widget.url}:$_retry'),
    cacheWidth:
        widget.cacheWidth ??
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round()
            .clamp(1, 4096),
    fit: BoxFit.contain,
    loadingBuilder: (context, child, progress) => progress == null
        ? child
        : const Center(child: CircularProgressIndicator()),
    errorBuilder: (context, error, stack) => Center(
      child: TextButton.icon(
        icon: const Icon(Icons.refresh),
        label: const Text('图片加载失败，重试'),
        onPressed: () async {
          await NetworkImage(widget.url).evict();
          if (mounted) setState(() => _retry++);
        },
      ),
    ),
  );
}
