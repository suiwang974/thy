// 批 M-6 补测：xhamster 等源的 home() 天生是空的（只走搜索），
// 所以补测搜索页（searchPage('test', 1)）的 poster/thumb 对比。
// 跑法：dart run tool/measure_search_covers.dart
// 同一 URL 只 HEAD 一次，超时 8 秒，拿不到 Content-Length 记缺口。
import 'dart:io';

import 'package:taohuayuan/data/sources.dart';

const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

Future<int?> _len(HttpClient client, String url, String referer) async {
  try {
    final req = await client
        .openUrl('HEAD', Uri.parse(url))
        .timeout(const Duration(seconds: 8));
    req.headers.set(HttpHeaders.userAgentHeader, _ua);
    if (referer.isNotEmpty) req.headers.set(HttpHeaders.refererHeader, referer);
    final res = await req.close().timeout(const Duration(seconds: 8));
    await res.drain<void>().timeout(const Duration(seconds: 8));
    final len = res.headers.contentLength;
    return len >= 0 ? len : null;
  } catch (_) {
    return null;
  }
}

String _kb(int b) => '${(b / 1024).toStringAsFixed(1)} KB';

Future<void> main() async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  final lengths = <String, int?>{};
  var totalBefore = 0;
  var totalAfter = 0;
  var unknown = 0;
  try {
    final targets = <Source>[
      XhamsterSource(),
      HtmlSearchSource(
        'xvideos',
        'XVideos',
        (q, p) =>
            'https://www.xvideos.com/?k=${Uri.encodeComponent(q)}&p=$p',
        r'\\/video\\.[^\"]+',
      ),
      HtmlSearchSource(
        'pornhub',
        'Pornhub',
        (q, p) =>
            'https://www.pornhub.com/video/search?search=${Uri.encodeComponent(q)}&page=$p',
        r'\\/view_video\\.php\\?viewkey=[^\"]+',
      ),
      HtmlSearchSource(
        'spankbang',
        'SpankBang',
        (q, p) => 'https://spankbang.com/s/${Uri.encodeComponent(q)}/$p/?o=all',
        r'\\/video\\/[^\"]+',
      ),
    ];
    for (final source in targets) {
      final result = await source
          .searchPage('test', 1)
          .timeout(const Duration(seconds: 30));
      if (result.items.isEmpty) {
        print('[${source.id}] 搜索页 0 条（${result.error ?? '无错误信息'}）');
        continue;
      }
      final beforeUrls = <String, String>{};
      final afterUrls = <String, String>{};
      var diff = 0;
      for (final item in result.items) {
        final ref = item.referer ?? item.pageUrl ?? '';
        if (item.poster.isNotEmpty) beforeUrls.putIfAbsent(item.poster, () => ref);
        final after = item.cardPoster;
        if (after.isNotEmpty) afterUrls.putIfAbsent(after, () => ref);
        if (item.thumbPoster.isNotEmpty && item.thumbPoster != item.poster) {
          diff++;
        }
      }
      final todo = <MapEntry<String, String>>[
        for (final e in {...beforeUrls, ...afterUrls}.entries)
          if (!lengths.containsKey(e.key)) e,
      ];
      const batch = 10;
      for (var i = 0; i < todo.length; i += batch) {
        final chunk = todo.skip(i).take(batch);
        final results = await Future.wait(
          chunk.map(
            (e) async =>
                MapEntry(e.key, await _len(client, e.key, e.value)),
          ),
        );
        for (final r in results) {
          lengths[r.key] = r.value;
        }
      }
      int sum(Map<String, String> urls) {
        var s = 0;
        for (final url in urls.keys) {
          final l = lengths[url];
          if (l == null) {
            unknown++;
          } else {
            s += l;
          }
        }
        return s;
      }

      final before = sum(beforeUrls);
      final after = sum(afterUrls);
      totalBefore += before;
      totalAfter += after;
      final ratio = before > 0
          ? '${(after / before * 100).toStringAsFixed(1)}%'
          : '—';
      print(
        '[${source.id}] 搜索页 ${result.items.length} 条，'
        '其中 $diff 条小图与原图不同：'
        '改前 ${beforeUrls.length} 张 ${_kb(before)} → '
        '改后 ${afterUrls.length} 张 ${_kb(after)}（$ratio）',
      );
    }
  } finally {
    client.close(force: true);
  }
  print('---');
  print('搜索页合计：改前 ${_kb(totalBefore)} → 改后 ${_kb(totalAfter)}');
  if (totalBefore > 0) {
    final saved = totalBefore - totalAfter;
    print(
      '节省 ${_kb(saved)}，降幅 ${(saved / totalBefore * 100).toStringAsFixed(1)}%，'
      '改后为改前的 ${(totalAfter / totalBefore * 100).toStringAsFixed(1)}%',
    );
  }
  if (unknown > 0) print('缺口：$unknown 个 URL 拿不到 Content-Length（未计入）');
}
