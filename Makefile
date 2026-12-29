.PHONY: help check lint test verify verify-all run icon bundle bundle-dev install install-user uninstall clean

help:
	@echo "Blood Clean — Build, Verify & macOS Install Targets"
	@echo ""
	@echo "  make install       Build, sign, and install to /Applications/Blood Clean.app"
	@echo "  make install-user  Build, sign, and install to ~/Applications/Blood Clean.app"
	@echo "  make uninstall     Remove /Applications/Blood Clean.app"
	@echo "  make bundle        Build dist/Blood Clean.app without installing"
	@echo "  make bundle-dev    Build isolated dist/Blood Clean Dev.app (dev.bloodclean.app.dev)"
	@echo "  make run           Run release binary directly (isolated Dev preferences)"
	@echo "  make icon          Regenerate assets/AppIcon.icns via scripts/generate_icon.swift"
	@echo "  make verify-all    Run check, lint, native test suite, and VM pkg/verify specs"
	@echo "  make clean         Remove dist/ build artifacts"
	@echo ""
	@echo "Signing overrides (no certificates are stored in this repository):"
	@echo "  BLOOD_CLEAN_SIGN_ID=\"Developer ID Application: Name (TEAMID)\" make install"
	@echo "  BLOOD_CLEAN_SIGN_ID=\"-\" make install-user"
	@echo "  BLOOD_CLEAN_BUNDLE_ID=\"com.example.bloodclean\" make install"

check:
	blood check --all-errors

lint:
	blood lint

test:
	blood test

verify:
	blood test --engine vm --tag verify

verify-all: check lint test verify

run:
	blood run --release

icon:
	swift scripts/generate_icon.swift --out assets/AppIcon.icns

bundle:
	./scripts/bundle_app.sh

bundle-dev:
	BLOOD_CLEAN_DEV=1 ./scripts/bundle_app.sh

install:
	./scripts/install_app.sh

install-user:
	./scripts/install_app.sh --user

uninstall:
	./scripts/install_app.sh --uninstall

clean:
	rm -rf dist
