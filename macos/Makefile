# mnpaper - macOS (AppKit) build.
#
#   make          build universal ./mnpaper and ./mnPaper.app
#   make test     build and run headless core checks
#   make clean

CC      ?= clang
ARCHS   ?= -arch x86_64 -arch arm64
CFLAGS  ?= -O2 -mmacosx-version-min=12.0
WARN     = -Wall -Wextra -Wno-unused-parameter
LDFLAGS  = -framework Cocoa -framework CoreGraphics -framework QuartzCore -framework Carbon

VER := $(shell sed -n 's/^\#define MNVER_STR *"\(.*\)"/\1/p' ../version.h)
APP  = mnPaper.app

all: $(APP)

mnpaper: mnpaper.m ../paper_core.h ../version.h ../linux/icon_tables.h
	$(CC) $(ARCHS) $(CFLAGS) $(WARN) -fobjc-arc mnpaper.m -o $@ $(LDFLAGS)

$(APP): mnpaper Info.plist.in
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp mnpaper $(APP)/Contents/MacOS/mnPaper
	sed 's/@VERSION@/$(VER)/g' Info.plist.in > $(APP)/Contents/Info.plist
	codesign --force --deep --sign - $(APP)

test: mnpaper tests/test_core
	./tests/test_core
	./mnpaper --version | grep -q "^$(VER)-macos$$"

tests/test_core: ../linux/tests/test_core.c ../paper_core.h
	mkdir -p tests
	$(CC) -O2 $(WARN) ../linux/tests/test_core.c -o $@ -lm

clean:
	rm -rf mnpaper $(APP) tests/test_core

.PHONY: all test clean
