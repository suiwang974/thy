import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

/// v33：应用内流量统计——下次他报流量直接看数，不用猜。
///
/// 只量能量到的，量不到的不编数：
/// - homeBytes：搜索/列表走 Dart http 的正文的字节数（解压后的数据量，
///   实际走的流量比这小——http 层 gzip 解压后的数；WebView 里下的东西
///   Dart 侧看不到，不混进来）；
/// - officialOpens：官方播放器打开次数；hiddenSniffs：隐藏嗅探次数。
/// 封面图走 Flutter 图片缓存、视频流走 WebView/原生播放器，字节数
/// 都不在这里。保存失败（比如测试环境没配 SharedPreferences）静默
/// 跳过，绝不影响搜索/播放。
class TrafficStats {
  TrafficStats._();
  static final TrafficStats instance = TrafficStats._();

  static const _homeBytesKey = 'traffic_home_bytes';
  static const _officialOpensKey = 'traffic_official_opens';
  static const _hiddenSniffsKey = 'traffic_hidden_sniffs';

  int homeBytes = 0;
  int officialOpens = 0;
  int hiddenSniffs = 0;
  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      homeBytes = prefs.getInt(_homeBytesKey) ?? 0;
      officialOpens = prefs.getInt(_officialOpensKey) ?? 0;
      hiddenSniffs = prefs.getInt(_hiddenSniffsKey) ?? 0;
    } catch (_) {}
    _loaded = true;
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_homeBytesKey, homeBytes);
      await prefs.setInt(_officialOpensKey, officialOpens);
      await prefs.setInt(_hiddenSniffsKey, hiddenSniffs);
    } catch (_) {}
  }

  void addHomeBytes(int n) {
    if (n <= 0) return;
    homeBytes += n;
    unawaited(_save());
  }

  void countOfficialOpen() {
    officialOpens++;
    unawaited(_save());
  }

  void countHiddenSniff() {
    hiddenSniffs++;
    unawaited(_save());
  }

  Future<void> reset() async {
    homeBytes = 0;
    officialOpens = 0;
    hiddenSniffs = 0;
    await _save();
  }

  /// 供单元测试清掉单例状态。
  void resetForTesting() {
    homeBytes = 0;
    officialOpens = 0;
    hiddenSniffs = 0;
    _loaded = false;
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
}
