# NoteGoose library backup format (`.ngbackup`)

This specification covers container v1, notes database v33 and reading database v3. Each has its own version number. To read a document in its current state, verify the container, extract both SQLite snapshots and their resources in directory order, then assemble the objects using the page array in `docs.metadata`. To read a saved version, use `notebook_versions` and `version_pages`. Both methods work without replaying the undo log or running NoteGoose.

## 1. File layout

All offsets are zero-based. Each range excludes its upper bound. The file has no compression, encryption, alignment padding or trailing directory. SHA-256 checks cover the original bytes and cannot authenticate the source. Treat extracted data as sensitive. It may include items in the trash, clipboard contents, edits that have been undone and attachments from earlier versions.

| Byte range | Contents |
| --- | --- |
| `[0,17)` | The 16 ASCII bytes `NOTEGOOSELIBRARY` followed by the version byte `01`. The full signature in hexadecimal is `4e 4f 54 45 47 4f 4f 53 45 4c 49 42 52 41 52 59 01` |
| `[17,25)` | Directory length H, an unsigned 64-bit big-endian integer. Valid values range from 1 to 16,777,216 bytes inclusive |
| `[25,57)` | The raw 32-byte SHA-256 digest of the next H bytes |
| `[57,57+H)` | Directory encoded as an Apple binary property list (`bplist00`). The root is an array of dictionaries as described below |
| `[57+H,EOF)` | The raw payloads concatenated in array order. Entry i starts at `57 + H + sum(size[0:i])`. No file names, length prefixes or extra digests separate the entries |

Each dictionary contains `kind`, `hash` and `size`. The value of `kind` must match a case-sensitive string in the table below. The `hash` field contains the SHA-256 digest of the entry’s payload in lowercase hexadecimal and must match the entire ASCII pattern `[0-9a-f]{64}`. The `size` field must be a positive integer no greater than `2^63−1`. Reject booleans, real numbers and strings. Dictionary keys may appear in any order. **The array determines the payload order.** Compute the directory digest over the original bytes without reserializing the directory.

| `kind` | Derived relative path | Contents |
| --- | --- | --- |
| `notes` | `notes.sqlite` | Exactly one notes database |
| `reading` | `reading.sqlite` | Exactly one reading database |
| `pdf` | `assets/<hash>.pdf` | Original PDF |
| `image` | `images/<hash>` | Original image. Identify its encoding from the file contents |
| `audio` | `audio/<hash>` | Original recording or imported audio file. The audio record identifies the container format |

The current writer emits the notes database, reading database, PDFs, images and audio in that order. It sorts each of the last three groups by ascending hash string. Readers must follow the directory order. Check for duplicates by **derived path**. The same hash may occur under different kinds. Reject unknown kinds, duplicate paths, a missing database, invalid digests, truncated data and trailing bytes. Derive paths exclusively from the table. Never accept paths supplied by the archive or construct paths from notebook titles.

First obtain the actual file length, check that `57 + H` fits and verify the directory digest. Track the bytes remaining in the payload area. For each entry, check `0 < size <= remaining` before subtracting `size`. Exactly zero bytes must remain at the end. The total payload length must not exceed `2^63−1`. Stream each entry up to its declared length and compute its digest as you copy it. Finally, confirm EOF. Work in a new, empty, private directory. Refuse to overwrite existing files or follow symbolic links. Never allocate a whole buffer based on an unverified length. On any failure, discard the staging copy and keep the archive and original library intact.

## 2. Snapshots and restore behavior

- The exporter pins a separate read transaction for each database and uses SQLite’s online backup API to create self-contained snapshots with `journal_mode=DELETE`. Each snapshot contains committed data and can be read without the `-wal` and `-shm` files or access to the original device. The two read views have no shared commit sequence number. The notes snapshot may include edits that have yet to reach the working document. Input still held in UI memory may be missing.
- The notes snapshot determines which resources to include. Unfinalized recordings in `recording_drafts` block both backup and restore. The archive excludes the working directory tree, external file bookmarks for working documents, automatic backup permissions and tasks, unfinished recording files, derived search and OCR indexes, thumbnails and device preferences. Restoring a backup does not grant access to external directories.
- Open SQLite in read-only mode on an isolated copy only after verifying the outer container and ensuring the copy cannot change. In Python, use `sqlite3.connect(path.resolve().as_uri()+"?mode=ro&immutable=1", uri=True)` with a `pathlib.Path` named `path`. Never use `immutable=1` on a live database that may receive writes. Disable extension loading and set `trusted_schema=OFF` first. Check the version and schema before querying content. Avoid executing arbitrary SQL from the backup.
- NoteGoose performs the following checks on each database. The integrity check must return a single row containing `ok`. The foreign key check must return no rows. Only after verifying resources and content does NoteGoose move the temporary directory to a new, separate destination on the same volume. It refuses to overwrite an existing destination. NoteGoose upgrades older databases on first open. Extraction alone requires no migration, version number change or database rebuild.

