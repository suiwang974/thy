// 批 M-1：封面磁盘缓存——学 Hentai-Park 的 ImageStore 再按咱们的来。
//
// 以前 QualityImage 只用 NetworkImage（内存缓存）：App 一重启、一切后台，
// 封面全得重下，刷一会儿首页就几百 MB。改成：下过的图按 URL 哈希存一份
// 到临时目录，命中直接读本地文件；上限 512MB，超了删最旧的。
// 拿不到缓存目录（测试环境、权限问题）时返回 serviceUp=false，调用方
// 改走 NetworkImage，不影响原有行为。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:path_provider/path_provider.dart';

/// 一次取图的结果：file 为空且 serviceUp 为真 = 服务可用但这次没下到
/// （服务端报错/断网），调用方按失败处理；serviceUp 为假 = 缓存不可用，
//  调用方改走 NetworkImage。
class CoverFetch {
  const CoverFetch(this.file, this.serviceUp);
  final File? file;
  final bool serviceUp;
}

class CoverDiskCache {
  CoverDiskCache._();
  static final CoverDiskCache instance = CoverDiskCache._();

  /// 磁盘缓存上限：512MB（Hentai-Park 是 1024MB，咱们先取一半）。
  static const int maxBytes = 512 * 1024 * 1024;

  /// 测试用：直接指定缓存目录，绕开 path_provider。
  static Directory Function()? directoryOverride;

  /// 测试用：直接指定取图实现，不走真实 HttpClient——flutter_test 里
  /// 真实 HTTP 一律返回 400 且不真发请求。返回 null = 没下到（404/断网）。
  static Future<Uint8List?> Function(Uri url, Map<String, String> headers)?
  fetchOverride;

  final Map<String, Future<CoverFetch>> _inFlight = {};
  bool _pruning = false;

