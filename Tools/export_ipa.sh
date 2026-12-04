#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 4 || $# -gt 5 ]]; then
    echo "Usage: export_ipa.sh APP_DIRECTORY TEAM_ID EXPORT_OPTIONS_PLIST OUTPUT_DIRECTORY [download|bundled]" >&2
    exit 2
fi

app_directory="$(cd "$1" && pwd)"
app_name="$(awk '/^name: / {print $2; exit}' "$app_directory/project.yml")"
team="$2"
export_options="$(cd "$(dirname "$3")" && pwd)/$(basename "$3")"
if [[ ! -f "$export_options" || -z "$app_name" ]]; then
    echo "Provide a valid ExportOptions.plist and an app's XcodeGen project.yml." >&2
    exit 2
fi
mkdir -p "$4"
mode="${5:-download}"
output="$(cd "$4" && pwd)/$app_name-$mode"

python3 - "$app_directory/Config" "$mode" <<'PY'
import hashlib
import json
from pathlib import Path
import re
import sys
from urllib.parse import urlparse

config = Path(sys.argv[1])
mode = sys.argv[2]
with (config / "ModelRelease.json").open(encoding="utf-8") as stream:
    release = json.load(stream)
if not (0 < release["bytes"] <= 300_000_000 and re.fullmatch("[a-f0-9]{64}", release["sha256"])):
    sys.exit("Provide the verified ModelRelease.json for this model.")
if not release.get("modifications", "").strip():
    sys.exit("Record the model modifications in ModelRelease.json.")
bundled = config / "BundledModel"
if mode == "download":
    if bundled.is_dir() and any(item.name != ".gitkeep" for item in bundled.iterdir()):
        sys.exit("Remove the model files from Config/BundledModel before exporting the download variant.")
    mirrors = release["mirrors"]
    if len(mirrors) != 2 or any(urlparse(m["url"]).scheme != "https" for m in mirrors):
        sys.exit("Configure both verified model mirrors before exporting the download variant.")
elif mode == "bundled":
    archive = bundled / "model.tar"
    license_file = bundled / "LICENSE_MODEL"
    if not archive.is_file() or not license_file.is_file() or not license_file.stat().st_size:
        sys.exit("Expected Config/BundledModel/model.tar and Config/BundledModel/LICENSE_MODEL.")
    if archive.stat().st_size != release["bytes"]:
        sys.exit("Bundled model size does not match the release.")
    sha = hashlib.sha256()
    with archive.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(chunk)
    if sha.hexdigest() != release["sha256"]:
        sys.exit("Bundled model SHA-256 does not match the release.")
else:
    sys.exit("Use download or bundled.")
PY

mkdir -p "$output"
xcodegen generate --spec "$app_directory/project.yml"
xcodebuild -project "$app_directory/$app_name.xcodeproj" -scheme "$app_name" \
    -configuration Release -destination 'generic/platform=iOS' \
    -archivePath "$output/$app_name.xcarchive" DEVELOPMENT_TEAM="$team" archive

application="$output/$app_name.xcarchive/Products/Applications/$app_name.app"
if [[ "$mode" == bundled ]]; then
    cmp "$app_directory/Config/BundledModel/model.tar" "$application/BundledModel/model.tar"
    cmp "$app_directory/Config/BundledModel/LICENSE_MODEL" "$application/BundledModel/LICENSE_MODEL"
elif [[ -n "$(find "$application" \( -name '*.mlmodelc' -o -name '*.mlpackage' -o -name '*.tar' -o -name 'weight.bin' \) -print -quit)" ]]; then
    echo "Model files found in the download variant" >&2
    exit 1
fi
xcodebuild -exportArchive -archivePath "$output/$app_name.xcarchive" \
    -exportOptionsPlist "$export_options" -exportPath "$output"
