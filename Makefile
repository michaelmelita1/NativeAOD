# NativeAOD: Apple's Always-On display on the OLED iPhones X to 13 Pro (iOS 16-27). One package for arm64 (X) and arm64e.
# Rootless by default. For rootful jailbreaks: add ROOTFUL=1.
ifneq ($(ROOTFUL),1)
THEOS_PACKAGE_SCHEME = rootless
endif

FINALPACKAGE ?= 1
TARGET = iphone:clang:latest:16.0
ARCHS ?= arm64 arm64e
INSTALL_TARGET_PROCESSES = backboardd SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = NativeAOD
NativeAOD_FILES = Tweak.x
NativeAOD_CFLAGS = -fobjc-arc
# Debug build (./build.sh debug): copies CoreBrightness / backlight log messages to /var/mobile/Media/NativeAOD-logs.
ifeq ($(DEBUG_LOG),1)
NATIVEAOD_VERSION := $(shell sed -n 's/^Version: //p' control)
export NATIVEAOD_VERSION
NativeAOD_FILES += DebugLog.m
NativeAOD_CFLAGS += -DNATIVEAOD_LOG=1 -DNATIVEAOD_VERSION='"$(NATIVEAOD_VERSION)"'
endif

include $(THEOS_MAKE_PATH)/tweak.mk

ifeq ($(DEBUG_LOG),1)
SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
endif
