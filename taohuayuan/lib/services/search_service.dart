import 'dart:async';
import 'dart:math';

import '../data/search_map.dart';
import '../data/sources.dart';
import '../models/video_item.dart';
import 'web_search.dart';

/// 排序方式。
enum SortOrder { relevance, newest, mostViewed, longest }

/// 搜索过滤条件（搜索页的过滤栏）。
/// - sourceIds 为空 = 查全部已启用的源（默认全选）。
/// - category 为空 = 不限分类。
/// - 时长：min/max 为 0 表示不限；时长未知的条目（durationSec=0）不被时长过滤掉，
///   因为源站没给数据，不能直接丢。
/// - hdOnly：只留 1080p+；分辨率未知的条目同样不丢（源站没给数据）。
class SearchFilters {
  final Set<String> sourceIds;

  /// “一个都不选”的标记：sourceIds 里只有这个值时表示全不选。
  /// 空集 = 全选（历史约定），所以全不选不能用空集表示，只能用标记。
  /// 搜索页点“全部”就是在“全选”和“全不选”之间切换。
  static const noneMarker = '__none__';

  /// 当前是不是“一个源都没选”。
  bool get selectsNone =>
      sourceIds.length == 1 && sourceIds.contains(noneMarker);
  final String category;
  final int minDurationSec;
  final int maxDurationSec;
  final bool hdOnly;
  final SortOrder sort;

  const SearchFilters({
    this.sourceIds = const {},
    this.category = '',
    this.minDurationSec = 0,
    this.maxDurationSec = 0,
    this.hdOnly = false,
    this.sort = SortOrder.relevance,
  });

  bool matches(VideoItem v) {
    if (category.isNotEmpty) {
      final terms = kCategories[category] ?? const [];
      final hay =
          '${v.title.toLowerCase()} ${v.keywords.join(' ').toLowerCase()}';
      final hit =
          hay.contains(category.toLowerCase()) ||
          terms.any((t) => hay.contains(t));
      if (!hit) return false;
    }
    if (minDurationSec > 0 &&
        v.durationSec > 0 &&
        v.durationSec < minDurationSec) {
      return false;
    }
    if (maxDurationSec > 0 &&
        v.durationSec > 0 &&
        v.durationSec > maxDurationSec) {
      return false;
    }
    if (hdOnly && v.resolution.isNotEmpty && !v.isHd) return false;
    return true;
  }

  /// 先过滤再按排序排。relevance 保持源站原顺序（不重排）。
  List<VideoItem> apply(List<VideoItem> items) {
    final out = items.where(matches).toList();
    switch (sort) {
      case SortOrder.newest:
        out.sort((a, b) => b.publishedAtMs.compareTo(a.publishedAtMs));
      case SortOrder.mostViewed:
        out.sort((a, b) => b.views.compareTo(a.views));
      case SortOrder.longest:
        out.sort((a, b) => b.durationSec.compareTo(a.durationSec));
      case SortOrder.relevance:
        break;
    }
    return out;
  }

  SearchFilters copyWith({
    Set<String>? sourceIds,
    String? category,
    int? minDurationSec,
    int? maxDurationSec,
    bool? hdOnly,
    SortOrder? sort,
  }) => SearchFilters(
    sourceIds: sourceIds ?? this.sourceIds,
    category: category ?? this.category,
    minDurationSec: minDurationSec ?? this.minDurationSec,
    maxDurationSec: maxDurationSec ?? this.maxDurationSec,
    hdOnly: hdOnly ?? this.hdOnly,
    sort: sort ?? this.sort,
  );
}

/// 多源搜索：默认查全部已启用的源，并行发出，结果随到随回。
/// - 每个源单独超时：普通源 8 秒，慢源（niacg、lianzu11、hanime1、hanimeone）
///   15 秒；超时的源跳过、不拖全场（返回一条带 error 的结果）；
/// - 慢源后台继续试：第一次失败后 2 秒试第 2 次、再 8 秒后试第 3 次，
///   成功了通过 onRetried 补回来，3 次都失败通过 onRetryFailed 告诉界面；
/// - 中文词映射走所有搜索路径（searchAll / searchPage / homeFeed 的兜底搜索
///   都先过 mapSearchQuery，33a1582 只接一条路导致供应商页搜“足” 0 结果的教训）。
class SearchService {
  /// 单个源最多等 8 秒，超时就跳过，不拖全场。
  static const sourceTimeout = Duration(seconds: 8);

