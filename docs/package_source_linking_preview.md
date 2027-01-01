# Package-scoped source linking (staged preview)

Use Admin → Link existing package sources (or the link-sources icon beside a movie/series package).
Add authorized HTTPS category URLs and explicitly choose the edition when the category is known to be subtitled or dubbed. Click Scan and Link. Existing package membership is read in batches; only public category metadata and candidate detail metadata is inspected. No works, seasons, episodes, or direct playback links are imported.

Matching compares normalized titles, declared aliases, release year, edition and explicit season evidence. Ambiguities and nonmatching titles are skipped. Movies require a matching known year. A unique series may match with a missing year, but the language edition must be known. Only exact season/episode ordinals are used when obtaining the declared playback options. Category pages with unavailable pagination or a failed response do not replace the previous snapshot.

Mappings and category configuration are local to the trial device. Scan results are persisted after each completed category, so stopping does not undo completed categories. No production database changes or direct media requests are performed by the scan. Opening a title/episode uses the existing public choice readers; options are short-lived in-memory choices, and the original stored rows serve only as staged fallback if no fresh choices are available. No new production health write-back is invoked for staged VOD playback.

This does not bypass provider access controls. Source availability and playback must be tested on an authorized source. A shared mapping store can be enabled after trial approval. No official APK release or production data changes are included.
