import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../data/sources.dart';
import '../models/video_item.dart';
import '../services/author_aggregation.dart';
import '../services/search_service.dart';
import '../services/store.dart';
import '../services/stream_resolver.dart';
import '../services/web_search.dart';
import 'content_translation.dart';
import 'player_screen.dart';
import 'widgets.dart';

/// 作者页：点作者名只看他的片；可以关注/取关。
/// 数据走 10 个在线源实时搜作者名（第 41 条：niacg/lianzu11/hanime 也一起搜，
/// 靠隐藏 WebView 过验证），中文映射同样生效，再按标题/作者名过滤。
/// 批次 D · 任务 9：多写法搜（下划线/空格/大小写算同一人）、三字段匹配、
/// 多源结果合并去重、每源状态明示（哪个源没搜到、为什么）。
class AuthorScreen extends StatefulWidget {
  final String author;
  final Store store;
  const AuthorScreen({super.key, required this.author, required this.store});

  @override
  State<AuthorScreen> createState() => _AuthorScreenState();
}

class _AuthorScreenState extends State<AuthorScreen> {
  List<VideoItem> _videos = [];
  List<AuthorSourceStatus> _statuses = [];
  bool _followed = false;
  bool _loading = true;

  // 第 41 条：WebView 内搜索用的隐藏 WebView（作者搜 niacg/lianzu11/hanime 也要它）。
  late final WebViewController _webController;
  late final WebSearchRunner _webRunner;

  @override
  void initState() {
    super.initState();
    _webController = WebViewController();
    _webRunner = WebSearchRunner(_webController);
    StreamResolver.attachHiddenRunner(_webRunner);
    _followed = widget.store.followedAuthors.contains(widget.author);
    _load();
  }

  Future<void> _load() async {
    final search = SearchService(
      disabledSources: widget.store.disabledSources,
      webSearch: _webRunner,
    );
    final variants = authorQueryVariants(widget.author);
    // 多写法都搜一遍；同一个源的多组结果留着，后面一起合并去重。
    final allResults = <SourceResult>[];
    for (final variant in variants) {
      final results = await search.searchAll(variant);
      allResults.addAll(results);
    }
    if (!mounted) return;

    // 按源聚合状态：同一源多次搜的结果合并成一条状态。
    final bySource = <String, AuthorSourceStatus>{};
    for (final status in statusesFromResults(allResults)) {
      final prev = bySource[status.sourceId];
      if (prev == null) {
        bySource[status.sourceId] = status;
      } else {
        bySource[status.sourceId] = AuthorSourceStatus(
          sourceId: status.sourceId,
          sourceName: status.sourceName,
          matched: prev.matched + status.matched,
          error: prev.error ?? status.error,
        );
      }
    }

    final matched = matchItemsForAuthor(
      allResults.expand((r) => r.items),
      variants,
    );
    final videos = mergeAuthorResults(matched);
    setState(() {
      _videos = videos;
      _statuses = bySource.values.toList();
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final missing = _statuses.where((s) => !s.ok || s.matched == 0).toList();
    return Scaffold(
      backgroundColor: const Color(0xFF141419),
      appBar: AppBar(
        backgroundColor: const Color(0xFF141419),
        iconTheme: const IconThemeData(color: Colors.white),
        title: Text(
          '👤 ${widget.author}',
          style: const TextStyle(color: Colors.white),
        ),
        actions: [
          TranslationControls(),
          TextButton(
            onPressed: () async {
              await widget.store.toggleFollow(widget.author);
              setState(() => _followed = !_followed);
            },
            child: Text(
              _followed ? '已关注 ✓' : '+ 关注',
              style: const TextStyle(color: Colors.pinkAccent, fontSize: 15),
            ),
          ),
        ],
      ),
      body: Stack(
        children: [
          // 第 41 条：WebView 内搜索用的隐藏 WebView（1x1 藏着）。
          Offstage(
            offstage: true,
            child: SizedBox(
              width: 1,
              height: 1,
              child: WebViewWidget(controller: _webController),
            ),
          ),
          _loading
              ? const Center(
                  child: CircularProgressIndicator(color: Colors.pinkAccent),
                )
              : TranslationPage(
                  enabled: widget.store.translateEnabled,
                  child: Column(
                    children: [
                      // 搜不全时明示：哪几个源没搜到、为什么（验证失败/超时/没这作者）。
                      if (missing.isNotEmpty)
                        Container(
                          width: double.infinity,
                          color: const Color(0xFF3A2A20),
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                          child: Text(
                            '以下源没搜全（结果可能不完整）：\n'
                            '${missing.map((s) => '· ${s.label}').join('\n')}',
                            style: const TextStyle(
                              color: Colors.amber,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      if (_videos.isEmpty)
                        const Expanded(
                          child: Center(
                            child: Text(
                              '这个作者暂无在线结果，换个名字试试',
                              style: TextStyle(color: Colors.white54),
                            ),
                          ),
                        )
                      else ...[
                        // 第 58 条：作者头像——真头像 > 第一条作品的封面 > 首字母圆圈。
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                          child: Row(
                            children: [
                              CircleAvatar(
                                radius: 28,
                                backgroundColor: Colors.pinkAccent,
                                backgroundImage:
                                    _videos.first.avatarOrCover.isNotEmpty
                                    ? NetworkImage(_videos.first.avatarOrCover)
                                    : null,
                                child: _videos.first.avatarOrCover.isEmpty
                                    ? Text(
                                        widget.author.isNotEmpty
                                            ? widget.author[0].toUpperCase()
                                            : '?',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 22,
                                        ),
                                      )
                                    : null,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      widget.author,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 17,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    Text(
                                      '${_videos.length} 条视频',
                                      style: const TextStyle(
                                        color: Colors.white54,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                        Expanded(
                          child: GridView.builder(
                            padding: const EdgeInsets.all(16),
                            gridDelegate:
                                const SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: 2,
                                  crossAxisSpacing: 12,
                                  mainAxisSpacing: 14,
                                  childAspectRatio: 16 / 13,
                                ),
                            itemCount: _videos.length,
                            itemBuilder: (_, i) => VideoCard(
                              item: _videos[i],
                              store: widget.store,
                              // 任务 9：来源角标明显化。
                              prominentSource: true,
                              onTap: () => Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => PlayerScreen(
                                    item: _videos[i],
                                    playlist: _videos,
                                    store: widget.store,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
        ],
      ),
    );
  }
}
