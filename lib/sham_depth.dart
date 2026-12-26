import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Stored per installation, so low-power devices can opt out independently.
class ShamDepthSettings {
  static const preferenceKey = 'shamtv_light_3d';
  static final enabled = ValueNotifier<bool>(true);

  static void load(SharedPreferences prefs) {
    enabled.value = prefs.getBool(preferenceKey) ?? true;
  }

  static Future<void> setEnabled(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(preferenceKey, value);
    if (saved) enabled.value = value;
  }
}

/// Adds a light edge and depth shadow without changing the card constraints,
/// image crop, navigation, or the underlying media loading behavior.
class ShamDepthSurface extends StatefulWidget {
  const ShamDepthSurface({
    super.key,
    required this.child,
    this.onTap,
    this.radius = 10,
    this.selected = false,
  });

  final Widget child;
  final VoidCallback? onTap;
  final double radius;
  final bool selected;

  @override
  State<ShamDepthSurface> createState() => _ShamDepthSurfaceState();
}

class _ShamDepthSurfaceState extends State<ShamDepthSurface> {
  bool _pressed = false;
  bool _focused = false;
  bool _hovered = false;

  void _clearPress() {
    if (_pressed) setState(() => _pressed = false);
  }

  @override
  Widget build(BuildContext context) {
    final interactive = widget.onTap == null
        ? Focus(canRequestFocus: false, skipTraversal: true,
            onFocusChange: (value) {
              if (_focused != value) setState(() => _focused = value);
            }, child: widget.child)
        : FocusableActionDetector(
            onShowFocusHighlight: (value) {
              if (_focused != value) setState(() => _focused = value);
              if (value) Scrollable.ensureVisible(context, duration: const Duration(milliseconds: 160),
                  alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
            },
            actions: <Type, Action<Intent>>{
              ActivateIntent: CallbackAction<ActivateIntent>(
                onInvoke: (_) { widget.onTap?.call(); return null; },
              ),
            },
            child: GestureDetector(
              onTap: widget.onTap,
              behavior: HitTestBehavior.opaque,
              child: widget.child,
            ),
          );
    return ValueListenableBuilder<bool>(
      valueListenable: ShamDepthSettings.enabled,
      child: interactive,
      builder: (context, enabled, child) {
        if (!enabled) return DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(widget.radius),
            border: _focused ? Border.all(color: const Color(0xFFD8AD58), width: 3) : null),
          child: child!,
        );
        final active = _focused || _hovered || widget.selected;
        final duration = MediaQuery.disableAnimationsOf(context)
            ? Duration.zero : const Duration(milliseconds: 130);
        final radius = BorderRadius.circular(widget.radius);
        return MouseRegion(
          onEnter: (_) { if (!_hovered) setState(() => _hovered = true); },
          onExit: (_) { if (_hovered) setState(() => _hovered = false); },
          child: Listener(
            onPointerDown: (_) { if (!_pressed) setState(() => _pressed = true); },
            onPointerUp: (_) => _clearPress(),
            onPointerCancel: (_) => _clearPress(),
            child: AnimatedScale(
              scale: _pressed ? 0.985 : active ? 1.018 : 1.0,
              duration: duration,
              curve: Curves.easeOut,
              child: AnimatedContainer(
                duration: duration,
                decoration: BoxDecoration(
                  borderRadius: radius,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(active ? 0.55 : 0.32),
                      blurRadius: active ? 8 : 3,
                      offset: Offset(0, active ? 3 : 1.5),
                    ),
                    if (active) BoxShadow(color: const Color(0xFFFFC95F).withOpacity(0.12),
                        blurRadius: 5, spreadRadius: 0.4),
                  ],
                ),
                foregroundDecoration: BoxDecoration(
                  borderRadius: radius,
                  border: Border.all(
                    color: active ? const Color(0xFFD8AD58) : Colors.white12,
                    width: _focused ? 3 : active ? 1.35 : 0.65,
                  ),
                ),
                child: child,
              ),
            ),
          ),
        );
      },
    );
  }
}
