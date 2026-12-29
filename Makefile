APP_NAME ?= Rhapsode Dev
BUNDLE_ID ?= com.vishk23.rhapsode.dev
BUILD_DIR = build
APP_BUNDLE = $(BUILD_DIR)/$(APP_NAME).app
# Stable signing identity so macOS keeps Accessibility / Microphone / Input-Monitoring
# grants across rebuilds (ad-hoc "-" changes the code hash every build and drops them).
# Hash = "Developer ID Application: Vishnu Kchitti (R78VP2V5AQ)" (two certs share that name,
# so we pin by SHA-1). Override with `make CODESIGN_IDENTITY=-` for an ad-hoc build.
CODESIGN_IDENTITY ?= DFA91A6910C03A08E484BEB0C53AC107C461C800
# Keychain profile created with `xcrun notarytool store-credentials` — lets
# `make notarize` run with zero arguments after `make release`.
NOTARIZE_PROFILE ?= rhapsode-notary
CONTENTS = $(APP_BUNDLE)/Contents
MACOS_DIR = $(CONTENTS)/MacOS
empty :=
space := $(empty) $(empty)
APP_EXECUTABLE = $(MACOS_DIR)/$(APP_NAME)
APP_EXECUTABLE_TARGET := $(subst $(space),\ ,$(APP_EXECUTABLE))

SOURCES = $(shell find Sources -name '*.swift' -type f | LC_ALL=C sort)
TEST_RUNNER = $(BUILD_DIR)/RhapsodeTests
RESOURCES = $(CONTENTS)/Resources
# The small program Claude and Codex chats start to reach the app.
HELPER_SOURCES = Tools/rhapsode-mcp/main.swift Sources/Meetings/Core/ConnectCatalog.swift \
	Sources/Meetings/Core/ConnectSocket.swift
ARCH ?= $(shell uname -m)
MACOS_MIN = 14.2

ifeq ($(ARCH),universal)
ARCHS = arm64 x86_64
else
ARCHS = $(ARCH)
endif
ifneq ($(filter-out arm64 x86_64,$(ARCHS)),)
$(error Unsupported ARCH "$(ARCH)": use arm64, x86_64 or universal)
endif

# Vendored SwiftPM package (FluidAudio behind a small facade), built as one
# static library per architecture and linked into the flat swiftc build.
SPEECH_DIR = Vendor/LocalSpeech
SPEECH_SOURCES = $(SPEECH_DIR)/Package.swift $(SPEECH_DIR)/Package.resolved \
	$(shell find $(SPEECH_DIR)/Sources -type f -name '*.swift')
# Where a build ends up depends on the Swift version, so the results are copied here.
speech_bin = $(SPEECH_DIR)/.build/app-$(1)
speech_lib = $(call speech_bin,$(1))/libLocalSpeech.a
SPEECH_LIBS = $(foreach arch,$(ARCHS),$(call speech_lib,$(arch)))

# The app imports only LocalSpeech, but swiftc still has to find the C modules
# underneath it; their module maps live in the package checkout.
SPEECH_C_SOURCES = $(SPEECH_DIR)/.build/checkouts/FluidAudio/Sources
SPEECH_MODULE_MAPS = $(foreach module,FastClusterWrapper MachTaskSelfWrapper,\
	-Xcc -fmodule-map-file=$(SPEECH_C_SOURCES)/$(module)/include/module.modulemap)

# $(1) = architecture, $(2) = output binary
define compile_app
swiftc \
	-O -whole-module-optimization \
	-parse-as-library \
	-o "$(2)" \
	-sdk $(shell xcrun --show-sdk-path) \
	-target $(1)-apple-macosx$(MACOS_MIN) \
	-I $(call speech_bin,$(1)) \
	$(SPEECH_MODULE_MAPS) \
	-L $(call speech_bin,$(1)) \
	-lLocalSpeech \
	-lc++ \
	$(SOURCES)

endef

# $(1) = architecture
define compile_helper
swiftc -O -o "$(BUILD_DIR)/rhapsode-mcp-$(1)" -sdk $(shell xcrun --show-sdk-path) \
	-target $(1)-apple-macosx$(MACOS_MIN) $(HELPER_SOURCES)

endef

# Pick the icon source based on which bundle we are building. Dev builds get
# a distinct hammer-on-waveform icon so a developer's dock shows at a glance
# which FreeFlow they are running when both are installed side by side.
ifeq ($(APP_NAME),Rhapsode Dev)
ICON_SOURCE = Resources/AppIcon-Dev-Source.png
ICON_ICNS = Resources/AppIcon-Dev.icns
else
ICON_SOURCE = Resources/AppIcon-Source.png
ICON_ICNS = Resources/AppIcon.icns
endif

