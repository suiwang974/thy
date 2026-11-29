import 'dart:async';
import 'dart:collection';

import '../data/gallery_sources.dart';
import '../models/gallery_item.dart';

/// A cover thumbnail is never enlarged into an original-image preview.
/// Resolve the first real page once, with bounded concurrency and cache size.
class GalleryPreview {
  static final _cache = <String, Future<GalleryItem>>{};
  static final _queue = Queue<void Function()>();
  static int _running = 0;

  static Future<GalleryItem> load(GallerySource source, GalleryItem item) {
    if (item.originalUrl.isNotEmpty) return Future.value(item);
    final key = '${source.id}:${item.id}';
    final existing = _cache[key];
    if (existing != null) return existing;
    final result = Completer<GalleryItem>();
    _cache[key] = result.future;
    if (_cache.length > 96) _cache.remove(_cache.keys.first);
    _queue.add(() {
      _running++;
      unawaited(() async {
        try {
          result.complete(
            await _resolve(source, item).timeout(const Duration(seconds: 12)),
          );
        } catch (error, stack) {
          _cache.remove(key);
          result.completeError(error, stack);
        } finally {
          _running--;
          _pump();
        }
      }());
    });
    _pump();
    return result.future;
  }

  static void _pump() {
    while (_running < 3 && _queue.isNotEmpty) {
      _queue.removeFirst()();
    }
  }

  static Future<GalleryItem> _resolve(
    GallerySource source,
    GalleryItem item,
  ) async {
    final detail = await source.detail(item.id);
    if (detail.item.originalUrl.isNotEmpty) return detail.item;
    final chapter = detail.chapters.isEmpty ? '_' : detail.chapters.first.id;
    final pages = await source.chapter(item.id, chapter);
    if (pages.isEmpty) throw const GalleryException('该图集暂时没有可用原图');
    final first = pages.first;
    final url = await source.resolvePage(first);
    if (url.isEmpty) throw const GalleryException('原图地址暂时不可用');
    return detail.item.copyWith(
      originalUrl: url,
      width: first.width,
      height: first.height,
    );
  }
}
