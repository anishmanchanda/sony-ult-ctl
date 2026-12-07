APP = SonyBGM

$(APP).app: main.swift Info.plist
	@mkdir -p $(APP).app/Contents/MacOS
	@cp Info.plist $(APP).app/Contents/
	swiftc -O -o $(APP).app/Contents/MacOS/$(APP) main.swift -framework CoreAudio -framework Cocoa -framework SwiftUI
	codesign --force --sign - --identifier com.anish.sonybgm $(APP).app
	@echo "Built $(APP).app"

test: $(APP).app
	./$(APP).app/Contents/MacOS/$(APP) --selftest

clean:
	@rm -rf $(APP).app

.PHONY: test clean
