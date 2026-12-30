.PHONY: test race vet-win build-win build-mac build-mac-release test-mac e2e-win deploy-win stop-win

test:
	go test ./...

race:
	go test -race ./internal/...

vet-win:
	GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go vet ./...

build-win:
	CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags "-s -w -H windowsgui" -o build/windows/receiver.exe ./cmd/receiver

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
