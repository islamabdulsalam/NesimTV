import 'dart:convert';
import 'dart:math' as math;

const liveFavoritesPackageId = '__sham_live_favorites__';
const liveServerHeaderHeight = 58.0;
const livePanelMinWidth = 100.0;
const livePanelMaxWidth = 500.0;
const livePanelDividerWidth = 1.0;
const livePanelTwoColumnWidth = livePanelMinWidth * 2 + livePanelDividerWidth;

String liveFavoritesKey(String user) => 'shamtv_live_favorites_$user';
String liveLastChannelKey(String user) => 'shamtv_live_last_channel_$user';
String liveId(Map<String, dynamic> row) => row['id']?.toString() ?? '';

class LiveLastChannel {
  final String channelId;
  final String packageId;
  const LiveLastChannel(this.channelId, this.packageId);

  String encode() => jsonEncode({'channel': channelId, 'package': packageId});
  static LiveLastChannel? decode(String? value) {
    if (value == null) return null;
    try {
      final decoded = jsonDecode(value);
      if (decoded is Map && decoded['channel'] is String && (decoded['channel'] as String).isNotEmpty) {
        return LiveLastChannel(decoded['channel'] as String, decoded['package']?.toString() ?? '');
      }
    } catch (_) {}
    return null;
  }
}

class LiveLaunchChoice {
  final String packageId;
  final List<Map<String, dynamic>> channels;
  final Map<String, dynamic> channel;
  const LiveLaunchChoice(this.packageId, this.channels, this.channel);
}

class LiveChannelNeighbors {
  final Map<String, dynamic>? previous, next;
  const LiveChannelNeighbors({this.previous, this.next});
  bool get hasNeighbor => previous != null || next != null;
}

/// A virtual favorites package: never an ID written to content_package_items.
/// All real package order and membership are preserved.
class LiveCatalogue {
  final List<Map<String, dynamic>> packages;
  final Map<String, List<Map<String, dynamic>>> packageChannels;
  final Iterable<String> favoriteIds;
  final Set<String> hiddenPackages;
  final Set<String> hiddenChannels;
  final bool admin;

  const LiveCatalogue({
    required this.packages, required this.packageChannels,
    required this.favoriteIds, required this.hiddenPackages,
    required this.hiddenChannels, required this.admin,
  });

  List<Map<String, dynamic>> get visiblePackages => packages
      .where((row) => liveId(row).isNotEmpty && liveId(row) != liveFavoritesPackageId &&
          (admin || !hiddenPackages.contains(liveId(row)))).toList();

  List<Map<String, dynamic>> get displayPackages => [
    {'id': liveFavoritesPackageId, 'name': 'المفضلة'},
    ...visiblePackages,
  ];

  List<Map<String, dynamic>> _realRows(String packageId) {
    if (packageId == liveFavoritesPackageId || (!admin && hiddenPackages.contains(packageId))) return [];
    final seen = <String>{};
    return (packageChannels[packageId] ?? const <Map<String, dynamic>>[])
        .where((row) => liveId(row).isNotEmpty &&
            (admin || (row['is_published'] != false && !hiddenChannels.contains(liveId(row)))) &&
            seen.add(liveId(row)))
        .map((row) => <String, dynamic>{...row, '_live_package_id': packageId}).toList();
  }

  List<Map<String, dynamic>> get allVisibleChannels {
    final ids = visiblePackages.map(liveId).toList();
    if (packages.isEmpty) ids.add('');
    final seen = <String>{};
    return [
      for (final id in ids)
        for (final row in _realRows(id))
          if (seen.add(liveId(row))) row,
    ];
  }

  List<Map<String, dynamic>> channelsFor(String packageId) {
    if (packageId != liveFavoritesPackageId) return _realRows(packageId);
    final byId = {for (final row in allVisibleChannels) liveId(row): row};
    final seen = <String>{};
    return [
      for (final id in favoriteIds)
        if (byId.containsKey(id) && seen.add(id))
          {...byId[id]!, '_live_source_package_id': byId[id]!['_live_package_id'],
            '_live_package_id': liveFavoritesPackageId},
    ];
  }

  /// Navigate only within the playing package, using its visible ordered rows.
  LiveChannelNeighbors neighborsFor(String packageId, String channelId) {
    final rows = channelsFor(packageId);
    final index = rows.indexWhere((row) => liveId(row) == channelId);
    if (index < 0) return const LiveChannelNeighbors();
    return LiveChannelNeighbors(
      previous: index > 0 ? rows[index - 1] : null,
      next: index + 1 < rows.length ? rows[index + 1] : null,
    );
  }

