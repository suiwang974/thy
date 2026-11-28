import 'dart:io';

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
    Widget child;
    final kind = posterKind(poster);
    if (kind == 'asset') {
      child = Image.asset(
        poster,
        width: width,
        height: height,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => _textCard(context),
      );
    } else if (kind == 'http') {
      child = Image.network(
        poster,
        width: width,
        height: height,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => _textCard(context),
      );
    } else if (kind == 'file') {
      child = Image.file(
        File(poster),
        width: width,
        height: height,
        fit: BoxFit.cover,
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

  Widget _textCard(BuildContext context) {
    // 小尺寸（如下載管理 54px 高）只放一个居中图标：标题/来源那两行字
    // 在 54px 里塞不下，硬塞会溢出；标题本来就在列表项里另有显示。
    if ((height ?? double.infinity) < 80) {
      return Container(
        width: width,
        height: height,
        color: const Color(0xFF2A2A35),
        child: const Center(
          child: Icon(
            Icons.play_circle_outline,
            color: Colors.white38,
            size: 20,
          ),
        ),
      );
    }
    return Container(
      width: width,
      height: height,
      color: const Color(0xFF2A2A35),
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // 没封面时显示中性占位（视频图标）。
          const Icon(
            Icons.play_circle_outline,
            color: Colors.white38,
            size: 20,
          ),
          const SizedBox(height: 4),
          Text(
            item.title,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '${item.source}${item.durationText.isEmpty ? ' · 时长未知' : ' · ${item.durationText}'}',
            style: const TextStyle(color: Colors.white60, fontSize: 11),
          ),
        ],
      ),
    );
  }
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
              title: const Text('在内置浏览器打开',
                  style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.of(sheetContext).pop();
                Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => WebSourceBrowser(
                    title: item.title,
                    url: pageUrl,
                    sourceId: item.source,
                    store: store,
                  ),
                ));
              },
            ),
            ListTile(
              leading: const Icon(Icons.open_in_new, color: Colors.white),
              title: const Text('用默认浏览器打开',
                  style: TextStyle(color: Colors.white)),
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
              title:
                  const Text('复制链接', style: TextStyle(color: Colors.white)),
              onTap: () async {
                Navigator.of(sheetContext).pop();
                await Clipboard.setData(ClipboardData(text: pageUrl));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制链接')),
                  );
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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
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
                    left: 6, top: 6,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (prominentSource && item.source.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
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
                                        horizontal: 5, vertical: 2),
                                    decoration: BoxDecoration(
                                        color: Colors.black87,
                                        borderRadius: BorderRadius.circular(4)),
                                    child: Text(badge,
                                        style: const TextStyle(
                                            color: Colors.white, fontSize: 11)),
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
                // 下载入口（第 27 条：每个视频都要有，点一下就开始下；
                // 点它不进播放页——IconButton 的手势赢了外层卡片的 onTap）。
                // 第 30 条：放封面右下角的小图标（16px + shrinkWrap），
                // 不要中间一个大圆圈挡画面；时长 chip 让位到左下角。
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: Container(
                    decoration: const BoxDecoration(
                      color: Colors.black87,
                      shape: BoxShape.circle,
                    ),
                    padding: const EdgeInsets.all(2),
                    child: DownloadButton(item: item, size: 16),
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
            TranslatedText(item.title, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w600))
          else
            Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w600)),
          const SizedBox(height: 3),
          Row(
            children: [
              if (item.author.isNotEmpty)
                GestureDetector(
                  onTap: onAuthorTap,
                  child: Text(
                    '👤 ${item.author}',
                    style: const TextStyle(color: Colors.amber, fontSize: 12),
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
  const SectionTitle(this.title, {super.key, this.subtitle});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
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
class GalleryCard extends StatelessWidget {
  final GalleryItem item;
  final VoidCallback onTap;
  const GalleryCard({super.key, required this.item, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final badges = galleryCardBadges(item);
    return GestureDetector(
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      color: const Color(0xFF2A2A35),
                      child: item.cover.isEmpty
                          ? const Center(
                              child: Icon(Icons.photo_library,
                                  color: Colors.white38, size: 32),
                            )
                          : Image.network(
                              item.cover,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => const Center(
                                child: Icon(Icons.broken_image,
                                    color: Colors.white38, size: 32),
                              ),
                            ),
                    ),
                  ),
                ),
                if (badges.isNotEmpty)
                  Positioned(
                    left: 6,
                    top: 6,
                    child: Wrap(
                      spacing: 4,
                      children: [
                        for (final badge in badges)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 2),
                            decoration: BoxDecoration(
                                color: Colors.black87,
                                borderRadius: BorderRadius.circular(4)),
                            child: Text(badge,
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 11)),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Text(item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600)),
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
