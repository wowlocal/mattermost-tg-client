#!/bin/bash
# relay-ocr for RELAY_QA_LOCAL_OCR on this Mac. Build the binary next to this script once:
#   xcrun swiftc -O -o <dir>/relay-ocr tools/relay-ocr.swift && cp tools/relay_qa/relay-ocr-local.sh <dir>/
# then RELAY_QA_LOCAL_OCR=<dir>/relay-ocr-local.sh qa.py run … Vision here misreads the top of 1260-px iPhone Air screenshots
# (text taken upside down: «Избранное» → «эоннedgeИ»); at 1.5 px per point it reads them right. Larger images are
# scaled to 1.5 px/pt first; the frames stay in points.
png="$1"; scale="$2"
if python3 -c "import sys; sys.exit(0 if float('$scale') > 2.5 and $(sips -g pixelWidth "$png" | awk '/pixelWidth/{print $2}') >= 1240 else 1)"; then
  tmp=$(mktemp -d); w=$(sips -g pixelWidth "$png" | awk '/pixelWidth/{print $2}'); h=$(sips -g pixelHeight "$png" | awk '/pixelHeight/{print $2}')
  nw=$(python3 -c "print(int($w/$scale*1.5))"); nh=$(python3 -c "print(int($h*$nw/$w))")
  sips -z $nh $nw "$png" --out "$tmp/s.png" >/dev/null
  "$(dirname "$0")/relay-ocr" "$tmp/s.png" 1.5; rc=$?; rm -rf "$tmp"; exit $rc
fi
exec "$(dirname "$0")/relay-ocr" "$png" "$scale"