  /// 慢源（niacg、lianzu11、hanime1、hanimeone：抓页面慢、还常被墙）
  /// 第一次放宽到 15 秒——用户只开这两个源时，8 秒一刀切会让两个都超时、
  /// 看起来全死了。放宽后首屏慢一点，但状态会显示“还在搜”，不无声停掉。
  static const slowSourceTimeout = Duration(seconds: 15);
  static const _slowSourceIds = {'niacg', 'lianzu11', 'hanime1', 'hanimeone'};

  /// 批 P-1：首页一次拼多少条——推荐 12 + 3D/国产/外国各 12 = 60，
  /// 再留去重/每源上限的余量。30 条时推荐+3D区先吃光，国产/外国区经常空
  /// （2026-11-29 用户真机截图）。只改截断数，不改抓取（各源本来就并行全抓）。
  static const homeFeedPageSize = 96;

  /// WebView 内搜索的源一次最多等 75 秒：Cloudflare 验证本身就要几秒，
  /// 三个源排队串行时后两个要等前面的；HTTP 源不受影响，先回来的先显示。
  /// WebSearchRunner 内部单次约 30 秒超时，75 秒是三源排队的上限。
  static const webSearchTimeout = Duration(seconds: 75);

  Duration _timeoutFor(Source s) {
    if (s.webViewOnly && webSearch != null) return webSearchTimeout;
    return _slowSourceIds.contains(s.id) ? slowSourceTimeout : sourceTimeout;
  }

  /// 第 41 条：WebView 内搜索的入口（搜索页/作者页挂一个隐藏 WebView 传进来）。
  /// 设了它，webViewOnly 的源（niacg、lianzu11、hanime）就参与搜索/翻页，
  /// 和普通源一样进结果列表；没设时保持老行为（只走内置浏览器按钮）。
  /// 注意：hanime1/hanimeone 是同一站两个镜像，只搜首选的 hanimeone.me
  /// （WebSearchRunner 内部过不了验证时自动切另一个镜像），不搜两份重结果。
  WebSearchHandler? webSearch;

  /// 参与 WebView 搜索的源：构造时传进来的 webViewOnly 源，hanime 只留首选镜像。
  List<Source> get webSearchSources =>
      _baseSources.where((s) => s.webViewOnly && s.id != 'hanime1').toList();

  /// 慢源后台最多再试次数（不含第一次）：第 1 次失败后 2 秒试第 2 次，
  /// 再失败 8 秒后试第 3 次；3 次都失败才算死，通过 onRetryFailed 告诉界面。
  static const maxRetries = 2;
  static const _retryDelays = [Duration(seconds: 2), Duration(seconds: 8)];

  /// 最近一次搜索/热门流里每个源花了多少毫秒（源 id -> 毫秒）。
  final Map<String, int> lastLatencies = {};

  /// 关掉的源（“我的”里的开关）：这些源不查、不出现在任何结果里。
  /// 之前只在搜索页过滤，推荐页和短视频用的 homeFeed 根本没过开关，
  /// 用户只开 Niacg/Lianzu11，推荐里照样出现 eporner——开关只是摆设。
  /// 现在服务层强制生效：推荐、短视频、搜索、追番、作者页全走这一道。
  final Set<String> disabledSources;

  /// 构造时传进来的源（只按开关过滤，不过 webViewOnly；`sources` 再按
  /// webSearch 有没有决定要不要把 webViewOnly 的源算进来——字段初始化时
  /// runner 还没挂上，`sources` 必须是 getter 才能晚点再算，第 41 条）。
  final List<Source> _baseSources;

  /// Network policy shared by recommendations and the shorts feed.
  static List<Source> networkAllowedSources(
    Iterable<Source> sources, {
    required bool proxyEnabled,
  }) =>
      // Unknown source IDs inherit domestic/direct defaults from Source.
      sources
          .where((s) => proxyEnabled || (s.isDomestic && !s.requiresProxy))
          .toList();

  /// 批次 E：SWAG / Shorties 在短视频流里的默认上限（各 ≤5%），可调。
  /// 两者份额都小于 RedGifs（批次 B 的约束），不能和 RedGifs 抢量。
  static const swagSharePercent = 5;
  static const shortiesSharePercent = 5;

  static List<VideoItem> composeQuotaPage({
    required Map<String, List<VideoItem>> bySource,
    required Iterable<Source> sources,
    required int pageSize,
    required int domesticPercent,
    required int foreignPercent,
    required int rule34ForeignSharePercent,
    int swagMaxPercent = swagSharePercent,
    int shortiesMaxPercent = shortiesSharePercent,
  }) {
    final sourceById = {for (final source in sources) source.id: source};
    final available = dedupeById([
      for (final entry in bySource.entries)
        if (sourceById.containsKey(entry.key)) ...entry.value,
    ]);
    if (available.any(
      (v) => const {'swag', 'shorties', 'redgifs'}.contains(v.source),
    )) {
      return _composeShortSources(
        available,
        sourceById,
        pageSize,
        domesticPercent,
        foreignPercent,
        rule34ForeignSharePercent,
        swagMaxPercent,
        shortiesMaxPercent,
      );
    }
    // Quotas shape a complete feed page. If the fetched batch cannot fill one,
    // retain its available results instead of dropping sources to meet ratios
    // that would round to zero (notably rule34 in small test/fallback batches).
    if (available.length <= pageSize) {
      return available;
    }

    final domestic = <VideoItem>[];
    final rule34 = <VideoItem>[];
    final foreign = <VideoItem>[];
    for (final entry in bySource.entries) {
      final source = sourceById[entry.key];
      if (source == null) continue;
      if (source.isDomestic) {
        domestic.addAll(entry.value);
      } else if (source.id == 'rule34videos') {
        rule34.addAll(entry.value);
      } else {
        foreign.addAll(entry.value);
      }
    }
    final foreignTarget = (pageSize * foreignPercent / 100).floor();
    final domesticCapacity = domestic.length < pageSize
        ? domestic.length
        : pageSize;
    // 批 P-4：国产 0% 时不再除以 domesticPercent（除零崩），外国直接取满目标。
    final foreignCapacityByDomestic = domesticPercent <= 0
        ? foreignTarget
        : (domesticCapacity * (100 - domesticPercent) / domesticPercent)
            .floor();
    final allowedForeign = foreignTarget < foreignCapacityByDomestic
        ? foreignTarget
        : foreignCapacityByDomestic;
    final rule34Target = (allowedForeign * rule34ForeignSharePercent / 100)
        .round();
    final selectedRule34 = rule34.take(rule34Target).toList();
    final selectedForeign = foreign
        .take(allowedForeign - selectedRule34.length)
        .toList();
    final foreignCount = selectedRule34.length + selectedForeign.length;
    final domesticCount = domestic.length < pageSize - foreignCount
        ? domestic.length
        : pageSize - foreignCount;
    final selectedDomestic = domestic.take(domesticCount).toList();
    return dedupeById([
      ...selectedDomestic,
      ...selectedRule34,
      ...selectedForeign,
    ]);
  }

  /// Apply E's caps after taste/history/duration filtering and page dedupe.
  /// The denominator is always the displayed list, never the requested size.
  static List<VideoItem> limitShortSourceShares(List<VideoItem> items, {
    int swagMaxPercent = swagSharePercent,
    int shortiesMaxPercent = shortiesSharePercent,
  }) {
    var output = items;
    while (true) {
      final reds = output.where((v) => v.source == 'redgifs').length;
      final counts = <String, int>{};
      final next = output.where((v) {
        final percent = switch (v.source) {
          'swag' => swagMaxPercent,
          'shorties' => shortiesMaxPercent,
          _ => null,
        };
        if (percent == null) return true;
        final count = (counts[v.source] ?? 0) + 1;
        counts[v.source] = count;
        return count <= (output.length * percent.clamp(0, 100) / 100).floor() && count < reds;
      }).toList();
      if (next.length == output.length) return next;
      output = next;
    }
  }

  // Preserve A's composer for ordinary sources. E's new sources need strict
  // caps against the actual output length, including partial/loading pages.
  static List<VideoItem> _composeShortSources(
    List<VideoItem> available, Map<String, Source> sources, int pageSize,
    int domesticPercent,
    int foreignPercent,
    int rule34Share,
    int swagPercent,
    int shortiesPercent,
  ) {
    if (pageSize <= 0) return [];
    final domestic = available
        .where(
      (v) => sources[v.source]?.isDomestic ?? false,
    ).toList();
    final foreign = available
        .where(
      (v) => !(sources[v.source]?.isDomestic ?? false),
    ).toList();
    // 批 P-4：国产占比不再夹回 70（2026-11-29 他亲口定「别把它锁死了」）——
    // 用户设 30 就是 30。国外 100% 时 capacity 不再除以 0，直接取整页。
    final domesticPct = domesticPercent.clamp(0, 100);
    final foreignLimit = foreignPercent.clamp(0, 100 - domesticPct);
    final capacity = foreignLimit >= 100
        ? pageSize
        : (domestic.length * foreignLimit / (100 - foreignLimit)).floor();
    final target = ((pageSize * foreignLimit / 100).floor()).clamp(0, capacity);
    final small = <VideoItem>[];
    for (final (source, percent) in [
      ('swag', swagPercent),
      ('shorties', shortiesPercent),
    ]) {
      small.addAll(
        foreign
            .where((v) => v.source == source)
            .take((pageSize * percent.clamp(0, 100) / 100).floor()),
      );
    }
    final rule = foreign
        .where((v) => v.source == 'rule34videos')
        .take((target * rule34Share.clamp(0, 100) / 100).round());
    final rest = foreign.where(
      (v) => !const {'swag', 'shorties', 'rule34videos'}.contains(v.source),
    ).toList();
    // Give the larger RedGifs share a slot before the two small sources;
    // upstream completion order must not make their required anchor disappear.
    final red = rest.where((v) => v.source == 'redgifs').toList();
    final maxSmall = max(small.where((v) => v.source == 'swag').length,
        small.where((v) => v.source == 'shorties').length);
    final reservedRed = red.take(maxSmall + 1).toList();
    final reservedIds = reservedRed.map((v) => v.id).toSet();
    var selected = <VideoItem>[
      ...rule, ...reservedRed, ...small,
      ...rest.where((v) => !reservedIds.contains(v.id)),
    ].take(target).toList();
    var output = <VideoItem>[];
    // Removing a capped source changes the denominator. Iterate until every
    // cap holds on the final page; spare domestic items fill released slots.
    for (var pass = 0; pass <= pageSize; pass++) {
      output = [...domestic.take(pageSize - selected.length), ...selected];
      final reds = selected.where((v) => v.source == 'redgifs').length;
      final counters = <String, int>{};
      final next = selected.where((v) {
        final percent = switch (v.source) {
          'swag' => swagPercent,
          'shorties' => shortiesPercent,
          _ => null,
        };
        if (percent == null) return true;
        final cap = (output.length * percent.clamp(0, 100) / 100).floor();
        final count = (counters[v.source] ?? 0) + 1;
        counters[v.source] = count;
        return count <= cap && count < reds;
    }).toList();
      if (next.length == selected.length) break;
      selected = next;
    }
    return output;
  }

  /// 能参与搜索的源：没设 webSearch 时只有 HTTP 源（webViewOnly 的源会被 WAF
  /// 拦，搜了也是误导人的“0 条”）；设了 webSearch，webViewOnly 的源也进来
  /// 走 WebView 搜索。hanime 两个镜像只留首选的 hanimeone.me（另一个由
  /// WebSearchRunner 内部当备选），不搜两份重结果。
  /// 批 Q-6：按 allSources() 的自然顺序返回，不再把 web 源追加在行尾——
  /// 之前 Niacg、Lianzu11、Hanime 排在 16 个 chips 后面，用户横滑翻不到，
  /// 以为“搜索有三个源都没有加进去”。现在 Niacg 第 3、Lianzu11 第 4、
  /// Hanime（hanimeone）第 6，一眼就看得到。
  List<Source> get sources {
    if (webSearch == null) {
      return _baseSources.where((s) => !s.webViewOnly).toList();
    }
    return _baseSources.where((s) => s.id != 'hanime1').toList();
  }

  /// HTTP 能查的源（已启用、且不是 webViewOnly；webSearch 设了时，
  /// webViewOnly 的源也留下来走 WebView 搜索——第 41 条）。
  /// webViewOnly 的源（niacg、lianzu11、hanime1、hanimeone）会被 WAF/
  /// Cloudflare 按 TLS 指纹拦，纯 HTTP 请求永远拿不到真结果，只会产出
  /// 误导人的“0 条”——所以没设 webSearch 时 HTTP 搜索/热门根本不查它们
  /// （2026-11-09 定），它们只走内置浏览器（见 webSources）。
  SearchService({
    List<Source>? sources,
    Set<String> disabledSources = const {},
    this.webSearch,
  }) : disabledSources = disabledSources,
       _baseSources = (sources ?? allSources())
           .where((s) => !disabledSources.contains(s.id))
           .toList();

  /// 单个源怎么查（第 41 条）：webViewOnly 的源走 WebView 搜索，
  /// 其他源走原来的 HTTP 搜索/翻页。
  Future<SourceResult> _searchSource(Source s, String query, {int page = 1}) {
    if (s.webViewOnly && webSearch != null) {
      return webSearch!.search(s, query, page: page);
    }
    return page <= 1 ? s.search(query) : s.searchPage(query, page);
  }

  /// 需要走内置浏览器的源（已启用、webViewOnly）：搜索页给它们放按钮，
  /// 不参与 HTTP 搜索，不在状态条里报“0 条”。
  List<Source> get webSources => (allSources())
      .where((s) => !disabledSources.contains(s.id) && s.webViewOnly)
      .toList();

  /// 搜一次：先把中文词映射成英文，再并行查所有源。
  /// 每当某个源返回，就调一次 onResult（带着目前为止的全部结果，先回来的先显示）。
  /// 慢的源后台继续试：超时/失败的源不挡首屏，2 秒后试第 2 次、再 8 秒后试
  /// 第 3 次，成功了通过 onRetried 补回来；3 次都失败通过 onRetryFailed
  /// 告诉界面“已试 3 次”，不让用户对着空白页猜。
  Future<List<SourceResult>> searchAll(
    String rawQuery, {
    SearchFilters? filters,
    void Function(List<SourceResult> partial)? onResult,
    void Function(SourceResult retried)? onRetried,
    void Function(SourceResult failed)? onRetryFailed,
  }) async {
    final query = mapSearchQuery(rawQuery);
    final active = _activeSources(filters);
    final done = <SourceResult>[];
    // 第 36 条：跨源/跨页合并时去重（同一视频在多源/多页出现，id 现在
    // 是归一化的视频 key，dedupeById 能认出来；不去重总数会对不上）。
    final seenIds = <String>{};
    await Future.wait(
      active.map((s) async {
        final sw = Stopwatch()..start();
        SourceResult r;
        try {
          r = await _searchSource(s, query).timeout(_timeoutFor(s));
        } on TimeoutException {
          r = SourceResult(
            sourceId: s.id,
            sourceName: s.name,
            error: '超时（${_timeoutFor(s).inSeconds}秒）',
          );
        } catch (e) {
          r = SourceResult(
            sourceId: s.id,
            sourceName: s.name,
            error: e.toString(),
          );
        }
        sw.stop();
        lastLatencies[s.id] = sw.elapsedMilliseconds;
        final filtered = filters != null ? filters.apply(r.items) : r.items;
        final items = filtered.where((v) => seenIds.add(v.id)).toList();
        r = SourceResult(
          sourceId: r.sourceId,
          sourceName: r.sourceName,
          items: items,
          error: r.error,
          elapsedMs: sw.elapsedMilliseconds,
          rawItemCount: filtered.length,
        );
        done.add(r);
        onResult?.call(List.of(done));
      }),
    );
    if (onRetried != null || onRetryFailed != null) {
      for (final r in done.where((r) => r.error != null)) {
        final s = active.firstWhere((e) => e.id == r.sourceId);
        if (s.webViewOnly) {
          onRetryFailed?.call(r); // Runner already performed its two retries.
        } else {
          unawaited(_retrySearch(s, query, filters, onRetried, onRetryFailed));
        }
      }
    }
    return done;
  }

