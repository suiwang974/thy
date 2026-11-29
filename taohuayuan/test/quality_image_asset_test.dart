import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/ui/widgets.dart';

/// 批 L-7：QualityImage 的 `asset://` 分支——图库“我的背景”用 App 内置
/// asset 图，不走磁盘缓存/网络，直接 Image.asset。
void main() {
  test('isAssetUrl 只认 asset:// 前缀', () {
    expect(
      QualityImage.isAssetUrl('asset://assets/app-background.jpg'),
      isTrue,
    );
    expect(
      QualityImage.isAssetUrl('https://example.com/a.jpg'),
      isFalse,
    );
    expect(
      QualityImage.assetPath('asset://assets/app-background.jpg'),
      'assets/app-background.jpg',
    );
  });

  testWidgets('asset:// 地址直接 Image.asset，不走网络', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: QualityImage(url: 'asset://assets/app-background.jpg'),
        ),
      ),
    );
    await tester.pump();
    final image = tester.widget<Image>(find.byType(Image));
    expect(image.image, isA<AssetImage>());
    expect(
      (image.image as AssetImage).assetName,
      'assets/app-background.jpg',
    );
    expect(tester.takeException(), isNull);
  });
}
