# MWB Client macOS

# Build configuration
PROJECT = MWBClient.xcodeproj
SCHEME = MWBClient
CONFIG = Debug
BUILD_DIR = ./build
APP = $(BUILD_DIR)/Products/$(CONFIG)/$(SCHEME).app

ifeq ($(CONFIG),Release)
DESTINATION = generic/platform=macOS
else
DESTINATION = platform=macOS
endif

.PHONY: build clean run open generate

generate:
	xcodegen generate

build:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) \
		-destination '$(DESTINATION)' \
		-configuration $(CONFIG) \
		-derivedDataPath $(BUILD_DIR)/DerivedData \
		SYMROOT=$(BUILD_DIR)/Products \
		build
ifeq ($(CONFIG),Release)
	lipo "$(APP)/Contents/MacOS/$(SCHEME)" -verify_arch arm64
	lipo "$(APP)/Contents/MacOS/$(SCHEME)" -verify_arch x86_64
	codesign --verify --deep --strict --all-architectures "$(APP)"
endif

clean:
	rm -rf $(BUILD_DIR)

run: build
	open "$(APP)"

open:
	open "$(APP)"

.PHONY: test interop benchmark
test:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -destination 'platform=macOS' test

interop:
	POWERTOYS_ROOT="$(abspath $(or $(POWERTOYS_ROOT),reference/PowerToys))" bash Interop/run.sh

benchmark:
	POWERTOYS_ROOT="$(abspath $(or $(POWERTOYS_ROOT),reference/PowerToys))" bash Interop/run.sh --benchmark