  Future<void> _retrySearch(
    Source s,
    String query,
    SearchFilters? filters,
    void Function(SourceResult)? onRetried,
    void Function(SourceResult)? onRetryFailed,
  ) async {
    String lastError = '失败';
    for (var attempt = 0; attempt < maxRetries; attempt++) {
      await Future.delayed(_retryDelays[attempt]);
      try {
        final sw = Stopwatch()..start();
        final r = await _searchSource(s, query).timeout(_timeoutFor(s));
        sw.stop();
        lastLatencies[s.id] = sw.elapsedMilliseconds;
        if (r.items.isEmpty && r.error == null) {
          // 空结果不是失败：确实没结果，不继续试了。
          onRetryFailed?.call(
            SourceResult(sourceId: s.id, sourceName: s.name, error: '没结果'),
          );
          return;
        }
        if (r.items.isEmpty) {
          lastError = r.error ?? '失败';
          continue;
        }
        onRetried?.call(
          SourceResult(
            sourceId: r.sourceId,
            sourceName: r.sourceName,
            items: filters != null ? filters.apply(r.items) : r.items,
            elapsedMs: sw.elapsedMilliseconds,
          ),
        );
        return;
      } on TimeoutException {
        lastError = '超时（${_timeoutFor(s).inSeconds}秒）';
      } catch (e) {
        lastError = e.toString();
      }
    }
    // 3 次都失败：把最终原因告诉界面，状态从“后台再试”改成“已试 3 次”。
    onRetryFailed?.call(
      SourceResult(
        sourceId: s.id,
        sourceName: s.name,
        error: '$lastError，已试 ${maxRetries + 1} 次',
      ),
    );
  }

  /// 分页搜第 page 页（搜索页“加载更多”用）：每个源只抓这一页，并行返回合并后的条目。
  Future<List<VideoItem>> searchPage(
    String rawQuery,
    int page, {
    SearchFilters? filters,
    bool proxyEnabled = true,
    int domesticQuotaPercent = 70,
    int foreignQuotaPercent = 30,
    int rule34ForeignSharePercent = 40,
    int pageSize = 30,
    bool applyFeedQuotas = false,
    int swagMaxPercent = swagSharePercent,
    int shortiesMaxPercent = shortiesSharePercent,
  }) async {
    final query = mapSearchQuery(rawQuery);
    final active = networkAllowedSources(
      _activeSources(filters),
      proxyEnabled: proxyEnabled,
    );
    final results = await Future.wait(
      active.map((s) async {
        try {
          return await _searchSource(
            s,
            query,
            page: page,
          ).timeout(_timeoutFor(s));
        } catch (_) {
          return SourceResult(sourceId: s.id, sourceName: s.name);
        }
      }),
    );
    final items = applyFeedQuotas
        ? composeQuotaPage(
            bySource: {
              for (final result in results) result.sourceId: result.items,
            },
            sources: active,
            pageSize: pageSize,
            domesticPercent: domesticQuotaPercent,
            foreignPercent: foreignQuotaPercent,
            rule34ForeignSharePercent: rule34ForeignSharePercent,
            swagMaxPercent: swagMaxPercent,
            shortiesMaxPercent: shortiesMaxPercent,
          )
        : dedupeById(results.expand((result) => result.items).toList());
    return filters == null ? items : filters.apply(items);
  }

