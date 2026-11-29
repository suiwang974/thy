import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

/// The video_player package's platform test seam: native creation can succeed
/// while the initialized event never arrives, as on a stalled network stream.
class FakeVideoPlayerPlatform extends VideoPlayerPlatform {
  FakeVideoPlayerPlatform({this.stallInitialization = false});

  final bool stallInitialization;
  final streams = <int, StreamController<VideoEvent>>{};
  final disposed = <int>[];
  final playing = <int>{};

  // 批 L-3：按 player 记位置——seekTo 赋值，play 后每次 getPosition
  // +100ms（video_player 2.14.1 的 play() 乐观置 isPlaying=true，位置
  // 靠 play 后每 100ms 的轮询读出来）。没有现有测试断言 fake 的
  // .position，改它安全。
  // 反向开关：置 true 时位置不再推进（模拟只出声不出画面的卡住播放器），
  // H-1 的“卡住的原生播放”用它；默认健康（播着位置就往前走）。
  final positions = <int, Duration>{};
  var stallPositions = false;

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final id = streams.length;
    final stream = streams[id] = StreamController<VideoEvent>();
    if (!stallInitialization) {
      stream.add(
        VideoEvent(
          eventType: VideoEventType.initialized,
          duration: const Duration(seconds: 120),
          size: const Size(1920, 1080),
        ),
      );
    }
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => streams[playerId]!.stream;
  @override
  Future<void> dispose(int playerId) async {
    disposed.add(playerId);
    playing.remove(playerId);
    positions.remove(playerId);
    await streams[playerId]!.close();
  }

  @override
  Future<void> play(int playerId) async => playing.add(playerId);
  @override
  Future<void> pause(int playerId) async => playing.remove(playerId);
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<void> seekTo(int playerId, Duration position) async {
    positions[playerId] = position;
  }

  @override
  Future<Duration> getPosition(int playerId) async {
    final pos = positions[playerId] ?? Duration.zero;
    if (playing.contains(playerId) && !stallPositions) {
      final next = pos + const Duration(milliseconds: 100);
      positions[playerId] = next;
      return next;
    }
    return pos;
  }
  @override
  Future<void> setPreventsDisplaySleepDuringVideoPlayback(
    int playerId,
    bool preventsDisplaySleepDuringVideoPlayback,
  ) async {}

  @override
  Widget buildView(int playerId) => const SizedBox.expand();
}
