# Pinterest Glass Bar

Replace Pinterest's custom bottom navigation with a native `UITabBar`, so
iOS 26+ provides the Liquid Glass surface, lens and drag selection.

## What the device scan showed

From `scan.txt` (402×874, safe-area bottom 34):

- Original bar: full-width `_ASDisplayView` container `(0,788,402,86)` with
  a background layer `(0,786,402,88)` and three centred 52×52 buttons —
  首頁 `tab-bar-button-home` (x=115, selected), 搜尋
  `tab-bar-button-search` (x=175), 已儲存 `tab-bar-button-profile` (x=235).
- Root is `CBLRootViewController` (`mainViewTabBarController`);
  `PINMainViewController` / `PINTabBarController` expose
  `setSelectedIndex:`, `selectedTab` / `setSelectedTab:`,
  `tabbarLongPressed:`, avatar and badge handling, and
  `isPINTabBarHidden`.
- A native bar already renders the system liquid lens (platter
  `(64,786,274,57)`), but the original container stayed visible because the
  old container search never rechecked an ancestor after finding the three
  buttons.

## Step 1 (current)

`PGBTabBar.m` is the whole tweak:

- Finds the original bar as the common superview of the three
  accessibility-identified buttons and hides only that container. If the
  buttons or container cannot be identified, it hides nothing.
- Installs a native `UITabBar` with drawn icons — Pinterest's P logo for
  首页， a magnifier for 搜索， a person for 我的 — black when unselected
  (label colour, so dark mode stays visible), Pinterest red (#E60023)
  when selected, with text labels. Capturing the original buttons kept
  producing white squares and platter relayout, so that route was dropped.
  No manual appearance override (overriding it masks the system glass).
- Forwards taps to the host's `setSelectedIndex:` and logs host state
  before/after each tap, so the index ↔ home/search/profile mapping is
  verified on device rather than assumed. The log file sits in the app
  sandbox, so **two-finger long-press** opens a diagnostic report (log plus
  current bottom hierarchy) with a copy button, like the old probe.
- Follows the host's `isPINTabBarHidden` and presented view controllers.
- **Recovery switch:** three-finger long-press anywhere toggles the tweak.
  Off fully restores the original bar; the choice persists across launches.
- **Settings:** long-press 我的 (Profile) to switch between standard
  geometry (aligned with the system tab bar) and the legacy floating
  geometry (higher, narrower); the choice persists.
- Tapping 首页 while already on home scrolls to top; tapping again at
  the top refreshes.

## Build

Standalone dylibs (what device testing uses), one script for both:

```sh
./build.sh          # PGBTabBar.dylib + PGBProbe.dylib
./build.sh tabbar   # only the tweak
./build.sh probe    # only the hierarchy probe
```

Or Theos package (`Makefile` builds the same `PGBTabBar.m`):

```sh
make package
```

`PGBProbe.m` remains as the separate hierarchy probe; `Diagnostic.xm` is
the older Theos probe and is no longer built by default.

## Device test checklist for step 1

1. Only one bottom bar is visible (glass capsule, no original strip behind).
2. Tap 首頁 / 搜尋 / 已儲存 — each switches to the matching page.
3. Drag across the capsule — lens follows and selects on release.
4. Three-finger long-press — original bar returns; again — glass bar back.
5. Open a Pin detail / present a sheet — bar hides; go back — bar returns.
6. Light and dark mode both look right.
7. Two-finger long-press, tap 复制报告, and send the report back
   (especially the tap lines) plus a screenshot of anything wrong, noting
   the page and mode.

## Roadmap

1. Skeleton: hide original, native glass bar, tap forwarding, toggle. ← now
2. Click semantics: home reselection scroll-to-top/refresh (done), selected-state sync.
3. Visibility following: detail/search/keyboard/modal edge cases.
4. Icons: drawn P logo/search/profile + labels (done early), badges still to do.
5. Original long-press forwarding (`tabbarLongPressed:`).
6. Polish: rotation, VoiceOver, scroll minimisation.
