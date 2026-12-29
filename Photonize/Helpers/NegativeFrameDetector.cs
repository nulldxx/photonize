using Photonize.Services;

namespace Photonize.Helpers;

/// <summary>What was found in one scan.</summary>
/// <param name="Crop">The picture, without film border, holder or neighbouring frames.</param>
/// <param name="FilmBase">The light passing through clear film, per channel.</param>
/// <param name="Bounded">True when clear film was found on both sides of the picture, so
/// its size can be trusted to judge the rest of the roll by.</param>
/// <param name="Doubtful">True when the crop is a guess the user should look at.</param>
public sealed record DetectedFrame(CropRect Crop, ChannelValues FilmBase, bool Bounded, bool Doubtful)
{
    /// <summary>Where the clear strips begin and end, for lining a frame up again.</summary>
    public IReadOnlyList<double> Edges { get; init; } = Array.Empty<double>();

    /// <summary>True when the clear strips lie above and below rather than left and right.</summary>
    public bool StripsAreRows { get; init; }

    /// <summary>The whole film area, inside the holder.</summary>
    public CropRect Film { get; init; } = CropRect.Full;
}

/// <summary>
/// Finds the picture in a camera scan of a strip of film.
///
/// The telltale is the strip of clear film between frames: bright, and evenly so all
/// the way across. A bright part of a picture is hardly ever that even, so evenness is
/// what separates the two where brightness alone would not.
/// </summary>
public static class NegativeFrameDetector
{
    // All relative to the light coming through clear film.
    private const double HolderLight = 0.05;   // a line that never exceeds this is outside the film
    private const double ClearLight = 0.72;    // dimmest a clear strip may be (lenses darken corners)
    private const double ClearEvenness = 0.80; // its dimmest part against its brightest

    // Shares of the film's length.
    private const double MinimumStrip = 0.006;
    private const double MinimumFrame = 0.25;

    // Trimmed from each side, for film that sits slightly crooked in the holder.
    private const double Inset = 0.012;

    // How far a frame may differ from the roll's usual size before it is refitted.
    private const double SizeTolerance = 0.05;

    public static DetectedFrame Detect(LinearImage image)
    {
        var width = image.Width;
        var height = image.Height;
        var green = new float[width * height];
        for (var i = 0; i < green.Length; i++)
            green[i] = image.Linear[1][image.Pixels[i * 3 + 1]];

        var clear = Math.Max(Percentile(green, 0.99), 1e-3f);
        for (var i = 0; i < green.Length; i++)
            green[i] /= clear;

        var filmBase = MeasureBase(image, green);
        var film = FindFilm(green, width, height);
        if (film.Width < width / 10 || film.Height < height / 10)
            return new DetectedFrame(CropRect.Full, filmBase, false, true);

        // Strips are usually scanned lying flat, with the gaps upright, but not always.
        var columns = FindSpan(green, width, height, film, rows: false);
        var rows = FindSpan(green, width, height, film, rows: true);
        var useRows = rows.Bounds > columns.Bounds;
        var best = useRows ? rows : columns;

        var pixels = useRows
            ? new PixelRect(film.X, best.Start, film.Width, best.End - best.Start)
            : new PixelRect(best.Start, film.Y, best.End - best.Start, film.Height);
        pixels = TrimToStrips(green, width, film, best, pixels, useRows);
        double extent = useRows ? height : width;

        return new DetectedFrame(
            WithInset(ToCrop(pixels, width, height)), filmBase, best.Bounds == 2, best.Bounds < 2)
        {
            Edges = best.Strips.SelectMany(strip => new[] { strip.Start / extent, strip.End / extent }).ToArray(),
            StripsAreRows = useRows,
            Film = ToCrop(film, width, height)
        };
    }

    /// <summary>
    /// Checks each frame against the others. One camera produced the whole roll, so a
    /// frame of a different size is almost certainly a misreading: it is given the usual
    /// size, lined up with whatever clear strip was found, and marked for checking.
    /// </summary>
    public static IReadOnlyList<DetectedFrame> Reconcile(IReadOnlyList<DetectedFrame> frames)
    {
        var results = frames.ToArray();
        foreach (var direction in new[] { false, true })
        {
            var trusted = frames
                .Where(frame => frame.Bounded && frame.StripsAreRows == direction)
                .Select(frame => Length(frame.Crop, direction))
                .Order()
                .ToList();

            // Two frames that disagree cannot say which of them is wrong.
            if (trusted.Count < 3)
                continue;

            var usual = trusted[trusted.Count / 2];
            for (var i = 0; i < results.Length; i++)
            {
                var frame = results[i];
                if (frame.StripsAreRows != direction)
                    continue;

                if (Math.Abs(Length(frame.Crop, direction) - usual) <= usual * SizeTolerance)
                    results[i] = frame with { Doubtful = false };
                else
                    results[i] = Refit(frame, usual, direction);
            }
        }

        return results;
    }

    private static DetectedFrame Refit(DetectedFrame frame, double usual, bool rows)
    {
        var (filmStart, filmEnd) = rows
            ? (frame.Film.Top, frame.Film.Bottom)
            : (frame.Film.Left, frame.Film.Right);
        var (start, end) = rows ? (frame.Crop.Top, frame.Crop.Bottom) : (frame.Crop.Left, frame.Crop.Right);
        var middle = (filmStart + filmEnd) / 2;

        // Try the frame against either side of every edge found, and in the middle. Best
        // is the one with edges at both ends, then the most central.
        var candidates = frame.Edges
            .SelectMany(edge => new[] { edge + Inset, edge - Inset - usual })
            .Append(middle - usual / 2)
            .Append(start)
            .Append(end - usual)
            .Where(from => from >= filmStart - Inset && from + usual <= filmEnd + Inset)
            .ToList();

        if (candidates.Count == 0)
            return frame with { Doubtful = true };

        double Penalty(double from)
        {
            double Nearest(double at) =>
                frame.Edges.Count == 0 ? 1 : frame.Edges.Min(edge => Math.Abs(edge - at));

            const double close = 0.02;
            var unmatched = (Nearest(from - Inset) > close ? 1 : 0) + (Nearest(from + usual + Inset) > close ? 1 : 0);
            return unmatched + Math.Abs(from + usual / 2 - middle);
        }

        var best = Math.Clamp(candidates.MinBy(Penalty), 0, 1 - usual);
        var crop = rows
            ? frame.Crop with { Top = best, Bottom = best + usual }
            : frame.Crop with { Left = best, Right = best + usual };
        return frame with { Crop = crop, Doubtful = true };
    }

    private static double Length(CropRect crop, bool rows) => rows ? crop.Height : crop.Width;

    private static CropRect ToCrop(PixelRect pixels, int width, int height) => new(
        (double)pixels.X / width,
        (double)pixels.Y / height,
        (double)pixels.Right / width,
        (double)pixels.Bottom / height);

    private static CropRect WithInset(CropRect crop) =>
        new(crop.Left + Inset, crop.Top + Inset, crop.Right - Inset, crop.Bottom - Inset);

    /// <summary>The average of everything as bright as clear film gets.</summary>
    private static ChannelValues MeasureBase(LinearImage image, float[] relative)
    {
        var sums = new double[3];
        var count = 0;
        for (var i = 0; i < relative.Length; i++)
        {
            if (relative[i] < 0.93f)
                continue;
            for (var channel = 0; channel < 3; channel++)
                sums[channel] += image.Linear[channel][image.Pixels[i * 3 + channel]];
            count++;
        }

        return ChannelValues.From(channel => count == 0 ? 1 : Math.Max(sums[channel] / count, 1e-3));
    }

    /// <summary>The area inside the holder: from the first line where something shines
    /// through to the last. Dark lines in between are dense picture, such as a bright sky.</summary>
    private static PixelRect FindFilm(float[] light, int width, int height)
    {
        var columns = Enumerable.Range(0, width)
            .Select(x => Percentile(Line(light, width, x, 0, height, column: true), 0.8) > HolderLight);
        var (left, right) = Extent(columns);

        var rows = Enumerable.Range(0, height)
            .Select(y => Percentile(Line(light, width, y, 0, width, column: false), 0.8) > HolderLight);
        var (top, bottom) = Extent(rows);

        return new PixelRect(left, top, right - left, bottom - top);
    }

    private sealed record Span(int Start, int End, int Bounds, IReadOnlyList<(int Start, int End)> Strips);

    /// <summary>The largest stretch between clear strips, and how many of its ends are one.</summary>
    private static Span FindSpan(float[] light, int width, int height, PixelRect film, bool rows)
    {
        var (from, to) = rows ? (film.Y, film.Bottom) : (film.X, film.Right);
        var (crossFrom, crossTo) = rows ? (film.X, film.Right) : (film.Y, film.Bottom);

        // Keep clear of the holder's soft shadow along the film's edges.
        var margin = (crossTo - crossFrom) / 12;
        var isClear = new bool[to - from];
        for (var i = from; i < to; i++)
        {
            var line = Line(light, width, i, crossFrom + margin, crossTo - margin, column: !rows);
            Array.Sort(line);
            var low = line[line.Length / 20];
            var high = line[line.Length * 19 / 20];
            isClear[i - from] = low > ClearLight && low > high * ClearEvenness;
        }

        var strips = new List<(int Start, int End)>();
        var minimumStrip = Math.Max(2, (int)Math.Round((to - from) * MinimumStrip));
        for (var i = 0; i < isClear.Length;)
        {
            var end = i;
            while (end < isClear.Length && isClear[end])
                end++;
            if (end - i >= minimumStrip)
                strips.Add((from + i, from + end));
            i = Math.Max(end, i + 1);
        }

        // The stretches between strips, including those running off either end of the film.
        var best = new Span(from, to, 0, strips);
        var bestScore = 0.0;
        var start = from;
        var startBound = 0;
        foreach (var (stripStart, stripEnd) in strips.Append((to, to)))
        {
            var endBound = stripStart < to ? 1 : 0;
            var length = stripStart - start;

            // A neighbour cut off by the holder can be long, so ends count for a lot.
            var score = length * (1 + startBound + endBound);
            if (length >= (to - from) * MinimumFrame && score > bestScore)
            {
                bestScore = score;
                best = best with { Start = start, End = stripStart, Bounds = startBound + endBound };
            }

            start = stripEnd;
            startBound = 1;
        }

        return best;
    }

    /// <summary>
    /// Trims the frame's other two sides to where the clear strips beside it end. Those
    /// are far easier to see than the edge of a dark picture against a dark holder, and
    /// taking the overlap of both strips allows for film lying slightly crooked.
    /// </summary>
    private static PixelRect TrimToStrips(
        float[] light, int width, PixelRect film, Span span, PixelRect frame, bool rows)
    {
        var (from, to) = rows ? (film.X, film.Right) : (film.Y, film.Bottom);
        var (start, end) = (from, to);

        foreach (var (stripStart, stripEnd) in span.Strips)
        {
            if (stripEnd != span.Start && stripStart != span.End)
                continue;

            var middle = (stripStart + stripEnd) / 2;
            var line = Line(light, width, middle, from, to, column: !rows);
            var (first, last) = Extent(line.Select(value => value > ClearLight / 2));
            if (last - first < (to - from) / 2)
                continue;

            start = Math.Max(start, from + first);
            end = Math.Min(end, from + last);
        }

        return rows
            ? frame with { X = start, Width = end - start }
            : frame with { Y = start, Height = end - start };
    }

    private static float[] Line(float[] light, int width, int index, int from, int to, bool column)
    {
        var line = new float[Math.Max(1, to - from)];
        for (var i = 0; i < line.Length; i++)
            line[i] = column ? light[(from + i) * width + index] : light[index * width + from + i];
        return line;
    }

    private static float Percentile(float[] values, double fraction)
    {
        var sorted = (float[])values.Clone();
        Array.Sort(sorted);
        return sorted[Math.Min(sorted.Length - 1, (int)(sorted.Length * fraction))];
    }

    private static (int Start, int End) Extent(IEnumerable<bool> flags)
    {
        var (first, last, index) = (-1, -1, 0);
        foreach (var flag in flags)
        {
            if (flag)
            {
                first = first < 0 ? index : first;
                last = index;
            }

            index++;
        }

        return first < 0 ? (0, 0) : (first, last + 1);
    }
}
