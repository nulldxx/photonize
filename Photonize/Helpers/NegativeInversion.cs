using Photonize.Services;

namespace Photonize.Helpers;

public enum FilmType
{
    BlackAndWhite,
    Colour
}

/// <summary>One number per colour channel.</summary>
public readonly record struct ChannelValues(double Red, double Green, double Blue)
{
    public double this[int channel] => channel switch { 0 => Red, 1 => Green, _ => Blue };

    public static ChannelValues From(Func<int, double> value) => new(value(0), value(1), value(2));
}

/// <summary>Everything that decides how one negative becomes a positive.</summary>
public sealed record NegativeSettings
{
    public FilmType Film { get; init; } = FilmType.BlackAndWhite;

    /// <summary>The light that gets through clear film: the reference density is measured from.</summary>
    public ChannelValues FilmBase { get; init; } = new(1, 1, 1);

    /// <summary>
    /// True once the film base has been picked by hand: clear film then becomes black,
    /// instead of the thinnest part of this particular frame.
    /// </summary>
    public bool BlackIsFilmBase { get; init; }

    /// <summary>The densities that become black and white, found by <see cref="NegativeInversion.WithAutoLevels"/>.</summary>
    public ChannelValues BlackDensity { get; init; } = new(0, 0, 0);
    public ChannelValues WhiteDensity { get; init; } = new(2, 2, 2);

    /// <summary>The part of the scan to keep, relative to the picture as stored.</summary>
    public CropRect Crop { get; init; } = CropRect.Full;

    public PictureOrientation Orientation { get; init; } = PictureOrientation.Upright;

    // The sliders. All run -1 to 1 with 0 as the automatic result.
    public double Exposure { get; init; }
    public double Contrast { get; init; }
    public double Blacks { get; init; }
    public double Whites { get; init; }
    public double Warmth { get; init; }
    public double Tint { get; init; }

    /// <summary>The input channel behind each output channel. Black-and-white film is
    /// read from green alone, the cleanest channel of a camera scan.</summary>
    public IReadOnlyList<int> SourceChannels => Film == FilmType.Colour ? ColourSources : MonoSources;

    private static readonly int[] ColourSources = { 0, 1, 2 };
    private static readonly int[] MonoSources = { 1, 1, 1 };
}

/// <summary>
/// The arithmetic of turning a negative into a positive.
///
/// Film records brightness as density, so a pixel's density above clear film
/// (log10 of base over transmitted light) is what gets stretched between black and
/// white. Measuring from the film base, channel by channel, is also what removes the
/// orange mask of colour negatives.
///
/// Every step works on one channel at a time, so the whole conversion comes down to a
/// 256-entry table per channel. The wizard and the exporter use the same tables, which
/// is what makes the preview trustworthy.
/// </summary>
public static class NegativeInversion
{
    // Share of the frame allowed to clip at each end, so dust and specks do not set the levels.
    private const double ClipFraction = 0.004;

    // A blank or fogged frame has almost no range; stretching that would only show grain.
    private const double MinimumRange = 0.25;

    // How far a slider at its end moves the matching point, as a share of the range.
    private const double PointSliderReach = 0.35;

    private const double DarkestLight = 1e-4;

    // Spread between two channels' densities beyond which the film is taken to be colour.
    // The black-and-white samples this was tuned on measure 0.015 or less.
    private const double ColourSpread = 0.04;

    /// <summary>Density of a light level, measured from the film base.</summary>
    public static double Density(double light, double filmBase) =>
        Math.Log10(Math.Max(filmBase, DarkestLight) / Math.Max(light, DarkestLight));

    /// <summary>Finds the densities to use as black and white from the picture inside the crop.</summary>
    public static NegativeSettings WithAutoLevels(NegativeSettings settings, LinearImage image)
    {
        var histograms = Histograms(image, settings.Crop);

        (double Black, double White) Levels(int channel)
        {
            // Bright codes are thin film, so the histogram's top end is the picture's black.
            var black = settings.BlackIsFilmBase
                ? 0
                : Density(image.Linear[channel][CodeAt(histograms[channel], 1 - ClipFraction)], settings.FilmBase[channel]);
            var white = Density(image.Linear[channel][CodeAt(histograms[channel], ClipFraction)], settings.FilmBase[channel]);
            return (black, Math.Max(white, black + MinimumRange));
        }

        var levels = new[] { Levels(0), Levels(1), Levels(2) };
        return settings with
        {
            BlackDensity = ChannelValues.From(channel => levels[channel].Black),
            WhiteDensity = ChannelValues.From(channel => levels[channel].White)
        };
    }

