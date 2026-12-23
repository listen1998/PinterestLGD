# Pinterest Glass Bar

A Theos tweak project for identifying Pinterest's bottom navigation view and then applying a floating, translucent glass surface.

## Build

Install [Theos](https://theos.dev/) and an iOS SDK, then run:

```sh
make package
```

The package targets the Pinterest app bundle identifier `com.pinterest`. It currently builds a diagnostic probe that prints the bottom portion of the live view hierarchy to the device log two seconds after a window lays out. Use those class names and frames to identify the actual navigation bar before enabling the visual hook in `Tweak.xm`.

## Project files

- `Diagnostic.xm` — temporary runtime view hierarchy probe
- `Tweak.xm` — initial tab bar styling hook
- `PinterestGlassBar.plist` — limits injection to Pinterest
- `control` — Debian package metadata
- `Makefile` — Theos build configuration
