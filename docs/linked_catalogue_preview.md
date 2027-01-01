# Linked catalogue preview (staged only)

The admin can select a JSON file from an authorized provider catalog. The app
reads only existing title IDs and metadata, matches exact normalized titles,
release years, edition and type, and stores the mapping on this test device.
No content, package, history or playback database rows are written.

Example **schema** (the domains are placeholders, not a functioning service):
```json
{"items":[
 {"provider_id":"provider.example","type":"movie","title":"Example film",
  "release_year":2026,"edition":"sub","playback_endpoint":"https://api.example.org/film/123"},
 {"provider_id":"provider.example","type":"series","title":"Example series",
  "release_year":2026,"edition":"dub","playback_endpoint":"https://api.example.org/series/456"}
]}
```
For a series the endpoint receives season and episode query parameters.
It must return JSON with an application/json Content-Type, without redirects:
```json
{"servers":[{"name":"Direct","quality":"720p",
"url":"https://video.example.org/authorized-demo.mp4",
"expires_at":"2027-01-02T12:00:00Z"}]}
```
Supply only choices the source authorizes for playback in SHAM TV. The endpoint
must be a public HTTPS integration endpoint without credentials in the URL.
It declares the playback URLs and their expiry; no scraping, protected player
session extraction, or challenge bypass is part of this integration.
Results are cached in memory briefly, and a failed source refresh keeps its
still-valid last result. A successful source replaces its previous choices.
The device retains the *mapping*, not a permanent copy of playback URLs.

The same provider_id should identify the source on previously stored rows
(e.g. the source_page_url host) to allow replacement instead of duplication.
Missing years, ambiguous names, and mismatched editions are skipped.
The test device must receive an actual authorized index to exercise live
additional-server playback. No production mapping migration or deployment
is included in this build.
