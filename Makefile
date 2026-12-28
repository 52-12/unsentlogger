TARGET = iphone:clang:latest:16.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = imagent

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = UnsentLogger
UnsentLogger_FILES = Tweak.x
UnsentLogger_FRAMEWORKS = Foundation
UnsentLogger_CFLAGS = -fobjc-arc -O2 -Wall -Wno-unused-function -Wno-unused-parameter -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk
