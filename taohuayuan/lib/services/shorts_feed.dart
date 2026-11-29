import 'package:flutter/foundation.dart';

import '../data/sources.dart';
import '../models/video_item.dart';
import 'search_service.dart';
import 'store.dart';

/// Only actual vertical feed adapters belong here; general tube results do not.
const shortStreamSourceIds = {
  'redgifs',
  'swag',
  'shorties',
  'popkontv',
  'soop',
  'tikporn',
  'popkontv_shortvideo',
  'soop_shortvideo',
};

bool isVerticalShort(VideoItem item) =>
    shortStreamSourceIds.contains(item.source) &&
    (item.durationSec <= 0 || item.durationSec <= 180);

List<Source> shortVideoSources() => allSources()
    .where((source) => shortStreamSourceIds.contains(source.id))
    .toList();

/// The home shelf and the swipe page share this phone-side batch. Long-form
/// quotas must not eliminate a dedicated shorts feed before its filter runs.
class ShortsFeed {
  static final items = ValueNotifier<List<VideoItem>>([]);
  static Future<List<VideoItem>>? _pending;
  static String _key = '';

  static Future<List<VideoItem>> load(Store store, {int rotation = 0}) {
    final disabled = store.disabledSources.toList()..sort();
    final key = '${store.proxyEnabled}:$disabled:$rotation';
    if (_pending != null && key == _key) return _pending!;
    _key = key;
    final future = _load(store, rotation, key);
    _pending = future;
    return future.whenComplete(() {
      if (identical(_pending, future)) _pending = null;
    });
  }

  static Future<List<VideoItem>> _load(
    Store store,
    int rotation,
    String key,
  ) async {
    final sources = SearchService.networkAllowedSources(
      shortVideoSources(),
      proxyEnabled: store.proxyEnabled,
    ).where((source) => !store.disabledSources.contains(source.id));
    final batches = await Future.wait(
      sources.map((source) async {
        try {
          final result = await source
              .home(page: 1 + rotation % 3)
              .timeout(const Duration(seconds: 8));
          if (result.error != null) {
            await store.recordSourceFailure(source.id, result.error!);
          } else {
            await store.clearSourceFailure(source.id);
          }
          return result.items;
        } catch (_) {
          await store.recordSourceFailure(source.id, '短视频源网络加载超时，请重试');
          return <VideoItem>[];
        }
      }),
    );
    final seen = <String>{};
    final result = batches
        .expand((batch) => batch)
        .where(
          (item) =>
              isVerticalShort(item) &&
              !store.disabledSources.contains(item.source) &&
              seen.add(item.id),
        )
        .toList();
    if (_key == key) items.value = result;
    return result;
  }
}
