TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TOOL_NAME = transferd
transferd_FILES = main.m
transferd_FRAMEWORKS = Foundation JavaScriptCore AssetsLibrary AVFoundation CoreMedia CoreData ImageIO CoreGraphics
transferd_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -I../includes -Iincludes -Wno-expansion-to-defined -Wno-deprecated-declarations
transferd_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk
