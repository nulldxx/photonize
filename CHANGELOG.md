# Changelog

All notable changes to Photonize will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## [Unreleased]

### Added
- **"Convert negative to positive" (Windows and macOS)**: right-clicking a DNG scan of film now offers **Convert negative to positive...**, which opens a wizard and writes the results as compressed DNGs to a `dng-positive` folder. **The originals are never changed**
  - **Every frame opens already cropped and toned.** Photonize finds the picture between the clear strips of film, ignoring the holder and the neighbouring frames, and compares the frames of a roll with one another so a misread one is corrected and flagged for checking
  - A live preview with a draggable crop, exposure, contrast, whites and blacks, rotate and flip, and a film base picker. Settings can be applied to the whole roll at once
  - Black-and-white film comes out neutral whatever light it was scanned with. Colour negatives have their orange mask removed, with warmth and tint to finish
  - The positives are ordinary DNGs that raw editors can open and adjust further, and keep the camera details and capture date. Edits previously made to the negative in Lightroom are deliberately not carried over
  - Works on DNGs saved with **lossy compression**. Others are listed with the reason; Adobe DNG Converter can re-save them (DNG 1.4 compatibility, lossy compression)
  - Both clients use the same arithmetic, so a roll converts the same way on either
- **Windows: "Video ▸ Extract clip"**: right-clicking a video now offers **Extract clip...**, which opens an iPhone-style trimmer — a preview above a filmstrip of the clip, with a handle at each end to drag inwards. The chosen range is written next to the source as `clip-clip.mp4`, and **the original is never touched**
  - Dragging a handle scrubs the preview to it and the read-out tracks it (`00:04.0 → 00:11.5 (7.5s)`); clicking anywhere on the strip moves the playhead without disturbing the range, and the play button previews just the selected range
  - **Fast by default, Precise on request.** Fast copies the streams: instant, and the picture is bit-for-bit the original. The catch is that a copied stream can only begin at a keyframe, so the clip may start a second or two before the mark — the dialog says so rather than leaving it to be discovered. **Precise** re-encodes so the cut lands on the frame you chose, at the cost of time and of flattening an HDR clip to standard range
  - A fast extract keeps the source container, because a `.mov` holding ProRes will not stream-copy into an `.mp4`; a precise one always writes `.mp4`. So the two modes produce different files rather than colliding, and re-extracting writes `clip-clip-2.mp4` instead of overwriting the last one
  - **The filmstrip is decoded by FFmpeg, not by Windows**, so an `.mkv` can be trimmed even on a machine with no Matroska codec. When Windows cannot play the clip the preview pane says so and shows the filmstrip frame under the playhead instead — the dialog stays fully usable rather than failing
  - Frames are sampled at the middle of each cell, so the strip opens on real footage rather than a black fade-in, and reaches the end of the clip
  - Progress is shown and the extract can be cancelled; cancelling removes the partial file rather than leaving a truncated clip in the folder
  - Only ever acts on one clip: one trim range cannot sensibly apply to several, so the entry resolves to the clip you right-clicked, even inside a larger selection
- **Windows: MKV thumbnails**: `.mkv` clips now appear in the grid alongside MP4, MOV and M4V, and can be reordered, tagged, renamed, moved and sliced/spliced like any other video. FFmpeg does the decoding, so the thumbnail shows even for clips Windows itself cannot play back — the preview pane still needs a system codec to play one, and says so if it has none. macOS continues to ignore `.mkv`: AVFoundation cannot read Matroska, so a tile there could only ever be a broken one
  - Slicing an `.mkv` writes Matroska parts rather than mislabelled MP4s, and splicing `.mkv` clips no longer fails on the faststart flag, which belongs to the MP4/MOV muxer alone
- **Windows: "Video ▸ Slice / Splice" context menu**: right-clicking a video now offers a **Video** submenu with two editing operations. It appears only on video tiles, and only when FFmpeg is installed
  - **Slice** cuts a clip into consecutive parts. A dialog asks for the part length in seconds and shows how many parts that will produce; parts are written next to the source as `clip-part-001.mp4`, `-002`, and so on
    - **Nothing is re-encoded** — the streams are copied, so a 4K clip slices in seconds and loses no quality. The trade-off is that cuts can only land on keyframes, so parts vary by a second or two from the requested length. The dialog says so rather than leaving it to be discovered
    - Each part starts at 00:00 rather than carrying the source's timestamps, so the pieces play as independent clips instead of appearing to begin with dead time
    - Re-slicing the same clip writes a fresh `clip-2-part-001.mp4` family instead of overwriting the previous run
    - Selecting several videos slices each of them with the same part length
  - **Splice** joins several clips into one, named after the first (`clip1-spliced.mp4`). It stays disabled until **two or more videos are selected**
    - Clips are joined in **grid order** — the order Apply Rename numbers by, not the order they were clicked — and the confirmation lists them in that order before anything runs
    - Clips that already match are joined by copying their streams: instant and lossless. Clips that differ in codec, resolution, frame rate, pixel format, rotation or audio format are re-encoded, normalised to the first clip. The completion message says which route was taken and why
    - **A silent clip mixed in with clips that have sound no longer produces a file whose audio stops partway through.** A plain stream copy does exactly that, with no error; Photonize detects the mismatch and generates matching silence for the silent clips instead
    - Portrait phone clips are handled: a rotation mismatch forces the re-encode path rather than rotating the landscape footage to match
  - Both operations show progress and can be cancelled; cancelling removes the partial output rather than leaving truncated clips in the folder
  - Folders, the `..` tile, photos and DNGs are ignored in a mixed selection, so a selection of clips and stills splices only the clips
- **Windows: FFmpeg is now also found on `PATH`**: previously only five fixed folders were checked, so a working FFmpeg installed anywhere else still produced the "FFmpeg Not Found" prompt on every launch
- **Adobe DNG support (Windows and macOS)**: `.dng` files now appear in the grid and behave like any other photo — drag, reorder, tag, rename, move between folders and drag out to Explorer/Finder
  - **Photonize shows the JPEG preview embedded in the DNG, not a render of the raw sensor data** — the same image Explorer, Finder and Lightroom's grid display. Because every practical DNG carries that preview, this covers uncompressed and compressed raw with one code path, at JPEG speed, and a folder of 60 MP files scrolls as smoothly as one of JPEGs
  - Portrait shots come out upright: a DNG stores its preview in the raw image's own orientation, which is read and applied
  - This also un-hides Topaz Photo AI's own output. Topaz converts RAW input to DNG, so results produced through Photonize's PhotoAI Upscale previously vanished from the grid
  - **DNGs are deliberately kept out of Export (WebP/PNG/JPG), PhotoAI Upscale and Auto-caption**, none of which can read a raw file. Their right-click menu omits those entries, and a mixed selection exports the ordinary images and reports the DNGs as skipped rather than failing them
  - A DNG that carries no usable preview shows a broken-image tile instead of the blank one that any undecodable image used to leave behind
  - Windows reads the preview itself rather than relying on a codec being registered, so a DNG looks the same on every machine whether or not Microsoft's Raw Image Extension is installed
  - Other vendors' raw formats (CR2, NEF, ARW) are not claimed, so the Windows and macOS grids agree on what a folder contains

### Changed
- **Sort by tag now slots untagged photos between tag 5 and tag 6 (Windows and macOS)**: they used to be swept to the very end of the grid regardless of what was tagged. Untagged photos now sort as though they carried a tag of 5.5, so tags 0-5 come before them and 6-9 after, which keeps a "reject" pile at the top and a "keep" pile at the bottom around the untouched middle. Folders and the `..` tile still hold the front of the grid, and untagged photos stay one contiguous run in their existing order.
- **macOS: Removed the App Sandbox**: Photonize is distributed as a GitHub DMG, not through the Mac App Store, so the sandbox was only ever a liability. Without a paid Developer ID its security-scoped bookmarks could not be validated against a stable code-signing identity, so restoring the last folder, "Open With" on a folder, the Finder "Open in Photonize" service, and dragging files in all failed under the ad-hoc signature — the app had to be pointed at every folder through Browse… each launch. The app now opens any folder the user navigates to directly. The hardened runtime stays enabled (what notarization needs). This fixes: last-folder restore on launch; "Open With Photonize" / Dock / `open -a` / the Finder service on a folder; and drag-to-import.

