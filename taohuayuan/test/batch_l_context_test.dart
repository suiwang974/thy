import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:taohuayuan/playback/playback_context.dart';
import 'package:taohuayuan/transfer/download_candidate.dart';

/// 批 L-1：播放上下文（纯逻辑，不碰网络与原生）。
/// 覆盖：入口协议判定、清单内容判定、过期、请求头合并、候选转换、
/// 清单内容拉取（MockClient）、候选挑最好的入口（pickBest）。

const _masterBody = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360
360p.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720
720p.m3u8
''';

const _mediaBody = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:10
#EXTINF:10.0,
seg0.ts
#EXTINF:10.0,
seg1.ts
''';

void main() {
  group('classifyEntryUrl', () {
    test('mp4/webm 是渐进式，可直接播', () {
      expect(
        PlaybackContext.classifyEntryUrl(
          'https://cdn.example.com/v/video_720p.mp4?token=abc',
          'video/mp4',
        ),
        PlaybackProtocol.progressive,
      );
      expect(
        PlaybackContext.classifyEntryUrl(
          'https://cdn.example.com/v/clip.webm',
          null,
        ),
        PlaybackProtocol.progressive,
      );
    });

    test('m3u8 是 HLS，扩展名和 MIME 都认', () {
      expect(
        PlaybackContext.classifyEntryUrl(
          'https://cdn.example.com/hls/master.m3u8',
          null,
        ),
        PlaybackProtocol.hls,
      );
      expect(
        PlaybackContext.classifyEntryUrl(
          'https://cdn.example.com/hls/list',
          'application/x-mpegURL',
        ),
        PlaybackProtocol.hls,
      );
    });

    test('mpd 是 DASH', () {
      expect(
        PlaybackContext.classifyEntryUrl(
          'https://cdn.example.com/dash/manifest.mpd',
          'application/dash+xml',
        ),
        PlaybackProtocol.dash,
      );
    });

    test('ts/m4s 只是分片，不能当播放入口', () {
      final ts = PlaybackContext.classifyEntryUrl(
        'https://cdn.example.com/hls/seg12.ts',
        'video/mp2t',
      );
      expect(ts, PlaybackProtocol.segment);
      final m4s = PlaybackContext.classifyEntryUrl(
        'https://cdn.example.com/dash/seg12.m4s',
        null,
      );
      expect(m4s, PlaybackProtocol.segment);
    });

    test('认不出的地址是 unknown', () {
      expect(
        PlaybackContext.classifyEntryUrl(
          'https://cdn.example.com/v/12345',
          null,
        ),
        PlaybackProtocol.unknown,
      );
    });
  });

  group('classifyManifestContent', () {
    test('含 STREAM-INF 是主清单', () {
      expect(
        PlaybackContext.classifyManifestContent(_masterBody),
        ManifestKind.master,
      );
    });

    test('只有 EXTINF 是媒体清单', () {
      expect(
        PlaybackContext.classifyManifestContent(_mediaBody),
        ManifestKind.media,
      );
    });

    test('没有 EXT M3U 不是清单', () {
      expect(
        PlaybackContext.classifyManifestContent('{"ok":true}'),
        ManifestKind.notManifest,
      );
      expect(
        PlaybackContext.classifyManifestContent(''),
        ManifestKind.notManifest,
      );
    });
  });

  group('PlaybackContext.fromCandidate', () {
    test('请求头合并：referer 覆盖 Referer 键，cookies 拼 Cookie 键', () {
      final ctx = PlaybackContext.fromCandidate(
        candidate: const DownloadCandidate(
          url: 'https://cdn.example.com/hls/master.m3u8',
          headers: {'User-Agent': 'UA', 'Referer': 'https://old.example/'},
          referer: 'https://site.example/watch/1',
          cookies: ['a=1', 'b=2'],
          mime: 'application/x-mpegURL',
          confidence: 0.9,
          expiresAt: null,
        ),
        contentId: 'c1',
        refreshEntry: 'https://site.example/watch/1',
      );
      expect(ctx.protocol, PlaybackProtocol.hls);
      expect(ctx.isPlayableEntry, isTrue);
      expect(ctx.headers['Referer'], 'https://site.example/watch/1');
      expect(ctx.headers['Cookie'], 'a=1; b=2');
      expect(ctx.headers['User-Agent'], 'UA');
      expect(ctx.cookieScope, 'https://site.example/watch/1');
      expect(ctx.confidence, 0.9);
    });

    test('过期判断：过去的时间戳过期，未来的不过期，不知道的不算过期', () {
      final past = PlaybackContext.fromCandidate(
        candidate: DownloadCandidate(
          url: 'https://cdn.example.com/v/a.mp4',
          expiresAt: DateTime.now().subtract(const Duration(hours: 1)),
        ),
        contentId: 'c1',
        refreshEntry: 'https://site.example/watch/1',
      );
      expect(past.isExpired, isTrue);
      final future = PlaybackContext.fromCandidate(
        candidate: DownloadCandidate(
          url: 'https://cdn.example.com/v/a.mp4',
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        ),
        contentId: 'c1',
        refreshEntry: 'https://site.example/watch/1',
      );
      expect(future.isExpired, isFalse);
      final unknown = PlaybackContext.fromCandidate(
        candidate: const DownloadCandidate(
          url: 'https://cdn.example.com/v/a.mp4',
        ),
        contentId: 'c1',
        refreshEntry: 'https://site.example/watch/1',
      );
      expect(unknown.isExpired, isFalse);
    });

    test('分片候选标 segment，不可当播放入口', () {
      final ctx = PlaybackContext.fromCandidate(
        candidate: const DownloadCandidate(
          url: 'https://cdn.example.com/hls/seg12.ts',
        ),
        contentId: 'c1',
        refreshEntry: 'https://site.example/watch/1',
      );
      expect(ctx.isSegmentOnly, isTrue);
      expect(ctx.isPlayableEntry, isFalse);
    });
  });

  group('fetchManifestKind', () {
    test('200 + 主清单内容返回 master，并把请求头带过去', () async {
      var sawHeaders = <String, String>{};
      final client = MockClient((http.Request req) async {
        sawHeaders = Map<String, String>.from(req.headers);
        return http.Response(_masterBody, 200);
      });
      final kind = await PlaybackContext.fetchManifestKind(
        client,
        'https://cdn.example.com/hls/master.m3u8',
        {'Referer': 'https://site.example/watch/1'},
      );
      expect(kind, ManifestKind.master);
      expect(sawHeaders['Referer'], 'https://site.example/watch/1');
    });

    test('200 + 媒体清单内容返回 media', () async {
      final client = MockClient(
        (_) async => http.Response(_mediaBody, 200),
      );
      expect(
        await PlaybackContext.fetchManifestKind(
          client,
          'https://cdn.example.com/hls/720p.m3u8',
          const {},
        ),
        ManifestKind.media,
      );
    });

    test('非 200 / 抛错都按不是清单处理', () async {
      final notFound = MockClient((_) async => http.Response('no', 404));
      expect(
        await PlaybackContext.fetchManifestKind(
          notFound,
          'https://cdn.example.com/hls/x.m3u8',
          const {},
        ),
        ManifestKind.notManifest,
      );
      final throwing = MockClient((_) async => throw Exception('boom'));
      expect(
        await PlaybackContext.fetchManifestKind(
          throwing,
          'https://cdn.example.com/hls/x.m3u8',
          const {},
        ),
        ManifestKind.notManifest,
      );
    });
  });

  group('pickBest', () {
    bool notPreview(String url) => url.contains('preview');

    test('HLS 优先于 mp4，同协议按置信度降序', () async {
      final best = await PlaybackContext.pickBest(
        candidates: const [
          DownloadCandidate(
            url: 'https://cdn.example.com/v/a.mp4',
            confidence: 0.95,
          ),
          DownloadCandidate(
            url: 'https://cdn.example.com/hls/master.m3u8',
            confidence: 0.7,
          ),
          DownloadCandidate(
            url: 'https://cdn.example.com/hls/low.m3u8',
            confidence: 0.6,
          ),
        ],
        contentId: 'c1',
        refreshEntry: 'https://site.example/watch/1',
        isExcluded: notPreview,
      );
      expect(best?.entryUrl, contains('master.m3u8'));
      expect(best?.protocol, PlaybackProtocol.hls);
    });

    test('分片和未知入口不要，预览地址排除', () async {
      final best = await PlaybackContext.pickBest(
        candidates: const [
          DownloadCandidate(url: 'https://cdn.example.com/hls/seg1.ts'),
          DownloadCandidate(
            url: 'https://cdn.example.com/v/preview.mp4',
            confidence: 0.99,
          ),
          DownloadCandidate(
            url: 'https://cdn.example.com/v/b.mp4',
            confidence: 0.5,
          ),
        ],
        contentId: 'c1',
        refreshEntry: 'https://site.example/watch/1',
        isExcluded: notPreview,
      );
      expect(best?.entryUrl, contains('b.mp4'));
    });

    test('排第一的 m3u8 内容验出不是清单就降级到下一条', () async {
      final best = await PlaybackContext.pickBest(
        candidates: const [
          DownloadCandidate(
            url: 'https://cdn.example.com/hls/fake.m3u8',
            confidence: 0.9,
          ),
          DownloadCandidate(
            url: 'https://cdn.example.com/v/b.mp4',
            confidence: 0.5,
          ),
        ],
        contentId: 'c1',
        refreshEntry: 'https://site.example/watch/1',
        isExcluded: notPreview,
        manifestKind: (url, _) async => url.contains('fake')
            ? ManifestKind.notManifest
            : ManifestKind.master,
      );
      expect(best?.entryUrl, contains('b.mp4'));
    });

    test('内容校验抛错不挡播放，照扩展名播排第一的', () async {
      final best = await PlaybackContext.pickBest(
        candidates: const [
          DownloadCandidate(
            url: 'https://cdn.example.com/hls/master.m3u8',
            confidence: 0.9,
          ),
        ],
        contentId: 'c1',
        refreshEntry: 'https://site.example/watch/1',
        isExcluded: notPreview,
        manifestKind: (_, _) async => throw Exception('net'),
      );
      expect(best?.entryUrl, contains('master.m3u8'));
    });

    test('没有可播入口返回 null', () async {
      expect(
        await PlaybackContext.pickBest(
          candidates: const [
            DownloadCandidate(url: 'https://cdn.example.com/hls/seg1.ts'),
          ],
          contentId: 'c1',
          refreshEntry: 'https://site.example/watch/1',
          isExcluded: notPreview,
        ),
        isNull,
      );
    });
  });
}
