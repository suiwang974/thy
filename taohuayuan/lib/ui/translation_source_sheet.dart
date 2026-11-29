import 'package:flutter/material.dart';

import '../services/page_translator.dart';
import '../services/store.dart';

/// 批 Q-7：长按翻译按钮出的换源单子——自动（整条链）+ 6 个源单选。
/// 每行显示该源当前状态（可用 / 最近失败 N 次 / 冷却中）+ 最近一次失败原因。
/// 点哪个就只用哪个翻（存进 Store，全 App 通用：内置浏览器和官方播放器共用）。
/// 返回 true 表示用户选了一个源（调用方接着重翻一遍），false 表示只是关掉。
class TranslationSourceSheet {
  static Future<bool> show(BuildContext context, Store store) async {
    final current = store.preferredTranslationProvider;
    final picked = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text(
                '翻译源',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                ),
              ),
              subtitle: Text(
                '点哪个就只用哪个翻，方便逐个测；选自动恢复整条链',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ),
            _option(context, store, null, '自动（按顺序试整条链）', current == null),
            for (final provider in PageTranslator.providerOrder)
              _option(
                context,
                store,
                provider,
                PageTranslator.providerDisplayName(provider),
                current == provider,
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    return picked ?? false;
  }

  static Widget _option(
    BuildContext context,
    Store store,
    String? provider,
    String label,
    bool selected,
  ) {
    final status = provider == null
        ? ''
        : PageTranslator.providerStatus(provider);
    final reason = provider == null
        ? null
        : PageTranslator.lastReasonFor(provider);
    return ListTile(
      leading: Icon(
        selected
            ? Icons.radio_button_checked
            : Icons.radio_button_unchecked,
        color: selected ? Colors.pinkAccent : Colors.white54,
      ),
      title: Text(label, style: const TextStyle(color: Colors.white)),
      subtitle: provider == null
          ? null
          : Text(
              reason != null && reason.isNotEmpty
                  ? '$status · $reason'
                  : status,
              style: const TextStyle(color: Colors.white54, fontSize: 12),
            ),
      onTap: () async {
        await store.setPreferredTranslationProvider(provider);
        if (context.mounted) Navigator.of(context).pop(true);
      },
    );
  }
}
