TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TransferPhotos
TransferPhotos_FILES = TransferPhotos.m
TransferPhotos_FRAMEWORKS = Foundation CoreData
TransferPhotos_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -Wno-expansion-to-defined -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk
