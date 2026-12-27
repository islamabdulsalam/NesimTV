import 'package:flutter/material.dart';

/// One compact button that expands into previous/next channel controls.
/// The owner controls visibility, timing and actual playback.
class LiveQuickNavigation extends StatefulWidget {
  const LiveQuickNavigation({
    super.key,
    required this.expanded,
    required this.canPrevious,
    required this.canNext,
    required this.busy,
    required this.color,
    this.backgroundColor = const Color(0xD9222222),
    this.dividerColor = Colors.white24,
    required this.toggleLabel,
    required this.previousLabel,
    required this.nextLabel,
    required this.onToggle,
    required this.onPrevious,
    required this.onNext,
  });

  final bool expanded, canPrevious, canNext, busy;
  final Color color, backgroundColor, dividerColor;
  final String toggleLabel, previousLabel, nextLabel;
  final VoidCallback onToggle, onPrevious, onNext;

  @override
  State<LiveQuickNavigation> createState() => _LiveQuickNavigationState();
}

class _LiveQuickNavigationState extends State<LiveQuickNavigation> {
  final _toggleFocus = FocusNode();
  final _previousFocus = FocusNode();
  final _nextFocus = FocusNode();

  @override
  void didUpdateWidget(covariant LiveQuickNavigation oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Keep Android TV remote focus on an available control after expansion.
    FocusNode? target;
    if (!oldWidget.expanded && widget.expanded && _toggleFocus.hasFocus) {
      target = widget.canPrevious ? _previousFocus : _nextFocus;
    } else if (oldWidget.expanded && !widget.expanded &&
        (_previousFocus.hasFocus || _nextFocus.hasFocus)) {
      target = _toggleFocus;
    }
    if (target != null) {
      final next = target;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && next.canRequestFocus) next.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _toggleFocus.dispose();
    _previousFocus.dispose();
    _nextFocus.dispose();
    super.dispose();
  }

  Widget _button(IconData icon, String label, FocusNode focus, VoidCallback? onPressed) =>
      SizedBox(
        width: 44, height: 44,
        child: IconButton(
          focusNode: focus,
          padding: EdgeInsets.zero,
          iconSize: 26,
          tooltip: label,
          color: widget.color,
          disabledColor: widget.color.withValues(alpha: .30),
          onPressed: onPressed,
          icon: Icon(icon),
        ),
      );

  @override
  Widget build(BuildContext context) => Material(
    color: widget.backgroundColor,
    borderRadius: BorderRadius.circular(12),
    clipBehavior: Clip.antiAlias,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!widget.expanded)
          _button(Icons.unfold_more_rounded, widget.toggleLabel, _toggleFocus, widget.onToggle)
        else ...[
          _button(Icons.keyboard_arrow_up_rounded, widget.previousLabel, _previousFocus,
            widget.canPrevious && !widget.busy ? widget.onPrevious : null),
          SizedBox(width: 32, height: 1, child: ColoredBox(color: widget.dividerColor)),
          _button(Icons.keyboard_arrow_down_rounded, widget.nextLabel, _nextFocus,
            widget.canNext && !widget.busy ? widget.onNext : null),
        ],
      ],
    ),
  );
}
