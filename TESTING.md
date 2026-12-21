# Data integrity tests

Run these commands from the directory containing `Package.swift` on an Apple silicon Mac with Xcode installed. The Swift package targets macOS 14 or later. We verified it with Xcode 27.2 and 27.3.

```sh
swift test -c debug --filter DataIntegrityTests
swift test -c release --filter DataIntegrityTests
```

Expect **179 XCTest cases with zero failures and zero skips** in each configuration. Each case creates its own temporary library and generates the documents, images or PDFs it needs. The tests run offline, without a signing identity, simulator, iPad or personal notebooks.

## What the tests check

| Test group | Cases | What must survive |
| --- | ---: | --- |
| [Saving and conflicts](Tests/DataIntegrity/DocumentSaveTests.swift) | 4 | Concurrent edits appear exactly once. Failed writes stay pending. Retrying preserves ink and attachment bytes. Conflicting local and external edits remain recoverable even after a move. |
| [Import](Tests/DataIntegrity/ImportIntegrityTests.swift) | 2 | Missing objects and corrupt exchange files leave no partial notebook. A repaired file imports successfully and existing ink remains intact. |
| [Migration and backups](Tests/DataIntegrity/BackupRecoveryTests.swift) | 4 | Failed migrations roll back and retry without duplicating ink. Restore rejects broken links and missing originals. A backup taken during writing restores a consistent sequence of committed strokes. |
| [Page history and export](Tests/DataIntegrity/PageIntegrityTests.swift) | 4 | After inserting, duplicating, moving and deleting pages, undo and redo survive reopening. Page IDs, ink, the cover and the rendered PDF agree. |
| [Two windows](Tests/DataIntegrity/WindowPublicationTests.swift) | 1 | Reopening a notebook while another session saves its reading position preserves both positions, the ink and a single copy of the notebook. |
| [Stroke geometry](Tests/DataIntegrity/LiveInkTests.swift) | 2 | The final stroke retains its visible geometry through lift and late input estimates. Dots stay visible. |
| [Ink merging and recovery](Tests/DataIntegrity/CloudInkMergeTests.swift) | 4 | Two sets of additions survive equal revision numbers. Remote deletion leaves prior undo available. Save and backup preserve erasures and recoverable PDF versions. |
| [Concurrent edits](Tests/DataIntegrity/LiveInkPeerTests.swift) | 14 | Two independent stores converge after incomplete transfers, moves, color changes, partial and whole erasures, undo, replay, conflicts, a 200,000-stroke clock, the legacy clock, identical images and audio, two different images and recordings, concurrent image moves with HLC history, image deletion plus ink on the other iPad, and undoing a created shape with a consistent layer clock. |
| [Batch ink commit](Tests/DataIntegrity/BatchInkTests.swift) | 1 | Finished strokes reach SQLite in one transaction before any file publication. A missing audio link is dropped without losing the stroke. |
| [Backup retention](Tests/DataIntegrity/FolderBackupRetentionTests.swift) | 1 | Nine automatic backups leave seven app-created files. A manually placed backup is never removed. |
| [Page history on disk](Tests/DataIntegrity/PageStructureClosedLoopTests.swift) | 1 | Page edits, embedded images and recovery data survive a save and a fresh open. |
| [Structure format](Tests/DataIntegrity/PageStructureFormatTests.swift) | 5 | A v16 archive and opaque top-level metadata survive ordinary and staged saves. A mismatched version, damaged object or oversized archive fails safely. |
| [Historical ink clocks](Tests/DataIntegrity/LegacyInkClockTests.swift) | 4 | Real writer samples from 0.1 through 0.5.2 and explicit zero controls survive upgrade and cold reopen. Invalid clocks leave no partial import, and stale packages cannot undo an erasure. |
| [Older files and recordings](Tests/DataIntegrity/PageStructureLegacyTests.swift) | 6 | A single writer can insert a page during playback. A later tag change retains clip and cue history. When recordings diverge, the copy keeps its cues linked to the copied strokes. |
| [Merge state](Tests/DataIntegrity/PageStructureMergeStateTests.swift) | 4 | Replicas preserve concurrent candidates and resolve page order and visibility consistently. |
| [Schema upgrade](Tests/DataIntegrity/PageStructureMigrationTests.swift) | 2 | Migration and backup restore from v32 preserve the notebook and initialize synchronization state. |
| [Page edits across stores](Tests/DataIntegrity/PageStructureRealMergeTests.swift) | 24 | Added, moved and deleted pages converge with concurrent writing. Old files cannot revive an observed deletion. Cover and outline changes merge independently. A rotation concurrent with new ink pauses sync. Local editing survives a restart. Repeated delivery, simultaneous copies and interrupted file creation preserve one independent copy. |
| [Interrupted ink updates](Tests/DataIntegrity/CloudInkPendingTests.swift) | 19 | Recovery verifies exact contents after interruptions, corrupted objects and edits from a third writer. Incomplete conflict versions keep sync paused. Retrying the same version reuses its copy even after a local save. |
| [Pending update size](Tests/DataIntegrity/CloudPendingSizeTests.swift) | 1 | A one-page edit in a 24-page notebook stages the changed objects and keeps the database record small. |
| [Other file providers](Tests/DataIntegrity/ProviderPendingTests.swift) | 2 | Concurrent changes and interrupted updates survive outside iCloud Drive. |
| [Emergency ink files](Tests/DataIntegrity/InkEmergencyTests.swift) | 10 | A failing journal falls back to verified files. Restore, replay, duplicate delivery, damaged captures and undo preserve the correct strokes. Both writes must fail before memory-only pressure can pause input. |
| [Tile reclamation](Tests/DataIntegrity/TileReclamationTests.swift) | 2 | Storage pressure releases disposable tiles, pauses refills and leaves unrelated files and links untouched. Rebuilding produces the same pixels. |
| [Ink journal and retries](Tests/DataIntegrity/InkSaveQueueTests.swift) | 24 | New strokes reach the journal during a stalled commit. Interrupted saves replay exactly once. Only a full journal volume triggers the storage warning. A second damaged entry gets a verified recovery copy or stays in memory. |
| [Save status and recovery](Tests/DataIntegrity/SaveStatusTests.swift) | 7 | All 96 status combinations have a defined priority. Pauses persist through restart and clear after retry. Recovery exports include only the selected notebook’s strokes. Import and automatic retry succeed in either order. |
| [Stroke isolation](Tests/DataIntegrity/QueuedInkTests.swift) | 7 | One rejected row cannot roll back good strokes. Deleted pages, transferred pages, trash, undo and audio links retain the correct ink. |
| [Background publication](Tests/DataIntegrity/BackgroundPublicationTests.swift) | 18 | A suspended provider cannot block a local commit or acknowledge a newer revision. Restart finds unpublished changes without opening external files. Older transferred pages keep their order and the latest deleted-page copy survives a second deletion. |
| [Concurrent imports](Tests/DataIntegrity/ImportConcurrencyTests.swift) | 6 | Local saves continue during PDF inspection and ZIP extraction. Duplicate delivery, cancellation, interrupted staging and tampered resources are covered. |

