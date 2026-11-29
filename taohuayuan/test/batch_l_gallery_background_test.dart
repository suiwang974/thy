import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/data/gallery_sources.dart';
import 'package:taohuayuan/ui/gallery_screen.dart';

import 'batch_i_player_test.dart' show phone, store;

/// 批 L-7（补）：图库首页 Scaffold 与 AppBar 必须透明，main.dart 的
/// AppBackground（DS娘比基尼吃冰棍）才能透出来——跟「我的」页同款。
/// 之前是默认不透明深色，整页盖住背景图，就是他 2026-11-29 20:23
/// 那张截图的样子；「我的背景」源条目（L-7 前半）只解决了图库里
/// 有没有这张图，没解决页背景透不透。
void main() {
  testWidgets('L-7 图库首页透明，背景图透出来', (tester) async {
    phone(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: GalleryHomeScreen(
          store: await store(),
          sources: [AppBackgroundGallerySource()],
        ),
      ),
    );
    await tester.pump();
    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
    expect(scaffold.backgroundColor, Colors.transparent);
    final appBar = tester.widget<AppBar>(find.byType(AppBar).first);
    expect(appBar.backgroundColor, Colors.transparent);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
