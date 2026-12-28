APP = MacWallpaperEngine.app
BIN = $(APP)/Contents/MacOS/MacWallpaperEngine
ENGINE = upstream/src/WallpaperEngine
TARGET = -target arm64-apple-macos13.0
SWIFT = swiftc $(TARGET) -import-objc-header Sources/Archive.h -lc++
OBJECTS = .build/Archive.o .build/PackageParser.o .build/Log.o
SOURCE_ARCHIVE = .build/MacWallpaperEngine-source.tar.gz
SOURCE_FILES = LICENSE NOTICE README.md Info.plist Makefile Aurora.html \
	Artwork/BuildIcon.swift Artwork/Logo.svg Artwork/Logo.png \
	$(wildcard Sources/*.swift Sources/*.cpp Sources/*.h Tests/*.swift scripts/*.sh) \
	upstream/LICENSE $(ENGINE)/Data/Parsers/PackageParser.cpp \
	$(ENGINE)/Data/Parsers/PackageParser.h $(ENGINE)/Data/Assets/Package.h \
	$(ENGINE)/Data/Assets/Types.h $(ENGINE)/Data/Utils/BinaryReader.h \
	$(ENGINE)/Logging/Log.cpp $(ENGINE)/Logging/Log.h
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

$(SOURCE_ARCHIVE): $(SOURCE_FILES)
	mkdir -p .build
	COPYFILE_DISABLE=1 tar -czf $@ $(SOURCE_FILES)

$(BIN): Sources/*.swift $(OBJECTS) Info.plist Aurora.html Makefile .build/AppIcon.icns $(SOURCE_ARCHIVE)
	mkdir -p $(dir $@) $(APP)/Contents/Resources
	cp Aurora.html .build/AppIcon.icns $(SOURCE_ARCHIVE) $(APP)/Contents/Resources/
	cp LICENSE $(APP)/Contents/Resources/LICENSE.txt
	cp NOTICE $(APP)/Contents/Resources/NOTICE.txt
	cp Info.plist $(APP)/Contents/
	$(SWIFT) -O Sources/*.swift $(OBJECTS) -o $@
	codesign --force --sign - $(APP)
	touch $(APP)

test: $(BIN)
	$(SWIFT) -Onone -g $(filter-out Sources/main.swift,$(wildcard Sources/*.swift)) Tests/main.swift $(OBJECTS) -o .build/tests
	.build/tests

clean:
	rm -rf .build $(APP)
