# NoteGoose file formats

**Your notes should outlive the app.** You can read, edit and rebuild an individual notebook independently. You can also extract the original PDFs, stored images and audio, page order, text, stroke samples and vector outlines separately. A compatible implementation can do all of this without launching NoteGoose, contacting a server or obtaining a decryption key.

This specification covers files written by NoteGoose 0.5.4 (build 13). The container signature uses version 1. Notebook manifests support versions 1 through 16. The app uses SQLite schema 33 for notebook content and 3 for reading state. The bundled sample backup retains schemas 32 and 3. These versions are independent. Readers and writers should first verify the file signature, manifest version and resource digests. Start with a copy of your document.

[Ink, coordinates and SVG](docs/format/INK.md) · [Library backups, databases and queries](docs/format/BACKUP.md) · [Two hand-written JSON files](Examples/Hello/)

## 1. Build a notebook from text

Run the commands in the directory containing this document and `Tools`. You can use either the repository root or the extracted standalone format package. The tools require Python 3.9 or later and use only the standard library. On Windows, you can replace `python3` with `py -3`. Choose **new, unused names** for output files and directories. Their parent directories must already exist. Work on a copy after the app has finished saving and closed the document. Leave the original untouched while it syncs.

```sh
python3 -B Tools/notegoose_pack.py --from-json Examples/Hello Hello.ngexport
python3 -B Tools/notegoose_extract.py Hello.ngexport Hello-source
```

You can inspect the entire input in [manifest.json](Examples/Hello/manifest.json) and [000001.json](Examples/Hello/pages/000001.json). The first file defines the document identity and page order. The second describes a blue rectangle on grid paper. In a copy, change `document.title` to your own title and `shapes[0].color` to `red.v1`, then generate an exchange file under a different name. This example requires no existing notebook, hidden template, font file or binary resource. When using the example to create a separate work, generate a fresh set of UUIDs and update all references to match.

To try a custom color, change the same rectangle’s `color` to `"#0ae0f7"`. Build a file with `--from-json` and extract it again. The rectangle’s color should be `"#0AE0F7"` and the manifest `version` should be 13. With the `red.v1` preset, this example stays at v1.

You can also start with files written by the app.

```sh
python3 -B Tools/notegoose_extract.py Examples/Sample.ngexport Book
python3 -B Tools/notegoose_to_svg.py Book Ink
python3 -B Tools/notegoose_pack.py Book Restored.ngexport
python3 -B Tools/notegoose_extract.py Examples/Sample.notegoose Working
python3 -B Tools/notegoose_extract.py Examples/Sample.ngbackup Library
```

| Goal | Where to look |
| --- | --- |
| Read or edit the source data for a notebook | `Book/manifest.json` and `Book/pages/000001.json`, etc. Page files are numbered in page order starting at 1. |
| Preserve the original binary records | The matching `.plist` files. The manifest omits the outer digest. By default, the packer and SVG converter read these files and ignore the JSON. |
| Extract original attachments | `Book/assets/*.pdf`, `Book/images/*.png` or `*.jpg`, and `Book/audio/*`. Filenames use hashes from the manifest and audio extensions identify the container. The tools preserve the original encoding. |
| Extract vector ink | Transparent overlays such as `Ink/000001.svg` omit the paper, text, shapes, images and PDF. The files may still contain obscured or cropped content. |
| Recover library data | `Library/notes.sqlite`, `reading.sqlite`, the resource subdirectories, `archive.plist` and `archive.json`. In a backup, image and audio filenames consist solely of the digest. See the [database guide](docs/format/BACKUP.md). |

**Choose the input for editing.** Edit the JSON in a working copy of `Book` and run `python3 -B Tools/notegoose_pack.py --from-json Book Changed.ngexport`. This mode ignores the old plist files, re-encodes every page, recomputes page sizes and digests, and uses the `revision` you supplied. If you change notebook content, increment `revision` accordingly and test the result in a separate library. Importing a notebook may reassign duplicate identifiers. A higher `revision` never grants permission to overwrite a document on another device.

- `--from-json` accepts UTF-8 JSON with no duplicate keys, nulls or nonfinite numbers. The current notebook model uses only dictionaries, arrays, strings, booleans, integers and real numbers. Avoid JSON editors that round large integers. If the notebook uses no media, you can omit `entries` and the tool will construct it in page order. If you supply it, page entries must follow the same order as their descriptors. Media references, byte counts and digests must remain valid. Page filenames use at least six decimal digits for the page number. A new source directory needs only the referenced files.
- The default mode preserves bytes. For an ordinary `.ngexport` written by the app, the packer can reassemble unedited plists and original resources into a byte-for-byte copy. When converting a working package to an exchange file, it removes the package-only fields `fileWriter`, `readingPosition`, `inkClock`, `pageInkClocks` and `pageStructure`. It omits resources kept solely to recover deleted pages and re-encodes the manifest. It leaves existing working packages, backing databases and backups untouched.
- The tools check the container structure, digests, ordering and selected object relationships. They never follow web links, execute SQL or decode media. They do not automatically reflow text, update brush geometry or recalculate scaling. When editing text, adjust style runs and frame height together. In the synthetic sample, you can replace the single line `NoteGoose sample` with `Open format test` and keep the original frame height.
- Original PDFs may contain unselected pages, annotations, forms or signatures. Partial erasure, masking and cropping cannot guarantee removal of the original data from every copy. Treat recovery and external sharing as separate tasks. Consider the privacy of deleted content and earlier revisions when keeping working packages and backups.

## 2. What each file stores

| File | Structure | What you can reconstruct |
| --- | --- | --- |
| `.notegoose` | A directory package containing `Manifest.ng` and `Objects/` | The last successfully published snapshot of one notebook, possibly with a reading anchor and writer ID |
| `.ngexport` | An uncompressed stream of length-delimited records | The same kind of editable snapshot and its referenced resources, suitable for transferring a notebook or building one independently |
| `.ngbackup` | A separate directory of entries, two SQLite snapshots and resources | The documents covered by the backup, library organization, persisted operations, historical versions and associated originals. See [BACKUP.md](docs/format/BACKUP.md) for the full rules. |

An individual notebook snapshot excludes the library’s version tree, the full undo and redo history, uncommitted input and recording drafts that have yet to be finalized. The local database and working package can temporarily diverge after a database commit and before writeback completes. PDF and PNG exports are useful for viewing. Keep editable snapshots and backups for recovery. Stroke samples may omit sensor fields. Partial erasure, resampling or editing may discard some of the original input points.

### Common encoding rules

- Offsets start at 0 and ranges exclude the upper bound. Ranges contain no extra padding, line breaks or separators. Standard binary property lists start with `bplist00`. The container determines the root object type. Hashes cover the **original bytes**. A digest prefix occupies 32 bytes. A digest stored as text in a record consists of 64 lowercase ASCII hexadecimal digits. Object keys and filenames are case-sensitive. Digests detect inconsistencies and provide neither encryption nor authentication.
- A trailing `?` denotes an optional key. Arrays preserve order. Sets are encoded as arrays whose element order has no meaning. Dictionary key order carries no application semantics. Different encodings of the same plist value can still yield different digests. UUIDs use the standard uppercase, hyphenated 8-4-4-4-12 form. Integers have signed 64-bit semantics. Length prefixes use big-endian UInt64. Never treat a boolean as an integer. A Double must be finite.
- A `Point` is `{x,y}` and a `Box` is `{x,y,width,height}`. All measurements use points. Dimensions must be positive. The model places the origin at the top left of the page. Coordinates increase to the right and downward. Page rotations use degrees and object rotations use radians. See [INK.md](docs/format/INK.md) for coordinate transforms.
- Files are independent of app accounts, database row IDs and device paths. Never use titles, links or arbitrary strings from an archive as output paths. Stop and preserve the original if you encounter an unknown container version, record type or required semantic feature. Readers and writers must preserve unrecognized optional data and report an error if they cannot safely rewrite it. When the same working package is updated, NoteGoose preserves unknown optional top-level manifest values. This does not guarantee preservation of extensions inside pages, nested records or a new export.

### Working package

```text
Example.notegoose/
    Manifest.ng          SHA256(M) || M
    Objects/
        <sha256>         Original bytes with this digest, no file extension
```

`M` is a notebook manifest of 1 to 16,777,216 bytes. The first 32 bytes of `Manifest.ng` contain the SHA-256 digest of all remaining bytes. The directory format has no magic number or manifest length prefix. Strip the digest before passing the manifest to a plist parser. Access objects only by digests listed in the manifest. Unreferenced older objects, unrelated files and temporary files fall outside the current notebook. A directory scan alone must never bring them into a new copy. Each object should be a regular file. Verify both its size and its digest.

To create a working package, first write each complete, verified record to `Objects/<sha256>`. Reuse identical content by digest. Publish `Manifest.ng` atomically as the last step. Maintaining an existing package also requires file coordination, conflict detection and a consistent local binding. An external location may temporarily retain objects from a previous generation. Retry if the manifest lags behind or objects have yet to arrive. Never write back a page as blank because its object is missing. For a first implementation, start by generating a new exchange file.

### Notebook exchange stream

| Byte range | Contents |
| --- | --- |
| `[0,10)` | ASCII `NOTEGOOSE` followed by the single byte `01`. The full hexadecimal sequence is `4e 4f 54 45 47 4f 4f 53 45 01`. |
| `[10,18)` | Big-endian UInt64 manifest length L, from 1 to 16,777,216 bytes |
| `[18,50)` | Raw SHA-256 digest of the next L bytes |
| `[50,50+L)` | Notebook manifest M, a binary plist with a dictionary root |
| `[50+L,EOF)` | Contiguous payloads in `M.entries` order |

Entry i starts at `50 + L + sum(size[0:i])` and occupies `size[i]` bytes. No filename, separate length or second digest precedes the payload. Check every length addition for overflow. The computed end of the payloads must equal the file length. Each record occupies its own segment even when two records have identical content. Never open `.ngexport` as ZIP or SQLite.

### Library backup stream

The signature consists of the 16 ASCII bytes of `NOTEGOOSELIBRARY` followed by a single `01` byte. An 8-byte big-endian length and a 32-byte directory digest follow. The directory starts at offset 57 with the root array `[{kind,hash,size}]`. Read strictly in directory order. The content database and reading database must each appear exactly once. See [BACKUP.md](docs/format/BACKUP.md) for the full table descriptions, versions, BLOB dictionaries, historical pages and SQL examples.

## 3. Notebook manifest M