  List<Map<String, dynamic>> search(String query) {
    final q = query.trim().toLowerCase();
    return allVisibleChannels.where((row) =>
        [row['name'], row['name_en']].map((v) => v?.toString() ?? '').join(' ').toLowerCase().contains(q)).toList();
  }

  LiveLaunchChoice? chooseStart(LiveLastChannel? last) {
    if (last != null) {
      final original = channelsFor(last.packageId);
      for (final row in original) {
        if (liveId(row) == last.channelId) return LiveLaunchChoice(last.packageId, original, row);
      }
      for (final row in allVisibleChannels) {
        if (liveId(row) != last.channelId) continue;
        final package = row['_live_package_id']?.toString() ?? '';
        return LiveLaunchChoice(package, channelsFor(package), row);
      }
    }
    // Favorites are a view, not the default startup package.
    final ids = visiblePackages.map(liveId).toList();
    if (packages.isEmpty) ids.add('');
    for (final id in ids) {
      final rows = channelsFor(id);
      if (rows.isNotEmpty) return LiveLaunchChoice(id, rows, rows.first);
    }
    return null;
  }
}

double livePanelWidth(double requested, double available) =>
    math.min(requested.clamp(livePanelMinWidth, livePanelMaxWidth).toDouble(), math.max(0, available));


/// The two stored widths are independent; only the available viewport can
/// reduce either of them. The previous setting was a combined panel width.
class LivePanelWidths {
  final double packageWidth;
  final double channelWidth;

  const LivePanelWidths({this.packageWidth = 120, this.channelWidth = 250});

  static double? _parse(dynamic value) {
    final parsed = double.tryParse(value?.toString() ?? '');
    return parsed != null && parsed.isFinite ? parsed : null;
  }

  static double _bounded(double value) =>
      value.clamp(livePanelMinWidth, livePanelMaxWidth).toDouble();

  factory LivePanelWidths.fromSettings(Map<dynamic, dynamic> settings) {
    final old = _parse(settings['width']);
    // Keep roughly the previous split for existing settings, while ensuring
    // each list is at least 100 logical pixels wide.
    final total = old == null ? null : _bounded(old);
    final oldPackage = total == null ? null : (total * .30).clamp(livePanelMinWidth, 132.0).toDouble();
    final oldChannel = total == null ? null : _bounded(total - oldPackage! - livePanelDividerWidth);
    return LivePanelWidths(
      packageWidth: _bounded(_parse(settings['package_width']) ?? oldPackage ?? 120),
      channelWidth: _bounded(_parse(settings['channel_width']) ?? oldChannel ?? 250),
    );
  }

  Map<String, double> toSettings() => {
    'package_width': _bounded(packageWidth),
    'channel_width': _bounded(channelWidth),
    // Older app versions still read the combined width.
    'width': _bounded(_bounded(packageWidth) + _bounded(channelWidth) + livePanelDividerWidth),
  };

  LivePanelLayout fit(double available, {required bool hasPackages}) {
    final limit = math.max(0.0, available);
    final packages = _bounded(packageWidth);
    final channels = _bounded(channelWidth);
    if (!hasPackages) {
      return LivePanelLayout.single(math.min(channels, limit));
    }
    if (limit < livePanelTwoColumnWidth) {
      // Only tiny windows need the package/channel switch button.
      return LivePanelLayout.single(math.min(math.max(packages, channels), limit));
    }
    final wanted = packages + channels + livePanelDividerWidth;
    final width = math.min(wanted, limit);
    if (width >= wanted) {
      return LivePanelLayout.both(packages, channels);
    }
    // Preserve the 100px minimum for each list, then shrink only the excess
    // proportionally when both requested widths cannot fit on the screen.
    final extra = width - livePanelTwoColumnWidth;
    final requestedExtra = wanted - livePanelTwoColumnWidth;
    final fittedPackages = livePanelMinWidth + extra * (packages - livePanelMinWidth) / requestedExtra;
    return LivePanelLayout.both(fittedPackages, width - fittedPackages - livePanelDividerWidth);
  }
}

class LivePanelLayout {
  final double width;
  final double packageWidth;
  final double channelWidth;
  final bool twoColumns;

  const LivePanelLayout.single(this.width)
      : packageWidth = 0, channelWidth = width, twoColumns = false;

  const LivePanelLayout.both(this.packageWidth, this.channelWidth)
      : width = packageWidth + channelWidth + livePanelDividerWidth, twoColumns = true;
}

double livePanelTop(double height, double safeTop, double factor) =>
    math.max(safeTop + liveServerHeaderHeight + 4, height * (1 - factor) / 2);
