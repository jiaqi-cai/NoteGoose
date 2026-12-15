<img src="App/Assets.xcassets/AppIcon.appiconset/Notebook.png" width="112" height="112" alt="A white goose painted in black ink">

# NoteGoose

Handwritten notes and document markup for iPad.

[Download NoteGoose](https://github.com/jiaqi-cai/NoteGoose/releases/latest) · [Installation guide](INSTALL.md) · [Your first notebook](#your-first-notebook) · [iCloud Drive](#one-notebook-on-two-ipads) · [Sharing and backups](#sharing-and-backups) · [File format](FORMAT.md) · [Build from source](BUILD.md) · [Run tests](TESTING.md)

<p align="center">
  <a href="screenshots/pdf-annotation.png"><img src="screenshots/pdf-annotation.png" width="49%" alt="A PDF lesson on ocean waves with highlighted text, a circled wavelength, and notes in the margin"></a>
  <a href="screenshots/wave-notes.png"><img src="screenshots/wave-notes.png" width="49%" alt="Notes on grid paper with two wave diagrams and a worked example of wave speed"></a>
</p>

*Mark up a lecture slide, then sketch the same idea on the next page.*

**iPadOS 18 or later** · The [IPA](https://github.com/jiaqi-cai/NoteGoose/releases/latest) is unsigned. Follow the [installation guide](INSTALL.md) to sign the app and its thumbnail extension with a Mac or Windows PC.

## About

NoteGoose is an iPad app for handwritten notes, reading, and document annotation. Open a PDF, write in the margins, highlight what matters, or start a notebook from a blank page.

Taking notes on an iPad should feel as natural as writing on paper. When you run out of room in the margin, you should be able to slip a sheet between two pages and keep writing. That’s why we built NoteGoose.

You choose where to keep your notes. You can read and write offline, organize your notebooks in Files, and share a PDF with anyone, even if they don’t use NoteGoose.

## Your notes should outlive the app

A notebook should still be useful if you can no longer run the program that created it. NoteGoose stores original PDFs, images and recordings separately from editable pages. A stroke can carry both captured samples and the outline used to draw it. Pressure and tilt are optional.

The [file format specification](FORMAT.md) describes how to read and write a notebook. With Python 3.9 or later and its standard library, you can build a new notebook from [two JSON files](Examples/Hello/), extract the original media, or [turn the saved ink into SVG](docs/format/INK.md). [Library backups](docs/format/BACKUP.md) also preserve the database snapshots needed to examine saved history.

Run these commands from the repository root. You can also download the format ZIP from the [release page](https://github.com/jiaqi-cai/NoteGoose/releases/latest) and run them inside the extracted `NoteGoose-Format` folder.

```sh
python3 -B Tools/notegoose_pack.py --from-json Examples/Hello Hello.ngexport
python3 -B Tools/notegoose_extract.py Examples/Sample.ngexport Book
python3 -B Tools/notegoose_to_svg.py Book Ink
```

## The goose

NoteGoose takes its name from a story about Wang Xizhi, a fourth-century Chinese calligrapher. According to [his biography in the *Book of Jin*](https://zh.wikisource.org/wiki/%E6%99%89%E6%9B%B8/%E5%8D%B7080), Wang admired a flock of geese kept by a Taoist priest. The priest offered him the whole flock in exchange for a handwritten copy of the *Tao Te Ching*.

> *Wang gladly finished the copy, put the geese in a cage, and went home delighted.*

## Install on iPad

Download the [unsigned IPA and checksum file](https://github.com/jiaqi-cai/NoteGoose/releases/latest). Follow the [installation guide](INSTALL.md) to verify the file and sign the app. You can also [build the app with Xcode](BUILD.md).

The instructions below describe the current source. Check the release notes for features included in the IPA you download.

## Your first notebook

Use the Files sidebar to pick a location. Tap an existing writable `.notegoose` notebook to edit it in place. To make an independent copy, open the import menu and choose **Import Files…** or **Import Folder…**. To pick a destination first, use **Import Files to Folder…** or **Import Folder to…**.

1. **Start with a page.** In the document browser, choose a folder and tap **New Note**. To start with a PDF, tap the down arrow in a square, choose **Import Files…**, and select the PDF.
2. **Write in the margins.** If you’re in reading mode, tap the pencil icon to annotate. Choose a pen or the highlighter. Tap the book icon to go back to reading.
3. **Make more room.** Tap **Add Page** beside the page number to insert a sheet of your default paper immediately after the current page.
4. **Try a different paper.** For a diagram, tap the grid icon to open **Manage Pages**. Tap **…** under a page, choose **Insert Page**, select **Grid**, and tap **Insert**. Your usual paper stays the same.

**Choose a pen color.** Tap the active pen again to see ten colors. Tap the multicolor ring to open the iPadOS color picker, then tap **Done**. Each pen remembers its own color. You can also save a pen with its color in your favorites.

**Read side by side.** Tap the notebook title and choose **Open in New Window**. Arrange the two windows side by side using iPadOS. Each window remembers its own page.

**Writing without Apple Pencil?** Open **Settings** in the document browser and turn on **Draw with Finger**. Write with one finger and scroll with two. With Apple Pencil, leave this setting off and scroll with one finger.

Tap the magnifying glass to search PDF text and recognized handwriting. Handwriting search uses Simplified Chinese and English recognition and may miss words. Tap the page number to jump straight to a page.

<p align="center">
  <a href="screenshots/insert-page.png"><img src="screenshots/insert-page.png" width="49%" alt="Insert Page offers blank, ruled, or grid paper before or after the current page"></a>
  <a href="screenshots/export-and-share.png"><img src="screenshots/export-and-share.png" width="49%" alt="Export and Share with PDF selected and options for the current page, the entire notebook, or a page range"></a>
</p>

*Choose paper for a single page, then share as much of the notebook as you like.*

<sub>The sample handwriting was generated with NoteGoose’s pen engine. Select any screenshot to enlarge it.</sub>

## One notebook on two iPads

> **Upgrading from 0.4.2 or earlier?** [Back up your library](#sharing-and-backups) and keep copies of your shared notebooks. Working files saved in v16 require NoteGoose 0.5 or later. For shared notebooks, update every iPad to 0.5.3 before resuming edits. This update keeps the v16 working file format introduced in 0.5.

1. In Files, put one `.notegoose` notebook in iCloud Drive. If it is already there, leave it in place.
2. On each iPad, open NoteGoose and tap **the same file** in iCloud Drive. **Import a Copy** creates a separate notebook.
3. Keep the page open. When iCloud delivers a saved change, NoteGoose updates the page after you finish any stroke or gesture in progress. The iPads can be on different networks.

**Pages.** If both iPads insert a page, you keep both pages. You can also move a page on one iPad and write on it on the other. If you delete a page while the other iPad adds a stroke to it, the page stays visible. Review it after syncing and delete it again if you still want it gone.

**Ink and media.** A whole-stroke erasure takes precedence over moving or recoloring that stroke. Images, shapes, text boxes, recordings, cues, layer order and locks merge independently. For competing edits, check **Version History** on the iPad that merged the changes.

## Saving and syncing

NoteGoose records finished strokes in a private journal on this iPad before adding them to the library. If the journal cannot accept a stroke, NoteGoose tries a separate, verified recovery file. Both paths replay automatically when the library reopens. A slow file provider can delay syncing while you continue writing. File updates run separately.

If a page disappears before a stroke reaches the library, look for the **Recovered page** bookmark. Strokes for a notebook in the trash stay in the journal until you restore it. NoteGoose can free space by removing cached PDF tiles. If it still cannot save a stroke, and you see a low storage warning, **keep NoteGoose open** and free up space. Saving resumes automatically.

**If sync pauses**, reopen the notebook from this iPad’s library to keep writing locally. Your new edits stay on this iPad until syncing resumes. Open **Saving and Sync** to check the reason or retry. For an incompatible page rotation, conflicting recording or missing shared history, NoteGoose tries to keep a separate editable copy of the incoming notebook when the file is complete and copying is allowed. Tap **Open Conflicted Copy** when it appears. The copy belongs to this iPad. It does not resolve the original conflict or send your local changes to other iPads.

**If strokes are only in memory**, keep NoteGoose open. The app will retry. If too much unsaved ink accumulates, writing pauses until the strokes are safe. If copying is allowed, you can also use **Recover Strokes** to export readable strokes from one notebook. Open the resulting `.ngexport` to check the writing on blank pages. The recovery file excludes original PDFs, images and recordings. Exporting leaves the original note and its journal in place. Damaged records may be unreadable.

## Sharing and backups

Tap **Export and Share** in a notebook and choose a format.

| What you want to do | Choose |
| --- | --- |
| Send someone a marked-up document | **PDF** for the whole notebook or selected pages |
| Share a sketch as an image | **PNG** for one image per selected page |
| Send an editable copy to another iPad | **Editable Notebook** (`.ngexport`) |

Keep the original PDF if it contains interactive forms, digital signatures, or links you rely on. These may not survive a PDF export.

**Back up your library.** In the document browser, choose **Settings → Backup and Data Management → Back Up Current Library**. Save the `.ngbackup` file outside the NoteGoose app folder. Restoring it creates a separate library and leaves your working files in place.

A backup captures the content and history saved in the current library on this iPad, including external notebooks opened in that library. It does not scan every folder in Files. Before backing up, open any notebooks you edited elsewhere and wait until the changes are visible here. If a storage warning appears, keep NoteGoose open and free up space. Wait for the warning to clear before backing up. The backup excludes strokes still waiting in the local journal. Keep independent copies of important originals.

## License

NoteGoose’s original source code is licensed under the [Mozilla Public License 2.0](LICENSE) (`MPL-2.0`). This covers the iPad app, the Quick Look extension, the NoteGoose bridge to Google Ink and the Python tools for reading and writing notebooks.

Third-party components retain their own licenses. The code license does not cover the NoteGoose logo, app icon or screenshots.

## Acknowledgments

NoteGoose uses [Google Ink](https://github.com/google/ink) and [Abseil](https://github.com/abseil/abseil-cpp/tree/20260526.0) for handwriting. The app includes the [Google Ink license](Vendor/Notices/GoogleInk.txt) and [Abseil license](Vendor/Notices/Abseil-20260526.txt).