### Fixed
- **Windows: PhotoAI Upscale failed on videos in the selection**: Select All followed by Upscale with PhotoAI handed every video to Topaz, which failed on each one and filled the result with errors. Upscale now takes only the image formats Topaz can read (JPG, PNG, WebP, BMP, GIF, TIFF) and reports how many videos or raw files it skipped, the same way Export does. Folders still expand to their images, and `.tif` files inside them are no longer missed
- **macOS: Export stripped all metadata**: WebP, PNG and JPG exports came out with no capture date, camera details, GPS position or XMP, because the image was decoded to bare pixels and written back out with nothing else attached. Exports now carry the source's EXIF, GPS, IPTC (JPG only) and XMP. Since the export rotates the pixels upright, the Orientation tag is reset to normal so viewers don't turn the photo a second time
  - WebP exports also keep the photo's colour space and embed its ICC profile. They used to be drawn into a generic device RGB, which flattened iPhone Display P3 photos
- **Windows: PhotoAI Upscale could lose metadata**: the upscaled WebP was re-encoded from Topaz's intermediate file, so it kept only whatever Topaz chose to write. EXIF and XMP are now copied from the original photo, with the recorded pixel size updated to the upscaled one. Topaz's own colour profile is kept, since it may have converted the colour. Plain Export on Windows already kept metadata. WebP and PNG have no place for IPTC, so IPTC is still dropped in those formats on both platforms
- **Windows: Batch operations could report success before the work had finished**: the worker queue treated an item as done the instant a worker pulled it off the queue, a fraction before the worker marked itself busy. Anything waiting on the queue — Export, PhotoAI Upscale, Auto-caption, thumbnail loading — could therefore see an idle queue while files were still being written, and carry on as though the batch were complete. Items now count as outstanding from the moment they are enqueued until their work actually returns.
- **Windows: Drag thumbnail left stranded on the desktop**: after dragging photos out to File Explorer the files moved correctly, but the floating drag preview stayed painted over the desktop until Photonize was killed. The drag-drop library only tears that preview down when a drag is cancelled or when it lands back inside the app, and a successful drop into Explorer is neither; the preview is now cleared however the drag ends, along with the arrow cursor it forces.
- **Windows: Deleting the `..` tile wiped the parent folder**: selecting the `..` navigation tile and pressing Delete (or using its context menu) recursively deleted the directory the app was sitting inside, contents and all. The tile is now excluded from delete, and filtered out of a mixed selection so the real photos still delete; with only `..` selected the Delete command is disabled.
- **macOS: Thumbnails stuck on the loading placeholder**: grid cells kept showing the spinner/grey placeholder until an unrelated relayout (e.g. toggling the inspector) forced a redraw. `PhotoItem`'s equality only compared `id`, so SwiftUI treated a late-arriving thumbnail (and new tags or renames) as "no change" and skipped repainting the cell. Equality now covers every rendered field; drag-reordering keys off `id` so it is unaffected.
- **macOS: Quick-tag digits (0-9) went to the address bar**: the directory field held keyboard focus, so pressing a digit to tag a selected photo typed into the path instead. The grid now catches its keys with a local event monitor that yields only while a text field is actually being edited, and clicking a photo takes focus off the address/prefix fields.

### Added
- **"Send to" context menu (Windows and macOS)**: right-clicking a photo or video now offers **Send to ▸ Front / Back**, moving it within the grid without a drag. This is list position — the order Apply Rename numbers by — not stacking order
  - **Front** means the first *photo* slot: the `..` tile and any folders keep the top of the grid, so a photo can never be sent above them. **Back** appends to the end
  - Multi-select moves the whole selection and preserves its relative order at the destination. Right-clicking a tile that is outside the current selection moves that tile alone, as Delete already does
  - Folder tiles have no Send to menu, and are never moved as part of a mixed selection
  - Entries disable themselves when the item is already at that end, so no spurious unsaved-changes prompt
  - As with drag-reordering, a later **Sort by tag** rebuilds the list and discards the move
- **Windows: Drag photos out to File Explorer**: Photos and folders can now be dragged from the grid straight into an Explorer window, which **moves** them there
  - A photo's `.txt` caption travels with it, so captions are never orphaned
  - Multi-select drags the whole selection; hold **Ctrl** while dropping to copy instead of move
  - The `..` tile can't be dragged, so a drag can never hand Explorer the parent folder — and it is filtered out of a mixed selection
  - The grid refreshes once the files have gone and their quick-tags are pruned from `.photonize-tags.json`
  - Photonize never deletes the originals itself: it advertises the move and lets Explorer perform it, so a cancelled or misread drop can't lose files. A drop target that only copies leaves the original in place