```sql
PRAGMA trusted_schema=OFF;
PRAGMA query_only=ON;
PRAGMA user_version;
SELECT type || ':' || name || ':' || sql
FROM sqlite_schema
WHERE sql IS NOT NULL AND name NOT GLOB 'sqlite_*'
ORDER BY type, name;
PRAGMA integrity_check(1);
PRAGMA foreign_key_check;
```

Each row of the `SELECT` above contains a single string. Encode the rows as UTF-8 in query order, join them with a single NUL byte between rows and compute the SHA-256 digest. Omit the trailing separator, preserve whitespace and leave the SQL unchanged. The fingerprints below identify the schema for each version. For current databases, the app compares the version and the array of schema SQL strings directly. For v32 it compares schema SQL with the two v33 tables excluded. For older supported databases, it compares the version and fingerprint. Even with identical columns, a rebuilt database may fail to restore if its whitespace, triggers or indexes differ.

| File | `user_version` | Schema SHA-256 |
| --- | --- | --- |
| notes.sqlite | 22 | `405ee83c0df119153608fb1c03914f363b85cf2c0526ab03c2612ad21c1a1edf` |
| notes.sqlite | 23 | `229fb4fcaa82e21cbc0109a170221e1927c93918c661c9699eef657af598d905` |
| notes.sqlite | 24 | `b64890fdd0979d17942b61641216ed97b03fdad5a99d6d850c3a092720c7928f` |
| notes.sqlite | 25, 26 | `eabe91b9784878f42ae149376205a0a1eb44f0fb3f124887ac78052dae237623` |
| notes.sqlite | 27 | `21cbea1a1c66cf3def34f7070ff46efa3455d4634b844c97782251ba7260b538` |
| notes.sqlite | 28, 29, 30 | `b4beb7aebb82ea8e98b0fb5ce50761c38383edfb434416a38e837ac2687a8121` |
| notes.sqlite | 31 | `d7ee82465044823ebfae595cfb13f109ea629e0bce13fa086b4d2ec3a34b6dda` |
| notes.sqlite | 32 | `6b95a9416f4f06744e1dee5a2e67755e5b2eb17ed603f5530ba648025c4db4f4` |
| notes.sqlite | 33 | `c1fe21ae441584033284515a54eda6c7a71d83b15ccd6ac143716953fa7e4a6e` |
| reading.sqlite | 3 | `05c2c67b12d390944b6dfc2bebba520a91bf5e525bd2e2ccb346169893d7212f` |

The tables available for queries depend on the notes database version. Audio first appeared in v23, recording drafts in v24, favorite documents and tags in v25, page bookmarks in v26 and PDF templates in v27. Version 28 added a trigger to clear linked redo branches. Version 31 introduced four tables for saved versions. Version 32 added records of documents received through sharing. Version 33 adds document and page synchronization state. The sample archive uses v32. The SQL for reading visible pages works with both versions. For earlier databases, identify the version using the table above and omit tables introduced later. The notes database can migrate from a wider range of starting versions than the archive restore process accepts.

## 3. SQLite data dictionary

The v33 notes database has 33 tables, one view and seven triggers. The reading database has four tables. The tables below list columns in physical order. Columns without a type suffix are TEXT. The suffix `:I` means INTEGER, `:B` means BLOB and `?` means the application allows a null value. SQLite permits NULL in some `TEXT PRIMARY KEY` columns of ordinary rowid tables. Readers must still reject missing identifiers and hashes. UUIDs use uppercase text with hyphens. Keep sequence numbers, relative millisecond offsets and Unix timestamps distinct.

