namespace Photonize.Helpers;

/// <summary>
/// How a stored picture is turned for viewing: an optional left-right flip, then a
/// number of clockwise quarter turns. This covers the same eight cases as the TIFF
/// orientation tag in a form that rotate and flip buttons can work with.
/// </summary>
public readonly record struct PictureOrientation(bool Mirrored, int QuarterTurns)
{
    public static PictureOrientation Upright => new(false, 0);

    public bool SwapsAxes => QuarterTurns % 2 == 1;

    /// <summary>From a TIFF orientation tag; anything outside 1-8 is upright.</summary>
    public static PictureOrientation FromTiff(int value) => value switch
    {
        2 => new(true, 0),
        3 => new(false, 2),
        4 => new(true, 2),
        5 => new(true, 3),
        6 => new(false, 1),
        7 => new(true, 1),
        8 => new(false, 3),
        _ => Upright
    };

    public PictureOrientation RotatedClockwise() => this with { QuarterTurns = (QuarterTurns + 1) % 4 };

    public PictureOrientation RotatedAnticlockwise() => this with { QuarterTurns = (QuarterTurns + 3) % 4 };

    /// <summary>Flips what is on screen left to right, whichever way round it is.</summary>
    public PictureOrientation Flipped() => new(!Mirrored, (4 - QuarterTurns) % 4);

    /// <summary>Where a point of the stored picture appears on screen, in fractions.</summary>
    public (double X, double Y) ToView(double x, double y)
    {
        if (Mirrored)
            x = 1 - x;

        return QuarterTurns switch
        {
            1 => (1 - y, x),
            2 => (1 - x, 1 - y),
            3 => (y, 1 - x),
            _ => (x, y)
        };
    }

    /// <summary>The inverse of <see cref="ToView(double, double)"/>.</summary>
    public (double X, double Y) ToStored(double x, double y)
    {
        (x, y) = QuarterTurns switch
        {
            1 => (y, 1 - x),
            2 => (1 - x, 1 - y),
            3 => (1 - y, x),
            _ => (x, y)
        };

        return Mirrored ? (1 - x, y) : (x, y);
    }

    public CropRect ToView(CropRect crop) => FromCorners(ToView(crop.Left, crop.Top), ToView(crop.Right, crop.Bottom));

    public CropRect ToStored(CropRect crop) =>
        FromCorners(ToStored(crop.Left, crop.Top), ToStored(crop.Right, crop.Bottom));

    private static CropRect FromCorners((double X, double Y) a, (double X, double Y) b) =>
        new(Math.Min(a.X, b.X), Math.Min(a.Y, b.Y), Math.Max(a.X, b.X), Math.Max(a.Y, b.Y));

    /// <summary>
    /// Turns the pixels, passing each through its channel's table on the way.
    /// </summary>
    /// <param name="tables">Three 256-entry tables, one per output channel.</param>
    /// <param name="sourceChannel">Which input channel feeds each output channel.</param>
    public (byte[] Pixels, int Width, int Height) Apply(
        byte[] source, int width, int height, byte[][] tables, IReadOnlyList<int> sourceChannel)
    {
        var (outWidth, outHeight) = SwapsAxes ? (height, width) : (width, height);
        var target = new byte[source.Length];
        var (mirrored, turns) = this;

        // Where the output's first pixel comes from, and how far apart neighbours are.
        int Index(int viewX, int viewY)
        {
            var (x, y) = turns switch
            {
                1 => (viewY, height - 1 - viewX),
                2 => (width - 1 - viewX, height - 1 - viewY),
                3 => (width - 1 - viewY, viewX),
                _ => (viewX, viewY)
            };
            return ((y * width) + (mirrored ? width - 1 - x : x)) * 3;
        }

        var origin = Index(0, 0);
        var stepX = outWidth > 1 ? Index(1, 0) - origin : 0;
        var stepY = outHeight > 1 ? Index(0, 1) - origin : 0;
        var (red, green, blue) = (tables[0], tables[1], tables[2]);
        var (fromRed, fromGreen, fromBlue) = (sourceChannel[0], sourceChannel[1], sourceChannel[2]);

        Parallel.For(0, outHeight, y =>
        {
            var from = origin + y * stepY;
            var to = y * outWidth * 3;
            for (var x = 0; x < outWidth; x++, from += stepX, to += 3)
            {
                target[to] = red[source[from + fromRed]];
                target[to + 1] = green[source[from + fromGreen]];
                target[to + 2] = blue[source[from + fromBlue]];
            }
        });

        return (target, outWidth, outHeight);
    }
}