- **macOS: Launch and Finder integration**: Photonize can now be opened straight into a folder from outside the app, matching the Windows Explorer verbs
  - `open -a Photonize <folder>`, dragging a folder onto the Dock icon or the app in Finder, and **Open With → Photonize** all navigate to that folder
  - Command-line flags via `--args`: `-d`/`--directory <folder>` opens a folder *instead of* restoring the last-used one (while keeping thumbnail size, prefix and pane layout), and `-e`/`--export-webp <file…>` exports images straight to WebP and reveals the output folder
  - Opening images (rather than a folder) navigates to their containing folder and pre-selects them
  - Two Finder right-click **Services** appear once the app has been launched from `/Applications`: **Open in Photonize** (folders) and **Export to WebP** (images)
  - **Export to WebP handles the whole selection in one app instance** — an improvement over the Windows verb, which launches one instance per selected file
  - A folder opened this way is remembered, so it reopens on the next launch; unknown arguments (e.g. Xcode's debugger flags) are ignored, and every entry point reuses the existing window rather than opening a second one
- **macOS: Prompt/caption text editor**: Each image can carry a caption in a `.txt` sidecar file (`photo.jpg` ↔ `photo.txt`) for AI-training workflows, matching Windows
  - The right-hand pane is now an inspector with **Preview** and **Text** tabs (a segmented switch), replacing the Windows two-panes/two-toggles arrangement; the tab you last used is remembered
  - The Text tab loads the selected image's caption, auto-saves as you type (debounced, not per keystroke), and deletes the `.txt` file when you empty it so a trainer never sees a blank caption
  - Switching photos mid-edit saves the outgoing caption against its own file before loading the next, so text can't cross-contaminate
  - Folders and videos show a disabled message rather than an editor
  - **The caption follows its image through a rename** — Apply Rename now renames `photo.txt` alongside `photo.jpg` instead of leaving it orphaned (a correctness improvement over the Windows client)
- **macOS: Video support**: MP4, MOV and M4V clips now appear and behave like photos, matching Windows — and with no FFmpeg dependency (AVFoundation decodes them natively)
  - Videos show real thumbnails with correct aspect ratio (portrait phone clips appear upright); a play-triangle badge marks them at a glance, and an unplayable file shows a broken-video placeholder
  - Selecting a video plays it in the preview pane with custom transport controls: play/pause, a scrubbable timeline that seeks on release, an `mm:ss / mm:ss` label, and a volume slider (default 0.8)
  - Playback auto-starts on selection and resets to the start at the end rather than looping; switching selection or closing the pane stops it immediately
  - Videos are included in batch renames alongside photos, in one filename-sorted sequence
  - The video right-click menu offers Open, Show in Finder and Delete (no Export or Image Compare); exporting a mixed selection exports only the images and reports the videos as skipped
- **macOS: Import from Finder and drag-into-folders**: Drag-and-drop now carries files in and out of the grid, matching Windows
  - **Import** — drag image files from Finder onto the grid and choose whether to insert them at the drop position or distribute them evenly through the existing photos; the folder is copied in (originals are never moved) and renumbered with the current prefix
  - Guards mirror Windows: a folder must be open, a prefix must be set, and the drop must contain at least one supported image, each with a clear message
  - **Move into folders** — drag photos or folders onto a subfolder tile, or onto the `..` tile to move up; the target folder highlights while it can accept the drop
  - Moving a folder into itself or a descendant is refused, as is merging a folder into an existing folder of the same name; file-name collisions prompt once (Overwrite All / Skip / Cancel)
  - An image's `.txt` caption sidecar travels with it on a move
  - The grid auto-scrolls when a drag nears its top or bottom edge
- **macOS: File operations and context-menu parity**: The right-click menu now matches Windows per item kind
  - Images and videos offer Open, Show in Finder and Delete; folders add folder deletion; the `..` tile only offers Open
  - **Folders can now be deleted** — right-click a subfolder and Delete moves it and all its contents to the Trash (restorable with ⌘Z in Finder); previously there was no way to remove a subfolder from inside the app
  - Delete confirmations use per-kind wording (files, folders-and-contents, or a mixed count)
  - On a volume with no Trash (e.g. a network share) you are asked once whether to delete permanently, and the answer applies to the rest of the batch
  - **The directory field is editable** — type or paste a folder path and press Return to load it; invalid or inaccessible paths report in the status bar instead of interrupting with an alert
  - **Path breadcrumb** — a clickable trail above the grid jumps straight to any ancestor folder
- **macOS: Grid keyboard and selection parity**: The photo grid now behaves like a Finder icon view
  - Arrow keys move the selection and wrap at row edges; ⇧+arrow extends the selection from the anchor
  - Shift-click selects the inclusive range from the last-clicked photo (previously it only added the one photo)
  - ⌘A (Edit ▸ Select All) selects every file, excluding folders
  - Delete/Backspace (File ▸ Delete) moves the selection to the Trash — now wired to the key, not just the context menu
  - Return opens the focused photo or navigates into the focused folder
  - Status bar now shows the total photo count alongside the selection count
  - Quitting with an un-applied reorder now warns first (deleting does not trigger the warning)
- **macOS: Settings window (⌘,)**: A native Settings scene with a default thumbnail size control and a "restore last folder on launch" toggle
- **macOS: App icon**: The app now ships with the Photonize icon in the Dock and Finder
- **macOS: Quick tagging (0-9)**: Select photos and press a digit to badge them, matching Windows
  - The tag shows as an accent-coloured badge in each thumbnail's top-right corner, sized to stay legible from 100 px to 400 px
  - One tag per photo — the same digit again clears it, a different digit replaces it; digits only tag when the grid has focus, so they still type normally in the path field and caption editor
  - Tags are saved per directory in a `.photonize-tags.json` sidecar, keyed by filename so a moved or copied folder keeps them, and restored on reload — the file format is **identical to the Windows client**, so a folder tagged on one platform reads correctly on the other
  - Tags follow their photos through an Apply Rename, with no stale entries left behind, and are kept consistent when a tagged photo is dragged into another folder
  - Right-click **Tags** submenu: **Move tagged images into sub-folders** (each group and its `.txt` captions moved into a named sub-folder, badges carried across), **Sort by tag** (folders first, then ascending digit, then untagged), and **Clear tags**
- **Quick tagging with the 0-9 keys**: Select one or more photos in the grid and press a number key to tag them
  - The tag appears as a small badge in the top-right corner of each thumbnail
  - One tag per photo — pressing a different digit replaces it, pressing the same digit again clears it
  - Tags are saved per directory in a `.photonize-tags.json` sidecar file and restored when the folder is reloaded
  - Tags follow their photos through an Apply Rename
  - New right-click "Tags" submenu:
    - **Move tagged images into sub-folders** — prompts for a folder name per tag, then moves each group (and its `.txt` caption) into place
    - **Sort by tag** — regroups the grid by tag, with untagged photos last
    - **Clear tags** — removes every tag in the current directory
- **Auto-caption (Florence-2 via ComfyUI)**: Right-click any image and choose "Auto-caption" to generate a descriptive caption using a Florence-2 workflow on a ComfyUI server
  - Works on a single image or a multi-selection of images
  - Each caption is saved as a `.txt` file next to its source image (e.g. "photo.webp" → "photo.txt")
  - Progress dialog with cancellation while captions are generated
  - Prompts before overwriting captions that already exist
  - Server address (default `mordor:8000`) is persisted in settings
- **Text Editor for AI Training Prompts**: Built-in text editor for managing AI training prompts alongside images
  - Automatically loads and saves .txt files with the same base name as selected images (e.g., "photo.jpg" → "photo.txt")
  - Real-time auto-save as you type
  - Auto-delete empty text files when all content is removed
  - Toggle between preview and text editor modes with dedicated TXT button
  - Monospace font (Consolas) for better prompt editing
  - Seamless switching between images updates the text editor with corresponding prompt files

### Changed
- **macOS: Universal binary**: The macOS app now ships as a universal build running natively on both Apple Silicon (arm64) and Intel (x86_64) Macs, instead of Intel-only through Rosetta. The release DMG is named `Photonize-<version>-universal.dmg`, and CI fails the build if the binary is not actually universal.
- **macOS: One release for both platforms**: A `v*` tag now builds and publishes the Windows MSI and the macOS DMG to a single GitHub release with shared notes from `CHANGELOG.md`; the previously-documented but non-existent `release-macos.yml` / `macos-v*` flow is gone.
- **macOS: Test suite runs in CI**: A new `PhotonizeTests` XCTest target covers the renamer, tagging, sorter, importer, exporter, selection maths, prompt store, thumbnail loader and launch-argument parsing. `xcodebuild test` runs on every build and release, and a failing test blocks the release. The tagging suites mirror the Windows `TagTests` for cross-client parity.
- **macOS: Last-folder restore on launch**: The last-opened folder is reopened automatically on the next launch
- **macOS: Preferences persist immediately**: Thumbnail size and preview toggle are now saved as you change them, not only when a folder is loaded or renamed
- **macOS: Single File menu**: Open Folder… (⌘O) and Refresh (⌘R) now live in the standard File menu instead of a duplicate one
- **macOS: Project generation**: The Xcode project is now generated from `macos/project.yml` with XcodeGen
- **macOS: Faster, progressive thumbnails**: Opening a folder now shows the grid immediately with placeholders that fill in as thumbnails decode, instead of waiting for the whole folder. Thumbnails are decoded through a bounded, cancellable loader so switching folders no longer leaves stale loads running, and memory use stays bounded regardless of the folder's pixel count. Folders now use the system folder icon (including custom icons set in Finder).

### Fixed
- **macOS: Unreliable double-click**: Double-clicking a photo or folder now reliably opens/navigates instead of being swallowed by the selection click
- **macOS: Folder drag dead zone**: A folder tile in the middle of the grid no longer blocks reordering a photo past it
- **macOS: Crash when dragging a removed photo**: Deleting or moving a photo mid-drag no longer crashes the app
- **macOS: Sideways photos**: Photos with EXIF orientation now appear upright in both the grid and the preview pane
- **macOS: Blurry thumbnails after resizing**: Enlarging the thumbnail slider now re-renders sharp thumbnails automatically instead of upscaling a small bitmap until the next Refresh

## [0.1.23] - 2026-01-09

### Added
- **Video Support**: Full support for organizing and batch-renaming video files (MP4, MOV, M4V) alongside photos
  - Video thumbnails with proper aspect ratio preservation
  - Video preview with playback controls in the preview pane
  - Timeline scrubbing, play/pause, and volume controls
  - Video-specific context menu (without image-specific export options)
