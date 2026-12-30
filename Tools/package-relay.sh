#!/bin/zsh
# Builds bikar-relay for Linux (arm64 and x86_64, static) from a Mac and packs each as a tarball beside its README,
# install script, service, licence and third-party notices: dist/bikar-relay-<version>-linux-<arch>.tar.gz and their
# SHA-256s. Needs the swift.org toolchain matching Xcode's Swift and its Static Linux SDK (docs/relay.md).
#   Tools/package-relay.sh <version>
set -euo pipefail
VERSION=${1:?which version?}
cd "$(dirname "$0")/.."
TC=$(plutil -extract CFBundleIdentifier raw ~/Library/Developer/Toolchains/swift-*-RELEASE.xctoolchain/Info.plist | head -1)
STRIP=$(ls -d ~/Library/Developer/Toolchains/swift-*-RELEASE.xctoolchain/usr/bin/llvm-objcopy | head -1)
rm -rf dist && mkdir -p dist
for arch in aarch64 x86_64; do
  name=$([[ $arch == aarch64 ]] && echo arm64 || echo x86_64)
  echo "== $name"
  TOOLCHAINS=$TC BIKAR_LINUX=1 nice -n 20 xcrun --toolchain $TC swift build -c release --product bikar-relay \
    --swift-sdk $arch-swift-linux-musl --scratch-path .build/linux
  d=dist/$name/bikar-relay
  mkdir -p $d/deploy
  $STRIP --strip-all .build/linux/$arch-swift-linux-musl/release/bikar-relay $d/bikar-relay
  cp deploy/* $d/deploy/ && cp docs/relay.md $d/README.md && cp LICENSE Tools/THIRD-PARTY-NOTICES.txt $d/
  xattr -cr $d
  (cd dist/$name && COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata --uid 0 --gid 0 --uname root --gname root \
    -czf ../bikar-relay-$VERSION-linux-$name.tar.gz bikar-relay)
done
shasum -a 256 dist/*.tar.gz
