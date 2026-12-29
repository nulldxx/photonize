# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Repository Overview

Photonize is a cross-platform desktop application that allows users to visually organize and batch-rename photographs. It's available for both Windows and macOS:

- **Windows**: Built with WPF and .NET 8, using strict MVVM architecture with drag-and-drop reordering
- **macOS**: Native Cocoa application built with Swift and AppKit, featuring native macOS UI patterns

Both versions share the same core functionality: visual photo organization, drag-and-drop reordering, and intelligent batch renaming with a two-pass atomic rename algorithm.

## Additional Documentation

- **[Topaz Photo AI CLI Reference](docs/Topaz.md)**: Command-line interface documentation for Topaz Photo AI integration, including all available parameters, settings structure, and known issues.

## Common Development Commands

### Windows Build Commands

#### Building and Running
```bash
# Build the solution
cd Photonize
dotnet restore
dotnet build -c Release

# Run the application
dotnet run

# Publish standalone executable
dotnet publish -c Release -r win-x64 --self-contained
# Output: Photonize/bin/Release/net8.0-windows/win-x64/publish/Photonize.exe
```

#### Visual Studio
```bash
# Open the solution
Photonize.sln
# Then press F5 to build and run
```

### macOS Build Commands

The Xcode project is **generated from `macos/project.yml` with XcodeGen** — it is not
edited by hand. Regenerate it after changing `project.yml` (the generated
`Photonize.xcodeproj` is committed so it opens without XcodeGen installed).

#### Building and Running
```bash
# Navigate to macOS project
cd macos

# One-time: install XcodeGen; regenerate after editing project.yml
brew install xcodegen
xcodegen generate

# Run the XCTest suites (PhotonizeTests/)
xcodebuild test \
  -project Photonize.xcodeproj \
  -scheme Photonize \
  -destination 'platform=macOS'

# Build the app as a universal binary (arm64 + x86_64).
# ARCHS is $(ARCHS_STANDARD) in project.yml, so the generic destination
# produces both slices.
xcodebuild -project Photonize.xcodeproj \
  -scheme Photonize \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath build \
  build

# The built app will be in:
# build/Build/Products/Release/Photonize.app
# Confirm it is universal:
lipo -archs build/Build/Products/Release/Photonize.app/Contents/MacOS/Photonize  # → x86_64 arm64

# Create DMG installer
mkdir -p dmg-contents
cp -R build/Build/Products/Release/Photonize.app dmg-contents/
ln -s /Applications dmg-contents/Applications
hdiutil create -volname "Photonize" \
  -srcfolder dmg-contents \
  -ov -format UDZO \
  Photonize.dmg
```

#### Xcode
```bash
# Regenerate (after editing project.yml) and open in Xcode
cd macos && xcodegen generate
open Photonize.xcodeproj
# Then press Cmd+R to build and run, or Cmd+U to run the tests
```

## Architecture

### Windows Architecture (WPF)

#### MVVM Pattern
The Windows application follows strict MVVM separation:
- **Models** (`Models/PhotoItem.cs`) - Data objects with INotifyPropertyChanged for UI binding
- **ViewModels** (`ViewModels/MainViewModel.cs`) - Business logic, commands, and state management
- **Views** (`MainWindow.xaml`) - XAML UI with data binding only, minimal code-behind

### Key Components

**MainViewModel** is the central orchestrator:
- Manages ObservableCollection<PhotoItem> for the photo grid
- Exposes ICommand properties (BrowseDirectory, LoadPhotos, ApplyRename, Refresh)
- Coordinates between services (ThumbnailGenerator, FileRenamer, SettingsService)
- Updates command CanExecute states when properties change via RelayCommand.RaiseCanExecuteChanged()

**Services Layer** (`Services/`):
- `ThumbnailGenerator` - Asynchronously loads images and creates BitmapImage thumbnails with caching
- `FileRenamer` - Implements two-pass atomic rename algorithm (ported from `~/dot-files/scripts/auto-rename`)
- `SettingsService` - JSON persistence to `%APPDATA%/Photonize/settings.json`

**Drag-and-Drop** (`Helpers/`):
- `PhotoDropHandler` implements `IDropTarget` from GongSolutions.Wpf.DragDrop — it handles reordering, dropping onto a folder tile (move), and files arriving from Explorer (import)
- Calls `MainViewModel.UpdateDisplayOrder()` after drop to update PhotoItem.DisplayOrder sequence
- This order determines final rename sequence
- `PhotoDragHandler` derives from gong's `DefaultDragHandler` and supplies the outbound payload. One `DataObject` carries **two** payloads: gong's own format (`dragInfo.DataFormat.Name`) so in-app drops are unchanged, and `CF_HDROP` via `SetFileDropList` so Explorer sees real files. `"Preferred DropEffect"` is set to `DROPEFFECT_MOVE` so Explorer defaults to moving rather than copying.
- **The drag source never deletes anything.** Explorer performs an "optimised move" — the files are already gone by the time `DragDropOperationFinished` runs — so `MainViewModel.CompleteExternalMoveAsync` just checks which paths actually disappeared, prunes their tags and reloads. Deleting on the strength of a reported drop effect would put the user's photos one wrong flag away from being destroyed by an ordinary in-app reorder.
- `DragPayloadBuilder` holds the pure rules (which files go into the drop list, `.txt` sidecar inclusion, excluding the `..` tile). Keep it **free of `System.Windows` types** — that is what lets `Photonize.Tests` exercise it.

### Rename Algorithm
The FileRenamer service uses a critical two-pass strategy to avoid file conflicts:
1. **First pass**: Rename all files to temporary names (`.tmp_rename` suffix)
2. **Second pass**: Rename from temporary names to final pattern `{prefix}-{number:D5}{extension}`

This prevents issues when reordering files where target names might conflict with existing source names. The algorithm is based on the Python `auto-rename` script from `~/dot-files/scripts/auto-rename`.

### Data Binding
- Photos collection binds to ItemsControl with WrapPanel layout
- ThumbnailSize property (100-400) drives Image Width/Height via RelativeSource binding to Window DataContext
- All commands use CanExecute to enable/disable UI buttons based on state

## Key NuGet Dependencies
- `CommunityToolkit.Mvvm` (8.4.0) - MVVM helpers (though custom RelayCommand is currently used)
- `gong-wpf-dragdrop` (4.0.0) - Drag-and-drop framework for ItemsControl
- `Newtonsoft.Json` (13.0.4) - Settings serialization
- `SixLabors.ImageSharp` (3.1.12) - Image processing and WebP export

**IMPORTANT**: When adding new NuGet packages, you **must** also update the WiX installer (`Photonize.Installer/Product.wxs`) to include the new DLL files. See the "Installer Configuration" section below.

## Supported Image Formats
JPG, JPEG, PNG, WebP, BMP, GIF, TIFF, DNG - defined in `ThumbnailGenerator.SupportedExtensions`
(Windows) and `ThumbnailGenerator.supportedExtensions` (macOS, which also has HEIC/HEIF).

**DNG is shown from the JPEG preview embedded in the file, never by demosaicing the
sensor data.** On Windows `DngPreviewExtractor` walks the file's TIFF IFDs and pulls the
largest preview out itself rather than trusting WIC, because Microsoft's Raw Image
Extension supersedes the native DNG codec when installed and demosaics the full sensor
for every tile. On macOS ImageIO handles it, but the decode options must use
`kCGImageSourceCreateThumbnailFromImageIfAbsent` for raw — `...FromImageAlways` forces
the same full demosaic.

Raw files are deliberately excluded from export (ImageSharp cannot read one), Topaz
PhotoAI and auto-caption; `PhotoItem.IsRaw` / `PhotoKind.raw` is the gate.

**Negative conversion is the one place DNG image data is decoded.** `LinearDngReader`
reads only *lossy linear* DNGs (compression 34892: already demosaiced, 8-bit JPEG tiles), which ImageSharp and ImageIO can decode; anything else is refused with a reason.
Every tone step is per-channel, so `NegativeInversion` reduces the whole conversion to
256-entry tables shared by the wizard preview and `NegativeConverter` — keep it that way,
or the preview stops matching the export. `LinearDngWriter` embeds a straight
`ProfileToneCurve` so raw editors do not add contrast. The reader, writer, detector and
inversion are free of WPF types so they can be tested without a UI.

The macOS client has the same classes under the same names in `macos/Photonize/Services/`,
giving identical tables for identical pixels. **Change both or neither.** There only
`JpegCodec.swift` uses ImageIO; the rest is plain Foundation, so it also compiles and runs
on Linux. `JpegCodec` must never colour-manage: tile values are measurements, not colours.
`JpegEncoder` exists because ImageIO halves colour resolution at any quality below 1.0.

