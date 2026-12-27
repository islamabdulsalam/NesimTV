import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Only remove near-black opaque pixels connected to the edges. An image
/// with authored transparency is left untouched, including its dark details.
Uint8List? removeOpaqueBlackBorder(Uint8List rgba, int width, int height) {
  final count = width * height;
  if (width <= 0 || height <= 0 || count > 4000000 || rgba.length != count * 4) return null;
  for (var i = 3; i < rgba.length; i += 4) {
    if (rgba[i] != 255) return null;
  }
  final out = Uint8List.fromList(rgba);
  final queue = Int32List(count);
  var head = 0, tail = 0;
  void visit(int p) {
    final i = p * 4;
    if (out[i + 3] == 0 || out[i] > 28 || out[i+1] > 28 || out[i+2] > 28) return;
    out[i] = out[i+1] = out[i+2] = out[i+3] = 0;
    queue[tail++] = p;
  }
  for (var x = 0; x < width; x++) {
    visit(x);
    visit((height - 1) * width + x);
  }
  for (var y = 0; y < height; y++) {
    visit(y * width);
    visit(y * width + width - 1);
  }
  if (tail == 0) return null;
  while (head < tail) {
    final p = queue[head++];
    final x = p % width, y = p ~/ width;
    if (x > 0) visit(p - 1);
    if (x + 1 < width) visit(p + 1);
    if (y > 0) visit(p - width);
    if (y + 1 < height) visit(p + width);
  }
  return out;
}

Uint8List? _removePixels((Uint8List, int, int) data) =>
    removeOpaqueBlackBorder(data.$1,data.$2,data.$3);

Future<ui.Image?> _filteredImage(ui.Image image) async {
  final width = image.width, height = image.height;
  if (width * height > 4000000) return null;
  final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (bytes == null) return null;
  final pixels = await compute(_removePixels, (bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes), width, height));
  if (pixels == null) return null;
  final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
  final descriptor = ui.ImageDescriptor.raw(buffer, width: width, height: height, pixelFormat: ui.PixelFormat.rgba8888);
  try {
    final codec = await descriptor.instantiateCodec();
    try { return (await codec.getNextFrame()).image; } finally { codec.dispose(); }
  } finally { descriptor.dispose(); buffer.dispose(); }
}

/// Paint a logo directly with its own alpha, not in an opacity layer or
/// painted rectangle. Optional background removal also handles existing
/// opaque JPEGs/logos without modifying the original stored image.
class TransparentOverlayImage extends StatefulWidget {
  final ImageProvider image;
  final double opacity;
  final bool removeBlackBackground;
  final VoidCallback? onReady;
  const TransparentOverlayImage({super.key,required this.image,required this.opacity,this.removeBlackBackground = true,this.onReady});

  factory TransparentOverlayImage.network(String url,{Key? key,required double opacity,bool removeBlackBackground = true,VoidCallback? onReady}) =>
      TransparentOverlayImage(key: key, image: ResizeImage(NetworkImage(url),width: 1536,height: 1536,policy: ResizeImagePolicy.fit),
          opacity: opacity,removeBlackBackground: removeBlackBackground,onReady: onReady);

  @override
  State<TransparentOverlayImage> createState() => _TransparentOverlayImageState();
}

class _TransparentOverlayImageState extends State<TransparentOverlayImage> {
  ImageStream? _stream;
  ImageInfo? _original;
  ui.Image? _filtered;
  late final ImageStreamListener _listener = ImageStreamListener(_receive,onError: _error);
  int _generation = 0;
  bool _ready = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolve();
  }

  @override
  void didUpdateWidget(covariant TransparentOverlayImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image != widget.image || oldWidget.removeBlackBackground != widget.removeBlackBackground) {
      _clear();
      _resolve();
    }
  }

  void _clear() {
    ++_generation;
    _stream?.removeListener(_listener);
    _stream = null;
    _original?.dispose();
    _original = null;
    _filtered?.dispose();
    _filtered = null;
    _ready = false;
  }

  void _resolve() {
    final stream = widget.image.resolve(createLocalImageConfiguration(context));
    if (_stream?.key == stream.key) return;
    _clear();
    _stream = stream;
    stream.addListener(_listener);
  }

  void _receive(ImageInfo info, bool synchronousCall) {
    if (!mounted) { info.dispose(); return; }
    final generation = ++_generation;
    _original?.dispose();
    _filtered?.dispose();
    _original = info;
    _filtered = null;
    _ready = !widget.removeBlackBackground;
    if (!synchronousCall) setState(() {});
    if (_ready) { widget.onReady?.call(); return; }
    final image = info.image.clone();
    _process(image,generation);
  }

  Future<void> _process(ui.Image image,int generation) async {
    ui.Image? result;
    try { result = await _filteredImage(image); }
    catch (_) { /* Keep the original image if optional filtering fails. */ }
    finally { image.dispose(); }
    if (!mounted || generation != _generation) { result?.dispose(); return; }
    setState(() { _filtered = result; _ready = true; });
    widget.onReady?.call();
  }

  void _error(Object error, StackTrace? stackTrace) {
    // Loading or failed images must not paint any rectangular placeholder.
    if (mounted) {
      setState(() { _ready = true; });
      widget.onReady?.call();
    }
  }

  @override
  void dispose() {
    _clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RawImage(
    image: _ready ? _filtered ?? _original?.image : null,
    fit: BoxFit.contain,
    opacity: AlwaysStoppedAnimation(widget.opacity.clamp(0.0,1.0).toDouble()),
    filterQuality: FilterQuality.medium,
  );
}
