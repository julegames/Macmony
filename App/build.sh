#!/bin/sh
set -eu
out=$(mktemp -d build/package.XXXXXX)
app="$out/Macmony.app"
res="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$res" build/art
swiftc -O -target arm64-apple-macos13.0 -framework Metal -framework QuartzCore App/Macmony.swift App/Keys.swift App/InputChannel.swift App/PhoneLayout.swift App/PhoneDisplay.swift App/Screen.swift App/FullScreen.swift App/Sound.swift App/Brightness.swift App/Controls.swift App/Packages.swift App/MacKeys.swift App/Clipboard.swift App/Volume.swift -o "$app/Contents/MacOS/Macmony"
if xcrun actool App/Macmony.icon --compile build/art --platform macosx --minimum-deployment-target 13.0 --app-icon Macmony --output-partial-info-plist build/art.plist --target-device mac --output-format human-readable-text && test -f build/art/Assets.car; then
    cp build/art/Assets.car build/art/Macmony.icns "$res/"
else
    cp App/Macmony.icns "$res/"
fi
cp App/Devices/*.png "$res/"
cp -R App/l10n/*.lproj "$res/"
cp App/Info.plist "$app/Contents/"
sh vm/build.sh
sh vm/gpu/build.sh
ditto build/gpu "$res/gpu"
export PATH="/opt/homebrew/opt/llvm/bin:$PATH"
python3 vm/guest/deps.py
mkdir -p "$res/guest"
cp build/guest/host build/guest/source-revision build/guest/guest-source.tar.gz build/guest/guest-license "$res/guest/"
for f in msh kernel; do [ -f "build/guest/$f" ] && cp "build/guest/$f" "$res/guest/"; done
cp vm/guest/pointer.py vm/guest/screen.py vm/guest/sound.py vm/guest/sideload.py vm/guest/light.py vm/guest/light.c vm/guest/clip.py vm/guest/clip.c vm/guest/volume.py vm/guest/volume.c vm/guest/front.c vm/guest/build-host.sh vm/guest/deps.py vm/guest/desktop.inc "$res/guest/"
cp build/stage build/dispatch build/libmacmony.so build/scanout.bin build/ref/unicorn/msh "$res/"

ditto build/bin/worker "$res/worker"
src=${DROIDMONY_SRC:-build/Droidmony}
mkdir -p "$res/Source"
git -C "$src" archive HEAD runtime native/image.cc LICENSE | tar -xf - -C "$res/Source"
cp build-reference.sh hapsign.py sideload.py "$res/Source/"
cp -R vm/gpu "$res/Source/gpu"
cp build/ref/unicorn/main.cc "$res/Source/main-unicorn.cc"
mkdir -p "$res/Notices"
cp notices/* "$res/Notices/"
cp "$(.venv/bin/python -c 'import sysconfig; print(sysconfig.get_path("stdlib"))')/LICENSE.txt" "$res/Notices/Python.txt"
codesign --force --deep --sign - "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$out/Macmony-arm64.zip"
# Keep a live bundle in place. Moving it breaks Finder references and can
# disrupt a running VM when its worker loads resources later in the session.
mv "$out/Macmony-arm64.zip" build/Macmony-arm64.zip
if ps -axo comm= | grep -Fq "$PWD/build/Macmony.app/Contents/"; then
    mv "$app" "$out/next-build.bundle"
    echo "Macmony 使用中，已保留运行版本。新版见 build/Macmony-arm64.zip"
else
    if test -d build/Macmony.app; then mv build/Macmony.app "$out/previous.bundle"; fi
    mv "$app" build/Macmony.app
fi
