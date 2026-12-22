import 'package:flutter/material.dart';

enum PosterBadgeMode {
  category,
  rating,
  hidden;

  static PosterBadgeMode fromSetting(Object? value) {
    final text = value?.toString().trim().toLowerCase();
    if (text == 'rating') return PosterBadgeMode.rating;
    if (text == 'false' || text == 'hidden') return PosterBadgeMode.hidden;
    return PosterBadgeMode.category;
  }

  // Keep the existing boolean values compatible with previous app releases.
  Object get settingValue => switch (this) {
    PosterBadgeMode.category => true,
    PosterBadgeMode.rating => 'rating',
    PosterBadgeMode.hidden => false,
  };
}

String? posterBadgeLabel(PosterBadgeMode mode, Map<String, dynamic> item) {
  if (mode == PosterBadgeMode.hidden) return null;
  if (mode == PosterBadgeMode.category) {
    final category = item['category']?.toString().trim() ?? '';
    return category.isEmpty ? null : category;
  }
  final rating = double.tryParse(item['rating']?.toString().trim() ?? '');
  if (rating == null || !rating.isFinite || rating <= 0 || rating > 10) return null;
  return '${rating.toStringAsFixed(1).replaceAll('.', '٫')}⭐';
}

/// Placed directly in a poster Stack; the label can never exceed its width.
class PosterCornerBadge extends StatelessWidget {
  const PosterCornerBadge({
    super.key,
    required this.mode,
    required this.item,
    required this.categoryBackground,
    required this.categoryText,
  });

  final PosterBadgeMode mode;
  final Map<String, dynamic> item;
  final Color categoryBackground;
  final Color categoryText;

  @override
  Widget build(BuildContext context) {
    final label = posterBadgeLabel(mode, item);
    if (label == null) return const SizedBox.shrink();
    final rating = mode == PosterBadgeMode.rating;
    return PositionedDirectional(
      top: 4,
      start: 4,
      end: 4,
      child: Align(
        alignment: AlignmentDirectional.topEnd,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
          decoration: BoxDecoration(
            color: rating ? Colors.black87 : categoryBackground,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(label,
            textDirection: rating ? TextDirection.ltr : null,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: rating ? Colors.amber : categoryText,
              fontSize: 10, fontWeight: FontWeight.bold),
          ),
        ),
      ),
    );
  }
}