### Documents and resources in notes.sqlite

| Table | Columns | Primary key and meaning |
| --- | --- | --- |
| `docs` | `id, metadata:B, hash?, revision:I` | `id`. `metadata` holds a Notebook, `hash` is the SHA-256 digest of the main PDF and `revision` is a nonnegative revision number that defaults to 0 |
| `pages` | `id, doc` | `id`. Maps a page UUID to `docs.id`. This table omits page numbers |
| `document_assets` | `doc, hash` | Both columns form the primary key. Retains links to PDFs, including originals that no current page references |
| `folders` | `id, parent?, name` | `id`. `parent` identifies the parent folder. NULL denotes the root. Sibling names are unique under SQLite’s NOCASE collation |
| `library` | `doc, folder?, title, trashed:I, copiedFrom?` | `doc`. One row per document. A NULL `folder` places the document at the root. A document is active when `trashed=0` and in the trash for any nonzero value. `copiedFrom` may identify the source of a copy |
| `library_favorites` | `doc` | `doc`. A row marks the document as a favorite |
| `library_tags` | `doc, key, title` | `(doc,key)`. Display `title` and sort by `key`. To derive the key, trim leading and trailing whitespace and newlines, normalize to NFC, then fold case and character width using the `en_US_POSIX` locale |
| `pdf_templates` | `id, name, hash, page:B` | `id`. The PDF template hash and a `page` encoded as a NotePage with a source page index |
| `shared_deliveries` | `id, hash, doc` | `id`. The received item’s UUID, the original input file hash and the destination document UUID. The hash allows duplicate detection on receipt and may have no corresponding library resource |
| `doc_sync` | `doc, replica, clock:B, tombstones:B, metadata:B, pending:B?` | `doc`. Replica identity, page history and an optional pending working-file update |
| `page_sync` | `page, geometry:B, content:B, ordering:B` | `page`. Geometry, content and ordering metadata for the page |

A restore into a separate library clears `doc_sync.pending`. Locally committed notes are already in the database. The restored library must not replay an interrupted write to the original working file. Use `docs.metadata` for the current page list.

### Page objects in notes.sqlite

| Table | Columns | Primary key and meaning |
| --- | --- | --- |
| `strokes` | `id, page, payload:B` | `id`. Page UUID and Stroke |
| `stroke_order` | `sequence:I, stroke` | `sequence`. `stroke` is a unique stroke UUID. A row can preserve the position of a temporarily absent stroke for undo |
| `fragment_order` | `child, rootSequence:I, branch` | `child` references `stroke_order.stroke`. Fragments from partial erasure inherit the original stroke’s drawing sequence. Compare `branch` as text |
| `text_boxes` | `id, page, payload:B` | `id`. Page UUID and TextBox |
| `page_shapes` | `id, page, payload:B` | `id`. Page UUID and PageShape |
| `image_resources` | `hash, width:I, height:I` | `hash`. Width and height of the original image in pixels |
| `page_images` | `id, page, hash, payload:B` | `id`. `hash` references `image_resources` and `payload` holds a PageImage |
| `page_layers` | `page, kind, object, position:I` | `(page,kind,object)`. Each `(page,position)` pair is unique. Positions increase from bottom to top. Slots can persist after their objects have been deleted |
| `object_locks` | `page, kind, object` | All three columns form the primary key and identify a locked LayerRef |
| `ink_clipboard` | `slot:I, page, token, payload:B, kind` | `slot` is always 1. Both `page` and `token` are UUIDs. The default kind `ink` denotes an array of Stroke values. The `objects` kind denotes an array of PageObject values |
| `element_favorites` | `id, name, count:I, payload:B` | `id`. An array of PageObject values saved as a favorite. The object count in `count` must be positive |

### Audio and edit history in notes.sqlite

| Table | Columns | Primary key and meaning |
| --- | --- | --- |
| `audio_resources` | `hash` | `hash`. A finalized original audio file |
| `doc_audio` | `id, doc, hash, payload:B` | `id`. An audio clip in the document. `hash` references `audio_resources` and `payload` holds a DocumentAudio value |
| `audio_cues` | `id, clip, offsetMS:I, payload:B` | `id`. `clip` references `doc_audio.id`, `offsetMS` is the time in milliseconds from the start of the clip and `payload` holds an AudioCue |
| `recording_drafts` | `id, doc, payload:B` | `id`. RecordingDraft contains `id`, `document`, `page` and `created` (a plist date). This table should be empty in a valid backup |
| `recording_cues` | `id, draft, payload:B` | `id`. `draft` references `recording_drafts` and `payload` holds an AudioCue. This table should be empty in a valid backup |
| `operations` | `id, doc?, revision:I?, command?, target?, inverse?, audioID?, offsetMs:I?, detail:B?, undoneBy?` | `id`. Each `(doc,revision)` pair is unique. Records the command, target, audio association and undo information. For page commands, `detail` holds a PageOperation. For a journaled stroke it may hold a replay receipt |
| `redo_stack` | `doc, undoRevision:I, operation, forward:B` | `(doc,undoRevision)`. The unique `operation` references the original operation. The `forward` field holds a RedoEntry |
| `notebook_versions` | `id, doc, label, created:I, revision:I, pageCount:I, digest, metadata:B` | `id`. `created` is a Unix timestamp in milliseconds. The `digest` verifies the original VersionHeader bytes in `metadata` |
| `version_pages` | `version, position:I, hash` | `(version,position)`. `version` references `notebook_versions.id`, `position` starts at 0 and `hash` references `version_payloads` |
| `version_payloads` | `hash, content:B` | `hash`. A CommittedPage deduplicated by content. The digest covers the original `content` bytes |
| `version_assets` | `version, kind, hash` | All three columns form the primary key. The version independently retains `pdf`, `image` and `audio` resources |

### reading.sqlite

| Table | Columns | Primary key and meaning |
| --- | --- | --- |
| `positions` | `document, anchor:B` | `document`. The default ReadingPosition |
| `visits` | `document, sequence:I` | `document`. Each `sequence` is unique. Sort in descending order to show the most recent visits first |
| `workspaces` | `session, tabs:B` | `session`. A window identifier string. The `tabs` field holds WorkspaceTabs with an ordered `documents` array of UUIDs and an optional `selected` UUID |
| `window_positions` | `session, document, anchor:B` | The two text columns form the primary key. Use this window’s ReadingPosition first. If the record is missing, fall back to `positions` |

A ReadingPosition contains `{pageID,point,alignment,zoom}`. Both `point` and `alignment` are two-dimensional points. The `zoom` value must be finite and positive. The page’s physical mapping defines the anchor coordinates. For display, invert that mapping to return to source coordinates, then apply the current page mapping. The `document` field in each visit should contain a valid UUID. There are no cross-file foreign keys between the two databases. Stale visits, windows and anchors must never create document content.

## 4. Verifying resource references

Run the following query on `notes.sqlite`. Compare its set of `(kind,hash)` pairs with the archive’s set of kinds and hashes after excluding both databases. The sets must match exactly. Collecting only objects on current pages can miss resources retained by the trash, undo history, templates and saved versions. For earlier databases, omit tables that do not yet exist, as described in Section 2.

```sql
SELECT 'pdf' AS kind, hash FROM docs WHERE hash IS NOT NULL
UNION SELECT 'pdf', hash FROM document_assets
UNION SELECT 'pdf', hash FROM pdf_templates
UNION SELECT 'image', hash FROM image_resources
UNION SELECT 'audio', hash FROM audio_resources
UNION SELECT kind, hash FROM version_assets
ORDER BY kind, hash;
```

The query sorts by kind as text to simplify set comparison. The directory in Section 1 still determines the physical order of entries. Validate the format of every hash before using it. Documents and saved versions may share original images and audio files. Retrieve their bytes by hash without decoding and re-encoding them.

## 5. Decoding BLOBs and reconstructing current documents

Structured BLOBs in the databases are Apple binary property lists. In Python, pass the raw bytes returned by SQLite directly to `plistlib.loads`. Dictionary keys are case-sensitive. Optional fields are often absent. Arrays preserve order. Sets use arrays whose order has no significance. Swift enums with associated values typically use the case name as the sole outer key. The nested dictionary uses argument labels as keys and `_0`, `_1` and so on for unlabeled arguments. Swift `Data` is a binary data value in the plist. If it contains a nested plist, decode it again. UUIDs are normally strings, and raw-value enums usually store their string values directly. Do not parse these SQLite BLOBs as JSON or compressed archives.

### 5.1 Listing and extracting pages

```sql
SELECT d.id, l.title, l.folder, l.trashed, d.revision, d.hash, length(d.metadata)
FROM docs AS d JOIN library AS l ON l.doc=d.id
ORDER BY l.trashed, l.title, d.id;

SELECT s.id FROM strokes AS s
LEFT JOIN stroke_order AS o ON o.stroke=s.id
WHERE o.sequence IS NULL;
```

The first query includes documents in the trash. To list only active documents, add `WHERE l.trashed=0` before the ordering clause. The second query should return no rows. Any stroke it returns would disappear in an inner join. Also check that every notebook has a `library` row. The `ordered_ink` view in the notes database exposes `id,page,payload,paintOrder,branchOrder`. The example below queries the base tables directly to show the ordering rules without executing the view. Pass `current_pages(db, doc)` the verified read-only connection from Section 2 and a document UUID from the first query. Each iteration yields a page description and a list of `(kind, object_dictionary)` pairs ordered from bottom to top.

```python
import plistlib

def current_pages(db, doc):
    row = db.execute("SELECT metadata FROM docs WHERE id=?", (doc,)).fetchone()
    if row is None:
        raise ValueError("missing document")
    book = plistlib.loads(row[0])
    ids = [page["id"] for page in book["pages"]]
    actual = {r[0] for r in db.execute("SELECT id FROM pages WHERE doc=?", (doc,))}
    if book["id"] != doc or not ids or len(ids) != len(actual) or set(ids) != actual:
        raise ValueError("page ownership")
    queries = [
        ("image", "SELECT id,payload FROM page_images WHERE page=? ORDER BY rowid"),
        ("shape", "SELECT id,payload FROM page_shapes WHERE page=? ORDER BY rowid"),
        ("ink", """SELECT s.id,s.payload FROM strokes AS s
                   JOIN stroke_order AS o ON o.stroke=s.id
                   LEFT JOIN fragment_order AS f ON f.child=s.id
                   WHERE s.page=?
                   ORDER BY coalesce(f.rootSequence,o.sequence),coalesce(f.branch,'')"""),
        ("text", "SELECT id,payload FROM text_boxes WHERE page=? ORDER BY rowid"),
    ]
    for page in book["pages"]:
        arg = (page["id"],)
        remaining = {}
        for kind, sql in queries:
            for ident, payload in db.execute(sql, arg):
                obj = plistlib.loads(payload)
                if ident != obj["id"] or (kind, ident) in remaining:
                    raise ValueError("object identity")
                remaining[kind, ident] = obj
        ordered = []
        slots = "SELECT kind,object FROM page_layers WHERE page=? ORDER BY position"
        for key in db.execute(slots, arg):
            obj = remaining.pop(tuple(key), None)
            if obj is not None:
                ordered.append((key[0], obj))
        ordered.extend((key[0], obj) for key, obj in remaining.items())
        yield page, ordered
```

This example relies on dictionary insertion order in Python 3.8 and later. Without explicit layer slots, place images, shapes, ink and text in that order over the paper or source PDF. If explicit slots exist, take the surviving objects in ascending `position` order, skip slots for deleted objects and append any missing objects in the default order. Stroke fragments from partial erasure inherit the original `paintOrder`. Each level of `branch` appends a zero-based sequence number encoded as eight uppercase hexadecimal digits. Sort these strings as text. The `assign_stroke_order` trigger preserves the order assigned on first insertion. The four `track_*_layer` triggers append new objects only on pages that already have explicit slots. Query `object_locks` separately. Locking and visibility are independent.

### 5.2 Key dictionaries and geometry

A `?` marks an optional key. A point has the form `{x,y}` and a rectangle has the form `{x,y,width,height}`. Coordinates and dimensions use floating-point values in page points. Reject nonfinite geometry values. Every object’s `id` must match its primary key in the object table.

