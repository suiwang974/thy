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
) => items.where((item) {
  if (disabled.contains(item.source)) return false;
  if (section == '推荐') return true;
  if (section == '短视频区') return isVerticalShort(item);
  return homeSectionSources[section]?.contains(item.source) ?? false;
}).toList();
