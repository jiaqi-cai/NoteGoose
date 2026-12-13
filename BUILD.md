# Build NoteGoose for iPad

The repository includes the Xcode project, Swift package, thumbnail extension and the arm64 dependencies for Apple silicon. NoteGoose targets iPadOS 18 or later. This build was tested with Xcode 27.2.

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

The [workflow](.github/workflows/data-integrity.yml) selects an available iPad on the iOS 27.2 runtime and checks the arm64 slice of the framework, app and thumbnail extension.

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
- `Tools/GoogleInkWindow/` contains the bridge sources and an optional rebuild script. Rebuilding uses Xcode, CMake 3.25 or later, Ninja and Python 3. Run `bash Tools/GoogleInkWindow/build.sh /path/to/work-directory` in a separate checkout. The script obtains the pinned upstream archives if needed, checks their SHA-256 digests and replaces the bundled framework and notices in that checkout.

## Notebook files

This repository includes the [specification](FORMAT.md), [examples](Examples/) and [Python tools](Tools/) for reading and writing notebooks. You can share an editable notebook as an `.ngexport` file or export a PDF for viewing.