## UI Theming
The application uses a comprehensive dark theme defined in `App.xaml`:
- **Color palette**: Charcoal/dark gray backgrounds (#1E1E1E, #2D2D30, #3E3E42) with light text (#F1F1F1)
- **Accent color**: Blue (#007ACC) for focus states, hover effects, and primary actions
- **Custom styles**: All controls (Window, TextBox, Button, GroupBox, Slider, etc.) have dark theme styles
- **Photo thumbnails**: Use `PhotoBorderStyle` with hover effects (border highlights on mouse-over)
- **Primary button**: "Apply Rename" uses `PrimaryButtonStyle` with accent blue background

When adding new UI elements, use existing resource brushes (`DarkBackgroundBrush`, `AccentBrush`, `TextPrimaryBrush`, etc.) to maintain consistency.

## Settings Persistence
AppSettings class with JSON serialization stores:
- LastDirectoryPath - Auto-loads on startup if directory still exists
- LastThumbnailSize - Restores slider position
- LastPrefix - Optional, for convenience

## Important Implementation Details

### Command Pattern
Commands use custom `RelayCommand` class with explicit `RaiseCanExecuteChanged()` calls. When adding new commands, ensure:
1. Property setters call `((RelayCommand)CommandName).RaiseCanExecuteChanged()` to update button states
2. CanExecute delegates reference current state (e.g., `() => Photos.Count > 0`)

### Async Loading
Thumbnail generation runs asynchronously to prevent UI blocking:
- `ThumbnailGenerator.GenerateThumbnailAsync()` uses `Task.Run()` with `BitmapImage.Freeze()` for cross-thread access
- MainViewModel sets `IsLoading` property to show/hide progress indicator in StatusBar

### File Safety
When modifying FileRenamer:
- Always validate prefix with `Path.GetInvalidFileNameChars()`
- Check for conflicts with existing files NOT in the rename set
- Maintain atomic two-pass rename to prevent data loss
- Handle exceptions at service layer and return tuple results `(bool Success, string Message)`

## Installer Configuration

### Adding NuGet Package Dependencies to the Installer

The WiX installer (`Photonize.Installer/Product.wxs`) manually lists each DLL file to include. When you add a new NuGet package, you **must** update the installer:

1. **Add a new Component** in the `DirectoryRef Id="INSTALLFOLDER"` section:
   ```xml
   <Component Id="YourPackageName" Guid="{NEW-GUID-HERE}">
     <File Id="YourPackageNameDll"
           Source="$(var.Photonize.TargetDir)YourPackage.dll"
           KeyPath="yes" />
   </Component>
   ```
   - Generate a new GUID using `uuidgen` or an online GUID generator
   - Use the exact DLL filename from the NuGet package

2. **Add a ComponentRef** to the `ProductFeature` feature:
   ```xml
   <Feature Id="ProductFeature" Title="Photonize" Level="1">
     <!-- ... existing components ... -->
     <ComponentRef Id="YourPackageName" />
   </Feature>
   ```

3. **Find DLL names** by checking the publish output:
   ```bash
   dotnet publish Photonize/Photonize.csproj -c Release -o temp
   ls temp/*.dll
   ```

### Common Issue: "Library not found" errors after installation

If the application works in Visual Studio but fails after installation with errors like "could not load library" or "assembly not found":

1. The installer is missing a required DLL
2. Check what DLLs are in the publish directory but not in Product.wxs
3. Add the missing Component and ComponentRef entries
4. Rebuild the installer

### Future Improvement: Automated File Harvesting

The current installer manually lists files. A better approach would be to use WiX Heat.exe to automatically harvest all files from the publish directory. This would prevent missing dependency issues but requires changes to the build process.

## Release Process

### Updating Release Notes

Before creating a new release, update the `CHANGELOG.md` file in the repository root:

1. **Add changes to the [Unreleased] section**:
   ```markdown
   ## [Unreleased]

   ### Added
   - New feature descriptions

   ### Changed
   - Changes to existing functionality

   ### Fixed
   - Bug fixes
   ```

2. **Follow Keep a Changelog format**:
   - Use categories: Added, Changed, Deprecated, Removed, Fixed, Security
   - Write clear, user-focused descriptions
   - Include specific feature names and behavior changes

3. **GitHub Action automatically uses CHANGELOG.md**:
   - The release workflow (`.github/workflows/release.yml`) extracts the `[Unreleased]` section
   - This content becomes the release notes on GitHub
   - Installation instructions and system requirements are automatically appended

### Creating a Release

1. **Ensure CHANGELOG.md is up to date** with all changes since the last release

2. **Create and push a version tag**:
   ```bash
   git tag v0.1.5
   git push origin v0.1.5
   ```

3. **GitHub Actions automatically** (a single `v*` tag ships **both platforms** —
   `release.yml` has `build-windows`, `build-macos` and a `create-release` job):
   - Builds the Windows application and MSI installer
   - Runs the macOS tests and builds the universal macOS app + DMG
   - Extracts release notes from CHANGELOG.md (shared by both platforms)
   - Creates one GitHub release with **both** the MSI and the universal DMG attached

4. **After release, archive the released changes**:
   - Move the `[Unreleased]` content to a new version section in CHANGELOG.md
   - Clear the `[Unreleased]` section for the next development cycle
   ```markdown
   ## [Unreleased]

   _(Empty - no unreleased changes)_

   ## [0.1.5] - 2025-12-05

   ### Added
   - Features that were released...
   ```

### Manual Release (if needed)

You can also trigger a release manually from GitHub Actions:
1. Go to Actions → Build and Release Photonize
2. Click "Run workflow"
3. Enter the version (e.g., `v0.1.5`)
4. Click "Run workflow"

### Release Checklist

A single `v*` tag releases both the Windows and macOS clients. Before tagging:
- [ ] All tests pass locally (Windows `dotnet test` **and** macOS `xcodebuild test`)
- [ ] CHANGELOG.md `[Unreleased]` section is complete and accurate (it is shared by both platforms' release notes)
- [ ] README.md reflects any new features or changes
- [ ] Version number follows semantic versioning (MAJOR.MINOR.PATCH)
- [ ] Build and test the MSI installer locally if possible
- [ ] `macos/project.yml` is regenerated and the committed `Photonize.xcodeproj` is up to date
