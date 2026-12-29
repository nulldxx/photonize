using System.IO;
using Photonize.Helpers;

namespace Photonize.Services;

/// <summary>One negative and how it is to be converted.</summary>
public sealed record NegativeJob(string FilePath, NegativeSettings Settings);

/// <summary>What the wizard needs to know about a negative before showing it.</summary>
/// <param name="Image">A small copy, enough to measure levels from.</param>
public sealed record NegativeAnalysis(LinearImage Image, DetectedFrame Frame);

/// <summary>
/// Turns negative DNGs into positive ones, in a subfolder. The originals are only read.
/// </summary>
public sealed class NegativeConverter
{
    public const string OutputFolderName = "dng-positive";

    private const int AnalysisSize = 500;
    private const int PreviewSize = 1024;

    // A 24-megapixel frame needs about 150 MB while it is being worked on, so memory
    // rather than processor count sets the limit.
    private const int MaxParallel = 3;

    /// <summary>Reads a negative just far enough to find the frame in it.</summary>
    /// <exception cref="DngFormatException">The file cannot be converted.</exception>
    public static NegativeAnalysis Analyse(string filePath, CancellationToken cancellationToken = default)
    {
        using var stream = File.OpenRead(filePath);
        var image = LinearDngReader.Open(stream).DecodeForDisplay(AnalysisSize, cancellationToken);
        return new NegativeAnalysis(image, NegativeFrameDetector.Detect(image));
    }

    /// <summary>A copy sharp enough to judge the picture by.</summary>
    /// <exception cref="DngFormatException">The file cannot be converted.</exception>
    public static LinearImage LoadPreview(string filePath, CancellationToken cancellationToken = default)
    {
        using var stream = File.OpenRead(filePath);
        return LinearDngReader.Open(stream).DecodeForDisplay(PreviewSize, cancellationToken);
    }

    /// <summary>The automatic starting point for a frame.</summary>
    public static NegativeSettings AutomaticSettings(NegativeAnalysis analysis, DetectedFrame frame)
    {
        var settings = new NegativeSettings
        {
            Crop = frame.Crop,
            FilmBase = frame.FilmBase,
            Film = NegativeInversion.GuessFilm(analysis.Image, frame.Crop, frame.FilmBase)
        };
        return NegativeInversion.WithAutoLevels(settings, analysis.Image);
    }

    /// <summary>
    /// Converts every job into <c>dng-positive</c> under <paramref name="directoryPath"/>.
    /// A file that fails is reported and does not stop the others.
    /// </summary>
    /// <param name="overwriteCallback">Asked once, with the names that already exist.</param>
    /// <exception cref="OperationCanceledException">Cancelled; finished files are kept and
    /// no partial one is left behind.</exception>
    public async Task<(bool Success, string Message)> ConvertAsync(
        IReadOnlyList<NegativeJob> jobs,
        string directoryPath,
        Func<List<string>, OverwriteOption>? overwriteCallback = null,
        IProgress<(int current, int total, string status)>? progress = null,
        CancellationToken cancellationToken = default)
    {
        if (jobs.Count == 0)
            return (false, "No negatives to convert.");

        var outputFolder = Path.Combine(directoryPath, OutputFolderName);
        string OutputPath(NegativeJob job) =>
            Path.Combine(outputFolder, Path.GetFileNameWithoutExtension(job.FilePath) + ".dng");

        var existing = jobs.Where(job => File.Exists(OutputPath(job))).ToList();
        var remaining = jobs;
        if (existing.Count > 0 && overwriteCallback != null)
        {
            switch (overwriteCallback(existing.Select(job => Path.GetFileName(OutputPath(job))).ToList()))
            {
                case OverwriteOption.Cancel:
                    throw new OperationCanceledException();
                case OverwriteOption.SkipExisting:
                    remaining = jobs.Except(existing).ToList();
                    break;
            }
        }

        Directory.CreateDirectory(outputFolder);

        var failures = new List<string>();
        var done = 0;
        progress?.Report((0, remaining.Count, "Converting..."));

        // Unlike WorkerQueue, this waits for running files even when cancelled, so their
        // temporary files are gone by the time the folder is reloaded.
        var options = new ParallelOptions
        {
            MaxDegreeOfParallelism = Math.Clamp(Environment.ProcessorCount / 2, 1, MaxParallel),
            CancellationToken = cancellationToken
        };
        await Task.Run(() => Parallel.ForEach(remaining, options, job =>
        {
            try
            {
                ConvertFile(job, OutputPath(job), cancellationToken);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                lock (failures)
                    failures.Add($"{Path.GetFileName(job.FilePath)}: {ex.Message}");
            }

            // Reported under the lock so the count can never appear to run backwards.
            lock (failures)
            {
                done++;
                progress?.Report((done, remaining.Count, $"Completed {done} of {remaining.Count}"));
            }
        }), CancellationToken.None);

        var converted = remaining.Count - failures.Count;
        var skipped = jobs.Count - remaining.Count;
        var message = $"{converted} negative{(converted == 1 ? "" : "s")} converted to '{outputFolder}'.";
        if (skipped > 0)
            message += $"\n{skipped} already there and skipped.";
        if (failures.Count > 0)
            message += $"\n\n{failures.Count} failed:\n{string.Join("\n", failures)}";

        return (converted > 0 || failures.Count == 0, message);
    }

    private static void ConvertFile(NegativeJob job, string outputPath, CancellationToken cancellationToken)
    {
        // The input folder may itself be a "dng-positive" sibling; never write over a source.
        if (string.Equals(Path.GetFullPath(job.FilePath), Path.GetFullPath(outputPath), StringComparison.OrdinalIgnoreCase))
            throw new IOException("the output would replace the original.");

        var settings = job.Settings;
        using var stream = File.OpenRead(job.FilePath);
        var reader = LinearDngReader.Open(stream);
        var region = settings.Crop.ToPixels(reader.Main.Width, reader.Main.Height);
        var image = reader.Decode(reader.Main, region, cancellationToken);

        var tables = NegativeInversion.ToDngTables(NegativeInversion.BuildCurves(settings, image.Linear));
        var (pixels, width, height) = settings.Orientation.Apply(
            image.Pixels, image.Width, image.Height, tables, settings.SourceChannels);

        var previewTable = Enumerable.Range(0, 256)
            .Select(code => (byte)Math.Round(NegativeInversion.LinearToScreen(Math.Pow(code / 255.0, 2)) * 255))
            .ToArray();

        // Written under another name first, so a failure cannot leave half a file behind
        // or destroy the one being replaced.
        var temporary = outputPath + "." + Guid.NewGuid().ToString("N")[..8] + ".tmp";
        try
        {
            using (var output = File.Create(temporary))
                LinearDngWriter.Write(output, pixels, width, height, previewTable, reader, cancellationToken);
            File.Move(temporary, outputPath, overwrite: true);
        }
        catch
        {
            File.Delete(temporary);
            throw;
        }
    }
}
