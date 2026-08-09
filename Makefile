APP = MyTaskbar.app

# Ad-hoc signing (`-`) produced a new cdhash on every build, so macOS treated
# each rebuild as a different binary: the Accessibility grant was destroyed
# on every rebuild, and the TCC row for local.mytaskbar was orphaned outright
# rather than merely denied. Pinning to a stable certificate-backed identity
# gives a designated requirement based on the cert chain instead of a
# per-build cdhash, so it survives rebuilds. This is the only codesigning
# identity on the machine (Apple Development: David Bauer, S8X3YQL28B); it
# expires 2027-08-09 — if signing suddenly breaks after that, renew it.
SIGN_IDENTITY ?= 7E40C6D01EB729BF1E3FD44ED5FBB0DB8FF8F0F5

.PHONY: build app run clean

build:
	swift build -c release

app: build
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp .build/release/MyTaskbar $(APP)/Contents/MacOS/MyTaskbar
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	codesign --force --sign $(SIGN_IDENTITY) $(APP)

run: app
	open $(APP)

clean:
	rm -rf .build $(APP)