- **Notebook** contains `id,title,sourceHash?,pages,coverPageID?,contents?`. Follow the `pages` array exactly for page order. Use the first page as the cover if the cover UUID is missing or matches no page. The table of contents in `contents` contains `headings,sources,sourcePages?`. Each heading contains `id,title,depth,pageID?,point?,mapping?`.
- **NotePage** contains `id,mapping,originalMapping?,retainedCrop?,assetHash?,sourceIndex?,hasSourceAnnotations?,template?,bookmarks?`. When present, `sourceIndex` is the zero-based PDF page number. Use `assetHash` to locate the PDF, falling back to the document’s `sourceHash`. If the page has no source index, use its paper type, which defaults to `blank.v1`. The spacing is 24 points for `ruled.v1` and 18 points for `grid.v1`, with a line width of 0.5 points for both. For `ruled.v2.S.Q` and `grid.v2.S.Q`, S is an integer spacing of 8 to 60 points and Q is an integer from 1 to 4. The line width is Q/4 points. Each bookmark contains `id,title,point,alignment,zoom` and uses the physical mapping for its position.
- **PageMapping** contains `crop,rotation`. Subtract the crop box origin from the source PDF coordinates to obtain `(x,y)`. Let `w,h` be the box width and height. The page origin is at the top left. Positive x points right and positive y points down. Rotations of 0, 90, 180 and 270 degrees map to `(x,h−y)`, `(y,x)`, `(w−x,y)` and `(h−y,w−x)` respectively. Swap width and height for 90 and 270 degrees. For the physical mapping, use `originalMapping` when present and `mapping` otherwise. Use `mapping` for the current display. Preserve `retainedCrop` and objects outside the crop so the crop can be adjusted later.
- **Stroke** contains `id,raw,center,outline,brush,additionalContours?,inkColor?,translation?,uniformScale?,rotation?,fragmentOf?,link?,highlightedText?,highlightGlyphs?`. The `raw` array holds samples. Each sample has `point,seconds` and optional `pressure,altitude,azimuth,estimatedMask,awaitingMask,updateIndex` fields. Both `center` and `outline` are arrays of points. Render the frozen `outline` and each ring in `additionalContours`. Rotate about the origin by `rotation` radians, multiply by the positive `uniformScale`, then add `translation`. These values default to 0, 1 and the zero vector respectively. Close all rings and fill them together in one pass using the nonzero winding rule. This preserves holes left by erasure. Do not resample `raw` or `center` to regenerate contours.
- **Brush** contains `version,width,smoothing,velocity,corner,pressureCurve,taper,aspect,angle,kind?,markerAutoStraight?`. The `kind` values are `ballpoint.v1`, `fountain.v1`, `highlighter.v1`, `brushPen.v1` and `pencil.v1`. Opacity is 0.36 for highlighter, 0.76 for pencil and 1 for the other brushes. The default InkColor is `graphite.v1` with a grayscale value of 0.1. The presets `red.v1`, `blue.v1`, `green.v1` and `yellow.v1` have sRGB values of `(214,34,54)/255`, `(42,76,188)/255`, `(18,124,70)/255` and `(1,0.84,0)` respectively. A custom InkColor uses `#RRGGBB` with two hexadecimal digits per sRGB component.
- **TextBox** contains `id,text,frame,layoutVersion,originalLayoutWidth?,inkColor?,styleRuns?,rotation?,link?`. Preserve the Unicode text and the layout version. The `styleRuns` array contains `{length,style}` entries. Measure each `length` in UTF-16 code units. Runs must cover the entire string contiguously without splitting surrogate pairs. Each `style` contains `fontName,pointSize,rgba?,underline?`. The `rgba` value is an unsigned 32-bit sRGB value in `RRGGBBAA` order. Font substitution may change the layout.
- **PageImage** contains `id,frame,resource,rotation?,link?`. The `resource` dictionary contains `{hash,pixelWidth,pixelHeight}`. Check the hash against `page_images.hash` and retrieve the original from `images`. **PageShape** contains `id,kind,start,end,color,lineWidth,rotation?,link?`. The `kind` is `line`, `rectangle` or `ellipse`. Positive object rotations are clockwise in page coordinates and measured in radians. A LayerRef contains `{kind,id}` with `kind` set to one of `image,shape,ink,text`. A PageObject wraps an object in its corresponding enum case, for example `{"ink":{"_0":Stroke}}`. Optional links target a document page UUID or a web page. Read their values during extraction without visiting websites automatically.
- **DocumentAudio** contains `{id,name,resource}`. The `resource` field contains `hash,container,durationMS`. Supported container names are `m4a,wav,aiff,caf,mp3,aac`. The duration in milliseconds must be positive. Check the hash against `doc_audio.hash` and retrieve the original from `audio`. **AudioCue** contains `{id,page,stroke?,time}` with `time` encoded as `{clip,offsetMS}`. Sort cues by clip row order, then by relative time within the clip. After edits, cues may still reference deleted pages or strokes. When extracting the current snapshot, keep only cues whose target pages still belong to the document.

