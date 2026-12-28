APP = MacWallpaperEngine.app
BIN = $(APP)/Contents/MacOS/MacWallpaperEngine
ENGINE = upstream/src/WallpaperEngine
TARGET = -target arm64-apple-macos13.0
SWIFT = swiftc $(TARGET) -import-objc-header Sources/Archive.h -lc++
OBJECTS = .build/Archive.o .build/PackageParser.o .build/Log.o
vpath %.cpp Sources $(ENGINE)/Data/Parsers $(ENGINE)/Logging

.PHONY: all test clean
all: $(BIN)

.build/%.o: %.cpp Sources/Archive.h
	mkdir -p .build
	clang++ $(TARGET) -std=c++20 -O2 -MMD -Iupstream/src -c $< -o $@

-include $(OBJECTS:.o=.d)

.build/AppIcon.icns: Artwork/Logo.svg Artwork/BuildIcon.swift
	swift Artwork/BuildIcon.swift
	iconutil -c icns .build/AppIcon.iconset -o $@

$(BIN): Sources/*.swift $(OBJECTS) Info.plist Aurora.html Makefile .build/AppIcon.icns
	mkdir -p $(dir $@) $(APP)/Contents/Resources
	cp Aurora.html .build/AppIcon.icns $(APP)/Contents/Resources/
	cp Info.plist $(APP)/Contents/
	$(SWIFT) -O Sources/*.swift $(OBJECTS) -o $@
	codesign --force --sign - $(APP)
	touch $(APP)

test: $(BIN)
	$(SWIFT) -Onone -g $(filter-out Sources/main.swift,$(wildcard Sources/*.swift)) Tests/main.swift $(OBJECTS) -o .build/tests
	.build/tests

clean:
	rm -rf .build $(APP)