    /// <summary>Guesses the film type: only colour film has channels that disagree.</summary>
    public static FilmType GuessFilm(LinearImage image, CropRect crop, ChannelValues filmBase)
    {
        var densities = Enumerable.Range(0, 3)
            .Select(channel => image.Linear[channel].Select(light => Density(light, filmBase[channel])).ToArray())
            .ToArray();
        var area = crop.ToPixels(image.Width, image.Height);

        double Spread(int channel)
        {
            double sum = 0, squares = 0;
            var count = 0;
            for (var y = area.Y; y < area.Bottom; y++)
            for (var x = area.X; x < area.Right; x++)
            {
                var index = (y * image.Width + x) * 3;

                // Clipped highlights and near-black codes lie about their colour.
                var green = image.Linear[1][image.Pixels[index + 1]];
                if (green is < 0.01f or > 0.95f)
                    continue;

                var difference = densities[channel][image.Pixels[index + channel]] - densities[1][image.Pixels[index + 1]];
                sum += difference;
                squares += difference * difference;
                count++;
            }

            return count == 0 ? 0 : Math.Sqrt(Math.Max(0, squares / count - sum / count * (sum / count)));
        }

        return Math.Max(Spread(0), Spread(2)) > ColourSpread ? FilmType.Colour : FilmType.BlackAndWhite;
    }

    /// <summary>The average light in a small patch, for picking the film base by hand.</summary>
    public static ChannelValues SampleLight(LinearImage image, double x, double y, int radius = 4)
    {
        var centreX = Math.Clamp((int)(x * image.Width), 0, image.Width - 1);
        var centreY = Math.Clamp((int)(y * image.Height), 0, image.Height - 1);
        var sums = new double[3];
        var count = 0;
        for (var py = Math.Max(0, centreY - radius); py <= Math.Min(image.Height - 1, centreY + radius); py++)
        for (var px = Math.Max(0, centreX - radius); px <= Math.Min(image.Width - 1, centreX + radius); px++)
        {
            for (var channel = 0; channel < 3; channel++)
                sums[channel] += image.Linear[channel][image.Pixels[(py * image.Width + px) * 3 + channel]];
            count++;
        }

        return ChannelValues.From(channel => Math.Max(sums[channel] / count, DarkestLight));
    }

    /// <summary>
    /// The finished tables: for each output channel, the positive's brightness (0-1, as
    /// a screen would show it) for every code of its source channel.
    /// </summary>
    public static double[][] BuildCurves(NegativeSettings settings, float[][] linear)
    {
        var curves = new double[3][];
        for (var output = 0; output < 3; output++)
        {
            var source = settings.SourceChannels[output];
            var black = settings.BlackDensity[source];
            var white = settings.WhiteDensity[source];
            var range = white - black;
            black += settings.Blacks * -PointSliderReach * range;
            white -= settings.Whites * PointSliderReach * range;
            range = Math.Max(white - black, 0.01);

            var stops = settings.Exposure * 1.5;
            if (settings.Film == FilmType.Colour)
            {
                stops += output switch
                {
                    0 => settings.Warmth * 0.4 + settings.Tint * 0.2,
                    1 => settings.Tint * -0.4,
                    _ => settings.Warmth * -0.4 + settings.Tint * 0.2
                };
            }

            // Brightness as a power curve: midtones move, black and white stay put.
            var power = Math.Pow(2, -stops);

            curves[output] = new double[256];
            for (var code = 0; code < 256; code++)
            {
                var value = Math.Clamp((Density(linear[source][code], settings.FilmBase[source]) - black) / range, 0, 1);
                value = Math.Pow(value, power);

                // Towards an S-curve, or the same distance the other way to flatten.
                var curved = value * value * (3 - 2 * value);
                curves[output][code] = Math.Clamp(value + settings.Contrast * (curved - value), 0, 1);
            }
        }

        return curves;
    }

    /// <summary>Tables giving ordinary 8-bit screen values.</summary>
    public static byte[][] ToScreenTables(double[][] curves) => ToTables(curves, value => value);

    /// <summary>Tables giving the codes <see cref="LinearDngWriter"/> stores.</summary>
    public static byte[][] ToDngTables(double[][] curves) =>
        ToTables(curves, value => LinearDngWriter.EncodeLinear(ScreenToLinear(value)));

    private static byte[][] ToTables(double[][] curves, Func<double, double> encode) =>
        curves.Select(curve => curve.Select(value => (byte)Math.Round(encode(value) * 255)).ToArray()).ToArray();

    /// <summary>The sRGB transfer function, screen value to linear light.</summary>
    public static double ScreenToLinear(double value) =>
        value <= 0.04045 ? value / 12.92 : Math.Pow((value + 0.055) / 1.055, 2.4);

    /// <summary>The inverse of <see cref="ScreenToLinear"/>.</summary>
    public static double LinearToScreen(double value) =>
        value <= 0.0031308 ? value * 12.92 : 1.055 * Math.Pow(value, 1 / 2.4) - 0.055;

    private static int[][] Histograms(LinearImage image, CropRect crop)
    {
        var histograms = new[] { new int[256], new int[256], new int[256] };
        var area = crop.ToPixels(image.Width, image.Height);
        for (var y = area.Y; y < area.Bottom; y++)
        for (var x = area.X; x < area.Right; x++)
        for (var channel = 0; channel < 3; channel++)
            histograms[channel][image.Pixels[(y * image.Width + x) * 3 + channel]]++;
        return histograms;
    }

    private static int CodeAt(int[] histogram, double fraction)
    {
        var target = histogram.Sum(count => (long)count) * fraction;
        long seen = 0;
        for (var code = 0; code < 256; code++)
        {
            seen += histogram[code];
            if (seen >= target && seen > 0)
                return code;
        }

        return 255;
    }
}
