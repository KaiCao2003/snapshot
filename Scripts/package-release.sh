#!/bin/zsh

set -euo pipefail

script_dir=${0:A:h}
project_root=${script_dir:h}
archive_path="${project_root}/build/SnapshotExplorer.xcarchive"
export_dir="${project_root}/build/export"
dmg_path="${project_root}/build/SnapshotExplorer.dmg"
notary_profile=${NOTARY_PROFILE:-}
developer_id_application=${DEVELOPER_ID_APPLICATION:-}
dmg_identifier="io.github.KaiCao2003.SnapshotExplorer.disk-image"
release_stage=""

cleanup() {
  if [[ -n "${release_stage}" && -d "${release_stage}" ]]; then
    /bin/rm -rf -- "${release_stage}"
  fi
}

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

gatekeeper_assess() {
  local label=$1
  shift

  local assessment=""
  local assessment_status=0
  if assessment=$(/usr/sbin/spctl --assess --raw "$@" 2>&1); then
    assessment_status=0
  else
    assessment_status=$?
  fi

  local verdict=""
  local override=""
  verdict=$(print -r -- "${assessment}" | /usr/bin/plutil -extract 'assessment:verdict' raw -o - - 2>/dev/null) || true
  override=$(print -r -- "${assessment}" | /usr/bin/plutil -extract 'assessment:authority.assessment:authority:override' raw -o - - 2>/dev/null) || true

  if [[ "${override}" == "security disabled" ]]; then
    print -u2 "Gatekeeper assessments are disabled, so ${label} cannot be meaningfully verified."
    print -u2 "Enable Gatekeeper assessments and rerun this release before distribution."
    return 77
  fi
  if (( assessment_status != 0 )) || [[ "${verdict}" != "true" ]]; then
    print -u2 "Gatekeeper rejected ${label}:"
    print -u2 -r -- "${assessment}"
    return 65
  fi

  print "Gatekeeper accepted ${label}."
}

missing_configuration=0
if [[ -z "${notary_profile}" ]]; then
  print -u2 "Set NOTARY_PROFILE to a notarytool Keychain profile."
  print -u2 "Create one with: xcrun notarytool store-credentials <profile-name>"
  missing_configuration=1
fi
if [[ -z "${developer_id_application}" ]]; then
  print -u2 "Set DEVELOPER_ID_APPLICATION to the complete Developer ID Application identity."
  print -u2 'Find it with: security find-identity -v -p codesigning'
  missing_configuration=1
fi
if (( missing_configuration != 0 )); then
  exit 64
fi

available_identities=$(/usr/bin/security find-identity -v -p codesigning 2>&1)
if [[ "${available_identities}" != *"\"${developer_id_application}\""* ]]; then
  print -u2 "The requested signing identity is not available in the current Keychain:"
  print -u2 "  ${developer_id_application}"
  print -u2 -r -- "${available_identities}"
  exit 65
fi

if ! /usr/bin/xcrun notarytool history \
  --keychain-profile "${notary_profile}" \
  --output-format json >/dev/null; then
  print -u2 "The notarytool profile '${notary_profile}' is unavailable or could not authenticate."
  exit 65
fi

/bin/mkdir -p "${project_root}/build"

for existing_path in "${archive_path}" "${export_dir}" "${dmg_path}"; do
  if [[ -e "${existing_path}" ]]; then
    print -u2 "Refusing to overwrite ${existing_path}; move it aside and retry."
    exit 73
  fi
done

/usr/bin/xcodebuild \
  -project "${project_root}/SnapshotExplorer.xcodeproj" \
  -scheme SnapshotExplorer \
  -configuration Release \
  -archivePath "${archive_path}" \
  archive

/usr/bin/xcodebuild \
  -exportArchive \
  -archivePath "${archive_path}" \
  -exportPath "${export_dir}" \
  -exportOptionsPlist "${project_root}/Distribution/ExportOptions.plist"

app_path="${export_dir}/Snapshot Explorer.app"
if [[ ! -d "${app_path}" ]]; then
  print -u2 "Xcode export did not produce ${app_path}."
  exit 66
fi

/usr/bin/codesign --verify --deep --strict --verbose=2 "${app_path}"
app_signature=$(/usr/bin/codesign --display --verbose=4 "${app_path}" 2>&1)
if [[ "${app_signature}" != *"Authority=${developer_id_application}"* ]]; then
  print -u2 "The exported app was not signed by the requested Developer ID Application identity."
  print -u2 -r -- "${app_signature}"
  exit 65
fi
if ! print -r -- "${app_signature}" | /usr/bin/grep -Eq 'flags=.*runtime'; then
  print -u2 "The exported app signature does not enable Hardened Runtime."
  exit 65
fi
if ! print -r -- "${app_signature}" | /usr/bin/grep -Eq '^Timestamp='; then
  print -u2 "The exported app signature does not contain a secure timestamp."
  exit 65
fi

if [[ -x /usr/bin/syspolicy_check ]]; then
  /usr/bin/syspolicy_check notary-submission "${app_path}" --verbose
else
  print -u2 "Warning: syspolicy_check is unavailable; continuing after codesign verification."
fi

release_stage=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/SnapshotExplorerRelease.XXXXXX")
/usr/bin/ditto "${app_path}" "${release_stage}/Snapshot Explorer.app"
/bin/ln -s /Applications "${release_stage}/Applications"

/usr/bin/hdiutil create \
  -volname "Snapshot Explorer" \
  -srcfolder "${release_stage}" \
  -format UDZO \
  "${dmg_path}"

/usr/bin/codesign \
  --sign "${developer_id_application}" \
  --timestamp \
  --identifier "${dmg_identifier}" \
  "${dmg_path}"
/usr/bin/codesign --verify --strict --verbose=2 "${dmg_path}"
/usr/bin/hdiutil verify "${dmg_path}"

notary_result=""
if notary_result=$(/usr/bin/xcrun notarytool submit "${dmg_path}" \
  --keychain-profile "${notary_profile}" \
  --wait \
  --output-format json); then
  print -r -- "${notary_result}"
else
  notary_exit=$?
  print -u2 "notarytool failed to submit or process ${dmg_path}:"
  print -u2 -r -- "${notary_result}"
  exit "${notary_exit}"
fi

notary_status=$(print -r -- "${notary_result}" | /usr/bin/plutil -extract status raw -o - - 2>/dev/null) || {
  print -u2 "notarytool returned a response without a readable status."
  exit 65
}
if [[ "${notary_status}" != "Accepted" ]]; then
  submission_id=$(print -r -- "${notary_result}" | /usr/bin/plutil -extract id raw -o - - 2>/dev/null) || submission_id=""
  print -u2 "Apple did not accept the notarization submission (status: ${notary_status})."
  if [[ -n "${submission_id}" ]]; then
    /usr/bin/xcrun notarytool log "${submission_id}" \
      --keychain-profile "${notary_profile}" || true
  fi
  exit 65
fi

/usr/bin/xcrun stapler staple "${dmg_path}"
/usr/bin/xcrun stapler validate "${dmg_path}"
/usr/bin/codesign --verify --strict --verbose=2 "${dmg_path}"
/usr/bin/hdiutil verify "${dmg_path}"

if [[ -x /usr/bin/syspolicy_check ]]; then
  /usr/bin/syspolicy_check distribution "${app_path}" --verbose
fi
gatekeeper_assess "the exported app" --type execute "${app_path}"
gatekeeper_assess "the signed disk image" \
  --type open \
  --context context:primary-signature \
  "${dmg_path}"

print "Created and notarized ${dmg_path}"
