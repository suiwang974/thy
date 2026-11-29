import 'package:flutter/foundation.dart';

import '../data/sources.dart';
import '../models/video_item.dart';
import 'search_service.dart';
import 'store.dart';

const shortStreamSourceIds = {
  'redgifs',
  'swag',
  'shorties',
  'popkontv',
  'soop',
  'tikporn',
  'popkontv_shortvideo',
  'soop_shortvideo',
  'rule34videos',
};

bool isVerticalShort(VideoItem item) {
  if (!shortStreamSourceIds.contains(item.source)) return false;
  if (item.source == 'rule34videos') {
    return item.durationSec > 0 && item.durationSec <= 180 ||
        item.coverAspect < 1 && item.durationSec <= 180;
  }
  return item.durationSec <= 0 || item.durationSec <= 180;
}

List<Source> shortVideoSources() => allSources()
    .where((source) => shortStreamSourceIds.contains(source.id))
    .toList();

/// Per-source pages survive between swipe loads; one empty/failed source never
/// terminates the other sources. Three workers bound network concurrency.
class ShortsPager {
  ShortsPager(this.sources, {int initialPage = 1, this.onResult})
    : _pages = {for (final source in sources) source.id: initialPage};
  final List<Source> sources;
  final void Function(Source source, String? error)? onResult;
  final Map<String, int> _pages;
  final _ended = <String>{};
  final _seen = <String>{};
  Future<List<VideoItem>>? _pending;

  Future<List<VideoItem>> next({
    int minItems = 24,
    int rounds = 3,
    int minRounds = 1,
  }) {
    if (_pending != null) return _pending!;
    final future = _next(minItems, rounds, minRounds);
    _pending = future;
    return future.whenComplete(() {
      if (identical(_pending, future)) _pending = null;
    });
  }

  Future<List<VideoItem>> _next(int minItems, int rounds, int minRounds) async {
    final out = <VideoItem>[];
    for (var round = 0; round < rounds; round++) {
      final active = sources.where((s) => !_ended.contains(s.id)).toList();
      if (active.isEmpty) break;
      final batches = List<List<VideoItem>>.generate(active.length, (_) => []);
      var cursor = 0;
      Future<void> worker() async {
        while (cursor < active.length) {
          final index = cursor++;
          final source = active[index];
          final page = _pages[source.id]!;
          try {
            final result = await source
                .home(page: page)
                .timeout(const Duration(seconds: 8));
            onResult?.call(source, result.error);
            if (result.error != null) continue; // Retry this page next batch.
            _pages[source.id] = page + 1;
            if (result.hasNext == false) _ended.add(source.id);
            batches[index] = result.items.where(isVerticalShort).toList();
          } catch (_) {
            onResult?.call(source, '短视频源暂时不可用，请重试');
          }
        }
      }

      await Future.wait(
        List.generate(active.length.clamp(0, 3), (_) => worker()),
      );
      // Round-robin interleave so the first large source cannot bury the rest.
      var index = 0;
      while (batches.any((batch) => index < batch.length)) {
        for (final batch in batches) {
          if (index >= batch.length) continue;
          final item = batch[index];
          final page = VideoItem.canonicalSourceUrl(item.pageUrl, item.source);
          final keys = [
            'id:${item.source}:${item.id}',
            if (page != null && page.isNotEmpty)
              'page:${page.split('#').first}',
          ];
          if (keys.any(_seen.contains)) continue;
          _seen.addAll(keys);
          out.add(item);
        }
        index++;
      }
      if (round + 1 >= minRounds && out.length >= minItems) break;
    }
    return out;
  }
}

class ShortsFeed {
  static final items = ValueNotifier<List<VideoItem>>([]);
  static Future<List<VideoItem>>? _pending;
  static ShortsPager? _pager;
  static String _key = '';
  static String _settings = '';

  static String _settingsKey(Store store) {
    final disabled = store.disabledSources.toList()..sort();
    return '${store.proxyEnabled}:$disabled';
  }

  static Future<List<VideoItem>> load(Store store, {int rotation = 0}) {
    final settings = _settingsKey(store);
    final key = '$settings:$rotation';
    if (_pending != null && key == _key) return _pending!;
    _key = key;
    _settings = settings;
    _pager = ShortsPager(
      SearchService.networkAllowedSources(
        shortVideoSources(),
        proxyEnabled: store.proxyEnabled,
      ).where((s) => !store.disabledSources.contains(s.id)).toList(),
      initialPage: 1 + rotation % 3,
      onResult: (source, error) {
        if (error == null) {
          store.clearSourceFailure(source.id);
        } else {
          store.recordSourceFailure(source.id, error);
        }
      },
    );
    final future = _pager!.next(minRounds: 2).then((result) {
      if (_key == key) items.value = result;
      return result;
    });
    _pending = future;
    return future.whenComplete(() {
      if (identical(_pending, future)) _pending = null;
    });
  }

  static Future<List<VideoItem>> next(Store store) async {
    if (_pager == null || _settings != _settingsKey(store)) return load(store);
    final key = _key;
    final result = await _pager!.next();
    if (key != _key) return const [];
    final seen = items.value.map((item) => item.id).toSet();
    items.value = [
      ...items.value,
      ...result.where((item) => seen.add(item.id)),
    ];
    return result;
  }
}
