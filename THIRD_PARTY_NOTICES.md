# Third-party notices

WebResearch was consolidated on December 1, 2026 from Camden Bopp's BrowserKit, RSSParse, and JSToSwift sources. Consolidation changes include a single SwiftPM manifest, a WebResearch umbrella module, documentation, and CI. Original source notices are preserved. As of 0.1.1, original contributions are MIT licensed; upstream-derived files keep their applicable licenses. See `LICENSE` for the complete file-level map.

- **FiveFilters Full-Text RSS**: Swift port of the AGPL free release v3.8 by Keyvan Minoukadeh. Sources in `Sources/FullTextRSS` retain original attribution and AGPL v3 notices. The six derived files are listed in `LICENSE` and retain AGPL-3.0-only; the full text is in `LICENSES/AGPL-3.0-only.txt`. Original files, including the clean feed parser and Swift string helpers in that module, are MIT licensed. The combined products still require AGPL compliance. Upstream: https://fivefilters.org/full-text-rss/
- **Readability**: Swift port of the FiveFilters PHP Readability implementation, based on Arc90 Readability. `Sources/Readability/Readability.swift` retains Apache License 2.0; the original byte-scanner helper `MarkupRewrite.swift` is MIT licensed; the license is included in `LICENSES/Apache-2.0.txt`. See `Sources/Readability/Readability.swift` for port notes.
- **Defuddle**: Swift extraction implementation in `Sources/BrowserKit/Defuddle`. Upstream Defuddle is by Steph Ango, MIT licensed. The upstream notice is included in `LICENSES/Defuddle-MIT.txt`. Upstream: https://github.com/kepano/defuddle
- **FiveFilters site configurations**: The bundled `Sources/SiteConfigData/site-config` rules are released to the public domain under CC0; their original `LICENSE.txt` is preserved. Upstream: https://github.com/fivefilters/ftr-site-config
- **SwiftSoup**: MIT-licensed external dependency, fetched by SwiftPM from https://github.com/scinfu/SwiftSoup. Its license remains in the dependency checkout.
- **libxml2**: System dependency supplied by the Apple SDK; linked rather than vendored. Upstream: https://gitlab.gnome.org/GNOME/libxml2

The original RSSParse port documentation is retained in `Documentation/RSSParse.md`; the JSToSwift documentation is retained in `Documentation/JSToSwift.md` and `Documentation/JSToSwift-SPEC.md`.
