using Photonize.Helpers;
using Photonize.Services;
using Xunit;

namespace Photonize.Tests;

/// <summary>
/// Turning negatives into positives: the tone arithmetic, finding the frame, the crop
/// and turning geometry, and the file handling around them.
/// </summary>
public class NegativeConversionTests
{
    private static readonly float[][] Straight = Enumerable.Range(0, 3)
        .Select(_ => Enumerable.Range(0, 256).Select(code => code / 255f).ToArray())
        .ToArray();

    // ------------------------------------------------------------------------- tones

    [Fact]
    public void ClearFilmBecomesBlackAndDenseFilmWhite()
    {
        var settings = new NegativeSettings { FilmBase = new(0.8, 0.8, 0.8), WhiteDensity = new(1, 1, 1) };

        var curve = NegativeInversion.BuildCurves(settings, Straight)[1];

        Assert.Equal(0, curve[204]);       // the film base itself
        Assert.Equal(1, curve[20], 0.02);  // a tenth of its light: density 1
        for (var code = 1; code < 256; code++)
            Assert.True(curve[code] <= curve[code - 1], $"more light must never give a brighter positive (code {code})");
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(1)]
    public void EverySliderKeepsTonesInOrder(double amount)
    {
        var plain = new NegativeSettings { WhiteDensity = new(1.5, 1.5, 1.5), Film = FilmType.Colour };
        foreach (var settings in new[]
                 {
                     plain with { Exposure = amount }, plain with { Contrast = amount }, plain with { Blacks = amount },
                     plain with { Whites = amount }, plain with { Warmth = amount }, plain with { Tint = amount }
                 })
        {
            foreach (var curve in NegativeInversion.BuildCurves(settings, Straight))
            {
                Assert.All(curve, value => Assert.InRange(value, 0, 1));
                for (var code = 1; code < 256; code++)
                    Assert.True(curve[code] <= curve[code - 1] + 1e-9);
            }
        }
    }

    [Fact]
    public void TheToneSlidersBrightenToTheRight()
    {
        var plain = new NegativeSettings { WhiteDensity = new(1.5, 1.5, 1.5) };
        double Middle(NegativeSettings settings) => NegativeInversion.BuildCurves(settings, Straight)[1][60];

        Assert.True(Middle(plain with { Exposure = 0.5 }) > Middle(plain));
        Assert.True(Middle(plain with { Whites = 0.5 }) > Middle(plain));
        Assert.True(Middle(plain with { Blacks = 0.5 }) > Middle(plain));
    }

    [Fact]
    public void BlackAndWhiteFilmComesOutNeutralWhateverTheLightSource()
    {
        // Every channel is read from green, so a tinted scan cannot tint the result.
        var settings = new NegativeSettings { FilmBase = new(0.45, 0.85, 0.55), Warmth = 1, Tint = 1 };

        var curves = NegativeInversion.BuildCurves(settings, Straight);

        Assert.Equal(curves[1], curves[0]);
        Assert.Equal(curves[1], curves[2]);
        Assert.Equal(new[] { 1, 1, 1 }, settings.SourceChannels);
    }

    [Fact]
    public void TheOrangeMaskOfColourFilmIsRemoved()
    {
        // The same grey ramp seen through an orange base: each channel is scaled down.
        var mask = new[] { 0.9, 0.5, 0.25 };
        var image = Paint(200, 50, (x, _) =>
        {
            var light = Math.Pow(10, -x / 200.0);
            return (light * mask[0], light * mask[1], light * mask[2]);
        });
        var settings = NegativeInversion.WithAutoLevels(
            new NegativeSettings { Film = FilmType.Colour, FilmBase = new(mask[0], mask[1], mask[2]) }, image);

        var tables = NegativeInversion.ToScreenTables(NegativeInversion.BuildCurves(settings, image.Linear));
        var (pixels, _, _) = PictureOrientation.Upright.Apply(image.Pixels, 200, 50, tables, settings.SourceChannels);

        // Blue has only a quarter of the codes to work with, and in the dense end one of
        // them is worth about ten levels of the result.
        foreach (var x in new[] { 40, 100, 160 })
        {
            Assert.InRange(pixels[x * 3] - pixels[x * 3 + 1], -10, 10);
            Assert.InRange(pixels[x * 3 + 2] - pixels[x * 3 + 1], -10, 10);
        }
    }

    [Fact]
    public void OnlyFilmWhoseChannelsDisagreeIsTakenForColour()
    {
        var baseLight = new ChannelValues(0.8, 0.8, 0.8);
        var mono = Paint(80, 80, (x, _) => Grey(0.1 + x * 0.008));
        var colour = Paint(80, 80, (x, y) => (0.1 + x * 0.008, 0.1 + y * 0.008, 0.4));

        Assert.Equal(FilmType.BlackAndWhite, NegativeInversion.GuessFilm(mono, CropRect.Full, baseLight));
        Assert.Equal(FilmType.Colour, NegativeInversion.GuessFilm(colour, CropRect.Full, baseLight));
    }

    [Fact]
    public void LevelsIgnoreEverythingOutsideTheCrop()
    {
        // Pitch-black holder around a mid-toned picture.
        var image = Paint(100, 100, (x, y) => Grey(x is > 20 and < 80 && y is > 20 and < 80 ? 0.2 + x * 0.004 : 0));
        var settings = new NegativeSettings { Crop = new(0.25, 0.25, 0.75, 0.75) };

        var cropped = NegativeInversion.WithAutoLevels(settings, image);
        var whole = NegativeInversion.WithAutoLevels(settings with { Crop = CropRect.Full }, image);

        Assert.InRange(cropped.WhiteDensity.Green, 0.4, 0.75);
        Assert.True(whole.WhiteDensity.Green > 3);
    }

    // ------------------------------------------------------------- finding the frame

    [Fact]
    public void FindsAFrameBetweenItsNeighbours()
    {
        var found = NegativeFrameDetector.Detect(Strip(140, 360));

        Assert.False(found.Doubtful);
        AssertNear(new CropRect(140 / 500.0, 20 / 330.0, 360 / 500.0, 310 / 330.0), found.Crop);
        Assert.Equal(0.8, found.FilmBase.Green, 0.02);
    }

    [Fact]
    public void FindsAFrameInAnUprightStrip()
    {
        var lying = Strip(140, 360);
        var upright = Paint(330, 500, (x, y) => Grey(lying.Pixels[(x * 500 + y) * 3] / 255.0));

        var found = NegativeFrameDetector.Detect(upright);

        Assert.False(found.Doubtful);
        AssertNear(new CropRect(20 / 330.0, 140 / 500.0, 310 / 330.0, 360 / 500.0), found.Crop);
    }

    [Fact]
    public void ABrightUnevenPartOfThePictureIsNotTakenForTheGap()
    {
        // Thin, textured film across a third of the frame, like a dark wood.
        var found = NegativeFrameDetector.Detect(Strip(140, 360, thinFrom: 200, thinTo: 280));

        AssertNear(new CropRect(140 / 500.0, 20 / 330.0, 360 / 500.0, 310 / 330.0), found.Crop);
    }

    [Fact]
    public void AMisreadFrameTakesTheRollsUsualSizeAndIsMarkedForChecking()
    {
        var good = NegativeFrameDetector.Detect(Strip(140, 360));

        // The right-hand gap was missed, so the frame ran on into the next one.
        var bad = good with
        {
            Crop = good.Crop with { Right = 0.95 },
            Bounded = false,
            Doubtful = true,
            Edges = good.Edges.Where(edge => edge < 0.5).ToArray()
        };

        var result = NegativeFrameDetector.Reconcile(new[] { good, good, bad, good });

        Assert.True(result[2].Doubtful);
        AssertNear(good.Crop, result[2].Crop);
        Assert.All(new[] { 0, 1, 3 }, i => Assert.Equal(good.Crop, result[i].Crop));
    }

    [Fact]
    public void TooFewFramesToCompareAreLeftAlone()
    {
        var one = NegativeFrameDetector.Detect(Strip(140, 360));
        var other = NegativeFrameDetector.Detect(Strip(140, 300));

        Assert.Equal(new[] { one.Crop, other.Crop }, NegativeFrameDetector.Reconcile(new[] { one, other }).Select(f => f.Crop));
    }

    [Fact]
    public void AnImageThatIsNotAFilmStripStillGetsAUsableCrop()
    {
        foreach (var light in new[] { 0.0, 0.5, 1.0 })
        {
            var found = NegativeFrameDetector.Detect(Paint(100, 80, (_, _) => Grey(light)));
            Assert.InRange(found.Crop.Width, 0.2, 1);
            Assert.True(found.Doubtful);
        }
    }

    // --------------------------------------------------------------------- geometry