```sql
SELECT kind,object FROM object_locks WHERE page=:page;
SELECT title FROM library_tags WHERE doc=:doc ORDER BY key;
SELECT a.id,a.hash,a.payload,c.offsetMS,c.payload
FROM doc_audio AS a LEFT JOIN audio_cues AS c ON c.clip=a.id
WHERE a.doc=:doc ORDER BY a.rowid,c.offsetMS,c.rowid;
```

Bind the appropriate UUIDs to the SQLite named parameters `:doc` and `:page`. The audio left join can return multiple rows per clip. Group these rows by `a.id`. A null cue means the clip has no time markers.

## 6. Extracting a saved version independently

Each named version is a complete snapshot. A page in a saved version may share a UUID with a current page yet contain entirely different content. Multiple versions can reference the same hash. Fetch pages exclusively through the selected version’s ordered references.

```sql
SELECT id,label,created,revision,pageCount,digest,metadata
FROM notebook_versions WHERE doc=:doc ORDER BY created DESC,rowid DESC;

SELECT p.position,p.hash,b.content
FROM version_pages AS p JOIN version_payloads AS b ON p.hash=b.hash
WHERE p.version=:version ORDER BY p.position;

SELECT kind,hash FROM version_assets WHERE version=:version ORDER BY kind,hash;
```

Bind `:version` to a version UUID from the first query. Perform these checks in order for each version.

1. Compute the SHA-256 digest of the original `metadata` BLOB and compare it with `digest`. The decoded **VersionHeader** contains `document,revision,audio,cues,tags,pages`. The `document` field holds a complete Notebook. The `audio`, `cues` and `tags` fields each hold an array. The `pages` field holds an **ordered array of page content digest strings**. The header’s `document.id` and `revision` must match the database row’s `doc` and `revision`.
2. The second query must return exactly `pageCount` rows. This count must be positive and equal both `len(header["pages"])` and `len(header["document"]["pages"])`. Positions must be consecutive from 0. Each row’s `hash` must match both the corresponding value in `VersionHeader.pages` and the hexadecimal SHA-256 digest of the raw `content` BLOB.
3. Decode `content` as a **CommittedPage** with keys `page,strokes,textBoxes,images,shapes,layerOrder,lockedRefs?`. The `page` field holds a complete NotePage and must match the page description at the same position in `document.pages`. The remaining fields hold arrays of objects, an array of LayerRef slots and an optional set of locked references. Apply the stacking rules in Section 5. Do not join the current object tables such as `strokes`.
4. The third query must return exactly the resources this version needs. For PDFs, include `document.sourceHash` and the PDF referenced by every page with a source index. For images, collect each `resource.hash` from each page’s `images` array. For audio, collect each `resource.hash` from `header.audio`. Deduplicate by kind and hash. The originals remain in the container’s three resource directories.
5. Export the version only after all checks pass. When restoring a version, NoteGoose imports a separate copy and may assign new UUIDs. For archival extraction, preserve the original links between version, document and page identities.

Use the Python function below as part of this validation sequence. It returns the saved header and page contents. The caller must also verify that primary keys are present, check the database schema and validate the resources.

```python
import hashlib
import plistlib

def read_version(db, doc, version):
    row = db.execute(
        "SELECT revision,pageCount,digest,metadata FROM notebook_versions WHERE id=? AND doc=?",
        (version, doc)).fetchone()
    if row is None or hashlib.sha256(row[3]).hexdigest() != row[2]:
        raise ValueError("version digest")
    header = plistlib.loads(row[3])
    book = header["document"]
    if (book["id"] != doc or header["revision"] != row[0] or
            not (0 < row[1] == len(book["pages"]) == len(header["pages"]))):
        raise ValueError("version header")
    sql = """SELECT p.position,p.hash,b.content FROM version_pages p
             JOIN version_payloads b ON b.hash=p.hash
             WHERE p.version=? ORDER BY p.position"""
    pages = []
    for i, digest, raw in db.execute(sql, (version,)):
        if (i != len(pages) or i >= row[1] or digest != header["pages"][i] or
                hashlib.sha256(raw).hexdigest() != digest):
            raise ValueError("version page digest")
        page = plistlib.loads(raw)
        if page["page"] != book["pages"][i]:
            raise ValueError("version page ownership")
        pages.append(page)
    if len(pages) != row[1]:
        raise ValueError("missing version page")
    return header, pages
```

