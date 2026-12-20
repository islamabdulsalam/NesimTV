import 'package:flutter_test/flutter_test.dart';
import '../lib/live_catalogue.dart';

Map<String, dynamic> row(String id, String name) => {'id': id, 'name': name, 'is_published': true};

LiveCatalogue catalogue({List<String> favorites = const ['b', 'a', 'x'], bool admin = false,
    Set<String> hiddenPackages = const {'hidden'}, Set<String> hiddenChannels = const {'d'}}) =>
    LiveCatalogue(
      packages: [row('empty', 'Empty'), row('p1', 'First'), row('p2', 'Second'), row('hidden', 'Hidden')],
      packageChannels: {
        'p1': [row('a', 'قناة أولى'), row('c', 'ثالثة')],
        'p2': [row('b', 'قناة ثانية'), row('a', 'قناة أولى'), row('d', 'Hidden channel')],
        'hidden': [row('x', 'Hidden favorite'), row('b', 'قناة ثانية')],
      },
      favoriteIds: favorites, hiddenPackages: hiddenPackages, hiddenChannels: hiddenChannels, admin: admin,
    );

void main() {
  test('favorites are a virtual package fixed above the saved packages', () {
    final c = catalogue();
    expect(c.displayPackages.map(liveId), [liveFavoritesPackageId, 'empty', 'p1', 'p2']);
    expect(c.packages.map(liveId), ['empty', 'p1', 'p2', 'hidden']);
  });
  test('favorites do not change regular package ordering or membership', () {
    final c = catalogue(favorites: ['c', 'b', 'a']);
    expect(c.channelsFor('p1').map(liveId), ['a', 'c']);
    expect(c.channelsFor('p2').map(liveId), ['b', 'a']);
    expect(c.channelsFor(liveFavoritesPackageId).map(liveId), ['c', 'b', 'a']);
  });
  test('favorites deduplicate IDs and never include hidden channels or packages', () {
    final c = catalogue(favorites: ['b', 'b', 'x', 'd', 'a']);
    final rows = c.channelsFor(liveFavoritesPackageId);
    expect(rows.map(liveId), ['b', 'a']);
    expect(rows.every((row) => row['_live_package_id'] == liveFavoritesPackageId), true);
    expect(catalogue(admin: true).channelsFor(liveFavoritesPackageId).map(liveId), ['b', 'a', 'x']);
  });
  test('empty favorites package is still present and is never auto-launched', () {
    final c = catalogue(favorites: []);
    expect(c.channelsFor(liveFavoritesPackageId), isEmpty);
    expect(liveId(c.displayPackages.first), liveFavoritesPackageId);
    expect(c.chooseStart(null)?.packageId, 'p1');
    expect(liveId(c.chooseStart(null)!.channel), 'a');
  });
  test('last played channel is restored in its saved real package', () {
    final c = catalogue();
    final choice = c.chooseStart(const LiveLastChannel('a', 'p2'))!;
    expect(choice.packageId, 'p2');
    expect(liveId(choice.channel), 'a');
    expect(choice.channels.map(liveId), ['b', 'a']);
  });
  test('last played favorite is restored if still present, otherwise original package', () {
    final saved = const LiveLastChannel('b', liveFavoritesPackageId);
    expect(catalogue().chooseStart(saved)?.packageId, liveFavoritesPackageId);
    expect(catalogue(favorites: []).chooseStart(saved)?.packageId, 'p2');
  });
  test('hidden removed or invalid saved channel falls back to first non-empty visible package', () {
    final c = catalogue();
    for (final saved in [const LiveLastChannel('x', 'hidden'), const LiveLastChannel('gone', 'p1'), const LiveLastChannel('d', 'p2')]) {
      expect(c.chooseStart(saved)?.packageId, 'p1');
      expect(liveId(c.chooseStart(saved)!.channel), 'a');
    }
    expect(LiveLastChannel.decode('broken-json'), isNull);
    expect(LiveLastChannel.decode(const LiveLastChannel('b', 'p2').encode())?.channelId, 'b');
    expect(liveLastChannelKey('guest'), isNot(liveLastChannelKey('account')));
  });
  test('global search preserves original package and skips hidden duplicates', () {
    final result = catalogue().search('قناة');
    expect(result.map(liveId), ['a', 'b']);
    expect(result.map((row) => row['_live_package_id']), ['p1', 'p2']);
  });
  test('configured channel list width runs from 100 to 500 and respects viewport', () {
    expect(livePanelWidth(100, 800), 100);
    expect(livePanelWidth(500, 800), 500);
    expect(livePanelWidth(700, 800), 500);
    expect(livePanelWidth(20, 800), 100);
    expect(livePanelWidth(500, 320), 320);
    expect(livePanelWidth(100, 80), 80);
  });
  test('channel list begins below the live server header even at maximum height', () {
    for (final factor in [.55, .88, .95]) {
      expect(livePanelTop(390, 16, factor), greaterThanOrEqualTo(16 + liveServerHeaderHeight + 4));
    }
  });
}
