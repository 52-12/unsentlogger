TARGET = iphone:clang:latest:16.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = imagent MobileSMS

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = UnsentLogger UnsentLoggerUI

UnsentLogger_FILES = Tweak.x
UnsentLogger_FRAMEWORKS = Foundation
UnsentLogger_CFLAGS = -fobjc-arc -O2 -Wall -Wno-unused-function -Wno-unused-parameter -Wno-deprecated-declarations

UnsentLoggerUI_FILES = UI.x
UnsentLoggerUI_FRAMEWORKS = UIKit Foundation QuickLook
UnsentLoggerUI_CFLAGS = -fobjc-arc -O2 -Wall -Wno-unused-function -Wno-unused-parameter -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk
