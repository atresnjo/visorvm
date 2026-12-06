#!/bin/bash
# Build a Windows 11 Arm64 ISO from Microsoft's Windows Update files.
#
# Microsoft's ISO download page rejects scripted requests, so VisorVM does
# what UTM's CrystalFetch does: it asks UUP dump (https://uupdump.net) which
# files make up a build, downloads them from Microsoft's servers with aria2,
# and runs UUP dump's converter to turn them into an ISO.
#
#   scripts/windows-iso.sh [--version 25H2] [--lang en-us] [--edition professional] [--out FILE]
#
# Needs: brew install aria2 cabextract wimlib cdrtools hivex
set -euo pipefail

version=25H2
lang=en-us
edition=professional
out=""
here="$(cd "$(dirname "$0")" && pwd)"
cache="${VISORVM_HOME:-$HOME/.visorvm}/cache"

while [ $# -gt 0 ]; do
  case "$1" in
    --version) version="$2"; shift 2 ;;
    --lang) lang="$2"; shift 2 ;;
    --edition) edition="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

for prog in aria2c cabextract wimlib-imagex mkisofs python3 cc; do
  command -v "$prog" >/dev/null || { echo "$prog is missing: brew install aria2 cabextract wimlib cdrtools hivex" >&2; exit 1; }
done

# chntpw needs OpenSSL 1.0 on macOS. hivex-setval does the same edit with hivex.
setval="$cache/bin/hivex-setval"
if [ ! -x "$setval" ]; then
  mkdir -p "$(dirname "$setval")"
  hivex="$(brew --prefix hivex)"
  cc -O2 -o "$setval" "$here/hivex-setval.c" -I"$hivex/include" -L"$hivex/lib" -lhivex
fi

echo "Looking up the latest Windows 11 $version Arm64 build..."
uuid_title="$(curl -fsS 'https://api.uupdump.net/listid.php?search=windows%2011&sortByDate=1' | python3 -c '
import json, re, sys
version = sys.argv[1]
builds = json.load(sys.stdin)["response"]["builds"]
builds = builds.values() if isinstance(builds, dict) else builds
pattern = re.compile(r"^Windows 11, version " + re.escape(version) + r" \(\d+\.\d+\)$")
for build in builds:
    if build["arch"] == "arm64" and pattern.match(build["title"]):
        print(build["uuid"] + "\t" + build["title"])
        break
' "$version")"
[ -n "$uuid_title" ] || { echo "No Arm64 build found for Windows 11 $version" >&2; exit 1; }
uuid="${uuid_title%%$'\t'*}"
title="${uuid_title#*$'\t'}"
build="$(echo "$title" | sed -E 's/.*\(([0-9.]+)\)$/\1/')"
echo "Found $title ($uuid)"

work="$cache/uup-$build-$lang-$edition"
mkdir -p "$work"
cd "$work"

query="id=$uuid&pack=$lang&edition=$edition"
curl -fsSL -X POST -d 'autodl=2&updates=1&cleanup=1' "https://uupdump.net/get.php?$query" -o package.zip
unzip -o -q package.zip

echo "Downloading the converter..."
aria2c --no-conf --console-log-level=warn -x16 -s16 -j2 --allow-overwrite=true --auto-file-renaming=false \
  -d files -i files/converter_multi

# Swap the chntpw edit of boot.wim's registry for hivex-setval.
python3 - "$setval" <<'PY'
import re, sys
path = "files/convert.sh"
text = open(path).read()
text = text.replace("for prog in aria2c cabextract wimlib-imagex chntpw; do", "for prog in aria2c cabextract wimlib-imagex; do")
chntpw = re.compile(r"echo 'cd Microsoft\\Windows NT\\CurrentVersion\n.*?\| chntpw -e \"\$tempDir/SOFTWARE\" >/dev/null\n", re.S)
setval = (
    f'"{sys.argv[1]}" "$tempDir/SOFTWARE" '
    "'Microsoft\\Windows NT\\CurrentVersion' SystemRoot 'X:\\$Windows.~bt\\Windows' "
    "'Microsoft\\Windows NT\\CurrentVersion\\WinPE' InstRoot 'X:\\$Windows.~bt'\n"
)
text, count = chntpw.subn(lambda _: setval, text)
if count != 1:
    sys.exit("convert.sh changed: couldn't find its chntpw step")
open(path, "w").write(text)
PY

echo "Asking Windows Update for the files..."
aria2c --no-conf --console-log-level=warn -o aria2_script.txt --allow-overwrite=true --auto-file-renaming=false \
  "https://uupdump.net/get.php?$query&aria2=2"
if grep -q '#UUPDUMP_ERROR:' aria2_script.txt; then
  grep '#UUPDUMP_ERROR:' aria2_script.txt >&2
  exit 1
fi

# UUP dump's converter can't integrate updates on macOS (that needs DISM), so
# skip them: Windows Update brings the VM current after it's installed.
python3 - <<'PY2'
import re
blocks, block = [], []
for line in open("aria2_script.txt"):
    if line.strip() and not line[0].isspace() and block:
        blocks.append(block); block = []
    block.append(line)
if block: blocks.append(block)
update = re.compile(r"out=(.*-kb\d+.*\.(msu|cab)|ssu-.*\.cab)\s*$", re.I)
keep = [b for b in blocks if not any(update.search(line.strip()) for line in b)]
open("aria2_script.txt", "w").writelines(line for b in keep for line in b)
PY2
find UUPs -maxdepth 1 \( -iname '*-kb*.msu' -o -iname '*-kb*.cab' -o -iname 'ssu-*.cab' \) -delete 2>/dev/null || true

echo "Downloading Windows (about 4 GB)..."
aria2c --no-conf --console-log-level=warn --summary-interval=30 -x16 -s16 -j5 -c -R -d UUPs -i aria2_script.txt

echo "Building the ISO..."
chmod +x files/convert.sh
./files/convert.sh wim UUPs 0

iso="$(find . -maxdepth 1 -iname '*.iso' | head -1)"
[ -n "$iso" ] || { echo "The converter didn't make an ISO" >&2; exit 1; }
# The converter names it after the base build it could assemble, such as 26100.1_PROFESSIONAL_ARM64_EN-US.ISO.
[ -n "$out" ] || out="$cache/Windows11-$(basename "$iso" | sed 's/\.[Ii][Ss][Oo]$//').iso"
mkdir -p "$(dirname "$out")"
mv "$iso" "$out"
rm -rf UUPs
echo "$out"
