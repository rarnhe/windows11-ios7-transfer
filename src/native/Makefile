TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = Transfer
Transfer_FILES = main.m
Transfer_FRAMEWORKS = UIKit Foundation AudioToolbox
Transfer_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -Wno-expansion-to-defined -Wno-deprecated-declarations

SUBPROJECTS += daemon tweak bulletin photos

include $(THEOS_MAKE_PATH)/application.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
