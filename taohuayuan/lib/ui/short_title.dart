import 'package:flutter/material.dart';

import '../services/content_translation.dart';
import 'content_translation.dart';

/// Translation only changes visible text. Manual translation also works when
/// the global automatic switch is off, and failures retain the original title.
class ShortTitle extends StatelessWidget {
  const ShortTitle({
    super.key,
    required this.title,
    required this.autoTranslate,
    this.queue,
  });
  final String title;
  final bool autoTranslate;
  final ContentTranslationQueue? queue;
  @override
  Widget build(BuildContext context) => TranslationPage(
    enabled: autoTranslate,
    child: Builder(
      builder: (context) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: TranslatedText(
              title,
              queue: queue,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          IconButton(
            key: const ValueKey('short-title-translate'),
            tooltip: '翻译标题',
            constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            padding: EdgeInsets.zero,
            icon: const Icon(Icons.translate, size: 20, color: Colors.white),
            onPressed: () => context
                .findAncestorStateOfType<TranslationPageState>()!
                .translatePage(),
          ),
        ],
      ),
    ),
  );
}