.PHONY: all clean run icon dmg codesign-dmg notarize test release install-skill

all: $(APP_EXECUTABLE_TARGET)

$(APP_EXECUTABLE_TARGET): $(SOURCES) $(HELPER_SOURCES) $(SPEECH_LIBS) Info.plist $(ICON_ICNS)
	@mkdir -p "$(MACOS_DIR)" "$(RESOURCES)"
ifeq ($(ARCH),universal)
	$(foreach arch,$(ARCHS),$(call compile_app,$(arch),$(MACOS_DIR)/$(APP_NAME)-$(arch)))
	lipo -create -output "$(MACOS_DIR)/$(APP_NAME)" \
		"$(MACOS_DIR)/$(APP_NAME)-arm64" \
		"$(MACOS_DIR)/$(APP_NAME)-x86_64"
	@rm "$(MACOS_DIR)/$(APP_NAME)-arm64" "$(MACOS_DIR)/$(APP_NAME)-x86_64"
else
	$(call compile_app,$(ARCH),$(MACOS_DIR)/$(APP_NAME))
endif
	@cp Info.plist "$(CONTENTS)/"
	@plutil -replace CFBundleName -string "$(APP_NAME)" "$(CONTENTS)/Info.plist"
	@plutil -replace CFBundleDisplayName -string "$(APP_NAME)" "$(CONTENTS)/Info.plist"
	@plutil -replace CFBundleExecutable -string "$(APP_NAME)" "$(CONTENTS)/Info.plist"
	@plutil -replace CFBundleIdentifier -string "$(BUNDLE_ID)" "$(CONTENTS)/Info.plist"
	@cp $(ICON_ICNS) "$(RESOURCES)/AppIcon.icns"
	@plutil -replace NSMicrophoneUsageDescription -string "$(APP_NAME) needs microphone access to transcribe your speech." "$(CONTENTS)/Info.plist"
	@plutil -replace NSSpeechRecognitionUsageDescription -string "$(APP_NAME) needs speech recognition to convert your voice to text." "$(CONTENTS)/Info.plist"
	@plutil -replace NSAccessibilityUsageDescription -string "$(APP_NAME) needs accessibility access to detect the text cursor position and paste transcribed text." "$(CONTENTS)/Info.plist"
	@mkdir -p "$(CONTENTS)/Helpers"
	$(foreach arch,$(ARCHS),$(call compile_helper,$(arch)))
	lipo -create -output "$(CONTENTS)/Helpers/rhapsode-mcp" $(foreach arch,$(ARCHS),$(BUILD_DIR)/rhapsode-mcp-$(arch))
	@codesign --force --options runtime --sign "$(CODESIGN_IDENTITY)" --identifier "$(BUNDLE_ID).mcp" "$(CONTENTS)/Helpers/rhapsode-mcp"
	@codesign --force --options runtime --sign "$(CODESIGN_IDENTITY)" --entitlements Rhapsode.entitlements "$(APP_BUNDLE)"
	@echo "Built $(APP_BUNDLE)"

# A Swift module only works with the compiler that made it, so an Xcode update has to
# rebuild this one. The file changes only when the compiler does.
SPEECH_COMPILER = $(SPEECH_DIR)/.build/app-compiler
$(shell mkdir -p $(SPEECH_DIR)/.build; swiftc --version 2>/dev/null | cmp -s - $(SPEECH_COMPILER) \
	|| swiftc --version > $(SPEECH_COMPILER) 2>/dev/null)

SPEECH_BUILD = swift build -c release --package-path $(SPEECH_DIR) --only-use-versions-from-resolved-file

$(SPEECH_DIR)/.build/app-%/libLocalSpeech.a: $(SPEECH_SOURCES) $(SPEECH_COMPILER)
	$(SPEECH_BUILD) --arch $*
	@mkdir -p $(@D)
	@bin="$$($(SPEECH_BUILD) --arch $* --show-bin-path)"; modules="$$bin"; \
		if [ -d "$$bin/Modules" ]; then modules="$$bin/Modules"; fi; \
		cp -R "$$modules/LocalSpeech.swiftmodule" $(@D)/ && cp "$$bin/libLocalSpeech.a" $@

test: $(TEST_RUNNER)
	swift test
	@$(TEST_RUNNER)