  /// 稳定哈希（Dart 的 String.hashCode 跨进程不稳定，不能当文件名）。
  static String fileNameFor(String url) {
    var h = 0xcbf29ce484222325;
    for (final c in url.codeUnits) {
      h ^= c;
      h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return '${h.toRadixString(16)}${_ext(url)}';
  }

  static String _ext(String url) {
    final path = Uri.tryParse(url)?.path ?? '';
    final dot = path.lastIndexOf('.');
    if (dot < 0) return '';
    final ext = path.substring(dot + 1).toLowerCase();
    return {'jpg', 'jpeg', 'png', 'webp', 'gif', 'avif'}.contains(ext)
        ? '.$ext'
        : '';
  }

  Future<Directory?> _dir() async {
    try {
      final override = directoryOverride;
      if (override != null) return override();
      final tmp = await getTemporaryDirectory();
      final dir = Directory('${tmp.path}/cover_cache');
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    } catch (_) {
      return null;
    }
  }

  /// 供测试用：当前缓存目录（拿不到返回 null）。
  Future<Directory?> directory() => _dir();

  Future<CoverFetch> getFile(
    String url, [
    Map<String, String> headers = const {},
  ]) {
    if (url.isEmpty || !url.startsWith('http')) {
      return Future.value(const CoverFetch(null, false));
    }
    return _inFlight.putIfAbsent(url, () => _fetch(url, headers));
  }

  Future<CoverFetch> _fetch(String url, Map<String, String> headers) async {
    try {
      final dir = await _dir();
      if (dir == null) return const CoverFetch(null, false);
      final file = File('${dir.path}/${fileNameFor(url)}');
      if (await file.exists()) {
        // 命中：摸一下 mtime 供 LRU 用（失败不影响返回）。
        try {
          await file.setLastModified(DateTime.now());
        } catch (_) {}
        return CoverFetch(file, true);
      }
      // 测试里 NetworkImage 的假客户端走这个 hook；线上是真 HttpClient。
      final bytes = await _download(Uri.parse(url), headers);
      if (bytes == null || bytes.isEmpty) return const CoverFetch(null, true);
      await file.writeAsBytes(bytes, flush: true);
      unawaited(prune(dir));
      return CoverFetch(file, true);
    } catch (_) {
      return const CoverFetch(null, true);
    } finally {
      _inFlight.remove(url);
    }
  }

  /// 真实下载（可被 fetchOverride 替换，见上）。
  /// 批 N-2：跟随重定向——HttpClient 默认不跟，图床回 301/302 就算失败。
  Future<Uint8List?> _download(Uri url, Map<String, String> headers) async {
    final override = fetchOverride;
    if (override != null) return override(url, headers);
    final client = debugNetworkImageHttpClientProvider?.call() ?? HttpClient();
    try {
      var current = url;
      for (var hop = 0; hop <= _maxRedirects; hop++) {
        final req = await client.getUrl(current);
        headers.forEach(req.headers.set);
        final res = await req.close().timeout(const Duration(seconds: 30));
        // 批 N-2：只有重定向状态码才读 Location 头——测试用的假 HttpClient
        // 没实现 headers，先读会抛 NoSuchMethodError。
        if (const {301, 302, 303, 307, 308}.contains(res.statusCode)) {
          final next = redirectTarget(
            res.statusCode,
            res.headers.value('location'),
            current,
          );
          if (next != null) {
            await res.drain<void>();
            current = next;
            continue;
          }
          return null;
        }
        if (res.statusCode != 200) return null;
        return await res
            .fold<BytesBuilder>(BytesBuilder(), (b, d) => b..add(d))
            .timeout(const Duration(seconds: 30))
            .then((b) => b.takeBytes());
      }
      return null; // 跳数超上限。
    } finally {
      client.close();
    }
  }

  /// 批 N-2：最多跟 5 跳重定向。
  static const int _maxRedirects = 5;

  /// 批 N-2：重定向目标（纯函数，供单测）。非重定向状态码或无 Location 返回 null。
  static Uri? redirectTarget(int statusCode, String? location, Uri current) {
    if (!const {301, 302, 303, 307, 308}.contains(statusCode)) return null;
    if (location == null || location.isEmpty) return null;
    try {
      return current.resolve(location);
    } catch (_) {
      return null;
    }
  }

  /// 删掉某条 URL 的缓存文件（手动重试时用，防止坏文件一直占着）。
  Future<void> evict(String url) async {
    _inFlight.remove(url);
    try {
      final dir = await _dir();
      if (dir == null) return;
      final file = File('${dir.path}/${fileNameFor(url)}');
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// 清掉整个缓存（测试/排障用）。
  Future<void> clear() async {
    try {
      final dir = await _dir();
      if (dir != null && await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  /// 删最旧的文件直到总量回到上限内。dir 不传就用默认缓存目录；limit 不传
  /// 就用 maxBytes（测试传个小值就能验，不用真写 512MB）。
  Future<void> prune([Directory? dir, int? limit]) async {
    if (_pruning) return;
    _pruning = true;
    try {
      final target = dir ?? await _dir();
      if (target == null || !await target.exists()) return;
      final entries = <_CachedFile>[];
      var total = 0;
      await for (final e in target.list()) {
        if (e is! File) continue;
        final stat = await e.stat();
        total += stat.size;
        entries.add(_CachedFile(e, stat.size, stat.modified));
      }
      final cap = limit ?? maxBytes;
      if (total <= cap) return;
      entries.sort((a, b) => a.modified.compareTo(b.modified));
      for (final entry in entries) {
        if (total <= cap) break;
        try {
          await entry.file.delete();
          total -= entry.size;
        } catch (_) {}
      }
    } catch (_) {
      // 清理失败不影响使用。
    } finally {
      _pruning = false;
    }
  }
}

class _CachedFile {
  const _CachedFile(this.file, this.size, this.modified);
  final File file;
  final int size;
  final DateTime modified;
}
