# Data integrity tests

Run this command from the directory containing `Package.swift` on an Apple silicon Mac with Xcode installed. The Swift package targets macOS 14 or later. We verified it with Xcode 27.2.

```sh
swift test -c release --filter DataIntegrityTests
```

Expect **152 XCTest cases with zero failures and zero skips**. Each case creates its own temporary library and generates the documents, images or PDFs it needs. The tests run offline, without a signing identity, simulator, iPad or personal notebooks.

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
| [Concurrent edits](Tests/DataIntegrity/LiveInkPeerTests.swift) | 13 | Two independent stores converge after incomplete transfers, moves, color changes, partial and whole erasures, undo, replay, conflicts, a 200,000-stroke clock, the legacy clock, identical images and audio, two different images and recordings, concurrent image moves with HLC history, and image deletion plus ink on the other iPad. |
| [Batch ink commit](Tests/DataIntegrity/BatchInkTests.swift) | 1 | Finished strokes reach SQLite in one transaction before any file publication. A missing audio link is dropped without losing the stroke. |
| [Backup retention](Tests/DataIntegrity/FolderBackupRetentionTests.swift) | 1 | Nine automatic backups leave seven app-created files. A manually placed backup is never removed. |
| [Page history on disk](Tests/DataIntegrity/PageStructureClosedLoopTests.swift) | 1 | Page edits, embedded images and recovery data survive a save and a fresh open. |
| [Structure format](Tests/DataIntegrity/PageStructureFormatTests.swift) | 4 | A v16 archive round-trips. A mismatched version, damaged object or oversized archive fails safely. |
| [Older files and recordings](Tests/DataIntegrity/PageStructureLegacyTests.swift) | 5 | Upgrade preserves content. Unsafe merges involving older files or different recordings preserve both sides. |
| [Merge state](Tests/DataIntegrity/PageStructureMergeStateTests.swift) | 4 | Replicas preserve concurrent candidates and resolve page order and visibility consistently. |
| [Schema upgrade](Tests/DataIntegrity/PageStructureMigrationTests.swift) | 2 | Migration and backup restore from v32 preserve the notebook and initialize synchronization state. |
| [Page edits across stores](Tests/DataIntegrity/PageStructureRealMergeTests.swift) | 19 | Added, moved and deleted pages converge with concurrent writing. Old files cannot revive an observed deletion. Cover and outline changes merge independently. A rotation concurrent with new ink pauses sync. |
| [Interrupted ink updates](Tests/DataIntegrity/CloudInkPendingTests.swift) | 16 | Recovery verifies exact file contents after interruptions, corrupted objects and edits from a third writer. An erasure survives a fork from the first published file. |
| [Pending update size](Tests/DataIntegrity/CloudPendingSizeTests.swift) | 1 | A one-page edit in a 24-page notebook stages the changed objects and keeps the database record small. |
| [Other file providers](Tests/DataIntegrity/ProviderPendingTests.swift) | 2 | Concurrent changes and interrupted updates survive outside iCloud Drive. |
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

The test also covers mixed archives, cancellation during a write, path traversal, the extraction budget and invalid CRCs. These checks use the numeric status codes declared in `zip_archive.h`. It runs separately from the 152 Swift tests.

## Scope

These tests exercise the storage and rendering engines. Reopening uses a new store instance, sometimes with an empty index. The migration test reconstructs the version 4 catalog failure in a temporary database and verifies recovery through schema version 33. The suite also checks upgrade and restore from v32.

## Check delivery on two iPads

Use a disposable notebook in iCloud Drive and open the same file on both iPads. Add a distinct mark on each, then keep the pages open. After iCloud delivers both changes, each mark should appear exactly once on each device. Close and reopen the file to confirm the result. Use a new test page to check erasing one stroke while the other iPad moves it.

To check page merging, start from a shared v16 notebook. Insert a page independently on each iPad and write a different label on each new page. After delivery, verify both labels and the same order on both devices. Move a page on one iPad while writing on it on the other. Reopen on both and confirm that the writing follows the page.

Host tests exercise local storage. Network delivery time, the iPad interface, process termination and Apple Pencil input require separate checks.
