TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TransferToggle
TransferToggle_FILES = Tweak.m
TransferToggle_FRAMEWORKS = UIKit Foundation AudioToolbox CoreGraphics
TransferToggle_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -Wno-expansion-to-defined -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk
