APP      := DiskCleaner
BUILD    := build
PRODUCT  := $(BUILD)/Build/Products/Release/$(APP).app
PORT     ?= 47821
TOKEN    := $(HOME)/Library/Application Support/DiskCleaner/mcp-token

.PHONY: project build test run install register clean

project:
	xcodegen generate --quiet

build: project
	xcodebuild -project $(APP).xcodeproj -scheme $(APP) -configuration Release \
		-derivedDataPath $(BUILD) -quiet build

test:
	cd Kit && swift test

run: build
	open $(PRODUCT)

# Copies the app to /Applications so that it keeps one stable location.
install: build
	rm -rf /Applications/$(APP).app
	cp -R $(PRODUCT) /Applications/$(APP).app

# Makes the MCP server and the skill available to Claude Code from any folder.
# The app creates the access token the first time it runs.
register:
	@test -s "$(TOKEN)" || { echo "Open DiskCleaner once first: it creates the access token."; exit 1; }
	-claude mcp remove --scope user disk-cleaner
	claude mcp add --transport http --scope user disk-cleaner http://127.0.0.1:$(PORT)/mcp \
		--header "Authorization: Bearer $$(cat "$(TOKEN)")"
	mkdir -p $(HOME)/.claude/skills
	ln -sfn $(CURDIR)/skill/disk-cleaner $(HOME)/.claude/skills/disk-cleaner

clean:
	rm -rf $(BUILD) Kit/.build $(APP).xcodeproj
