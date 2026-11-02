using System.Diagnostics;
using System.IO;
using Photonize.Models;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Formats.Webp;

namespace Photonize.Services;

public class TopazPhotoAIService
{
    private const string TopazInstallPath = @"C:\Program Files\Topaz Labs LLC\Topaz Photo AI";
    private const string TopazExeName = "tpai.exe";

    /// <summary>
    /// Image formats an upscale will hand to tpai. Videos are not here because tpai
    /// cannot read them, and raw (.dng) is not here because Topaz writes DNG rather
    /// than reading it, and the post-process step opens its output with ImageSharp,
    /// which cannot read DNG either.
    /// </summary>
    public static readonly IReadOnlyList<string> SupportedExtensions = new[]
    {
        ".jpg", ".jpeg", ".png", ".webp", ".bmp", ".gif", ".tiff", ".tif"
    };

    /// <summary>True when <paramref name="filePath"/> is a format Topaz Photo AI can upscale.</summary>
    public static bool IsSupportedInput(string filePath) =>
        SupportedExtensions.Contains(Path.GetExtension(filePath), StringComparer.OrdinalIgnoreCase);

    /// <summary>
    /// Checks if Topaz Photo AI is installed by looking for tpai.exe
    /// </summary>
    public bool IsTopazInstalled()
    {
        var tpaiPath = Path.Combine(TopazInstallPath, TopazExeName);
        return File.Exists(tpaiPath);
    }

    /// <summary>
    /// Gets the full path to tpai.exe
    /// </summary>
    private string GetTopazExePath()
    {
        return Path.Combine(TopazInstallPath, TopazExeName);
    }

    /// <summary>
    /// Upscales a list of photos using Topaz Photo AI with autopilot settings.
    /// Autopilot automatically analyzes each image and chooses optimal settings.
    /// Users can configure autopilot defaults in the Topaz Photo AI GUI application.
    /// </summary>
    /// <param name="photos">List of photos to upscale (can include folders)</param>
    /// <param name="directoryPath">Base directory containing the photos</param>
    /// <param name="overwriteCallback">Callback to ask user about overwriting existing files. Returns OverwriteOption.</param>
    /// <param name="progress">Progress reporter for tracking operation progress</param>
    /// <param name="cancellationToken">Cancellation token to cancel the operation</param>
    /// <returns>Tuple with success status and message</returns>
    public async Task<(bool Success, string Message)> UpscalePhotosAsync(
        List<PhotoItem> photos,
        string directoryPath,
        Func<List<string>, OverwriteOption>? overwriteCallback = null,
        IProgress<(int current, int total, string status)>? progress = null,
        CancellationToken cancellationToken = default)
    {
        if (photos == null || photos.Count == 0)
        {
            return (false, "No photos to upscale.");
        }

        if (string.IsNullOrEmpty(directoryPath) || !Directory.Exists(directoryPath))
        {
            return (false, "Invalid directory path.");
        }

        if (!IsTopazInstalled())
        {
            return (false, $"Topaz Photo AI not found at: {TopazInstallPath}");
        }

        // Expand folders into their image files
        var expandedPhotos = new List<PhotoItem>();
        foreach (var item in photos)
        {
            if (item.IsFolder && Directory.Exists(item.FilePath))
            {
                // Get all image files in the folder that Topaz can take
                var imageFiles = Directory.GetFiles(item.FilePath)
                    .Where(IsSupportedInput)
                    .ToList();

                foreach (var imageFile in imageFiles)
                {
                    expandedPhotos.Add(new PhotoItem
                    {
                        FilePath = imageFile,
                        FileName = Path.GetFileName(imageFile),
                        IsFolder = false
                    });
                }
            }
            else if (!item.IsFolder && IsSupportedInput(item.FilePath))
            {
                expandedPhotos.Add(item);
            }
        }

        if (expandedPhotos.Count == 0)
        {
            return (false, "No image files found to upscale.");
        }

        photos = expandedPhotos;

        try
        {
            var tpaiExePath = GetTopazExePath();
            var outputFolder = Path.Combine(directoryPath, "TopazUpscaled");
            var tempFolder = Path.Combine(Path.GetTempPath(), $"Photonize_Topaz_{Guid.NewGuid():N}");

            // Create output folder if it doesn't exist
            if (!Directory.Exists(outputFolder))
            {
                Directory.CreateDirectory(outputFolder);
            }

            // Create temp folder for intermediate files
            Directory.CreateDirectory(tempFolder);

            // Check for existing WebP files (final output format)
            var existingFiles = new List<string>();
            foreach (var photo in photos)
            {
                var outputFileNameWithoutExt = Path.GetFileNameWithoutExtension(photo.FileName);
                var webpFileName = outputFileNameWithoutExt + ".webp";
                var webpFilePath = Path.Combine(outputFolder, webpFileName);

                if (File.Exists(webpFilePath))
                {
                    existingFiles.Add(webpFileName);
                }
            }

            // Ask about overwriting if there are existing files
            OverwriteOption overwriteOption = OverwriteOption.OverwriteAll;
            if (existingFiles.Count > 0)
            {
                if (overwriteCallback != null)
                {
                    overwriteOption = overwriteCallback(existingFiles);
                    if (overwriteOption == OverwriteOption.Cancel)
                    {
                        return (false, "Upscale cancelled by user.");
                    }
                }
            }

            // Process each photo using worker queue with 2 concurrent workers
            int processedCount = 0;
            int skippedCount = 0;
            int totalPhotos = photos.Count;
            List<string> failedFiles = new List<string>();
            var lockObj = new object();

            try
            {
                var staggerDelay = TimeSpan.FromSeconds(3);
                var workerCount = Math.Max(1, Environment.ProcessorCount);
                using var workerQueue = new WorkerQueue<(PhotoItem photo, int index)>(workerCount: workerCount, staggerDelay: staggerDelay);

                // Subscribe to completion events
                workerQueue.WorkItemCompleted += (sender, args) =>
                {
                    int currentCount;
                    lock (lockObj)
                    {
                        processedCount++;
                        currentCount = processedCount;
                    }
                    // Report progress after successful completion
                    progress?.Report((currentCount, totalPhotos, $"Completed {currentCount} of {totalPhotos}"));
                };

                workerQueue.WorkItemFailed += (sender, args) =>
                {
                    int currentCount;
                    lock (lockObj)
                    {
                        if (args.Exception.Message.StartsWith("FAILED: "))
                        {
                            failedFiles.Add(args.Exception.Message.Substring(8));
                        }
                        else
                        {
                            failedFiles.Add($"{args.Item.photo.FileName}: {args.Exception.Message}");
                        }
                        currentCount = processedCount + failedFiles.Count;
                    }
                    // Report progress after failure (count processed + failed as completed work)
                    progress?.Report((currentCount, totalPhotos, $"Completed {currentCount} of {totalPhotos}"));
                };

                // Enqueue all photos for processing
                for (int i = 0; i < photos.Count; i++)
                {
                    if (cancellationToken.IsCancellationRequested)
                    {
                        break;
                    }

                    var photo = photos[i];
                    var index = i;

                    // Check if we should skip this photo
                    var outputFileNameWithoutExt = Path.GetFileNameWithoutExtension(photo.FileName);
                    var webpFileName = outputFileNameWithoutExt + ".webp";
                    var webpFilePath = Path.Combine(outputFolder, webpFileName);

                    if (overwriteOption == OverwriteOption.SkipExisting && File.Exists(webpFilePath))
                    {
                        int currentCount;
                        lock (lockObj)
                        {
                            skippedCount++;
                            currentCount = processedCount + skippedCount + failedFiles.Count;
                        }
                        // Report progress for skipped items
                        progress?.Report((currentCount, totalPhotos, $"Completed {currentCount} of {totalPhotos}"));
                        continue;
                    }

                    workerQueue.Enqueue((photo, index), async (workItem, ct) =>
                    {
                        await ProcessSinglePhotoAsync(
                            workItem.photo,
                            workItem.index,
                            totalPhotos,
                            tpaiExePath,
                            tempFolder,
                            outputFolder,
                            null,  // Don't report progress during processing, only on completion
                            ct);
                    }, cancellationToken);
                }

                // Wait for all work to complete (async so UI doesn't hang)
                await workerQueue.WaitForCompletionAsync(cancellationToken: cancellationToken);
            }
            finally
            {
                // Clean up temp folder
                try
                {
                    if (Directory.Exists(tempFolder))
                    {
                        Directory.Delete(tempFolder, recursive: true);
                    }
                }
                catch
                {
                    // Ignore cleanup errors - temp folder will be cleaned up by OS eventually
                }
            }

            // Report final progress
            progress?.Report((processedCount, totalPhotos, "Complete"));

            // Build result message
            string message;
            if (cancellationToken.IsCancellationRequested)
            {
                var cancelParts = new List<string>();
                if (processedCount > 0) cancelParts.Add($"{processedCount} processed");
                if (skippedCount > 0) cancelParts.Add($"{skippedCount} skipped");

                message = $"Operation cancelled: {string.Join(", ", cancelParts)} of {totalPhotos} photo(s).";
                return (processedCount > 0, message);
            }
            else if (processedCount == photos.Count)
            {
                message = $"Successfully upscaled {processedCount} photo(s) with Topaz Photo AI in '{outputFolder}'";
            }
            else if (processedCount > 0 || skippedCount > 0)
            {
                var parts = new List<string>();

                if (processedCount > 0)
                {
                    parts.Add($"{processedCount} upscaled");
                }
                if (skippedCount > 0)
                {
                    parts.Add($"{skippedCount} skipped");
                }
                if (failedFiles.Count > 0)
                {
                    parts.Add($"{failedFiles.Count} failed");
                }

                message = $"Upscale complete: {string.Join(", ", parts)} of {photos.Count} photo(s).";

                if (failedFiles.Count > 0)
                {
                    message += $"\n\nFailed files:\n{string.Join("\n", failedFiles)}";
                }
            }
            else
            {
                message = $"Failed to upscale photos:\n{string.Join("\n", failedFiles)}";
            }

            return (processedCount > 0, message);
        }
        catch (Exception ex)
        {
            return (false, $"Error during Topaz Photo AI upscale: {ex.Message}");
        }
    }

    /// <summary>
    /// Processes a single photo through Topaz Photo AI with retry logic
    /// </summary>
    private async Task ProcessSinglePhotoAsync(
        PhotoItem photo,
        int index,
        int totalPhotos,
        string tpaiExePath,
        string tempFolder,
        string outputFolder,
        IProgress<(int current, int total, string status)>? progress,
        CancellationToken cancellationToken)
    {
        // Validate input file exists
        if (!File.Exists(photo.FilePath))
        {
            throw new Exception($"FAILED: {photo.FileName}: Input file not found");
        }

        // Retry up to 3 times for exit code -2 (transient errors)
        const int maxRetries = 3;
        bool success = false;
        int lastExitCode = 0;
        string lastError = "";

        for (int attempt = 1; attempt <= maxRetries && !success; attempt++)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                throw new OperationCanceledException();
            }

            // Note: Progress reporting has been moved to WorkItemCompleted/WorkItemFailed events
            // to avoid progress bar jumping backward when workers complete out of order

            // Build command line arguments for tpai.exe using ArgumentList
            var processStartInfo = new ProcessStartInfo
            {
                FileName = tpaiExePath,
                WorkingDirectory = TopazInstallPath,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true
            };

            // Add arguments individually - Write to temp folder instead of network folder
            processStartInfo.ArgumentList.Add("--output");
            processStartInfo.ArgumentList.Add(tempFolder);

            // Preserve the original format
            var extension = Path.GetExtension(photo.FilePath).TrimStart('.').ToLowerInvariant();
            if (!string.IsNullOrEmpty(extension))
            {
                processStartInfo.ArgumentList.Add("--format");
                processStartInfo.ArgumentList.Add(extension);
            }

