import 'package:flutter_test/flutter_test.dart';
import 'package:sham_tv/ads_draft_settings_page.dart';

void main() {
  test('default is disabled and preview-only', () {
    const draft = AdsSettingsDraft();
    expect(draft.preview, false);
    expect(draft.selectedFormats, isEmpty);
    expect(draft.canRequestLiveAds, false);
    expect(draft.toValue()['mode'], 'preview_only');
    expect(draft.toValue()['live_enabled'], false);
  });

  test('saved draft round trips chosen options', () {
    const draft = AdsSettingsDraft(
      provider: 'admob',
      selectedFormats: {'banner', 'rewarded'},
      placement: 'optional',
      intervalMinutes: 25,
      preview: true,
    );
    final loaded = AdsSettingsDraft.fromValue(draft.toValue());
    expect(loaded.provider, 'admob');
    expect(loaded.selectedFormats, {'banner', 'rewarded'});
    expect(loaded.placement, 'optional');
    expect(loaded.intervalMinutes, 25);
    expect(loaded.preview, true);
    expect(loaded.canRequestLiveAds, false);
  });

  test('invalid values and live flags never activate requests', () {
    final loaded = AdsSettingsDraft.fromValue({
      'provider': 'unknown',
      'formats': ['banner', 'invalid', 4],
      'placement': 'invalid',
      'interval_minutes': 999,
      'live_enabled': true,
      'mode': 'live',
    });
    expect(loaded.provider, 'unity');
    expect(loaded.selectedFormats, {'banner'});
    expect(loaded.placement, 'home');
    expect(loaded.intervalMinutes, 120);
    expect(loaded.canRequestLiveAds, false);
    expect(loaded.toValue()['live_enabled'], false);
    expect(loaded.toValue()['mode'], 'preview_only');
    expect(AdsSettingsDraft.fromValue('invalid JSON').selectedFormats, isEmpty);
  });
}
