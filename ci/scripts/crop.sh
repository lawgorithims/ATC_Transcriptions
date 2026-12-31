#!/bin/bash
# Cut a rectangle out of a screenshot at full resolution and save it as a JPEG.
#
#   crop.sh IN.png OUT.jpg X Y WIDTH HEIGHT QUALITY      (pixels of the screenshot, from the top left)
#
# Prints the tool that did it. ImageIO first, because its rectangle means what it says; `sips` if
# that script does not run.
set -uo pipefail
in="$1"; out="$2"; x="$3"; y="$4"; w="$5"; h="$6"; quality="$7"
script="$(dirname "$out")/crop.swift"

cat > "$script" << 'SWIFT'
import CoreGraphics
import Foundation
import ImageIO

let a = CommandLine.arguments
guard a.count == 8,
      let x = Int(a[3]), let y = Int(a[4]), let w = Int(a[5]), let h = Int(a[6]), let quality = Double(a[7]),
      let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: a[1]) as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      let cut = image.cropping(to: CGRect(x: x, y: y, width: w, height: h)),
      let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[2]) as CFURL,
                                                        "public.jpeg" as CFString, 1, nil)
else { exit(1) }
CGImageDestinationAddImage(destination, cut,
                           [kCGImageDestinationLossyCompressionQuality: quality / 100.0] as CFDictionary)
exit(CGImageDestinationFinalize(destination) ? 0 : 2)
SWIFT

rm -f "$out"
if xcrun --sdk macosx swift "$script" "$in" "$out" "$x" "$y" "$w" "$h" "$quality" > "$script.log" 2>&1 && [ -s "$out" ]; then
  echo imageio
  exit 0
fi
rm -f "$out"
if sips -c "$h" "$w" --cropOffset "$y" "$x" -s format jpeg -s formatOptions "$quality" "$in" --out "$out" > /dev/null 2>&1 \
   && [ -s "$out" ]; then
  echo sips
  exit 0
fi
tail -5 "$script.log" >&2
exit 1
