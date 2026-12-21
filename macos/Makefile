# gvcap / GV Capture - macOS user-space capture for the I-O DATA GV-USB2
#
# Needs libusb 1.0 (brew install libusb pkg-config).
# Works on Intel and Apple Silicon; Homebrew's prefix is found via pkg-config.
#
#   make        command-line tools: build/gvcap, build/gvdump
#   make app    the GV Capture app: build/GVCapture.app (needs only the
#               Command Line Tools, not Xcode; recording needs ffmpeg)

CC      ?= cc
CFLAGS  ?= -O2 -g
CFLAGS  += -std=c11 -Wall -Wextra -Wno-unused-parameter
# Oldest macOS we target (Mac Pro 6,1 tops out at Monterey). Note that a
# Homebrew libusb is built for the machine it was installed on; to ship a
# binary to an older macOS, build libusb there or link a static one built
# with the same -mmacosx-version-min.
MACOS_MIN := 12.3
CFLAGS  += -mmacosx-version-min=$(MACOS_MIN)
USB_CFLAGS := $(shell pkg-config --cflags libusb-1.0)
USB_LIBS   := $(shell pkg-config --libs libusb-1.0)

SWIFTC      ?= swiftc
ARCH        := $(shell uname -m)
SWIFTFLAGS  ?= -O
SWIFTFLAGS  += -swift-version 5 -parse-as-library -target $(ARCH)-apple-macos$(MACOS_MIN)
SWIFT_SRCS  := $(wildcard app/*.swift)

BUILD := build
BINS  := $(BUILD)/gvcap $(BUILD)/gvdump
APP   := $(BUILD)/GVCapture.app

all: $(BINS)

app: $(APP)

$(BUILD)/%.o: src/%.c src/gvusb2.h src/gvstream.h | $(BUILD)
	$(CC) $(CFLAGS) $(USB_CFLAGS) -c $< -o $@

$(BUILD)/gvcap: $(BUILD)/gvcap.o $(BUILD)/gvusb2.o
	$(CC) $(CFLAGS) $^ $(USB_LIBS) -lpthread -o $@

$(BUILD)/gvdump: $(BUILD)/gvdump.o $(BUILD)/gvusb2.o
	$(CC) $(CFLAGS) $^ $(USB_LIBS) -o $@

$(BUILD)/GVCapture: $(SWIFT_SRCS) app/Bridging.h $(BUILD)/gvstream.o $(BUILD)/gvusb2.o
	$(SWIFTC) $(SWIFTFLAGS) -import-objc-header app/Bridging.h \
		$(SWIFT_SRCS) $(BUILD)/gvstream.o $(BUILD)/gvusb2.o $(USB_LIBS) -o $@

$(APP): $(BUILD)/GVCapture app/Info.plist
	rm -rf $@
	mkdir -p $@/Contents/MacOS
	cp app/Info.plist $@/Contents/Info.plist
	/usr/libexec/PlistBuddy -c "Add :GVSourceRevision string $$(git describe --always --dirty 2>/dev/null || echo unknown)" $@/Contents/Info.plist
	cp $(BUILD)/GVCapture $@/Contents/MacOS/GVCapture
	codesign --force --sign - $@

$(BUILD):
	mkdir -p $(BUILD)

clean:
	rm -rf $(BUILD)

.PHONY: all app clean
