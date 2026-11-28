LIBUSB_CFLAGS := $(shell pkg-config --cflags libusb-1.0 2>/dev/null)
LIBUSB_LDFLAGS := $(shell pkg-config --libs libusb-1.0 2>/dev/null)
ifeq ($(strip $(LIBUSB_LDFLAGS)),)
BREW_PREFIX := $(shell brew --prefix libusb 2>/dev/null || brew --prefix)
LIBUSB_CFLAGS := -I$(BREW_PREFIX)/include/libusb-1.0
LIBUSB_LDFLAGS := -L$(BREW_PREFIX)/lib -lusb-1.0
endif

ARCH := $(shell uname -m)
MIN_MACOS = 13.0
CFLAGS = -O2 -Wall -Wextra -std=c11 -mmacosx-version-min=$(MIN_MACOS) -MMD -MP
SWIFT_FLAGS = -O -target $(ARCH)-apple-macosx$(MIN_MACOS)

APP = PSVR2Player.app
SWIFT_SRCS = main.swift AppDelegate.swift Renderer.swift VideoSource.swift HeadTracker.swift \
	MediaFormat.swift InputController.swift RemoteWindow.swift overlay.swift sweeper.swift \
	meta.swift passthrough.swift
HEADERS = cpsvr2.h ShaderTypes.h
C_OBJS = cpsvr2.o lut.o
DEPS = $(C_OBJS:.o=.d)

all: $(APP)

cpsvr2.o: cpsvr2.c $(HEADERS)
	clang $(CFLAGS) $(LIBUSB_CFLAGS) -c $< -o $@

lut.o: lut.c cpsvr2.h
	clang $(CFLAGS) -c $< -o $@

psvr2player: $(SWIFT_SRCS) $(C_OBJS) $(HEADERS)
	swiftc $(SWIFT_FLAGS) -import-objc-header cpsvr2.h $(SWIFT_SRCS) $(C_OBJS) \
		$(LIBUSB_LDFLAGS) \
		-framework AppKit -framework Metal -framework MetalKit \
		-framework AVFoundation -framework CoreAudio -framework CoreVideo -framework MediaToolbox -framework MediaPlayer \
		-o $@

# The bundle is needed for more than launching from Finder: without Info.plist
# macOS cannot show the external-disk access prompt, and reading the volume hangs forever
$(APP): psvr2player Info.plist environment.jpg Shader.metal ShaderTypes.h
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources $(APP)/Contents/Frameworks
	cp Info.plist $(APP)/Contents/Info.plist
	cp psvr2player $(APP)/Contents/MacOS/psvr2player
	cp environment.jpg $(APP)/Contents/Resources/environment.jpg
	cp Shader.metal $(APP)/Contents/Resources/Shader.metal
	cp ShaderTypes.h $(APP)/Contents/Resources/ShaderTypes.h
	@LIBUSB_DYLIB=$$(otool -L $(APP)/Contents/MacOS/psvr2player | awk '/libusb-1\.0.*\.dylib/ {print $$1; exit}'); \
	if [ -n "$$LIBUSB_DYLIB" ] && [ -f "$$LIBUSB_DYLIB" ]; then \
		cp -f "$$LIBUSB_DYLIB" $(APP)/Contents/Frameworks/libusb-1.0.0.dylib; \
		chmod 755 $(APP)/Contents/Frameworks/libusb-1.0.0.dylib; \
		install_name_tool -id @executable_path/../Frameworks/libusb-1.0.0.dylib $(APP)/Contents/Frameworks/libusb-1.0.0.dylib; \
		install_name_tool -change "$$LIBUSB_DYLIB" @executable_path/../Frameworks/libusb-1.0.0.dylib $(APP)/Contents/MacOS/psvr2player; \
		codesign --force --sign - $(APP)/Contents/Frameworks/libusb-1.0.0.dylib; \
	fi
	codesign --force --sign - $(APP)/Contents/MacOS/psvr2player
	codesign --force --sign - $(APP)
	@echo "Done: $(APP) — run ./play [file]"

test:
	@../tests/run_tests.sh

clean:
	rm -rf psvr2player $(C_OBJS) $(DEPS) $(APP)

-include $(DEPS)

.PHONY: all clean test