## Concurrent ZIP extraction

Run the [ZIP regression test](Tools/check_zip_concurrency.py) with Python 3.9 or later, a C compiler and zlib development headers.

```sh
python3 -B Tools/check_zip_concurrency.py
```

The test builds the C library in a temporary directory and calls `ng_unzip` and `ng_unzip_status` directly. For each of Stored and Deflate, Python first verifies eight distinct 8 MiB payloads and their CRCs. Expect 8/8 serial and 16/16 parallel calls per method, with zero CRC failures and zero incorrect outputs. Each parallel round starts eight workers together and checks the extracted bytes against the original SHA-256 digests in separate directories.

The test also covers mixed archives, cancellation during a write, path traversal, the extraction budget and invalid CRCs. These checks use the numeric status codes declared in `zip_archive.h`. It runs separately from the 179 Swift tests.

## Scope

These tests exercise the storage and rendering engines. Reopening uses a new store instance, sometimes with an empty index. The migration test reconstructs the version 4 catalog failure in a temporary database and verifies recovery through schema version 33. The suite also checks upgrade and restore from v32.

## Simulator and localization checks

On GitHub the app job checks the selected toolchain, builds the app and thumbnail extension, compares the compiled strings with the three source languages and checks keys extracted by Xcode. The UI suite uses a new disposable iPad simulator. It writes ink, reopens the notebook, checks undo and redo, inserts a page and verifies a language change after relaunch.

Run the workflow manually with the alternate macOS runner if the default label is unavailable. Both runners need Apple silicon and Xcode 27.2 or 27.3 with the corresponding simulator SDK. The job accepts an iPad runtime matching that SDK. Xcode 27.3 can also run these tests on iOS 27.2.

## Check delivery on two iPads

Use a disposable notebook in iCloud Drive and open the same file on both iPads. Add a distinct mark on each, then keep the pages open. After iCloud delivers both changes, each mark should appear exactly once on each device. Close and reopen the file to confirm the result. Use a new test page to check erasing one stroke while the other iPad moves it.

To check page merging, start from a shared v16 notebook. Insert a page independently on each iPad and write a different label on each new page. After delivery, verify both labels and the same order on both devices. Move a page on one iPad while writing on it on the other. Reopen on both and confirm that the writing follows the page.

Host tests exercise local storage. Network delivery time, the iPad interface, process termination and Apple Pencil input require separate checks.

## Before adding Traditional Chinese handwriting search

The released search configuration uses Simplified Chinese and US English. Check on-device language support offline before offering Traditional Chinese. Keep the current pair available on devices without the third language. Compare mixed-script pages with the current configuration using the same real handwriting, including names, numbers and English phrases. Record missed matches, incorrect hits, indexing time and memory on the oldest supported iPad.

Include the recognition revision and ordered list of languages in the handwriting index key. Verify that an existing index is rebuilt after changing languages, survives a cold launch and works without a network connection. Test scanned PDFs separately because they use a different index.
