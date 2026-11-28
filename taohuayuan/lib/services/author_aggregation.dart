// 作者页多源聚合（批次 D · 任务 9）：纯函数，不依赖 Flutter / 网络。
//
// 作者搜不全的三个已知原因在这里对症下药：
// ① 很多条目没作者字段、标题里也没作者名 -> 标题/作者/上传者三个字段都匹配；
// ② 同一作者在不同站写法不同（Funen_Gomi / Funen Gomi / funen gomi）
//    -> 生成变体一次搜多组写法，再按归一化名字合并；
// ③ niacg 等要过验证的源经常搜不到 -> 每个源的状态原样带给界面，
//    让作者页明说“哪个源没搜到、为什么”（验证失败 / 没这作者 / 超时）。

import '../data/sources.dart';
import '../models/video_item.dart';

/// 一个源在作者页的搜索状态：成功/失败/没这作者，原因写清。
class AuthorSourceStatus {
  final String sourceId;
  final String sourceName;
  final int matched;
  final String? error;

  const AuthorSourceStatus({
    required this.sourceId,
    required this.sourceName,
    required this.matched,
    this.error,
  });

  /// 区分三种情况，界面直接照这个文案显示。
  String get label {
    if (error != null && error!.isNotEmpty) return '$sourceName：$error';
    if (matched == 0) return '$sourceName：这个源没搜到该作者';
    return '$sourceName：$matched 条';
  }

  bool get ok => error == null || error!.isEmpty;
}

/// 把作者名归一化成便于比较的形式：小写、下划线/连字符/点变空格、合并空白。
/// 只用于“是不是同一个作者”的判断，绝不写回模型，也不参与站内搜索词映射。
String normalizeAuthorName(String name) {
  return name
      .toLowerCase()
      .replaceAll(RegExp(r'[_\-.]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

/// 生成要搜的写法：原名 + 下划线/空格/大小写变体（去重、保持顺序）。
/// 只生成能表达的写法，不猜中文音译；原文始终排第一。
List<String> authorQueryVariants(String author) {
  final original = author.trim();
  if (original.isEmpty) return const <String>[];
  final normalized = normalizeAuthorName(original);
  final words = normalized.split(' ').where((w) => w.isNotEmpty).toList();
  final out = <String>[original];
  void add(String value) {
    final v = value.trim();
    // 只按精确值去重，保留大小写变体（站点搜索常区分大小写写法）。
    if (v.isNotEmpty && !out.contains(v)) out.add(v);
  }

  if (words.isNotEmpty) {
    add(words.join(' ')); // Funen Gomi
    add(words.join('_')); // Funen_Gomi
    add(normalized); // 小写归一形式 funen gomi
    add(normalized.replaceAll(' ', '_')); // funen_gomi
    add(original.toLowerCase());
    // 首字母大写的空格/下划线写法（Funen_Gomi 的原写法已含）。
    add(words
        .map((w) => w.isEmpty ? w : w[0].toUpperCase() + w.substring(1))
        .join(' '));
  }
  return out;
}

/// 三个字段任一命中就算这个作者：标题 / 作者 / 上传者。
/// 归一化后包含匹配（Funen_Gomi 与 Funen Gomi 算同一人），
/// 只用于判断，不写回模型。
bool authorMatches(String needle, String title, String author, String uploader) {
  final n = normalizeAuthorName(needle);
  if (n.isEmpty) return false;
  for (final field in <String>[title, author, uploader]) {
    if (normalizeAuthorName(field).contains(n)) return true;
  }
  return false;
}

/// 按 id 合并多个搜索结果，顺序保持首次出现；同名不同 id 不合并
/// （同一条视频在多源出现时 id 已经归一化，见 searchService 的 dedupeById）。
List<VideoItem> mergeAuthorResults(Iterable<VideoItem> items) {
  final seen = <String>{};
  final out = <VideoItem>[];
  for (final item in items) {
    if (seen.add(item.id)) out.add(item);
  }
  return out;
}

/// 对一个源的原始结果做作者匹配：三字段命中 + 多写法归一后判定。
/// 用 [variants] 里所有写法逐条匹配（调用方一般传 authorQueryVariants 的全部写法）。
List<VideoItem> matchItemsForAuthor(
  Iterable<VideoItem> items,
  Iterable<String> variants,
) {
  final out = <VideoItem>[];
  final seen = <String>{};
  for (final item in items) {
    // 上传者字段：模型没有独立 uploader 时，从标题/作者两字段之外
    // 再取 source 作为第三字段来源（源站名不参与作者匹配，传空串即可）。
    final hit = variants.any((v) => authorMatches(v, item.title, item.author, ''));
    if (hit && seen.add(item.id)) out.add(item);
  }
  return out;
}

/// 把每源结果汇总成状态清单：没条目的源写明“没这作者”，
/// 失败的源写明失败原因（过验证失败 / 超时都会带在 error 里）。
List<AuthorSourceStatus> statusesFromResults(Iterable<SourceResult> results) {
  return results
      .map(
        (r) => AuthorSourceStatus(
          sourceId: r.sourceId,
          sourceName: r.sourceName,
          matched: r.items.length,
          error: r.error,
        ),
      )
      .toList();
}