    [Fact]
    public void TurningPixelsAgreesWithTurningPoints()
    {
        // 3x2, each pixel holding its own index.
        var source = Enumerable.Range(0, 6).SelectMany(i => new[] { (byte)i, (byte)i, (byte)i }).ToArray();
        var plain = Enumerable.Repeat(Enumerable.Range(0, 256).Select(i => (byte)i).ToArray(), 3).ToArray();

        for (var tiff = 1; tiff <= 8; tiff++)
        {
            var orientation = PictureOrientation.FromTiff(tiff);
            var (pixels, width, height) = orientation.Apply(source, 3, 2, plain, new[] { 0, 1, 2 });
            for (var y = 0; y < 2; y++)
            for (var x = 0; x < 3; x++)
            {
                var (viewX, viewY) = orientation.ToView((x + 0.5) / 3, (y + 0.5) / 2);
                Assert.Equal(y * 3 + x, pixels[((int)(viewY * height) * width + (int)(viewX * width)) * 3]);

                var (backX, backY) = orientation.ToStored(viewX, viewY);
                Assert.Equal((x + 0.5) / 3, backX, 9);
                Assert.Equal((y + 0.5) / 2, backY, 9);
            }
        }
    }

    [Fact]
    public void FlippingMirrorsWhatIsOnScreenHoweverItIsTurned()
    {
        for (var tiff = 1; tiff <= 8; tiff++)
        {
            var orientation = PictureOrientation.FromTiff(tiff);
            var before = orientation.ToView(0.2, 0.3);
            var after = orientation.Flipped().ToView(0.2, 0.3);
            Assert.Equal(1 - before.X, after.X, 9);
            Assert.Equal(before.Y, after.Y, 9);
        }
    }

    [Fact]
    public void CropEdgesStopAtThePictureAndAtEachOther()
    {
        var crop = new CropRect(0.2, 0.2, 0.8, 0.8);

        Assert.Equal(0, crop.Drag(CropHandle.Left, -5, 0).Left);
        Assert.Equal(CropRect.MinimumSize, crop.Drag(CropHandle.Left, 5, 0).Width, 9);
        Assert.Equal(CropRect.MinimumSize, crop.Drag(CropHandle.Bottom | CropHandle.Right, -5, -5).Height, 9);

        var moved = crop.Drag(CropHandle.Move, 5, -5);
        Assert.Equal((0.4, 0.0, 1.0), (Math.Round(moved.Left, 9), Math.Round(moved.Top, 9), Math.Round(moved.Right, 9)));
    }

    [Fact]
    public void CropHandlesAreFoundAtEdgesAndCorners()
    {
        var crop = new CropRect(0.2, 0.2, 0.8, 0.8);

        Assert.Equal(CropHandle.Left | CropHandle.Top, crop.HitTest(0.21, 0.19, 0.02, 0.02));
        Assert.Equal(CropHandle.Right, crop.HitTest(0.8, 0.5, 0.02, 0.02));
        Assert.Equal(CropHandle.Move, crop.HitTest(0.5, 0.5, 0.02, 0.02));
        Assert.Equal(CropHandle.None, crop.HitTest(0.1, 0.5, 0.02, 0.02));
    }

    // ------------------------------------------------------------------------- files

    [Fact]
    public async Task ConvertsCropsAndTurnsWithoutTouchingTheOriginal()
    {
        using var folder = new TemporaryFolder();
        var source = folder.AddNegative("roll.dng");
        var original = File.ReadAllBytes(source);
        var settings = new NegativeSettings
        {
            Crop = new(0.25, 0, 0.75, 1),
            Orientation = PictureOrientation.FromTiff(6),
            WhiteDensity = new(1, 1, 1)
        };

        var (success, message) = await new NegativeConverter().ConvertAsync(new[] { new NegativeJob(source, settings) }, folder.Path);

        Assert.True(success, message);
        Assert.Equal(original, File.ReadAllBytes(source));
        using var output = File.OpenRead(folder.Output("roll.dng"));
        var main = LinearDngReader.Open(output).Main;
        Assert.Equal((80, 100), (main.Width, main.Height)); // 100x80 kept, then turned
    }

    [Fact]
    public async Task OneBadFileDoesNotStopTheOthers()
    {
        using var folder = new TemporaryFolder();
        var good = folder.AddNegative("good.dng");
        var bad = System.IO.Path.Combine(folder.Path, "bad.dng");
        File.WriteAllText(bad, "not a DNG at all");

        var (success, message) = await new NegativeConverter().ConvertAsync(
            new[] { new NegativeJob(bad, new()), new NegativeJob(good, new()) }, folder.Path);

        Assert.True(success);
        Assert.Contains("bad.dng", message);
        Assert.Equal(new[] { folder.Output("good.dng") }, Directory.GetFiles(folder.OutputPath));
    }