            // Use autopilot mode
            processStartInfo.ArgumentList.Add("--upscale");
            processStartInfo.ArgumentList.Add(photo.FilePath);

            // Determine expected intermediate output file path (Topaz output in temp folder)
            var intermediateFileName = Path.GetFileName(photo.FilePath);
            var intermediateFilePath = Path.Combine(tempFolder, intermediateFileName);

            // Determine final WebP output file path
            var webpFileNameWithoutExt = Path.GetFileNameWithoutExtension(photo.FilePath);
            var webpFileName = webpFileNameWithoutExt + ".webp";
            var webpFilePath = Path.Combine(outputFolder, webpFileName);

            using (var process = Process.Start(processStartInfo))
            {
                if (process == null)
                {
                    throw new Exception($"FAILED: {photo.FileName}: Failed to start Topaz Photo AI process");
                }

                // Read output asynchronously
                var outputTask = process.StandardOutput.ReadToEndAsync();
                var errorTask = process.StandardError.ReadToEndAsync();

                // Wait for process with timeout (5 minutes per image)
                if (!process.WaitForExit(300000))
                {
                    process.Kill();
                    throw new Exception($"FAILED: {photo.FileName}: Process timeout (exceeded 5 minutes)");
                }

                var output = await outputTask;
                var error = await errorTask;
                lastExitCode = process.ExitCode;
                lastError = error;

                // Check if intermediate output file was created successfully
                if (File.Exists(intermediateFilePath))
                {
                    var fileInfo = new FileInfo(intermediateFilePath);
                    if (fileInfo.Length > 0)
                    {
                        // Convert to WebP and delete intermediate file
                        try
                        {
                            using (var image = Image.Load(intermediateFilePath))
                            {
                                // Take EXIF/XMP from the original rather than trusting
                                // whatever tpai carried into its intermediate file.
                                // Identify reads metadata without decoding pixels.
                                var sourceInfo = Image.Identify(photo.FilePath);
                                ImageMetadataCopier.CopyFrom(sourceInfo.Metadata, image);

                                var webpEncoder = new WebpEncoder
                                {
                                    Quality = 90,
                                    FileFormat = WebpFileFormatType.Lossy,
                                    SkipMetadata = false
                                };
                                image.Save(webpFilePath, webpEncoder);
                            }

                            // Delete the intermediate file
                            File.Delete(intermediateFilePath);

                            // Verify WebP file was created
                            if (File.Exists(webpFilePath) && new FileInfo(webpFilePath).Length > 0)
                            {
                                success = true; // Success! Exit retry loop
                                return;
                            }
                            else
                            {
                                lastError = "Failed to create WebP file";
                            }
                        }
                        catch (Exception conversionEx)
                        {
                            // Try to clean up intermediate file
                            if (File.Exists(intermediateFilePath))
                            {
                                try { File.Delete(intermediateFilePath); } catch { }
                            }
                            throw new Exception($"FAILED: {photo.FileName}: WebP conversion failed - {conversionEx.Message}");
                        }
                    }
                    else
                    {
                        throw new Exception($"FAILED: {photo.FileName}: Output file is empty");
                    }
                }
                else
                {
                    // Output file wasn't created
                    // Check if this is exit code -2 (transient error) and we have retries left
                    if (lastExitCode == -2 && attempt < maxRetries)
                    {
                        // Will retry on next iteration after a brief delay
                        await Task.Delay(2000, cancellationToken);
                        continue;
                    }
                    else
                    {
                        // Out of retries or different error
                        lastError = $"Output file not created. Exit code: {lastExitCode} (0x{lastExitCode:X})";
                        if (!string.IsNullOrEmpty(error))
                            lastError += $"\nStderr: {error}";
                        break;
                    }
                }
            }
        }

        // If we didn't succeed after all retries, throw exception
        if (!success)
        {
            throw new Exception($"FAILED: {photo.FileName}: {lastError}");
        }
    }
}
