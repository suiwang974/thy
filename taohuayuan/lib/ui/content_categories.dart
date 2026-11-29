import 'package:flutter/material.dart';

const contentCategories = ['全部', 'COS', '本子', 'CG', '套图', '韩漫', '日漫'];

bool isDurationLabel(String value) =>
    RegExp(r'^\s*\d{1,3}:\d{2}(?::\d{2})?\s*$').hasMatch(value);

bool matchesContentCategory(String category, Iterable<String> labels) {
  if (category == '全部') return true;
  final aliases = switch (category) {
    'COS' => ['cos', 'cosplay'],
    '本子' => ['本子', '同人志', 'doujin', 'doujinshi'],
    'CG' => ['cg'],
    '套图' => ['套图', '写真', 'photo', 'photoset'],
    '韩漫' => ['韩漫', '韓漫', 'manhwa'],
    '日漫' => ['日漫', 'manga'],
    _ => [category.toLowerCase()],
  };
  return labels.any((label) => aliases.contains(label.trim().toLowerCase()));
}

/// Native route supplies anchoring, viewport clamping and outside dismissal.
/// Explicit opaque colors also work over the app's transparent background.
class CompactDropdown extends StatelessWidget {
  const CompactDropdown({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });
  final String label;
  final String value;
  final List<String> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => DropdownButtonFormField<String>(
    initialValue: value,
    isExpanded: true,
    isDense: true,
    dropdownColor: const Color(0xFF24242D),
    borderRadius: BorderRadius.circular(8),
    menuMaxHeight: 360,
    barrierDismissible: true,
    style: const TextStyle(color: Colors.white, fontSize: 13),
    decoration: InputDecoration(
      labelText: label,
      isDense: true,
      filled: true,
      fillColor: const Color(0xFF24242D),
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
    ),
    selectedItemBuilder: (context) => [
      for (final option in options)
        Align(alignment: Alignment.centerLeft, child: Text(option)),
    ],
    items: [
      for (final option in options)
        DropdownMenuItem(
          value: option,
          child: Container(
            key: ValueKey('dropdown-$label-$option'),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            height: 42,
            decoration: BoxDecoration(
              color: value == option ? const Color(0xFF513445) : null,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Row(
              children: [
                Expanded(child: Text(option, maxLines: 1)),
                if (value == option)
                  const Icon(Icons.check, size: 16, color: Colors.pinkAccent),
              ],
            ),
          ),
        ),
    ],
    onChanged: (next) {
      if (next != null) onChanged(next);
    },
  );
}
