TARGET := iphone:clang:latest:15.0
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME := PinterestGlassBar
PinterestGlassBar_FILES := Diagnostic.xm
PinterestGlassBar_PLIST := PinterestGlassBar.plist
PinterestGlassBar_CFLAGS := -fobjc-arc
PinterestGlassBar_FRAMEWORKS := UIKit QuartzCore
PinterestGlassBar_PRIVATE_FRAMEWORKS :=

include $(THEOS_MAKE_PATH)/tweak.mk
