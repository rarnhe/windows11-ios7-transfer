TARGET := iphone:clang:9.3:7.0
ARCHS := arm64
include $(THEOS)/makefiles/common.mk
APPLICATION_NAME = iPadGallery
iPadGallery_FILES = main.m
iPadGallery_FRAMEWORKS = UIKit Foundation JavaScriptCore
iPadGallery_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -Iincludes -Wno-expansion-to-defined
include $(THEOS_MAKE_PATH)/application.mk
