import 'package:http/http.dart' as http;

import '../transfer/download_candidate.dart';

/// L-1 播放上下文：传给播放器的不再是一个 URL 字符串，而是一套可刷新的
/// 播放上下文（GPT 第一轮第 2 条；第二轮第 19/20 条核对过官方依据）。
/// 区分“请求播放地址的 API 所需鉴权”和“请求视频字节所需鉴权”：
/// 前者由 refreshEntry/refreshKind 描述（过期后重新嗅探或重新解析的入口），
/// 后者由 headers 描述（已合并 referer/cookie 的有效请求头）。
enum PlaybackProtocol {
  /// HLS（.m3u8）。
  hls,

  /// DASH（.mpd）。
  dash,

  /// 渐进式文件（.mp4/.webm 等，可直接播）。
  progressive,

  /// 只是分片（.ts/.m4s），单个地址不能代表整片，不能当播放入口。
  segment,

  /// 扩展名和 MIME 都认不出来。
  unknown,
}

/// 清单内容判定结果（RFC 8216；第二轮第 15/16 条核对过定义）。
enum ManifestKind {
  /// 主清单：含 #EXT-X-STREAM-INF，组织多码率变体与可选音轨。
  master,

  /// 媒体清单：含 #EXTINF，列出媒体分片。
  media,

  /// 不是 HLS 清单。
  notManifest,
}

/// 过期后重新拿地址的路。
enum RefreshKind {
  /// 重新跑原生嗅探（默认：地址是浏览器会话里抓到的）。
  sniff,

  /// 重新跑静态解析器。
  resolve,
}

class PlaybackContext {
  /// 内容 ID（VideoItem.id）：刷新时按它找回原条目。
  final String contentId;

  /// 最终媒体入口（manifest 或渐进式文件地址）。
  final String entryUrl;

  final PlaybackProtocol protocol;
  final String? mime;
  final String? qualityLabel;

  /// 已合并 referer/cookie 的有效请求头（直接给 video_player 的 httpHeaders）。
  final Map<String, String> headers;

  /// Cookie 适用的 URL 范围（通常是详情页地址）；读到不等于播放器自动共享。
  final String? cookieScope;

  /// 签名地址到期时间（可空：不知道就按不过期处理，播失败再刷新）。
  final DateTime? expiresAt;

  /// 过期后重新拿地址的入口（通常是详情页地址）。
  final String refreshEntry;

  final RefreshKind refreshKind;

  /// 解析与播放用的网络出口（'proxy' / 'direct'，未知为 null）。
  final String? egress;

  /// 候选置信度（原生侧打分，见 CandidateNormalizer）。
  final double confidence;

  const PlaybackContext({
    required this.contentId,
    required this.entryUrl,
    required this.protocol,
    this.mime,
    this.qualityLabel,
    this.headers = const {},
    this.cookieScope,
    this.expiresAt,
    required this.refreshEntry,
    this.refreshKind = RefreshKind.sniff,
    this.egress,
    this.confidence = 0.5,
  });

  /// 签名过期了：不要当永久地址保存，按 refreshEntry 重新拿。
  bool get isExpired =>
      expiresAt != null && DateTime.now().isAfter(expiresAt!);

  /// 只是分片：不能当播放入口，要回查同一批候选里的清单地址。
  bool get isSegmentOnly => protocol == PlaybackProtocol.segment;

  /// 能直接交给播放器的入口（HLS/DASH/渐进式）。
  bool get isPlayableEntry =>
      protocol == PlaybackProtocol.hls ||
      protocol == PlaybackProtocol.dash ||
      protocol == PlaybackProtocol.progressive;

  /// 从原生嗅探候选建上下文：请求头复用候选自带的 effectiveHeaders
  ///（先放 headers，再用 referer 覆盖 Referer 键，再加 Cookie 键）。
  factory PlaybackContext.fromCandidate({
    required DownloadCandidate candidate,
    required String contentId,
    required String refreshEntry,
    RefreshKind refreshKind = RefreshKind.sniff,
    String? cookieScope,
    String? egress,
    String? qualityLabel,
  }) {
    return PlaybackContext(
      contentId: contentId,
      entryUrl: candidate.url,
      protocol: classifyEntryUrl(candidate.url, candidate.mime),
      mime: candidate.mime,
      qualityLabel: qualityLabel,
      headers: candidate.effectiveHeaders(),
      cookieScope: cookieScope ?? refreshEntry,
      expiresAt: candidate.expiresAt,
      refreshEntry: refreshEntry,
      refreshKind: refreshKind,
      egress: egress,
      confidence: candidate.confidence,
    );
  }

  /// 按扩展名 + MIME 判协议（纯函数）。注意：只看扩展名分不出主清单和
  /// 媒体清单——那是内容判定（classifyManifestContent）的事。
  static PlaybackProtocol classifyEntryUrl(String url, String? mime) {
    final lowerMime = (mime ?? '').toLowerCase();
    if (lowerMime.contains('mpegurl') ||
        lowerMime.contains('application/x-mpegurl')) {
      return PlaybackProtocol.hls;
    }
    if (lowerMime.contains('application/dash+xml')) {
      return PlaybackProtocol.dash;
    }
    final bare = url
        .toLowerCase()
        .split('#')
        .first
        .split('?')
        .first;
    if (bare.endsWith('.m3u8') || bare.endsWith('.m3u')) {
      return PlaybackProtocol.hls;
    }
    if (bare.endsWith('.mpd')) return PlaybackProtocol.dash;
    if (bare.endsWith('.mp4') ||
        bare.endsWith('.webm') ||
        bare.endsWith('.mkv') ||
        bare.endsWith('.mov') ||
        bare.endsWith('.m4v')) {
      return PlaybackProtocol.progressive;
    }
    if (bare.endsWith('.ts') || bare.endsWith('.m4s')) {
      return PlaybackProtocol.segment;
    }
    return PlaybackProtocol.unknown;
  }

  /// 按响应内容判清单（纯函数）：#EXT-X-STREAM-INF 出现即主清单，
  /// 只有 #EXTINF 即媒体清单；没有 #EXTM3U 就不是 HLS 清单。
  /// 主清单可能含独立音轨，只拿视频媒体清单可能漏声音——
  /// 所以挑候选时主清单优先（见 L-5）。
  static ManifestKind classifyManifestContent(String body) {
    if (!body.contains('#EXTM3U')) return ManifestKind.notManifest;
    if (body.contains('#EXT-X-STREAM-INF')) return ManifestKind.master;
    if (body.contains('#EXTINF')) return ManifestKind.media;
    return ManifestKind.notManifest;
  }

  /// 拉清单内容验主清单/媒体清单（L-5）：只看响应前 8KB，
  /// 不下载整段媒体。非 200 一律按不是清单处理。
  static Future<ManifestKind> fetchManifestKind(
    http.Client client,
    String url,
    Map<String, String> headers,
  ) async {
    try {
      final res = await client.get(Uri.parse(url), headers: headers);
      if (res.statusCode != 200) return ManifestKind.notManifest;
      final head = res.body.length > 8192
          ? res.body.substring(0, 8192)
          : res.body;
      return classifyManifestContent(head);
    } catch (_) {
      return ManifestKind.notManifest;
    }
  }

  /// 从一批嗅探候选里挑最好的播放入口（L-2/L-5，供 StreamResolver 用）。
  /// 规则：先过排除（广告/预览，调用方传 `Sniffer.isExcludedUrl`，
  /// 这里不直接引 sniffer.dart——它反向依赖 stream_resolver，
  /// 引进来就成循环依赖）；只留可直接播的入口（分片/未知不要）；
  /// 协议排序 HLS > DASH > 渐进式，同协议按置信度降序。
  /// 排第一的是 m3u8 时，若给了 manifestKind 就用内容验一下：
  /// 不是清单才降级（验失败、超时一律按“不知道”处理，不挡播放，
  /// 只靠扩展名照播——manifest 拉取本身也可能被站方拦）。
  static Future<PlaybackContext?> pickBest({
    required List<DownloadCandidate> candidates,
    required String contentId,
    required String refreshEntry,
    required bool Function(String url) isExcluded,
    Future<ManifestKind> Function(String url, Map<String, String> headers)?
        manifestKind,
  }) async {
    final contexts = <PlaybackContext>[];
    for (final c in candidates) {
      if (c.url.isEmpty) continue;
      if (isExcluded(c.url)) continue;
      final ctx = PlaybackContext.fromCandidate(
        candidate: c,
        contentId: contentId,
        refreshEntry: refreshEntry,
      );
      if (!ctx.isPlayableEntry) continue;
      contexts.add(ctx);
    }
    if (contexts.isEmpty) return null;
    contexts.sort((a, b) {
      final rank = _protocolRank(a.protocol).compareTo(
        _protocolRank(b.protocol),
      );
      if (rank != 0) return rank;
      return b.confidence.compareTo(a.confidence);
    });
    final top = contexts.first;
    if (top.protocol == PlaybackProtocol.hls && manifestKind != null) {
      ManifestKind kind;
      try {
        kind = await manifestKind(top.entryUrl, top.headers);
      } catch (_) {
        return top;
      }
      if (kind == ManifestKind.notManifest) {
        contexts.removeAt(0);
        if (contexts.isEmpty) return null;
        return contexts.first;
      }
    }
    return top;
  }

  static int _protocolRank(PlaybackProtocol p) {
    return switch (p) {
      PlaybackProtocol.hls => 0,
      PlaybackProtocol.dash => 1,
      PlaybackProtocol.progressive => 2,
      PlaybackProtocol.segment => 3,
      PlaybackProtocol.unknown => 4,
    };
  }
}
