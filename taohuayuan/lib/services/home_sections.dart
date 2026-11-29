import '../models/video_item.dart';
import 'shorts_feed.dart';

const homeSectionSources = <String, Set<String>>{
  '推荐': {},
  '3D区': {
    'rule34videos',
    'redgifs',
    'kfan2',
    '91hub',
    'niacg',
    'iwara',
    'hentaihaven',
    'gamcore',
  },
  '国产区': {
    'kfan2',
    '91hub',
    'lianzu11',
    'porn91',
    'drama91',
    'cool18',
    'cosplaytele',
    'chub',
  },
  '外国区': {
    'eporner',
    'pornhub',
    'xvideos',
    'xhamster',
    'spankbang',
    'jable',
    'missav',
    'supjav',
    'av123',
    'ixxx',
    'thumbzilla',
    'tubesafari',
    'tikporn',
  },
  '短视频区': shortStreamSourceIds,
};

List<VideoItem> homeSectionItems(
  String section,
  Iterable<VideoItem> items,
  Set<String> disabled,
) {
  final seen = _DisplaySeen();
  return items.where((item) {
    if (disabled.contains(item.source)) return false;
    final eligible =
        section == '推荐' ||
        (section == '短视频区'
            ? isVerticalShort(item)
            : (homeSectionSources[section]?.contains(item.source) ?? false));
    return eligible && seen.add(item);
  }).toList();
}

/// Reserve only cards actually rendered on the home shelves. More/list pages
/// keep the complete category feed; recommendations have first claim.
Map<String, List<VideoItem>> homeDisplaySections(
  Iterable<VideoItem> ranked,
  Iterable<VideoItem> shorts,
  Set<String> disabled, {
  int limit = 12,
}) {
  final seen = _DisplaySeen();
  return {
    for (final section in homeSectionSources.keys)
      section: homeSectionItems(
        section,
        section == '短视频区' ? shorts : ranked,
        disabled,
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