## 7. Undo, redo and extraction limits

The local revision number in `docs.revision` can change on import, rename, tag edits, undo or redo. It need not equal the number of strokes, saved versions or rows in `operations`. The object tables and page metadata in Section 5 determine the currently visible content. These queries identify the next candidates for undo and redo.

```sql
SELECT id,revision,command,target,inverse,detail,audioID,offsetMs
FROM operations
WHERE doc=:doc AND undoneBy IS NULL AND command NOT IN ('undo','redo')
ORDER BY revision DESC LIMIT 1;

SELECT undoRevision,operation,forward FROM redo_stack
WHERE doc=:doc ORDER BY undoRevision DESC LIMIT 1;
```

- For `addStroke`, both `id` and `target` are the stroke UUID. The `inverse` text is `removeStroke` and `detail` may be null or contain a 32-byte SHA-256 receipt identifying the original capture. Treat the receipt as opaque. Replaying a stroke after a crash must respect earlier erasure and undo. The private ink journal stays on the original device. Only committed strokes and their history enter a library snapshot. Page commands generally store structured inverse operations in `detail`, which decodes as `PageOperation{request,focus,inverse?}`. The `request` field holds the original PageCommand enum value, `focus` is the focused page UUID and `inverse` is a PageInverse enum value. The audio fields identify an associated clip or recording draft and the offset.
- For example, the inverse of a page deletion may contain an array under `_0` in the `restorePages` case. Each SavedPage entry contains `page,index,ink,layers?,shapes?,images?,textBoxes?,lockedRefs?`. Each RemovedStroke in `ink` contains `id` and `payload`, an embedded binary Stroke plist. For bulk object replacement, the `objects` case contains `page,remove,install,order`. These fields represent the page UUID, an array of LayerRef values to remove, an array of PageObject values to install and the layer slots respectively. Preserve the original `detail` bytes whenever their meaning is unknown.
- Undo sets the original row’s `undoneBy` to the undo operation and saves a `RedoEntry{effect,focus}` in `redo_stack`. The `effect` field holds the PageInverse to reapply. Redo clears `undoneBy` on the original row and removes the corresponding stack entry. Both undo and redo also write to `operations`. After a new edit, `clear_redo_branch` clears the document’s redo branch.
- A `transferPages` command spans two documents. Each operation references the other operation’s ID. The `transfer` inverse carries a PageTransfer and a `forward` flag. PageTransfer contains `source,destination,sourceOperation,destinationOperation,entries,destinationSlot,sourceFocus,destinationAnchor,replacement?,sounds`. Each item in `entries` contains `slot,original,received`. Each item in `sounds` contains `original,received,cues`. Before a new edit, `clear_transfer_branches` recursively clears dependent redo branches in related documents. Replaying the operations of a single document cannot reliably reconstruct this shared state.
- Retain both databases and all resources to preserve undo branches, templates, favorites, clipboard contents and saved versions. Extracting only the current pages and attachments loses this library-level information. Explicitly report missing resources, inconsistent identities, unknown schemas and digest mismatches. If you salvage readable content, save it separately and list all missing items. Never present a partial result as a fully restored library.

## 8. Implementation references

See `Packages/NativeDocumentIO/LibraryArchive.swift` for container reading and writing, `Packages/Persistence/LibraryBackup.swift` and `Packages/Persistence/SQLite.swift` for snapshots and restore checks, and `Packages/Persistence/NotebookStore.swift` and `Packages/Persistence/NotebookVersions.swift` for schemas and versions. See `Packages/DocumentCore/PageLayers.swift` and `Packages/Persistence/PageCommands.swift` for object order and undo. All paths are relative to the NoteGoose source root. The standalone format package omits the application source code. A reader only needs to handle file bytes, property lists, SHA-256 and SQLite.
