TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = TransferBulletin
TransferBulletin_INSTALL_PATH = /System/Library/BulletinBoardPlugins
TransferBulletin_FILES = TransferBulletinDataProvider.m
TransferBulletin_FRAMEWORKS = Foundation UIKit CoreGraphics
TransferBulletin_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -Wno-expansion-to-defined -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/bundle.mk
