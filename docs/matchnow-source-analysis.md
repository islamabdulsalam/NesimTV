# Match Now APK — static analysis and integration requirements

Static inspection of the supplied APK: ZIP contains 1474 entries. classes79.dex contains AeTvSource, AyTvSource, BsTvSource, DrTvSource, EdTvSource, FkTvSource, GnTvSource, TvServerRepository, extractDirectServersField, extractEmbedUrlFromHtml and resolveCandidatesParallel. RemoteConfigManager and RemoteConfigCrypto are also present. String presence alone does not prove execution order, authentication, API availability or authorization.

Approved source registry: OS, YS, ED, GN, DR, AY, BS, FK, AE. No other source is approved.

Integration design: independent authorized provider adapters, normalized channel records, source-specific server records, explicit administrator enable/disable, manual refresh, preservation of existing working servers on refresh failure, conservative channel matching and manual review for ambiguity. Keep source identity and supported playback metadata. Do not bypass provider access controls or DRM. Only integrate feeds for which distribution and access are authorized.

Status: static string inspection completed; runtime requests, response schemas, provider permissions, playback and signed builds not verified. Keep all new connectors disabled until validated.