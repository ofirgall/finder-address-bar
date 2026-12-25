APP := FinderPathBar.app
ID := dev.ofirgall.finderpathbar
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

.PHONY: build install

build:
	./build.sh

# An ad hoc signature changes with every build and macOS ties permissions to it: the old entries would look
# switched on without having any effect, so they are cleared and the app asks again.
install: build
	pkill -x FinderPathBar || true
	rm -rf /Applications/$(APP)
	ditto $(APP) /Applications/$(APP)
	$(LSREGISTER) -f /Applications/$(APP)  # tccutil only knows registered apps
	tccutil reset Accessibility $(ID)
	tccutil reset AppleEvents $(ID)
	open -a /Applications/$(APP)
