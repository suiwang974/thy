import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/store.dart';
import 'package:taohuayuan/ui/download_button.dart';
import 'package:taohuayuan/ui/widgets.dart';

void main() {
  testWidgets('I-1 download in long-press menu, favorite below cover', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final store = await Store.load();
    await store.setTranslateEnabled(false);
    const item = VideoItem(
      id: 'xvideos-1',
      title: '视频标题',
      source: 'xvideos',
      durationSec: 600,
    );
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 120,
              height: 206,
              child: VideoCard(
                item: item,
                store: store,
                onTap: () => opened = true,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final image = tester.getRect(
      find.byKey(const ValueKey('video-card-image')),
    );
    final favorite = find.byKey(const ValueKey('video-card-favorite'));
    expect(tester.getRect(favorite).top, greaterThanOrEqualTo(image.bottom));
    final duration = tester.getRect(find.text('10:00'));
    expect(image.right - duration.right, lessThan(8));
    expect(image.bottom - duration.bottom, lessThan(8));
    expect(find.byType(DownloadButton), findsNothing);
    expect(find.byIcon(Icons.play_circle_outline), findsNothing);
    expect(find.byIcon(Icons.play_circle_fill), findsNothing);
    await tester.tap(favorite);
    await tester.pumpAndSettle();
    expect(store.likedIds, contains(item.id));
    expect(opened, isFalse);
    await tester.longPress(find.byType(VideoCard));
    await tester.pumpAndSettle();
    expect(find.text('下载视频'), findsOneWidget);
    expect(
      tester.widget<DownloadButton>(find.byType(DownloadButton)).asMenuItem,
      isTrue,
    );
    expect(opened, isFalse);
    expect(tester.takeException(), isNull);
  });
}
