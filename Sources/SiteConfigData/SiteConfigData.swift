// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Access to the bundled ftr-site-config extraction rules (one hostname.txt
/// per site, plus global.txt). Kept in its own target so the FullTextRSS
/// engine stays data-free; consumers that want the community rules depend on
/// this product and pass `directoryURL` to a SiteConfigStore.
public enum SiteConfigData {
    /// Directory containing the .txt site config files, or nil if the
    /// resource bundle is missing.
    public static var directoryURL: URL? {
        Bundle.module.url(forResource: "site-config", withExtension: nil)
    }
}
