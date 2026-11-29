import 'dart:async';
import 'dart:collection';

import '../data/gallery_sources.dart';
import '../models/gallery_item.dart';

/// A cover thumbnail is never enlarged into an original-image preview.
/// Resolve the first real page once, with bounded concurrency and cache size.
class GalleryPreview {
  static final _cache = <String, Future<GalleryItem>>{};
  static final _watchers = <String, List<bool Function()>>{};
  static final _queue = Queue<_PreviewTask>();
  static int _running = 0;

  static Future<GalleryItem> load(
    GallerySource source,
    GalleryItem item, {
    bool Function()? isActive,
  }) {
    if (item.originalUrl.isNotEmpty) return Future.value(item);
    releaseInactive();
    final key = '${source.id}:${item.id}';
    final existing = _cache[key];
    if (existing != null) {
      _watchers[key]?.add(isActive ?? () => true);
      return existing;
    }
    final result = Completer<GalleryItem>();
    _cache[key] = result.future;
    _watchers[key] = [isActive ?? () => true];
    // Never evict an in-flight future and accidentally issue it twice.
    while (_cache.length > 96) {
      final completed = _cache.keys.where((key) => !_watchers.containsKey(key));
      if (completed.isEmpty) break;
      _cache.remove(completed.first);
    }
    _queue.add(
      _PreviewTask(key, result, () {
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
            _watchers.remove(key);
            _running--;
            _pump();
          }
        }());
      }),
    );
    _pump();
    return result.future;
  }

  /// Remove work whose last visible/cache-window consumer scrolled away.
  /// A second live card sharing the same future keeps the request alive.
  static void releaseInactive() {
    _queue.removeWhere((task) {
      if (_watchers[task.key]?.any((active) => active()) ?? true) return false;
      _cache.remove(task.key);
      _watchers.remove(task.key);
      task.result.completeError(const GalleryPreviewCancelled());
      return true;
    });
  }

  static void _pump() {
    releaseInactive();
    while (_running < 3 && _queue.isNotEmpty) {
      _queue.removeFirst().run();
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

class GalleryPreviewCancelled implements Exception {
  const GalleryPreviewCancelled();
}

class _PreviewTask {
  _PreviewTask(this.key, this.result, this.run);
  final String key;
  final Completer<GalleryItem> result;
  final void Function() run;
}
