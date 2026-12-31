#!/bin/zsh
# framework.sh <builddir> <iphonesimulator|iphoneos> <original .framework> <out dir>
# Links the static libraries into MapLibre.framework, taking headers, strings and pictures from the original.
set -e
D=$1; SDK=$(xcrun --sdk $2 --show-sdk-path); O=$3; OUT=$4/MapLibre.framework
T=arm64-apple-ios15.0; [[ $2 == iphonesimulator ]] && T=$T-simulator
mkdir -p $4/lto; cp -R $O $4/; 
S=$D/ios-sdk-static.framework/ios-sdk-static
nm -arch arm64 -gU $O/MapLibre | awk '{print $3}' | sort -u > $4/orig.syms
rm $OUT/MapLibre                              # so that a failed link cannot leave the old engine here under the new name
LIBS=($D/libmbgl-core.a $D/libmbgl-freetype.a $D/libmbgl-harfbuzz.a $D/libmbgl-vendor-calloutview.a $D/libmbgl-vendor-csscolorparser.a $D/libmbgl-vendor-icu.a $D/libmbgl-vendor-parsedate.a $D/vendor/maplibre-tile-spec/cpp/libfastpfor-lib.a $D/vendor/maplibre-tile-spec/cpp/libmlt-cpp.a)
FW=(MobileCoreServices Security WebKit CoreGraphics CoreLocation QuartzCore CoreImage MetalKit CoreText ImageIO SystemConfiguration Metal UIKit Foundation)
xcrun clang++ -dynamiclib -target $T -isysroot $SDK -o $OUT/MapLibre -install_name @rpath/MapLibre.framework/MapLibre \
  -Wl,-object_path_lto,$4/lto -Wl,-force_load,$S $LIBS -Wl,-dead_strip -Wl,-rpath,@executable_path/Frameworks ${FW/#/-Wl,-framework,} -lz -lsqlite3 ${=EXTRA} > $4/link.log 2>&1 || { cat $4/link.log; echo "THE LINK FAILED"; exit 1; }
# The C++ core is only compiled at link time (thin LTO), into $4/lto: without it the dSYM has no C++ files.
dsymutil $OUT/MapLibre -o $4/MapLibre.framework.dSYM
rm -rf $4/lto
nm -gU $OUT/MapLibre | awk '{print $3}' | sort -u > $4/new.syms
strip -S -x $OUT/MapLibre 2>/dev/null
plutil -replace MinimumOSVersion -string 15.0 $OUT/Info.plist
echo "exported before/after: $(wc -l < $4/orig.syms) $(wc -l < $4/new.syms); missing: $(comm -23 $4/orig.syms $4/new.syms | wc -l)"
echo "missing Objective-C or C: "; comm -23 $4/orig.syms $4/new.syms | grep -E "OBJC|^_[A-Za-z]" | grep -v "^__Z" | head -20
ls -la $OUT/MapLibre