  /// 首页推荐流：各源并行取热门。
  /// 有 home() 的源走 home()；没有的（niacg 首页无列表、xvideos 等）走默认词搜索兜底，
  /// 默认词按源的站内偏好分（3D 站搜 3d、综合站搜足控/亚洲），冷启动口味一致。
  /// 每当某个源回结果就调一次 onResult，先回来的先显示；单个源 8 秒超时跳过。
  /// 慢的源后台再试：没回结果的源 2 秒后再试一次，成功了通过 onRetried 把新条目补回来。
  /// 按 id 去重（同一条不要在推荐流里出现两次）：保留第一次出现的位置。
  static List<VideoItem> dedupeById(List<VideoItem> items) {
    final seen = <String>{};
    return items.where((v) => seen.add(v.id)).toList();
  }

  /// 轮换用的词：每次刷新按 rotation 换词、换页，别每次都拿同一批最热。
  /// rotation 1–5 换词（第 1 页），6–10 同批词翻第 2 页，11–15 第 3 页，
  /// 之后循环。eporner 的 home(page) 直接翻最热页，其他源走 searchPage。
  static const _rotationQueries = ['footjob', '3d', 'asian', 'foot', 'femdom'];
  static String _rotationQuery(int rotation) =>
      _rotationQueries[rotation % _rotationQueries.length];
  static int _rotationPage(int rotation) =>
      1 + (rotation ~/ _rotationQueries.length) % 3;

  /// 某个源的一次推荐取数：rotation 0 走老路（home + 默认词兜底）；
  /// rotation > 0 走轮换（换词翻页搜，空了回落 home(page)，再空回落默认词）。
  Future<SourceResult> _fetchHome(Source s, int rotation) async {
    if (s.webViewOnly && webSearch != null) {
      final query = rotation <= 0
          ? _defaultQueryFor(s.id)
          : _rotationQuery(rotation);
      return webSearch!
          .search(
            s,
            mapSearchQuery(query),
            page: rotation <= 0 ? 1 : _rotationPage(rotation),
          )
          .timeout(_timeoutFor(s));
    }
    if (rotation <= 0) {
      var r = await s.home().timeout(_timeoutFor(s));
      if (r.items.isEmpty) {
        r = await s
            .search(mapSearchQuery(_defaultQueryFor(s.id)))
            .timeout(_timeoutFor(s));
      }
      return r;
    }
    var r = await s
        .searchPage(
          mapSearchQuery(_rotationQuery(rotation)),
          _rotationPage(rotation),
        )
        .timeout(_timeoutFor(s));
    if (r.items.isEmpty) {
      r = await s.home(page: _rotationPage(rotation)).timeout(_timeoutFor(s));
    }
    if (r.items.isEmpty) {
      r = await s
          .search(mapSearchQuery(_defaultQueryFor(s.id)))
          .timeout(_timeoutFor(s));
    }
    return r;
  }

