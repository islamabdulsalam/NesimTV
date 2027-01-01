# Linked package catalogue union (staged)

- Builds from the tested package-linking previews (regular 342 and Plus 513). No production deployment or database migrations/writes.
- Existing local cards remain authoritative. Category scanning keeps safe public catalogue metadata for unmatched titles, plus page associations for known titles. Missing seasons and episodes appear by explicitly reported ordinal; no sequential gaps are fabricated.
- The same package poster layout shows additional titles; search includes metadata-only additions. Duplicate titles are merged by known edition, title aliases, compatible release year, and exact episode number. Ambiguous candidates are intentionally skipped.
- Additional catalogue metadata and associations remain device-only. Previous links migrate on a complete background scan at package entry or an admin rescan. Background refresh is at most every six hours after success; failures are throttled, and the previous complete snapshot is retained.
- A linked-only episode has a synthetic device ID, not a new database record. Only its declared page metadata is stored; playback stays on the existing read-only picker path. No media streams are downloaded or tested by CI; fixtures use example domains.
- Test on the actual authorized categories with existing titles, missing episodes/seasons, new titles, distinct dubbed/subtitled versions, and the app's current layout. User/device testing is required before production rollout. Existing separately configured Direct Package mode remains unchanged.
