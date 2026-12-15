# Build NoteGoose for iPad

The repository includes the Xcode project, Swift package, thumbnail extension and the arm64 dependencies for Apple silicon. NoteGoose targets iPadOS 18 or later. The simulator build was tested with Xcode 27.2 and 27.3.

## Run on an iPad simulator

Clone the repository and open the project from its root directory.

```sh
git clone https://github.com/jiaqi-cai/NoteGoose.git
cd NoteGoose
open NoteGoose.xcodeproj
```

Select the **NoteGoose** scheme, choose an iPad simulator and press **Run**. A normal build works offline once you have the repository and the required Xcode components.

For a clean Release build, run `xcrun simctl list devices available` and set the shell variable `ipad` to the identifier of an available iPad simulator. The bundled simulator framework requires arm64.

```sh
xcodebuild -project NoteGoose.xcodeproj -scheme NoteGoose \
  -configuration Release -destination "platform=iOS Simulator,id=$ipad,arch=arm64" \
  -derivedDataPath .build/Simulator -jobs 3 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO clean build
```

The [workflow](.github/workflows/data-integrity.yml) checks Xcode 27.2 or 27.3 against the installed simulator SDK, selects an available iPad on the matching runtime or iOS 27.2 and checks the arm64 slice of the framework, app and thumbnail extension.

## Build for a device

For an unsigned device build, run this command in the directory containing the project.

```sh
xcodebuild -project NoteGoose.xcodeproj -scheme NoteGoose \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath .build/Device CODE_SIGNING_ALLOWED=NO clean build
```

The app is in `.build/Device/Build/Products/Release-iphoneos/NoteGoose.app`. A physical iPad needs a signed build. Configure the same team for the app and the thumbnail extension. For an independent installation, choose a separate app identifier and use its `.Thumbnail` suffix for the extension.

## Test data integrity

Run `swift test -c release --filter DataIntegrityTests` on an Apple silicon Mac. The [test guide](TESTING.md) lists the cases and explains what they verify. GitHub Actions runs the [same command](.github/workflows/data-integrity.yml) on pushes and pull requests to `main`, plus `python3 -B -m unittest discover -s Tools -p 'test_*.py'` for the format tools and localized ZIP messages. Run `python3 -B Tools/check_zip_concurrency.py` separately for the C archive reader.

## Project layout

- `App/` contains the system document browser, window scenes, notebook editor and translations.
- `Packages/` contains the local Swift package, document and storage engines, drawing, audio, search, import and export.
- `ThumbnailExtension/` renders notebook covers for Quick Look.
- `Vendor/` provides the Google Ink bridge, privacy manifests and the [Google Ink](Vendor/Notices/GoogleInk.txt) and [Abseil](Vendor/Notices/Abseil-20260526.txt) notices.
- `Tools/GoogleInkWindow/` contains the bridge sources, checksums and an optional rebuild script.

## Verify the bundled Google Ink bridge

From the repository root, check the three arm64 static libraries offline with the macOS system tool. Each path should report `OK`. A missing or changed library makes the command fail.

```sh
shasum -a 256 -c Tools/GoogleInkWindow/SHA256SUMS.txt
```

The [checksums](Tools/GoogleInkWindow/SHA256SUMS.txt) cover the binaries in `Vendor/GoogleInkWindow.xcframework`. Use the checksum list from a trusted copy of the same release. Each archive records SDK 27.2, with deployment targets of iOS 18.0, iOS Simulator 18.0 and macOS 14.0 respectively. The toolchain used to check these artifacts was Xcode 27.2 (27B52), Apple Clang 21.0.0 (clang-2100.4.1.1) and Apple Swift 6.4.2 on Apple silicon.

### Optional rebuild

The [build script](Tools/GoogleInkWindow/build.sh) pins [Google Ink commit 1b7a473](https://github.com/google/ink/commit/1b7a473979750049b85f69c85650e01c1e600aee) and [Abseil 20260526.0](https://github.com/abseil/abseil-cpp/tree/20260526.0). It downloads missing source archives and verifies their SHA-256 digests.

Run `bash Tools/GoogleInkWindow/build.sh /path/to/work-directory` in a separate checkout with Xcode, CMake 3.25 or later, Ninja and Python 3. The script replaces the framework and notices in that checkout.

Pinning the sources alone does not guarantee a byte-for-byte rebuild. Compiler and archiver versions, archive member order and timestamps can affect the output. Record the exact tool versions when rebuilding and investigate differences before updating the checksums.

## Notebook files

This repository includes the [specification](FORMAT.md), [examples](Examples/) and [Python tools](Tools/) for reading and writing notebooks. You can share an editable notebook as an `.ngexport` file or export a PDF for viewing.