| Key | Type and rules |
| --- | --- |
| `version` | Integer feature version from 1 through 16. Choose it using the table below. |
| `revision` | Current revision, an integer from 0 through 2⁶³−2. Never use this value to count strokes or decide whether another writer’s changes conflict. |
| `document` | A `Notebook` dictionary, described in the next section |
| `entries` | An array of `Entry` records whose order determines the payload order |
| `tags?` | Array of tag strings. Trim leading and trailing whitespace and newlines, then normalize to NFC. Reject empty strings and control characters. Tags must be unique after case and character-width folding with the en_US_POSIX locale. |
| `audio?`, `cues?` | Arrays of audio clips and time cues, described in section 5. Omitted arrays default to empty. |
| `fileWriter?` | UUID of the writer that published the working package. It identifies local writebacks. A new writer must never assume an existing writer’s identity. |
| `readingPosition?` | Current reading anchor in a working package, `{pageID,point,alignment,zoom}`. The point uses current page coordinates, alignment gives the relative position in the viewport and zoom must be positive. Page bookmarks and the full reading database state are separate. |
| `inkClock?` | Legacy working-package merge history stored as one binary plist. Read for compatibility with v0.2 files; new writers use `pageInkClocks`. See [ink synchronization](#ink-synchronization). |
| `pageInkClocks?` | Optional dictionary from page UUID to `{sha256, size}`. The object holds that page's binary-plist merge register. This field requires at least version 14. Readers can render or export without these objects. |
| `pageStructure?` | Working package only. A `{sha256, size}` reference to an immutable [page structure archive](#page-structure) of 1 to 134,217,728 bytes. Requires version 16. |

Each `Entry` is a dictionary `{kind,key,sha256,size}`. The size is a positive integer giving the payload length in bytes. The cumulative length must fit in UInt64. Each `(kind,key)` pair must be unique. Objects with identical payload hashes can have distinct identities.

| kind | key | Payload |
| --- | --- | --- |
| `page` | Page UUID | A `CommittedPage` binary plist of at most 134,217,728 bytes |
| `pdf` | Same as sha256 | The original PDF bytes, preserved without redrawing the page |
| `image` | Same as sha256 | Stored PNG or JPEG bytes |
| `audio` | Same as sha256 | The container bytes of recorded or imported audio |

When writing a complete notebook, the app emits all pages first, followed by three groups of resources in order, `pdf`, `image` and `audio`. It deduplicates each group and sorts it by ascending hash. Read entries in the actual order in the manifest. Filtering for `page` entries must produce a key sequence that matches `document.pages[].id` exactly. **Each page record’s `page` descriptor must also equal the complete descriptor at the same position in the manifest.** Inserting, moving or copying pages requires more than renaming files. For each copy, assign fresh UUIDs to the page and its objects. Remap layers, locks, links to copied targets and audio relationships.

### Choosing the manifest version

Use the highest version required by any feature present. The current decoder supports versions 1 through 16. Track the manifest version independently of the brush version, text layout version, SQLite schema version and final byte of the container signature.

| Minimum version | Feature or condition |
| ---: | --- |
| 1 | Basic documents, ink, text, images, shapes and layers |
| 2 | Any object has a rotation key, even when the value is 0 |
| 3 | Nonempty lockedRefs |
| 4 | A page has originalMapping |
| 5 | An object has a link |
| 6 | Audio clips or time cues |
| 7 | Document tags |
| 8 | A page has bookmarks |
| 9 | A page has retainedCrop |
| 10 | Custom contents or coverPageID |
| 11 | A text box has styleRuns |
| 12 | A text box has layoutVersion 4 |
| 13 | A stroke, shape or text box uses a custom `#RRGGBB` value for InkColor |
| 14 | The working manifest carries `pageInkClocks` instead of the legacy `inkClock` |
| 15 | A page clock uses `{strokes, objects}` and hybrid logical timestamps |
| 16 | A working package references a page structure archive |

When `--from-json` encounters a custom color, it automatically raises a supported earlier manifest version to v13. Per-page clock objects require v14 or later. With preset colors alone, it preserves the input version. When reading a binary notebook, the tools reject custom colors in v1 through v12 and stop. Readers that support only v12 or earlier cannot open notebooks with custom colors.

Document new features, read and write constraints and compatibility limits for future extensions. Add standalone samples and regression tests. Skipping a record can lose its meaning. Preserve the original file before handling a future version.

## 4. Documents and pages

A `Notebook` contains `id`, `title` and `pages`. Optional fields are `sourceHash`, `contents` and `coverPageID`. The title must remain nonempty after trimming whitespace. The `pages` field holds a nonempty, ordered array of `NotePage` objects with unique page UUIDs. The first page serves as the default cover. Select an explicit cover by page UUID. Page numbers come from array positions. Always use the UUID for page identity.

| NotePage key | Meaning |
| --- | --- |
| `id` | Page UUID, independent of its position in the document |
| `mapping` | Current `{crop: Box, rotation: Int}`. Rotation must be 0, 90, 180 or 270. |
| `originalMapping?` | Original physical page mapping. If absent, use mapping. If present, it must differ from the current mapping. A different crop also requires retainedCrop. |
| `retainedCrop?` | Rectangle in source coordinates containing both the physical page crop and the current crop. Content outside the visible area may still exist. |
| `sourceIndex?` | Page index in the referenced PDF, starting at 0. The physical mapping of the PDF page should match that of this page. |
| `assetHash?` | Preferred PDF hash for this page. If omitted, fall back to `document.sourceHash`. A page without sourceIndex must omit assetHash. |
| `hasSourceAnnotations?` | Boolean flag for source PDF annotations. The original annotations remain in the PDF. |
| `template?` | Paper for a non-PDF page, blank by default. PDF pages display the PDF. |
| `bookmarks?` | Array of bookmarks on this page, described below |

The set of PDF entries is the union of the hashes resolved for all PDF pages and `document.sourceHash`, if present. Retain the primary original even if you remove every page that references it. Inserting a sheet of paper requires no placeholder PDF. The built-in paper types are `blank.v1`, `ruled.v1` and `grid.v1`. The latter two use a line width of 0.5 pt with default spacing of 24 and 18 pt respectively. Custom types use `ruled.v2.S.Q` or `grid.v2.S.Q`. S is an integer spacing from 8 to 60 pt, and Q ranges from 1 to 4 for a line width of Q/4 pt.

A bookmark `{id,title,point,alignment,zoom}` has an ID unique within the document. The point uses **original physical page** coordinates and must lie within the retained area. First convert it to source coordinates using the physical mapping, then place it on the page using the current mapping. Both x and y of alignment must lie in the range 0 to 1 inclusive. The zoom must be finite and positive. The title must be nonempty and contain no null characters.

`contents` has the form `{headings,sources,sourcePages?}`. The sources form a set of source hashes. The sourcePages dictionary maps source identifiers to sets of original page indices. The headings form an array in preorder, with each item encoded as `{id,title,depth,pageID?,point?,mapping?}`. IDs must be unique. Titles must be nonempty and contain no null characters. Depth starts at 0, has a maximum of 255 and can increase by at most one level between consecutive items. Groups may omit a target. A pageID, when present, must refer to a page in the document. If a mapping is supplied, use it to convert the point to source coordinates before applying the current mapping. Otherwise, use the page point directly.

## 5. Page records, layers, import and media

Each `CommittedPage` root dictionary requires `page` and five arrays, `strokes`, `images`, `shapes`, `textBoxes` and `layerOrder`. It may also contain `lockedRefs`. Write empty arrays as `[]`. Pages and all four types of current objects share a single set of UUIDs that must be unique across the document. Each object has an `id` and may include `rotation` and `link`. See the [ink specification](docs/format/INK.md) for stroke placement.

### Layers and links

- A `LayerRef` is `{kind,id}`, where kind is `image`, `shape`, `ink` or `text`. The layerOrder array lists slots from bottom to top without duplicates. First place objects that still exist into their slots. Then append unlisted images, shapes, strokes and text in that order, preserving the original array order within each group. A slot may remain after object deletion. Never recreate a deleted object from a slot.
- `lockedRefs` is a set of references to existing objects. A lock restricts editing and leaves visibility unchanged.
- An object link is a dictionary with exactly one branch. A page link looks like `{"page":{"_0":"10000000-0000-4000-8000-000000000002"}}` and a web link looks like `{"web":{"_0":{"relative":"https://example.org/note"}}}`. The app currently accepts HTTP and HTTPS URLs with a host. Independent readers should never fetch these URLs. If a target page disappears, preserve the link data and report that navigation is unavailable.
- Objects other than ink rotate about the center of their bounding box. Positive angles rotate clockwise. Lines encode direction through their endpoints and omit rotation. The transformed bounds of shapes, text and images must fit within the retained area. Include the stroke width when checking a shape’s bounds.

### Object colors

`strokes[].inkColor`, `shapes[].color` and `textBoxes[].inkColor` share the `InkColor` string format. Shapes require an explicit color. Strokes and text boxes default to `graphite.v1` when the color is absent. The five case-sensitive presets are `graphite.v1`, `red.v1`, `blue.v1`, `green.v1` and `yellow.v1`. See the [ink specification](docs/format/INK.md) for color components and rendering rules.

Write custom values as `#RRGGBB`. Encode the 8-bit sRGB components in red, green, blue order, using two uppercase ASCII hexadecimal digits per component. Readers also accept lowercase digits. Shorthand, whitespace, alpha channels and other color names are invalid. The brush controls highlighter opacity. Text style runs still store `style.rgba` as a separate 32-bit integer. Using that field alone requires only the existing text style and layout versions.

### Text

A `TextBox` contains `id,text,frame,layoutVersion` and may include `inkColor,originalLayoutWidth,rotation,link,styleRuns`. The frame is a Box. Text must remain nonempty after trimming whitespace. The layout width must exceed 8 pt. The current default font is PingFangSC-Regular at 18 pt. The default color is graphite. Font substitution and line-breaking engines may change the appearance. When the original font is available, the frame height must match the app’s measurement.

| layoutVersion | Rules |
| --- | --- |
| 1 | Omit styleRuns and originalLayoutWidth. Lay out text at the frame width. |
| 2 | Omit styleRuns and include originalLayoutWidth. |
| 3 | Require styleRuns. Scale fixed line spacing by the ratio of each paragraph’s largest font size to 18 pt. |
| 4 | Use natural line height computed from glyph ascent, descent and nonnegative leading. The styleRuns field is optional. |

The layout width is `originalLayoutWidth ?? frame.width`. If the original width is present, scale the laid-out text uniformly by `frame.width / originalLayoutWidth`. Layout includes 4 pt of padding on each side. Versions 1 through 3 use a 26 pt line height and a baseline 20 pt below the top of each line. Multiply both values by the paragraph’s font size ratio, which defaults to 1 for unstyled text. A single line has a default height of 34 pt. Exact line breaks depend on font metrics. Pixels may differ across platforms.

Each style run is `{length,style}`. Measure length in **UTF-16 code units**. Runs must have positive lengths, cover the text continuously without gaps and preserve surrogate pairs. The style requires `fontName,pointSize` and may include `rgba,underline`. A font name must be nonempty, contain no control characters and fit in 255 UTF-8 bytes. Font sizes range from 1 to 512 pt. Color is an unsigned 32-bit sRGB value in `RRGGBBAA` order. If omitted, it inherits the text box color. Underline defaults to false.

### Images, shapes and audio

- A `PageImage` contains `id,resource,frame,rotation?,link?`. Its resource is `{hash,pixelWidth,pixelHeight}`. Apply orientation metadata when determining the pixel dimensions. The frame preserves the pixel aspect ratio. The app currently accepts single-frame PNG and JPEG files up to 64 MiB and 48 million pixels. The set of image entry hashes must exactly match the images used across all current pages.
- A `PageShape` contains `id,kind,start,end,color,lineWidth,rotation?,link?`. The kind is `line`, `rectangle` or `ellipse`. The two `Point` values specify line endpoints or opposite corners of the bounding box. The points must be distinct. Rectangles and ellipses must span both axes. The `lineWidth` must be positive and `color` must be an `InkColor` string.
- Each audio clip is `{id,name,resource}`. Clip UUIDs must be unique and names nonempty. The resource is `{hash,container,durationMS}`. Supported containers are `m4a,wav,aiff,caf,mp3,aac`. Divide the frame count by the sample rate, multiply by 1000 and round to the nearest integer millisecond. The resulting duration must be positive. Multiple clips may reference the same original. The set of audio entries should match the set of originals used by the clips.
- Each cue is `{id,page,stroke?,time}`. A cue UUID must be unique within the cue array. The time field is `{clip,offsetMS}`. The clip field references a clip UUID. The offset is an integer number of milliseconds from 0 through durationMS, including the endpoint. The page field references a page UUID. A cue may reference a stroke that becomes invisible after editing. A cue and a stroke may share a UUID.

## 6. Validation and implementation limits

Start in an empty directory. Validate the full directory of entries, remaining length, duplicates, reference sets and digest of each segment before parsing objects and publishing the result. If any check fails, leave the source untouched and never substitute blank pages for missing pages. Even with an unchanged manifest, objects can disappear. A single read during synchronization offers no cross-device transaction guarantee. Preserve links and unknown fields without executing their contents.

The reference implementation copies each payload in chunks of at most 1 MiB. It converts one page at a time and parses the manifest in memory. Expanding JSON and using temporary copies during compilation require extra disk space. To limit malformed input, the tools cap binary plist nesting at 64 levels and apply additional bounds to the expanded structure. JSON input limits are 128 MiB for a manifest and 1 GiB per page. These limits belong to the tools. The tools stage output directories under the same parent and rename them into place. Creating an exchange file requires hard link support on the target filesystem. Use a separate, writable local directory with ample free space and no concurrent changes. Forced termination or a power loss may leave temporary files behind.

The Python tools cover only a subset of the device’s checks for geometry, fonts, media decoding, SQLite recovery and database migration. A matching SHA-256 digest cannot establish trust in an input. Process unfamiliar attachments in a restricted environment. When moving a document between applications, verify the pages, attachments and ink. Different renderers can produce different pixels.

## Reference tools license

The Python source code in `Tools/` is licensed under the [Mozilla Public License 2.0](LICENSE) (`MPL-2.0`).

## Ink synchronization

The optional merge metadata belongs to a working package. The page objects contain the complete visible document. A v0.2 file stores one binary plist in `inkClock`. A v0.3 file stores one immutable object per page and lists `{sha256, size}` under `pageInkClocks`; manifest version 14 marks that layout. Version 15 changes each page clock object to `{strokes, objects}` and adds hybrid-logical timestamps. An older app rejects the newer version instead of ignoring the clock. New writers do not emit `inkClock`. The extractor preserves the original manifest in `manifest.plist`, omits both clock fields from editable JSON, and ignores the clock objects because they are not in the entry list. Exchange files omit them.

In 0.5.4, a page with no stroke history and only the initial empty layer order and locks can omit its entry in `pageInkClocks`. A missing entry leaves the page content intact. Writers must preserve deletion markers and the history of edits that return the layer order or locks to an empty value.

For `inkClock`, the outer plist array alternates page UUIDs and their registers. For `pageInkClocks`, each v15 or v16 clock object is one page archive with a `strokes` register and an `objects` register. Each stroke register array alternates an original stroke UUID and a dictionary. Group partial-erase fragments under their original `fragmentOf` UUID. Each object register key is `image:<uuid>`, `shape:<uuid>`, `text:<uuid>`, `order` or `locks`. The special page UUID `00000000-0000-0000-0000-00000000A0D0` holds `clip:<uuid>` and `cue:<uuid>`. Each dictionary holds the following fields.

| Field | Meaning |
|---|---|
| `position` | Original paint rank. Break ties by uppercase UUID in ascending order. |
| `generation` | Starts at zero and increases on a change to this stroke family. |
| `visibility` | Starts at zero. An erase advances it to an odd number and an explicit restoration advances it to the next even number. |
| `hash` | SHA-256 bytes of the ordered family encoded as a Swift JSON array with sorted keys and unescaped slashes. An empty byte string is a deletion marker. |
| `parent?` | Previous family hash for an edit or restoration. |
| `time?` | Hybrid logical time in milliseconds. Zero means a clock written before v15. A larger value wins after visibility; generation, hash and UUID break ties. |

A greater visibility counter wins, then a greater hybrid logical time, then a greater generation, then the lexicographically greater hash. Objects with equal versions are identical; if the hashes differ, one deterministic winner is published and the other page state remains in version history. A missing entry alone cannot erase ink. The app keeps disputed states in its version history. Images, audio and linked objects merge per object; concurrent changes to the same object use the timestamp and deterministic tie-break. Independent editors should create a new exchange snapshot rather than reuse stale merge metadata. The reference implementation is in `Packages/Persistence/LiveInk.swift`.

## Page structure

**Compatibility policy.** The current working format is v16. Changes that affect how a reader interprets, merges or deletes content require a version gate. An older writer must preserve the original and refuse to rewrite versions beyond its supported range. Optional, self-contained top-level values are carried forward when updating the same working package. Use a higher format version for new semantics, including any new references to content or resources.

The upgrade suite reads working files produced by 0.1 through 0.5.2, writes an additional page and stroke and checks the result in an empty library. An absent ink timestamp is interpreted as zero only in the older single-block and bare page-register layouts. A malformed timestamp, a missing modern timestamp or a per-page clock below v14 fails validation. Opening a document alone does not require rewriting it to the latest format.

NoteGoose writes page history to v16 working packages. Older readers must reject v16. To render a notebook, follow the ordered pages in `document.pages` and the matching `page` entries. Never append pages from the recovery history to that list.

The `pageStructure` reference points to a binary plist in `Objects/<sha256>`, outside the ordered entry stream. Verify its length and digest before use. If a transfer is incomplete, wait for the missing objects before merging or writing. A format 1 archive contains the following fields.

| Field | Meaning |
| --- | --- |
| `format`, `document`, `revision` | Archive format number, notebook UUID and snapshot revision |
| `clock` | A dictionary with `values` mapping replica identifiers to counters |
| `pages` | Current page records with `id`, `page`, `order`, `contentHash`, `resources` and `clock` |
| `tombstones` | Deleted page records. Each retains `pageID`, `page`, `order`, `contentHash`, a `recovery` page, `resources`, `deletedAtRevision` and `deletedAtClock` |
| `state?` | Merge state with a document UUID, clock, and maps of pages and deletions by UUID |

The merge state tracks visibility, geometry, content and order separately. A register records a causal context and candidates identified by replica and sequence number. Concurrent candidates can coexist. A concurrent edit can keep a deleted page visible. A later deletion that observes the edit prevents an older package from bringing the page back. See `Packages/Persistence/PageStructure.swift` and `PageStructureMerge.swift` for the Swift types.

The optional `state.metadata` dictionary contains separate `cover` and `outline` version vectors. Each records the document clock at the last edit to that field. Only compare these vectors for the same field and notebook. If two concurrent values differ, stop the merge. A page deletion can hide an outline or cover target. The published snapshot includes only reachable targets.

Optional `initialCover` and `initialOutline` values are SHA-256 digests of the original unversioned fields. The Swift writer uses sorted-key JSON, sorting source sets and their page number sets before encoding. A missing field clock alone cannot establish that a differing value came from an older revision. A writer that cannot establish the shared baseline should preserve the input files and defer the merge. See `Packages/Persistence/DocumentMetadata.swift`.

**Sharing a copy.** Deleted pages can retain writing and references to PDF or image resources. The working package may therefore contain more media than the current pages use. The Python extractor verifies the structure object and stores the original manifest in `manifest.plist`. Its editable JSON omits the merge fields and recovery-only entries. A new `.ngexport` omits this history and recovery-only media. Keep the original working package for synchronization. An original PDF can still include pages beyond the current selection.
