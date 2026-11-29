import '../models/video_item.dart';
import 'shorts_feed.dart';

const homeSectionSources = <String, Set<String>>{
  '推荐': {},
  // 批 N-7b：名单里只留 App 里真实存在的源。gamcore、
  // porn91/drama91/cool18/cosplaytele/chub、jable/missav/supjav/av123/
  // ixxx/thumbzilla/tubesafari 在 Hentai-Park 插件里有、App 没接，写进来
  // 也匹配不到任何视频（等批 G 接）；tikporn 已注册、niacg 存在，都保留。
  // 批 G-1：iwara 已接，进 3D 区。批 G-2：hentaihaven 已接，进 3D 区。
  // 批 P-2：91Hub 踢出 3D 区——它首页没有任何 3D 分区，全是真人分类，
  // 之前按源名硬划进来，真人片就混进了 3D区（2026-11-29 用户真机截图）。
  '3D区': {
    'rule34videos',
    'redgifs',
    'kfan2',
    'niacg',
    // 批 G-1：iwara 进 3D 区。
    'iwara',
    // 批 G-2：hentaihaven 进 3D 区。
    'hentaihaven',
  },
  '国产区': {
    'kfan2',
    '91hub',
    'lianzu11',
  },
  '外国区': {
    'eporner',
    'pornhub',
    'xvideos',
    'xhamster',
    'spankbang',
    'tikporn',
  },
  '短视频区': shortStreamSourceIds,
};

List<VideoItem> homeSectionItems(
  String section,
  Iterable<VideoItem> items,
  Set<String> disabled, {
  // 批 N-7a：推荐每源上限（默认不限）。国产配额 70% 但信息流里国产只有
  // kfan2+91hub 能出片（niacg/lianzu11 为省流量被排除），不限源的话推荐
  // 前 12 条全被他俩占。被截掉的条不进本区返回列表 → 外层跨区 seen 没记
  // 它 → 仍能进 3D 区/国产区/外国区。
  int? perSourceCap,
  // 批 L-6：不重复——这些 id 不进本区（首页开关开着时传观看历史 id）。
  Set<String> excludeIds = const {},
  // 批 Q-6：分区选源——只留这些源的条（空/null = 不过滤，全部）。
  Set<String>? onlySources,
}) {
  final seen = _DisplaySeen();
  final kept = <VideoItem>[];
  final perSource = <String, int>{};
  for (final item in items) {
    if (disabled.contains(item.source)) continue;
    if (excludeIds.contains(item.id)) continue;
    if (onlySources != null &&
        onlySources.isNotEmpty &&
        !onlySources.contains(item.source)) {
      continue;
    }
    var eligible =
        section == '推荐' ||
        (section == '短视频区'
            ? isVerticalShort(item)
            : (homeSectionSources[section]?.contains(item.source) ?? false));
    // 批 P-2：3D区按内容分——标了“国产”的条目是真人片，不进 3D区；
    // 国产区反过来，标了“动漫”的不进（看番动漫分区的条目归 3D区）。
    // 标签只有看番首页解析会打（P-2），别处不设，不误伤；没打标签的
    // （搜索结果、顶部轮播）保持老行为，两个区都能进。
    if (eligible && section == '3D区' && item.keywords.contains('国产')) {
      eligible = false;
    }
    if (eligible && section == '国产区' && item.keywords.contains('动漫')) {
      eligible = false;
    }
    if (!eligible || !seen.add(item)) continue;
    if (perSourceCap != null) {
      final count = (perSource[item.source] ?? 0) + 1;
      if (count > perSourceCap) continue;
      perSource[item.source] = count;
    }
    kept.add(item);
  }
  return kept;
}

/// Reserve only cards actually rendered on the home shelves. More/list pages
/// keep the complete category feed; recommendations have first claim.
Map<String, List<VideoItem>> homeDisplaySections(
  Iterable<VideoItem> ranked,
  Iterable<VideoItem> shorts,
  Set<String> disabled, {
  int limit = 12,
  // 批 L-6：不重复——这些 id 哪个区都不进。
  Set<String> excludeIds = const {},
  // 批 Q-6：分区选源——每区只留选中的源（空 = 不过滤，全部）。
  Map<String, Set<String>>? onlySourcesBySection,
}) {
  final seen = _DisplaySeen();
  return {
    for (final section in homeSectionSources.keys)
      section: homeSectionItems(
        section,
        section == '短视频区' ? shorts : ranked,
        disabled,
        // 批 N-7a：推荐每源最多 3 条（12 个位置至少 4 个源才填满）。
        perSourceCap: section == '推荐' ? 3 : null,
        excludeIds: excludeIds,
        onlySources: onlySourcesBySection?[section],
      ).where(seen.add).take(limit).toList(),
  };
}

class _DisplaySeen {
  final _keys = <String>{};
  bool add(VideoItem item) {
    final keys = <String>[if (item.id.isNotEmpty) 'id:${item.id}'];
    final url = VideoItem.canonicalSourceUrl(item.pageUrl, item.source);
    final uri = url == null ? null : Uri.tryParse(url);
    if (uri != null && uri.hasAuthority) {
      keys.add(
        'page:${uri.replace(fragment: '').toString().replaceFirst(RegExp(r'/+$'), '')}',
      );
    }
    if (keys.isEmpty) keys.add('title:${item.source}:${item.title}');
    if (keys.any(_keys.contains)) return false;
    _keys.addAll(keys);
    return true;
  }
}
