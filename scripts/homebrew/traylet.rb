cask "traylet" do
  version "0.1.1"
  sha256 "<REPLACE_WITH_ZIP_SHA256>"

  url "https://github.com/isharechat/traylet/releases/download/v#{version}/Traylet-macos-arm64-v#{version}-build33.zip"
  name "Traylet"
  desc "Lightweight on-device macOS menu bar utility for capture, translation, OCR recognition, and clipboard history"
  homepage "https://github.com/isharechat/traylet"

  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

  app "Traylet.app"

  caveats <<~EOS
    Traylet open-source builds are ad-hoc signed and not notarized by Apple.
    If macOS Gatekeeper blocks the first launch, Control-click Traylet.app and choose Open,
    or run:
      xattr -cr /Applications/Traylet.app
  EOS
end
