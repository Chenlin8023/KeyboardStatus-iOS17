ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = KeyboardStatusExt
KeyboardStatusExt_FILES = KeyboardStatusExt.m
KeyboardStatusExt_FRAMEWORKS = UIKit Foundation CoreFoundation
KeyboardStatusExt_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable
KeyboardStatusExt_OBJCCFLAGS = -fno-modules
KeyboardStatusExt_LDFLAGS = -Wl,-rpath,/var/jb/Library/Frameworks -Wl,-rpath,/var/jb/usr/lib

include $(THEOS_MAKE_PATH)/tweak.mk
