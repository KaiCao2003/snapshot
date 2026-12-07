# Snapshot Explorer

Snapshot Explorer is a native macOS browser and recovery tool for SMB servers that expose Windows **Previous Versions**, including Dell PowerScale/OneFS. It presents a Finder-like folder browser with a Time Machine-inspired timeline and mounts each selected historical version read-only.

The app does not require OneFS administrator access, collect SMB passwords, create snapshots, or modify snapshot contents. Users first connect to the live share in Finder, then choose that mounted share in Snapshot Explorer.

Snapshot Explorer queries previous versions for the full share-relative folder using the existing SMB session. This avoids Apple's `smbutil snapshot` submount behavior, which can return unrelated share-wide dates. Listing dates requires no new mount; opening a version mounts only the exact selected folder, read-only.

Snapshot Explorer opens full screen. **Control–Command–F** toggles full screen while keeping your place. Drag the timeline to preview dates and release to open one, click an exposed window, or choose a date from **Versions**. The right-side arrows move **up for older** and **down for newer**.

The next older version mounts in the background while you browse. Selecting a date moves its window to the front immediately. Its files load in place while you can keep stepping in either direction. **Cancel Opening** returns to the last loaded version. Snapshot discovery failures appear above the file list with a retry action.

On first access, macOS may ask Snapshot Explorer for permission to read files on network volumes. The app waits for that decision before starting the timed SMB status check.

## Requirements

- macOS 14 or later
- Xcode 26 or later to build
- An already-mounted SMB share whose server supports SMB shadow copies
- Cached Kerberos/SMB credentials capable of opening a second, read-only session

The implementation uses macOS SMB facilities:

- `SMBListSnapshots` from the system SMBClient framework for folder-scoped discovery using Finder's existing connection
- `/usr/bin/smbutil snapshot … -f JSON` as a fallback for share-root mounts if the framework entry points are unavailable
- `/sbin/mount -t smbfs -o snapshot=@GMT-…` for a read-only historical mount

The SMBClient entry points are private system APIs loaded at runtime. If unavailable, subfolder discovery reports an error rather than showing unrelated share-wide versions.

It does not collect SMB credentials or use the OneFS management API.

## Build and test

```sh
xcodebuild -project SnapshotExplorer.xcodeproj \
  -scheme SnapshotExplorer \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project SnapshotExplorer.xcodeproj \
  -scheme SnapshotExplorer \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO test
```

Integration tests are opt-in so routine test runs do not mount network snapshots. Copy `Integration/SMBIntegration.example.json` to `.snapshot-explorer-integration.json` beside the Xcode project and set the mounted share path. The local configuration is git-ignored. The test enumerates the catalog, mounts the newest version read-only, lists its root, and ejects it. Set `testItem` to a known share-relative path to also recover and verify that item locally.

```sh
xcodebuild -project SnapshotExplorer.xcodeproj \
  -scheme SnapshotExplorer \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  -only-testing:SnapshotExplorerTests/SMBIntegrationTests test
```

## Local same-Mac package

For local testing without an Apple Developer certificate, run:

```sh
Scripts/package-local.sh
```

The script builds a universal arm64/x86_64 Release app with signing disabled during compilation, then applies a complete ad-hoc signature with Hardened Runtime and the app entitlements. It strictly verifies the app, creates and ad-hoc signs a drag-install DMG with an Applications link, and verifies the disk image before publishing either artifact.

The validated outputs are `build/local/Snapshot Explorer.app` and `build/SnapshotExplorer-local.dmg`. The script never installs the app or changes `~/Applications`, and it refuses to overwrite either output. This package is intended for testing on the Mac that built it. Ad-hoc signing is not Developer ID signing or notarization, so do not treat this DMG as a distributable release and expect other Macs to trust it.

## Developer ID distribution

Snapshot mounting requires a direct Developer ID build with App Sandbox disabled. Hardened Runtime remains enabled. Configure your Apple development team in Xcode, archive the `SnapshotExplorer` scheme, sign with **Developer ID Application**, notarize, staple, and package the app in a notarized DMG. No privileged helper or installer package is required; standard users can install in `~/Applications`.

`Scripts/package-release.sh` requires `DEVELOPER_ID_APPLICATION` and a stored `NOTARY_PROFILE`. It validates the signed app, creates a drag-install DMG with an Applications link, signs and notarizes the image, staples it, and runs final Gatekeeper checks.

The app never accepts passwords. If a historical mount cannot authenticate, reconnect the live share in Finder with the same account and retry.

## Safety model

- Historical volumes are verified as SMB snapshot mounts and read-only before being shown.
- Historical browsing uses an exact-subpath mount; its SMB source, snapshot token, and read-only status are verified before use.
- All restore conflicts require an explicit Keep Both, Replace, or Skip decision.
- Directories are never merged or replaced recursively.
- Recovery stages and verifies copies before committing them to their destination.
- Snapshot mounts are reference-counted and are never force-ejected automatically.