  Future<List<VideoItem>> homeFeed({
    void Function(List<VideoItem> partial)? onResult,
    void Function(List<VideoItem> extra)? onRetried,
    int rotation = 0,
    String? firstSourceId,
    bool proxyEnabled = true,
    int domesticQuotaPercent = 70,
    int foreignQuotaPercent = 30,
    int rule34ForeignSharePercent = 40,
    int pageSize = 30,
    int swagMaxPercent = swagSharePercent,
    int shortiesMaxPercent = shortiesSharePercent,
    void Function(String sourceId, String reason)? onSourceSkipped,
    // 批 M-3：首页刷新默认仍全量（含 webViewOnly）；首页传 false 时跳过
    // webViewOnly 源——每次刷新都在隐藏 WebView 里整页下一遍，流量大头。
    // webViewOnly 源等用户点进分区列表页（HomeCategoryScreen）时再嗅。
    bool includeWebViewSources = true,
  }) async {
    final bySource = <String, List<VideoItem>>{};
    final failed = <Source>[];
    // 批次 E：webViewOnly 的源走隐藏 WebView 供片管线；其余源走 HTTP 热门/搜索。
    final eligibleSources = networkAllowedSources(
      sources,
      proxyEnabled: proxyEnabled,
    );
    final feedSources = includeWebViewSources
        ? eligibleSources
        : eligibleSources.where((s) => !s.webViewOnly).toList();
    await Future.wait(
      feedSources.map((s) async {
        final sw = Stopwatch()..start();
        SourceResult r;
        try {
          if (s.webViewOnly) {
            final handler = webSearch!;
            r = handler is WebSearchRunner && rotation <= 0
                ? await handler.fetchFeed(s)
                : await handler.search(
                    s,
                    mapSearchQuery(
                      rotation <= 0
                          ? _defaultQueryFor(s.id)
                          : _rotationQuery(rotation),
                    ),
                  );
          } else {
            r = await _fetchHome(s, rotation);
        }
        } catch (e) {
          r = SourceResult(sourceId: s.id, sourceName: s.name, error: '$e');
        }
        sw.stop();
        lastLatencies[s.id] = sw.elapsedMilliseconds;
        if (r.items.isNotEmpty) {
          bySource[s.id] = r.items;
          onResult?.call(
            composeQuotaPage(
              bySource: bySource,
              sources: eligibleSources,
              pageSize: pageSize,
              domesticPercent: domesticQuotaPercent,
              foreignPercent: foreignQuotaPercent,
              rule34ForeignSharePercent: rule34ForeignSharePercent,
              swagMaxPercent: swagMaxPercent,
              shortiesMaxPercent: shortiesMaxPercent,
            ),
          );
        } else if (s.webViewOnly) {
          onSourceSkipped?.call(s.id, r.error ?? '该源没搜到：没有匹配条目');
        } else {
          failed.add(s);
        }
      }),
    );
    if (onRetried != null) {
      for (final s in failed) {
        unawaited(
          _retryHome(s, (extra) {
            bySource[s.id] = extra;
            onRetried(
              composeQuotaPage(
                bySource: bySource,
                sources: eligibleSources,
                pageSize: pageSize,
                domesticPercent: domesticQuotaPercent,
                foreignPercent: foreignQuotaPercent,
                rule34ForeignSharePercent: rule34ForeignSharePercent,
                swagMaxPercent: swagMaxPercent,
                shortiesMaxPercent: shortiesMaxPercent,
              ),
            );
          }, rotation),
        );
      }
    }
    final result = composeQuotaPage(
      bySource: bySource,
      sources: eligibleSources,
      pageSize: pageSize,
      domesticPercent: domesticQuotaPercent,
      foreignPercent: foreignQuotaPercent,
      rule34ForeignSharePercent: rule34ForeignSharePercent,
      swagMaxPercent: swagMaxPercent,
      shortiesMaxPercent: shortiesMaxPercent,
    );
    if (firstSourceId == null || firstSourceId.isEmpty) return result;
    // 稳定分区：只按来源排，条目之间的相对顺序不变。
    final first = <VideoItem>[];
    final rest = <VideoItem>[];
    for (final it in result) {
      if (it.source == firstSourceId) {
        first.add(it);
      } else {
        rest.add(it);
      }
    }
    return [...first, ...rest];
  }

  Future<void> _retryHome(
    Source s,
    void Function(List<VideoItem>) onRetried,
    int rotation,
  ) async {
    for (var attempt = 0; attempt < maxRetries; attempt++) {
      await Future.delayed(_retryDelays[attempt]);
      try {
        final sw = Stopwatch()..start();
        final r = await _fetchHome(s, rotation);
        sw.stop();
        lastLatencies[s.id] = sw.elapsedMilliseconds;
        if (r.items.isNotEmpty) {
          onRetried(dedupeById(r.items));
          return;
        }
      } catch (_) {
        // 3 次都失败就安静收尾，不打扰用户。
      }
    }
  }

  List<Source> _activeSources(SearchFilters? filters) {
    if (filters == null || filters.sourceIds.isEmpty) return sources;
    if (filters.selectsNone) return [];
    return sources.where((s) => filters.sourceIds.contains(s.id)).toList();
  }

  static String _defaultQueryFor(String sourceId) {
    switch (sourceId) {
      case 'niacg':
      case 'lianzu11':
      case 'rule34videos':
      case 'hanime1':
      case 'hanimeone':
        return '3d';
      case 'xhamster':
      case 'spankbang':
        return 'asian';
      default:
        return 'footjob';
    }
  }
}