    [Fact]
    public async Task ExistingFilesAreSkippedOrLeftAloneAsAsked()
    {
        using var folder = new TemporaryFolder();
        var jobs = new[] { new NegativeJob(folder.AddNegative("a.dng"), new()) };
        Directory.CreateDirectory(folder.OutputPath);
        File.WriteAllText(folder.Output("a.dng"), "keep me");
        var converter = new NegativeConverter();

        await converter.ConvertAsync(jobs, folder.Path, _ => OverwriteOption.SkipExisting);
        Assert.Equal("keep me", File.ReadAllText(folder.Output("a.dng")));

        await Assert.ThrowsAnyAsync<OperationCanceledException>(
            () => converter.ConvertAsync(jobs, folder.Path, _ => OverwriteOption.Cancel));
        Assert.Equal("keep me", File.ReadAllText(folder.Output("a.dng")));

        await converter.ConvertAsync(jobs, folder.Path, _ => OverwriteOption.OverwriteAll);
        Assert.NotEqual("keep me", File.ReadAllText(folder.Output("a.dng")));
    }

    [Fact]
    public async Task CancellingLeavesNoPartialFiles()
    {
        using var folder = new TemporaryFolder();
        var jobs = Enumerable.Range(0, 20)
            .Select(i => new NegativeJob(folder.AddNegative($"{i}.dng"), new()))
            .ToList();
        using var cancel = new CancellationTokenSource();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => new NegativeConverter().ConvertAsync(
            jobs, folder.Path, progress: new Immediate(p => { if (p.current >= 1) cancel.Cancel(); }),
            cancellationToken: cancel.Token));

        var written = Directory.GetFiles(folder.OutputPath);
        Assert.InRange(written.Length, 1, 19);
        Assert.All(written, file => Assert.EndsWith(".dng", file));
    }

    // ---------------------------------------------------------------------- helpers

    private static (double, double, double) Grey(double light) => (light, light, light);

    private static LinearImage Paint(int width, int height, Func<int, int, (double R, double G, double B)> light)
    {
        var pixels = new byte[width * height * 3];
        for (var y = 0; y < height; y++)
        for (var x = 0; x < width; x++)
        {
            var (r, g, b) = light(x, y);
            var i = (y * width + x) * 3;
            pixels[i] = (byte)Math.Round(r * 255);
            pixels[i + 1] = (byte)Math.Round(g * 255);
            pixels[i + 2] = (byte)Math.Round(b * 255);
        }

        return new LinearImage(width, height, pixels, Straight);
    }

    /// <summary>
    /// A 500x330 scan of film lying in a black holder: the frame wanted, a clear gap of
    /// 30 pixels at each side, and parts of the frames beyond them.
    /// </summary>
    private static LinearImage Strip(int left, int right, int thinFrom = 0, int thinTo = 0) =>
        Paint(500, 330, (x, y) =>
        {
            if (x is < 10 or >= 490 || y is < 20 or >= 310)
                return Grey(0);
            if ((x >= left - 30 && x < left) || (x >= right && x < right + 30))
                return Grey(0.8);
            if (x >= thinFrom && x < thinTo)
                return Grey((x * 7 + y * 13) % 40 < 8 ? 0.25 : 0.76);
            return Grey(0.08 + (x * 31 + y * 17) % 50 * 0.006);
        });

    private static void AssertNear(CropRect expected, CropRect actual)
    {
        const double tolerance = 0.03;
        Assert.Equal(expected.Left, actual.Left, tolerance);
        Assert.Equal(expected.Top, actual.Top, tolerance);
        Assert.Equal(expected.Right, actual.Right, tolerance);
        Assert.Equal(expected.Bottom, actual.Bottom, tolerance);
    }

    /// <summary>Reports straight away; Progress would post to another thread.</summary>
    private sealed class Immediate : IProgress<(int current, int total, string status)>
    {
        private readonly Action<(int current, int total, string status)> _report;

        public Immediate(Action<(int current, int total, string status)> report) => _report = report;

        public void Report((int current, int total, string status) value) => _report(value);
    }

    private sealed class TemporaryFolder : IDisposable
    {
        public string Path { get; } = Directory.CreateTempSubdirectory("photonize-negatives-").FullName;

        public string OutputPath => System.IO.Path.Combine(Path, NegativeConverter.OutputFolderName);

        public string Output(string name) => System.IO.Path.Combine(OutputPath, name);

        /// <summary>A 200x80 DNG with a plain ramp in it.</summary>
        public string AddNegative(string name)
        {
            var path = System.IO.Path.Combine(Path, name);
            var ramp = Paint(200, 80, (x, _) => Grey(x / 200.0));
            using var stream = File.Create(path);
            LinearDngWriter.Write(stream, ramp.Pixels, 200, 80, new byte[256]);
            return path;
        }

        public void Dispose() => Directory.Delete(Path, recursive: true);
    }
}
