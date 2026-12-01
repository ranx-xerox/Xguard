# Save as: .github/workflows/build-macos-pkg.yml in ranx-xerox/Xguard
# Place build-xguard-universal.command in your repo root (chmod +x)
name: Build Xguard Universal macOS PKG

on:
  workflow_dispatch:
    inputs:
      version:
        description: "Optional version (e.g. 1.0.12). Leave empty for auto 1.0.<run_number>"
        required: false
        default: ""
        type: string
      runner:
        description: "GitHub macOS runner (macos-15-intel avoids arm64 queue capacity limits)"
        required: false
        default: "macos-15-intel"
        type: choice
        options:
          - macos-15-intel
          - macos-15
  push:
    branches: [main, master]
    paths:
      - "build-xguard-universal.command"
      - "AppIcon.icns"
      - "AppIcon.png"
      - "icon.png"
      - ".github/workflows/build-macos-pkg.yml"

concurrency:
  group: build-xguard-${{ github.ref }}
  cancel-in-progress: true

jobs:
  build-universal-pkg:
    runs-on: ${{ inputs.runner || 'macos-15-intel' }}
    timeout-minutes: 15
    permissions:
      contents: write
    steps:
      - name: Checkout repository
        uses: actions/checkout@v6

      - name: Compute release version
        run: |
          RAW_VER="${{ inputs.version }}"
          RAW_VER="${RAW_VER#v}"
          if [[ -z "$RAW_VER" ]]; then
            RAW_VER="1.0.${{ github.run_number }}"
          fi
          echo "BUILD_VERSION=$RAW_VER" >> "$GITHUB_ENV"
          echo "RELEASE_TAG=v$RAW_VER" >> "$GITHUB_ENV"

      - name: Build Xguard Universal .pkg (arm64 + x86_64)
        env:
          SEQUOIA_BUILD_VERSION: ${{ env.BUILD_VERSION }}
          SEQUOIA_BUILD_NUMBER: ${{ github.run_number }}
        run: |
          chmod +x ./build-xguard-universal.command
          zsh ./build-xguard-universal.command
          ls -lh "$HOME/Desktop/Xguard-Universal.pkg"
          mkdir -p dist-artifacts
          cp "$HOME/Desktop/Xguard-Universal.pkg" dist-artifacts/
          shasum -a 256 dist-artifacts/Xguard-Universal.pkg | awk '{print $1}' > dist-artifacts/Xguard-Universal.pkg.sha256
          cat dist-artifacts/Xguard-Universal.pkg.sha256

      - name: Verify Universal Mach-O architectures (arm64 + x86_64)
        run: |
          pkgutil --expand-full dist-artifacts/Xguard-Universal.pkg /tmp/pkg-check
          ARCHS=$(lipo -archs /tmp/pkg-check/Xguard-component.pkg/Payload/Applications/Xguard.app/Contents/MacOS/Xguard)
          echo "Verified architectures: $ARCHS"
          echo "$ARCHS" | grep -qw "arm64"
          echo "$ARCHS" | grep -qw "x86_64"

      - name: Upload Xguard-Universal.pkg & SHA-256 Artifact
        uses: actions/upload-artifact@v6
        with:
          name: Xguard-Universal-macOS
          path: dist-artifacts/
          retention-days: 30

      - name: Publish GitHub Release
        env:
          GH_TOKEN: ${{ github.token }}
          TARGET_SHA: ${{ github.sha }}
        run: |
          if gh release view "$RELEASE_TAG" >/dev/null 2>&1; then
            gh release upload "$RELEASE_TAG" dist-artifacts/Xguard-Universal.pkg dist-artifacts/Xguard-Universal.pkg.sha256 --clobber
          else
            gh release create "$RELEASE_TAG" dist-artifacts/Xguard-Universal.pkg dist-artifacts/Xguard-Universal.pkg.sha256 --target "$TARGET_SHA" --title "Xguard $RELEASE_TAG" --notes "Universal (arm64 + x86_64) macOS build #${{ github.run_number }} (SHA-256 pinned)."
          fi
