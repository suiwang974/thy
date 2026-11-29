// 批 M-6 · 封面流量实测 v2：对同一组列表（各源 home() 第一页），
// HEAD 取每张 poster（改前：卡片直接下 poster）和 cardPoster
// （改后：有小图用小图，没有回落 poster）的 Content-Length 求和，
// 对比改前改后。跑法：dart run tool/measure_cover_traffic.dart
// （纯 Dart，不依赖 flutter；VM 出网拿不到的源如实记缺口，不编数字）。
// v2 改动：① 同一 URL 只 HEAD 一次（多数源 poster==thumb，v1 白白测两遍）；
// ② 超时 8 秒，HEAD 拿不到 Content-Length 就记缺口，不再补 Range GET；
// ③ 每做完一个源就往 measure_m6.log 写一行，半路被杀也能看到已测的数。
import 'dart:io';

import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/video_item.dart';

const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

final _log = File('tool/measure_m6.log');

void _say(String line) {
  print(line);
  _log.writeAsStringSync('$line\n', mode: FileMode.append);
}

/// HEAD 取 Content-Length；拿不到返回 null（记缺口，不编数）。
Future<int?> _contentLength(
  HttpClient client,
  String url, {
  String? referer,
}) async {
  try {
    final req = await client
        .openUrl('HEAD', Uri.parse(url))
        .timeout(const Duration(seconds: 8));
    req.headers.set(HttpHeaders.userAgentHeader, _ua);
    if (referer != null && referer.isNotEmpty) {
      req.headers.set(HttpHeaders.refererHeader, referer);
    }
    final res = await req.close().timeout(const Duration(seconds: 8));
    await res.drain<void>().timeout(const Duration(seconds: 8));
    final len = res.headers.contentLength;
    return len >= 0 ? len : null;
  } catch (_) {
    return null;
  }
}

String _kb(int bytes) => '${(bytes / 1024).toStringAsFixed(1)} KB';

Future<void> main() async {
  _log.writeAsStringSync(
    'M-6 实测开始 ${DateTime.now().toIso8601String()}\n',
  );
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  // 同一 URL 只 HEAD 一次（多数源 poster==thumb）。
  final lengths = <String, int?>{};
  var totalBefore = 0;
  var totalAfter = 0;
  var totalBeforeKnown = 0;
  var totalAfterKnown = 0;
  var totalUnknown = 0;
  try {
    for (final source in allSources()) {
      if (source.webViewOnly) {
        _say('[${source.id}] 跳过：webViewOnly，VM 没有真 WebView 嗅不了'
            '（首页刷新已不再拉它，见 M-3）');
        continue;
      }
      if (const {'swag', 'shorties', 'popkontv', 'soop', 'tikporn'}
          .contains(source.id)) {
        _say('[${source.id}] 跳过：短视频源，不走列表封面');
        continue;
      }
      SourceResult result;
      try {
        result = await source.home().timeout(const Duration(seconds: 20));
      } catch (e) {
        _say('[${source.id}] 列表拉取失败：$e');
        continue;
      }
      if (result.items.isEmpty) {
        _say('[${source.id}] 列表 0 条（${result.error ?? '无错误信息'}）');
        continue;
      }
      // 同一 URL 只算一次（磁盘缓存让重复封面只下一次）。
      final beforeUrls = <String, String>{};
      final afterUrls = <String, String>{};
      var diffCount = 0;
      for (final item in result.items) {
        final ref = item.referer ?? item.pageUrl ?? '';
        if (item.poster.isNotEmpty) {
          beforeUrls.putIfAbsent(item.poster, () => ref);
        }
        final after = item.cardPoster;
        if (after.isNotEmpty) afterUrls.putIfAbsent(after, () => ref);
        if (item.thumbPoster.isNotEmpty && item.thumbPoster != item.poster) {
          diffCount++;
        }
      }
      // 先量所有没量过的 URL（两列并集，一次量完）。
      final todo = <MapEntry<String, String>>[
        for (final e in {...beforeUrls, ...afterUrls}.entries)
          if (!lengths.containsKey(e.key)) e,
      ];
      const batch = 10;
      for (var i = 0; i < todo.length; i += batch) {
        final chunk = todo.skip(i).take(batch);
        final results = await Future.wait(
          chunk.map(
            (e) async => MapEntry(
              e.key,
              await _contentLength(client, e.key, referer: e.value),
            ),
          ),
        );
        for (final r in results) {
          lengths[r.key] = r.value;
        }
      }
      int sumUrls(Map<String, String> urls) {
        var sum = 0;
        for (final url in urls.keys) {
          final len = lengths[url];
          if (len == null) {
            totalUnknown++;
          } else {
            sum += len;
          }
        }
        return sum;
      }

      final before = sumUrls(beforeUrls);
      final after = sumUrls(afterUrls);
      totalBefore += before;
      totalAfter += after;
      totalBeforeKnown += beforeUrls.length;
      totalAfterKnown += afterUrls.length;
      final ratio = before > 0
          ? '${(after / before * 100).toStringAsFixed(1)}%'
          : '—';
      _say(
        '[${source.id}] ${result.items.length} 条，'
        '其中 $diffCount 条小图与原图不同：'
        '改前 ${beforeUrls.length} 张 ${_kb(before)} → '
        '改后 ${afterUrls.length} 张 ${_kb(after)}（$ratio）',
      );
    }
  } finally {
    client.close(force: true);
  }
  _say('---');
  _say('合计：改前 ${_kb(totalBefore)}（$totalBeforeKnown 张）→ '
      '改后 ${_kb(totalAfter)}（$totalAfterKnown 张）');
  if (totalBefore > 0) {
    final saved = totalBefore - totalAfter;
    _say(
      '节省 ${_kb(saved)}，降幅 ${(saved / totalBefore * 100).toStringAsFixed(1)}%，'
      '改后为改前的 ${(totalAfter / totalBefore * 100).toStringAsFixed(1)}%',
    );
  }
  if (totalUnknown > 0) {
    _say('缺口：$totalUnknown 个 URL 拿不到 Content-Length（未计入，未编数）');
  }
  _say('M-6 实测结束 ${DateTime.now().toIso8601String()}');
}
