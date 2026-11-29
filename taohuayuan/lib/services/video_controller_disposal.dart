import 'package:video_player/video_player.dart';

// video_player.dispose waits for platform creation and subscription teardown.
// Concurrent calls can both reach ChangeNotifier.dispose before it completes.
final _disposals = Expando<Future<void>>('video controller disposal');

Future<void> disposeVideoController(VideoPlayerController? controller) {
  if (controller == null) return Future<void>.value();
  return _disposals[controller] ??= controller.dispose();
}
