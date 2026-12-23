TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TOOL_NAME = jsc_daemon
jsc_daemon_FILES = main.m
jsc_daemon_FRAMEWORKS = Foundation JavaScriptCore AssetsLibrary AVFoundation CoreMedia CoreData
jsc_daemon_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -I../includes -Iincludes -Wno-expansion-to-defined -Wno-deprecated-declarations
jsc_daemon_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk
