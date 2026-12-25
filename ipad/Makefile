ARCHS = armv7
TARGET = iphone:clang:latest:9.0

THEOS ?= $(HOME)/theos

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = FWDisplay

FWDisplay_FILES = main.m FWDAppDelegate.m FWDViewController.m FWDTCPServer.m FWDFrameDecoder.m FWDPicture.m FWDCursor.m FWDTouchInput.m FWDSleepView.m FWDKeepAwake.m
FWDisplay_FRAMEWORKS = UIKit CoreGraphics Foundation QuartzCore ImageIO Accelerate
FWDisplay_LIBRARIES = compression
FWDisplay_CFLAGS = -fobjc-arc
# Current Xcode tools reject the module maps in the iOS 9.3 SDK
FWDisplay_USE_MODULES = 0

include $(THEOS_MAKE_PATH)/application.mk
