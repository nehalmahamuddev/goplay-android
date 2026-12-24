# Changelog

All notable changes to the GoPlay application will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [2.6.7] - 2026-12-22

• Fixed events loading issue with optimized GitHub Events API endpoint (auto-updates every 5 minutes)
• Improved event stream switching latency and faster server connection
• Enhanced background caching for instant event feed on app launch
• General app performance and polling optimizations

---

## [2.6.6] - 2026-12-22

• Fixed the events loading and playback issues.
• General app performance and polling optimizations.

---

## [2.6.5] - 2026-12-18

• Fixed Toffee channel playback and header handling.
• Fixed expired stream token refresh on category load.

---

## [2.6.4] - 2026-12-18

• Fixed broken category channels.
• Optimized the playlists section.
• Improved real-time live events reliability.
• Faster channel playback startup time.

---

## [2.6.3] - 2026-12-17

• Faster Live Events Feed: Upgraded the live events client to the new edge endpoint with smart ETag caching and smoother background polling.
• Complete Update Changelogs: Added a rate-limit-proof GitHub Atom feed fallback and expanded the update popup so all release notes display cleanly without truncation.

---

## [2.6.2] - 2026-12-17

• Updated Live Events: Improved live events feed so matches load properly and every event server works reliably.
• Home Page Performance Boost: Optimized the Home screen for faster loading and smoother scrolling.
• Improved Playlists: Refined the Playlists page layout, spacing, and overall experience.

---

## [2.6.1] - 2026-12-06

• Fixed Live Sports Events: Updated the live events and sport category feed to the new V2 endpoint with automatic fallback.
• Direct Event Playback: Tapping any live or upcoming event now launches the player directly with in-player server switching and auto-failover.
• Sport Category Counters Toggle: Added a setting under Layout → Features to show or hide event counts on sport filter pills.

---

## [2.6.0] - 2026-11-30

• Added New IPTV Playlist Manager: Easily add, organize, and watch your own M3U & Xtream playlists in one place.
• Faster & More Reliable Channels: Optimized channel loading and auto-recovery for a higher stream working rate.
• Hot Matches on Top: Featured live and upcoming games now always show first on the home screen.
• Smoother & More Reliable: General speed boosts, crash fixes, and overall playback improvements.

---

## [2.5.0] - 2026-11-18

• Customizable Navigation Tabs: Reorder, show, and hide bottom navigation tabs (3 to 5 tabs supported) to personalize your app navigation.
• Dedicated Favorites Tab: Quick access to pinned favorite channels directly from the bottom navigation bar.
• Configurable Launch Screen: Choose your preferred initial landing screen (Home or custom default tab) or resume your last active tab on app launch.
• Full-Screen Layout Settings: Redesigned layout preferences with options to toggle edge-to-edge content and customize navigation bar behavior.
• Advanced Player Volume & Brightness Controls: CloudStream-inspired volume boost up to 200% with LoudnessEnhancer and 200% extra brightness overlay.
• Hardware Volume Key Interception: Smoothly adjust volume using physical volume keys while in fullscreen player mode.
• Minimalist Player OSD: Transparent, unobtrusive on-screen display for volume and brightness adjustments without clutter.
• Player Gesture Customization: Settings toggles for volume/brightness vertical swipes and 10s double-tap seek.

---

## [2.4.2] - 2026-11-16

• Video Resolution Selector: Switch stream quality on the fly with a clean YouTube-style resolution popup.
• Premium Pure White Theme: Added a sleek, modern Pure White color accent theme.
• Revamped Events Page: Upgraded event cards and layout for a cleaner, more premium look.
• Smart Channel Switcher: Player now displays the active category title (e.g. BANGLA CHANNELS).
• UI polish and performance improvements.

---

## [2.4.1] - 2026-11-12

• Redesigned event card surface with custom bottom notch for non-hot matches.
• Updated hot match card with curved shoulder tab badge, vector flame, and glowing border highlight.
• Integrated dynamic theme surface and accent colors across all event card variants.
• Clean borderless card design with enhanced visual contrast and responsiveness.

---

## [2.4.0] - 2026-11-09

• Redesigned Home screen layout: removed "Trending Channels" and "Today's Matches" headings for a modern, content-first look.
• Refined spacing across all home sections, including 16dp header gaps and 8dp match card separation.
• Updated top app bar with dedicated Cast and custom SVG Profile action buttons.
• Updated Channels navigation icon to minimal TV vector with solid filled state on selection.
• General UI polish, performance optimizations, and stability improvements.

---

## [2.3.9] - 2026-11-09

• Redesigned server switcher bottom sheet with smooth slide animation.
• Refined floating snackbar styling and elevation across dark & AMOLED modes.
• Updated channel navigation icons with filled active states.
• General UI polish and player performance improvements.

---

## [2.3.8] - 2026-11-06

### Added
- Redesigned navigation bar & TV rail with custom vector icons for Home, Categories, Channels, and Events.
- Distinct default (pure white) and selected (primary lime green accent with filled solid icons) navigation states.
- Dynamic collapsing header in Home screen smoothly transitions to nav bar surface color on scroll.
- Seamless edge-to-edge status bar integration with borderless header styling.

### Fixed
- Navigation icon & text label contrast against dark and AMOLED backgrounds.
- Polished player controls, server chip styling, and fullscreen top bar touch targets.
- Resolved header and status bar visual cutoff on scroll.

---

## [2.3.7] - 2026-11-06

### Added
- Dynamic collapsing header in Home screen smoothly transitions to nav bar surface color on scroll.
- Seamless edge-to-edge status bar integration with borderless header styling.

### Fixed
- Polished player controls, server chip styling, and fullscreen top bar touch targets.
- Resolved header and status bar visual cutoff on scroll.

---

## [2.3.6] - 2026-10-31

[MANDATORY]

### Added
- Redesigned player with modern server switcher, fullscreen controls, and screen lock.
- Added direct GitHub in-app update system.
- Added pull-to-refresh and improved home feed synchronization.
- Added channel sorting, filtering, and search enhancements.
- Redesigned Settings UI and updated community links.

### Fixed
- Automated GitHub release pipeline with dynamic changelog extraction.
- Streamlined release APK build and deployment triggers.
- Improved UI consistency, theming, and status bar integration.
- Fixed text overflow and dialog styling issues.
- Improved Android debug build signing configuration.

---

## [2.3.5] - 2026-10-31
### Added
- Redesigned player with modern server switcher, fullscreen controls, and screen lock.
- Added direct GitHub in-app update system.
- Added pull-to-refresh and improved home feed synchronization.
- Added channel sorting, filtering, and search enhancements.
- Redesigned Settings UI and updated community links.

### Fixed
- Automated GitHub release pipeline with dynamic changelog extraction.
- Streamlined release APK build and deployment triggers.
- Improved UI consistency, theming, and status bar integration.
- Fixed text overflow and dialog styling issues.
- Improved Android debug build signing configuration.
---

## [2.3.4] - 2026-10-31

### Added
- Redesigned player with modern server switcher, fullscreen controls, and screen lock.
- Added direct GitHub in-app update system.
- Added pull-to-refresh and improved home feed synchronization.
- Added channel sorting, filtering, and search enhancements.
- Redesigned Settings UI and updated community links.

### Fixed
- Improved UI consistency, theming, and status bar integration.
- Fixed text overflow and dialog styling issues.
- Improved Android debug build signing configuration.

---

## [2.3.3] - 2026-10-30

### Added
- **Player Enhancements**:
  - Redesigned server selection modal into a compact, modern YouTube-style popup card.
  - Replaced top header server actions with streamlined bottom bar server button using `dns_rounded` icon.
  - Added fullscreen server switcher with touch screen lock mode and dynamic theme pill badges.
- **Update System**:
  - Direct GitHub Releases update system featuring web redirect fallback and startup checks.
  - 5-minute safety cooldown for update detection with session dismissal memory.
- **Home & Feed Interactions**:
  - Native pull-to-refresh with Android clamping physics and full data synchronization across home feeds.
  - Dynamic spacing collapse between search input and trending section.
- **Search & Filter Experience**:
  - Upstream-style `SearchPillCard` component for Categories and Channels headers.
  - Channels sorting and filtering bottom sheet with active indicators and responsive grid integration.
- **Community & Settings**:
  - Updated community links in Settings (replaced GitHub link with Facebook and updated official Telegram link).
  - Full Settings hub redesign matching Upstream UI standards with subpages for General, Player, Layout, and Accounts.

### Fixed
- **UI & Theming Polish**:
  - Cleaned up search text field borders across surfaces for a borderless aesthetic.
  - Adapted Settings search bar styling to dynamic theme colors.
  - Resolved text overflow in the Account Info bottom sheet sync status indicator.
  - Fixed mobile status bar visibility with seamless header background blending.
  - Removed borders and outlines across dialog surfaces and action buttons.
- **Build & Packaging**:
  - Configured Gradle to use release signing configuration for debug builds when a release keystore is present.

---

## [2.3.2] - 2026-10-30

### Fixed
- **Categories Active Filter**:
  - Filter categories and channel list strictly by active status.
  - Automatically reset selected category state if deactivated from remote database.
  - Fallback to local cached channels when direct stream fetch is empty.

---

## [2.3.1] - 2026-10-30

### Fixed
- **In-App Updater Auto-Check**:
  - Replaced the 6-hour delay with a 5-minute safety cooldown to detect releases immediately on app launch.
  - Added smooth transition settle delay when displaying the update dialog after navigating away from splash.
  - Implemented session dismissal state for optional updates so users aren't repeatedly interrupted.
  - Linked the "Show app updates" toggle in Settings to persistent storage.

### Changed
- **Update Dialog Theme Integration**:
  - Adapted dialog background to active `AppThemeMode.cardColor` across AMOLED, Cyber Lime, Dracula, and Dark modes.
  - Applied dynamic accent colors (`colorScheme.primary` and `colorScheme.onPrimary`) to the icon badge, headers, progress bars, and buttons.
  - Removed all borders and outline strokes across card surfaces and buttons for a borderless aesthetic.

---

## [2.3.0] - 2026-10-30

### Added
- **Player Enhancements**:
  - Fullscreen stream server switcher bottom sheet with fast multi-source switching.
  - Screen touch lock mode with auto-dimming unlock pill button for uninterrupted viewing.
  - Dynamic theme-aware server pill badges and active playback indicators.
- **Search & Navigation**:
  - Upstream-style `SearchPillCard` integrated across Categories, Channels, and Events headers.
  - Category and channel filters sheet with instant alphabetical, favorite, and channel-count sorting.
- **UI Architecture & Theming**:
  - Comprehensive Settings hub redesign with 6 dedicated subpages (General, Player, Layout, Updates, Sync, Accounts).
  - Openstream pure black AMOLED (`#000000`) and refined Dark (`#111111`) palettes with borderless `#161616` container cards.
  - Unified collapsing header delegate with edge-to-edge system status bar spacing and smooth fade transitions.
  - Modularized `HomeScreen` architecture with responsive sections and dynamic spacing.

### Fixed
- Pinned status bar spacing on Events and Categories headers during scroll collapse.
- Top status bar overlapping issues on devices with camera cutouts and notches.
- Offline service fallbacks and local cache resilience for channel streams.
- Card and component border bleeds in favor of clean borderless surfaces.

---

## [2.2.2] - 2026-10-29

### Added
- In-app auto-updater powered by GitHub Releases API with automated background checks.
- Direct APK download and installation manager with progress tracking.
- TV remote D-Pad navigation focus wrappers across all major interactive cards.

### Fixed
- Stream stability improvements and playback reconnect handling.
- Event card timestamp alignment and UTC/GMT lifecycle evaluation.

---

## [2.2.1] - 2026-10-25

### Added
- New Categories screen with categorized live streams.
- Sport category filter chips on the Home screen.
- Real-time live match indicator badge and countdown timer.

## v2.6.8 (2026-12-24)
- **Channel section:** Optimized multi-server support. Every channel section now includes multiple channel servers for better reliability and failover.
- **Events & Live Events:** Enhanced performance for live events, sports events, and matches, fixing previous issues in the live section.
- **Playlist section:** Optimized playlist loading and rendering performance for smoother navigation.
