ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = KeyboardStatusQQ
KeyboardStatusQQ_FILES = KeyboardStatusQQ.m
KeyboardStatusQQ_FRAMEWORKS = UIKit Foundation CoreFoundation CoreGraphics
KeyboardStatusQQ_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable -Wno-deprecated-declarations -Wno-arc-performSelector-leaks
KeyboardStatusQQ_OBJCCFLAGS = -fno-modules
KeyboardStatusQQ_LDFLAGS = -install_name @rpath/KeyboardStatusQQ.dylib

include $(THEOS_MAKE_PATH)/library.mk
