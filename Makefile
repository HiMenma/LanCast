.PHONY: test race vet-win build-win build-win-dev build-winapp build-winapp-debug build-mac build-mac-release test-mac e2e-win deploy-win stop-win icons

test:
	go test ./...

race:
	go test -race ./internal/...

vet-win:
	GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go vet ./...

build-win:
	CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags "-s -w -H windowsgui" -o build/windows/receiver.exe ./cmd/receiver

build-win-dev:
	./scripts/build-win-dev.sh

# MyGo Windows GUI app + NSIS installer (build/mygo/windows-amd64/LanCast.exe)
build-winapp:
	./scripts/build-winapp.sh

# Debug variant with the MyGo automation inspector (for UI/tray verification)
build-winapp-debug:
	./scripts/build-winapp.sh --debug

icons:
	python3 scripts/make-icons.py

build-mac:
	xcodebuild -project mac/LanCast.xcodeproj -scheme LanCast -configuration Debug -derivedDataPath build build

build-mac-release:
	xcodebuild -project mac/LanCast.xcodeproj -scheme LanCast -configuration Release -derivedDataPath build-release build

test-mac:
	swift test --package-path mac/LanCastCore

deploy-win: build-win
	./scripts/deploy-win.sh

stop-win:
	./scripts/stop-win.sh

e2e-win:
	SOURCE=patternWindow VARIANT=window ./scripts/verify-win-e2e.sh
