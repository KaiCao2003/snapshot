#!/bin/zsh

set -euo pipefail

script_dir=${0:A:h}
project_root=${script_dir:h}
project_path="${project_root}/SnapshotExplorer.xcodeproj"
entitlements_path="${project_root}/SnapshotExplorer/SnapshotExplorer.entitlements"
build_root="${project_root}/build"
local_output_dir="${build_root}/local"
app_output="${local_output_dir}/Snapshot Explorer.app"
dmg_output="${build_root}/SnapshotExplorer-local.dmg"
dmg_identifier="io.github.KaiCao2003.SnapshotExplorer.local-disk-image"
local_stage=""

cleanup() {
  if [[ -n "${local_stage}" && -d "${local_stage}" ]]; then
    /bin/rm -rf -- "${local_stage}"
  fi
}

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

refuse_existing() {
  local path=$1
  if [[ -e "${path}" || -L "${path}" ]]; then
    print -u2 "Refusing to overwrite ${path}; move it aside and retry."
    exit 73
  fi
}

if [[ ! -d "${project_path}" ]]; then
  print -u2 "Xcode project not found at ${project_path}."
  exit 66
fi
if [[ ! -f "${entitlements_path}" ]]; then
  print -u2 "Entitlements file not found at ${entitlements_path}."
  exit 66
fi

refuse_existing "${app_output}"
refuse_existing "${dmg_output}"

/bin/mkdir -p "${build_root}"
local_stage=$(/usr/bin/mktemp -d "${build_root}/.SnapshotExplorerLocal.XXXXXX")
derived_data="${local_stage}/DerivedData"
app_path="${derived_data}/Build/Products/Release/Snapshot Explorer.app"
binary_path="${app_path}/Contents/MacOS/Snapshot Explorer"
dmg_stage="${local_stage}/DiskImage"
staged_dmg="${local_stage}/SnapshotExplorer-local.dmg"

/usr/bin/xcodebuild \
  -project "${project_path}" \
  -scheme SnapshotExplorer \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "${derived_data}" \
  ARCHS='arm64 x86_64' \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  build

if [[ ! -d "${app_path}" || ! -x "${binary_path}" ]]; then
  print -u2 "Xcode did not produce the expected app at ${app_path}."
  exit 66
fi

architectures=$(/usr/bin/lipo -archs "${binary_path}")
if [[ " ${architectures} " != *" arm64 "* || " ${architectures} " != *" x86_64 "* ]]; then
  print -u2 "Expected a universal arm64/x86_64 app, but found: ${architectures}"
  exit 65
fi

/usr/bin/codesign \
  --force \
  --deep \
  --sign - \
  --options runtime \
  --timestamp=none \
  --entitlements "${entitlements_path}" \
  "${app_path}"
/usr/bin/codesign --verify --deep --strict --verbose=4 "${app_path}"

app_signature=$(/usr/bin/codesign --display --verbose=4 "${app_path}" 2>&1)
if [[ "${app_signature}" != *"Signature=adhoc"* ]]; then
  print -u2 "The local app does not have the expected ad-hoc signature."
  print -u2 -r -- "${app_signature}"
  exit 65
fi
if ! print -r -- "${app_signature}" | /usr/bin/grep -E 'flags=.*runtime' >/dev/null; then
  print -u2 "The local app signature does not enable Hardened Runtime."
  exit 65
fi

/bin/mkdir -p "${dmg_stage}"
/usr/bin/ditto "${app_path}" "${dmg_stage}/Snapshot Explorer.app"
/bin/ln -s /Applications "${dmg_stage}/Applications"

/usr/bin/hdiutil create \
  -volname "Snapshot Explorer" \
  -srcfolder "${dmg_stage}" \
  -format UDZO \
  "${staged_dmg}"

/usr/bin/codesign \
  --force \
  --sign - \
  --timestamp=none \
  --identifier "${dmg_identifier}" \
  "${staged_dmg}"
/usr/bin/codesign --verify --strict --verbose=4 "${staged_dmg}"
/usr/bin/hdiutil verify "${staged_dmg}"

# Re-check immediately before committing the validated artifacts to predictable paths.
refuse_existing "${app_output}"
refuse_existing "${dmg_output}"
/bin/mkdir -p "${local_output_dir}"
/bin/mv "${app_path}" "${app_output}"
/bin/mv "${staged_dmg}" "${dmg_output}"

/usr/bin/codesign --verify --deep --strict --verbose=4 "${app_output}"
/usr/bin/codesign --verify --strict --verbose=4 "${dmg_output}"
/usr/bin/hdiutil verify "${dmg_output}"

print "Created local app: ${app_output}"
print "Created local disk image: ${dmg_output}"
print "Architectures: ${architectures}"
print "This is an ad-hoc signed same-Mac build; it is not Developer ID signed or notarized."
