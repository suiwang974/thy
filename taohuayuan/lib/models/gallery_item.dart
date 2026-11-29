// 图集条目：画廊 / 章节 / 图片页。
// 图集源（nhentai、禁漫天堂、WNACG、秀人网、E-Hentai、Danbooru 系）的数据类型，
// 和 VideoItem 分开——画廊没有时长/直链，只有封面、作者、标签、章节、图片地址。
// 规则和 VideoItem 一样：没有的数据就留空/0，显示时写“未知”，不要编数字。

/// 一个画廊（本子 / 写真集 / 插画帖）。
class GalleryItem {
  final String id;
  final String title;
  final String subtitle;
  final String cover; // 封面图地址；'' = 没有封面，显示文字卡
  final String originalUrl;
  final int? width;
  final int? height;
  final String author; // 作者（多个作者用“、”连接；'' = 未知）
  final List<String> tags;
  final int views;
  final int likes;
  final int publishedAtMs;

  /// 总页数 / 图片数；0 = 源没给，未知，不许编。
  final int pageCount;

  /// 来源标识：nhentai / jm / wnacg / xiuren / ehentai / danbooru / gelbooru / yandere
  final String source;

  /// 在源站的画廊页地址。
  final String url;

  /// 语言（中文/日文/英文；'' = 未知）。
  final String language;

  const GalleryItem({
    required this.id,
    required this.title,
    this.subtitle = '',
    this.cover = '',
    this.originalUrl = '',
    this.width,
    this.height,
    this.author = '',
    this.tags = const [],
    this.views = 0,
    this.likes = 0,
    this.publishedAtMs = 0,
    this.pageCount = 0,
    required this.source,
    this.url = '',
    this.language = '',
  });

  GalleryItem copyWith({String? originalUrl, int? width, int? height}) =>
      GalleryItem(
        id: id,
        title: title,
        subtitle: subtitle,
        cover: cover,
        originalUrl: originalUrl ?? this.originalUrl,
        width: width ?? this.width,
        height: height ?? this.height,
        author: author,
        tags: tags,
        views: views,
        likes: likes,
        publishedAtMs: publishedAtMs,
        pageCount: pageCount,
        source: source,
        url: url,
        language: language,
      );

  /// 页数文案：有就 “[12页]”这种，没有就 ''（不显示、不编）。
  String get pageCountText => pageCount > 0 ? '$pageCount页' : '';

  /// 同一个图集就是同一个东西：卡片只按源+编号判断是不是同一条，
  /// 列表刷新重建对象时不许因此重解析封面（批 J-6：重试出图两三秒
  /// 又消失的根因就是 GalleryItem 没重写 ==，每次重建都当新条重解析）。
  @override
  bool operator ==(Object other) =>
      other is GalleryItem && other.source == source && other.id == id;

  @override
  int get hashCode => Object.hash(source, id);
}

/// 画廊里的一个章节（话 / 卷 / 分册）。单图站（Danbooru 系、Gelbooru）
// 只有一章，id 固定 '_'，标题“原图”。
class GalleryChapter {
  final String id;
  final String title;

  /// 这一章的图片数；0 = 未知。
  final int count;
  const GalleryChapter({required this.id, required this.title, this.count = 0});
}

/// 画廊详情：条目 + 章节列表 + 简介。
class GalleryDetail {
  final GalleryItem item;
  final List<GalleryChapter> chapters;
  final String description;
  const GalleryDetail({
    required this.item,
    this.chapters = const [],
    this.description = '',
  });
}

/// 画廊里的一张图（看图页用）。
class GalleryPage {
  /// 图片直链；e-hentai 的是单图页链接（/s/...），看图时再解析成直链。
  final String url;
  final int? width;
  final int? height;
  const GalleryPage({required this.url, this.width, this.height});
}

/// 图集分区：本子 / 美图 / CG。
enum GalleryCategory {
  /// 同人志、漫画本子。
  doujin,

  /// 写真、插画美图。
  photo,

  /// CG 图集。
  cg,
}