$(TEST_RUNNER): Sources/AppContextService.swift Sources/LLMAPITransport.swift Sources/LLMCooldownManager.swift Sources/ModelConfiguration.swift Tests/AppContextServiceTests.swift
	@mkdir -p "$(BUILD_DIR)"
	swiftc \
		-parse-as-library \
		-o "$(TEST_RUNNER)" \
		-sdk $(shell xcrun --show-sdk-path) \
		-target $(ARCH)-apple-macosx$(MACOS_MIN) \
		Sources/AppContextService.swift Sources/LLMAPITransport.swift Sources/LLMCooldownManager.swift Sources/ModelConfiguration.swift Tests/AppContextServiceTests.swift

icon: $(ICON_ICNS)

$(ICON_ICNS): $(ICON_SOURCE)
	@mkdir -p $(BUILD_DIR)/AppIcon.iconset
	@sips -z 16 16 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_16x16.png > /dev/null
	@sips -z 32 32 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_16x16@2x.png > /dev/null
	@sips -z 32 32 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_32x32.png > /dev/null
	@sips -z 64 64 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_32x32@2x.png > /dev/null
	@sips -z 128 128 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_128x128.png > /dev/null
	@sips -z 256 256 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_128x128@2x.png > /dev/null
	@sips -z 256 256 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_256x256.png > /dev/null
	@sips -z 512 512 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_256x256@2x.png > /dev/null
	@sips -z 512 512 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_512x512.png > /dev/null
	@sips -z 1024 1024 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_512x512@2x.png > /dev/null
	@iconutil -c icns -o $@ $(BUILD_DIR)/AppIcon.iconset
	@rm -rf $(BUILD_DIR)/AppIcon.iconset
	@echo "Generated $@"

dmg: all
	@rm -f "$(BUILD_DIR)/$(APP_NAME).dmg"
	@rm -rf $(BUILD_DIR)/dmg-staging
	@mkdir -p $(BUILD_DIR)/dmg-staging
	@cp -R "$(APP_BUNDLE)" $(BUILD_DIR)/dmg-staging/
	@osascript -e 'tell application "Finder" to make alias file to POSIX file "/Applications" at POSIX file "'"$$(cd $(BUILD_DIR)/dmg-staging && pwd)"'"'
	@ALIAS=$$(find $(BUILD_DIR)/dmg-staging -maxdepth 1 -not -name '*.app' -not -name '.DS_Store' -type f | head -1) && mv "$$ALIAS" "$(BUILD_DIR)/dmg-staging/Applications"
	@fileicon set "$(BUILD_DIR)/dmg-staging/Applications" /System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/ApplicationsFolderIcon.icns
	@echo "Creating DMG..."
	@create-dmg \
		--volname "$(APP_NAME)" \
		--volicon "$(ICON_ICNS)" \
		--background "Resources/dmg-background.tiff" \
		--window-pos 200 120 \
		--window-size 660 400 \
		--icon-size 128 \
		--icon "$(APP_NAME).app" 180 170 \
		--hide-extension "$(APP_NAME).app" \
		--icon "Applications" 480 170 \
		--no-internet-enable \
		"$(BUILD_DIR)/$(APP_NAME).dmg" \
		"$(BUILD_DIR)/dmg-staging"
	@rm -rf $(BUILD_DIR)/dmg-staging
	@echo "Created $(BUILD_DIR)/$(APP_NAME).dmg"

codesign-dmg: dmg
	codesign --force --sign "$(CODESIGN_IDENTITY)" "$(BUILD_DIR)/$(APP_NAME).dmg"

notarize:
	xcrun notarytool submit "$(BUILD_DIR)/$(APP_NAME).dmg" \
		--keychain-profile "$(NOTARIZE_PROFILE)" --wait
	xcrun stapler staple "$(BUILD_DIR)/$(APP_NAME).dmg"

# Production build + signed DMG in one step: non-dev name, bundle id, and icon.
# Requires: brew install create-dmg fileicon. Add NOTARIZE_PROFILE=<keychain
# profile> and run `make notarize APP_NAME="Rhapsode"` afterwards for a
# Gatekeeper-clean download; unnotarized DMGs need right-click > Open once.
release:
	$(MAKE) clean
	$(MAKE) APP_NAME="Rhapsode" BUNDLE_ID=com.vishk23.rhapsode codesign-dmg

clean:
	rm -rf $(BUILD_DIR)

run: all
	open "$(APP_BUNDLE)"

install-skill:
	sh Tools/voice-profile/install-skill.sh
