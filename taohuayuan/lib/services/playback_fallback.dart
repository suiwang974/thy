import 'dart:async';

/// Every continuation must check its lease before creating/attaching a decoder.
/// Future.timeout does not cancel the source Future (Dart Future documentation).
class PlaybackLease {
  bool _active = true;
  final _onCancel = <void Function()>[];
  bool get isActive => _active;
  void onCancel(void Function() release) {
    if (_active) {
      _onCancel.add(release);
    } else {
      release();
    }
  }

  void removeOnCancel(void Function() release) => _onCancel.remove(release);

  void cancel() {
    if (!_active) return;
    _active = false;
    final releases = _onCancel.toList();
    _onCancel.clear();
    for (final release in releases) {
      release();
    }
  }
}

enum PlaybackStage { direct, refresh, hidden, native, official, error }

/// One phone-side attempt chain, shared by the detail and shorts players.
/// Reserve eight seconds of the 20-second startup budget for the official page.
/// This deadline also preempts hidden capture and hung native initializers.
class PlaybackFallback {
  PlaybackFallback({
    this.pictureTimeout = const Duration(seconds: 12),
    this.directTimeout = const Duration(seconds: 8),
    this.hiddenTimeout = const Duration(seconds: 25),
  });

  final Duration pictureTimeout;
  final Duration directTimeout;
  final Duration hiddenTimeout;
  PlaybackStage stage = PlaybackStage.direct;
  String reason = '解析失败';
  final _finished = Completer<PlaybackStage>();
  PlaybackLease? _lease;
  Timer? _deadline;
  bool _cancelled = false;
  void Function(PlaybackStage)? _onStage;

  bool get isActive => !_cancelled && !_finished.isCompleted;

  Future<PlaybackStage> run({
    required Future<bool> Function(bool refresh, PlaybackLease lease) direct,
    required Future<bool> Function(PlaybackLease lease) hidden,
    required void Function(PlaybackStage stage) onStage,
    required void Function(String reason) official,
  }) {
    _onStage = onStage;
    void fallback(String message) {
      if (!isActive) return;
      reason = message;
      _lease?.cancel();
      _deadline?.cancel();
      stage = PlaybackStage.official;
      onStage(stage);
      _finished.complete(stage);
      official(message);
    }

    _deadline = Timer(pictureTimeout, () => fallback('播放准备超时，已切换官方播放器'));
    unawaited(() async {
      for (final refresh in [false, true]) {
        if (!isActive) return;
        stage = refresh ? PlaybackStage.refresh : PlaybackStage.direct;
        onStage(stage);
        final lease = _lease = PlaybackLease();
        var played = false;
        try {
          played = await direct(refresh, lease).timeout(directTimeout);
        } catch (error) {
          reason = error is TimeoutException ? '解析或播放器初始化超时' : '播放失败：$error';
        } finally {
          lease.cancel();
        }
        if (!isActive) return;
        if (played) {
          _completeNative();
          return;
        }
      }
      if (!isActive) return;
      stage = PlaybackStage.hidden;
      onStage(stage);
      final lease = _lease = PlaybackLease();
      var played = false;
      try {
        played = await hidden(lease).timeout(hiddenTimeout);
      } catch (error) {
        reason = error is TimeoutException ? '隐藏播放器嗅流超时' : '隐藏播放器失败：$error';
      } finally {
        lease.cancel();
      }
      if (!isActive) return;
      if (played) {
        _completeNative();
      } else {
        fallback('$reason；已切换官方播放器');
      }
    }());
    return _finished.future;
  }

  void _completeNative() {
    _deadline?.cancel();
    stage = PlaybackStage.native;
    _onStage?.call(stage);
    _finished.complete(stage);
  }

  void noteFailure(String message) {
    reason = message;
  }

  void failOfficial(String message) {
    if (_cancelled) return;
    reason = message;
    stage = PlaybackStage.error;
    _onStage?.call(stage);
  }

  void cancel() {
    _cancelled = true;
    _lease?.cancel();
    _deadline?.cancel();
    if (!_finished.isCompleted) _finished.complete(stage);
  }
}
