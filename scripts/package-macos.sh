#!/bin/sh
set -eu

case "$1" in
    local) suffix="-local" ;;
    notarize)
        : "${DEVELOPER_ID_APPLICATION:?Set the Developer ID Application certificate name}"
        : "${NOTARY_PROFILE:?Set the notarytool keychain profile name}"
        case "$DEVELOPER_ID_APPLICATION" in
            "Developer ID Application: "*) ;;
            *) echo "Expected a Developer ID Application certificate" >&2; exit 1 ;;
        esac
        suffix="" ;;
    *) exit 2 ;;
esac

work=$(mktemp -d "$PWD/target/release/package.XXXXXX")
mount="$work/mount"
attached=no
cleanup() {
    if [ "$attached" = yes ]; then
        hdiutil detach "$mount" || return 1
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/image"
app="$work/image/TokenTray.app"
ditto target/release/TokenTray.app "$app"
ln -s /Applications "$work/image/Applications"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
name="TokenTray-$version-$(uname -m)$suffix.dmg"
dmg="$work/$name"
if [ "$1" = notarize ]; then
    codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID_APPLICATION" "$app"
fi
codesign --verify --strict "$app"
hdiutil create -quiet -volname TokenTray -fs HFS+ -srcfolder "$work/image" -format UDZO "$dmg"
if [ "$1" = notarize ]; then
    codesign --timestamp --sign "$DEVELOPER_ID_APPLICATION" "$dmg"
    xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$dmg"
    xcrun stapler validate "$dmg"
    spctl --assess --type open --context context:primary-signature "$dmg"
fi
hdiutil verify -quiet "$dmg"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$dmg"
attached=yes
codesign --verify --strict "$mount/TokenTray.app"
"$mount/TokenTray.app/Contents/MacOS/TokenTray" --check fixtures/snapshot.json fixtures/token-usage.json
hdiutil detach -quiet "$mount"
attached=no
mv "$dmg" "target/release/$name"
(cd target/release && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
