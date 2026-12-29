using System.Buffers.Binary;
using System.IO;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.PixelFormats;

namespace Photonize.Services;

/// <summary>Thrown for a DNG we cannot decode, with a message fit to show the user.</summary>
public sealed class DngFormatException : Exception
{
    public DngFormatException(string message, Exception? inner = null) : base(message, inner)
    {
    }
}

/// <summary>A rectangle in whole pixels.</summary>
public readonly record struct PixelRect(int X, int Y, int Width, int Height)
{
    public int Right => X + Width;
    public int Bottom => Y + Height;
}

/// <summary>
/// Decoded pixels in the file's own 8-bit encoding, plus what each code is worth.
/// </summary>
/// <param name="Pixels">Interleaved RGB, three bytes a pixel, no row padding.</param>
/// <param name="Linear">For each channel, the linear light (0-1) of each of the 256 codes.</param>
public sealed record LinearImage(int Width, int Height, byte[] Pixels, float[][] Linear);

/// <summary>
/// One resolution of the picture inside the file: the full image, or a reduced copy.
/// Each carries its own encoding, because Adobe's converter picks a different black
/// level for every one of them.
/// </summary>
public sealed record DngLevel(
    int Width,
    int Height,
    int TileWidth,
    int TileHeight,
    IReadOnlyList<uint> TileOffsets,
    IReadOnlyList<uint> TileByteCounts,
    float[][] Linear);

/// <summary>
/// Decodes the picture data of a "lossy linear" DNG: one already demosaiced and stored
/// as ordinary 8-bit JPEG tiles, which is what Adobe DNG Converter and Lightroom write
/// when asked for lossy compression with DNG 1.4 compatibility.
///
/// That is the one kind of DNG whose image can be read with nothing but a JPEG decoder.
/// Mosaiced sensor data needs a full raw converter, so it is refused with an explanation
/// rather than half-supported.
///
/// Free of WPF types, like <see cref="DngPreviewExtractor"/>.
/// </summary>
public sealed class LinearDngReader
{
    private const ushort TagNewSubfileType = 254;
    private const ushort TagImageWidth = 256;
    private const ushort TagImageLength = 257;
    private const ushort TagCompression = 259;
    private const ushort TagPhotometric = 262;
    private const ushort TagSamplesPerPixel = 277;
    private const ushort TagTileWidth = 322;
    private const ushort TagTileLength = 323;
    private const ushort TagTileOffsets = 324;
    private const ushort TagTileByteCounts = 325;
    private const ushort TagSubIfds = 330;
    private const ushort TagLinearizationTable = 50712;
    private const ushort TagBlackLevel = 50714;
    private const ushort TagWhiteLevel = 50717;
    private const ushort TagOpcodeList1 = 51008;
    private const ushort TagOpcodeList2 = 51009;

    private const uint CompressionLossyJpeg = 34892;
    private const uint PhotometricLinearRaw = 34892;

    private const int OpcodeMapPolynomial = 8;
    private const uint OpcodeFlagOptional = 1;

    private const int MaxTiles = 65536;
    private const int MaxDimension = 40000;
    private const long MaxPixels = 250_000_000;
    private const int MaxTileBytes = 64 * 1024 * 1024;

    private const string UnsupportedHint =
        "Only DNGs saved with lossy compression can be converted. Adobe DNG Converter can " +
        "re-save this file that way: choose compatibility with DNG 1.4 and tick lossy compression.";

    private readonly TiffReader _reader;

    private LinearDngReader(TiffReader reader, TiffIfd root, DngLevel main, IReadOnlyList<DngLevel> reduced)
    {
        _reader = reader;
        Root = root;
        Main = main;
        Reduced = reduced;
    }

    /// <summary>The first IFD, which holds the camera details.</summary>
    public TiffIfd Root { get; }

    public TiffReader Tiff => _reader;

    /// <summary>The full-size picture.</summary>
    public DngLevel Main { get; }

    /// <summary>Smaller copies of the same picture, narrowest first. May be empty.</summary>
    public IReadOnlyList<DngLevel> Reduced { get; }

    /// <summary>
    /// Reads the file's structure without decoding any pixels. The stream must stay open
    /// for as long as the reader is used.
    /// </summary>
    /// <exception cref="DngFormatException">The file is damaged, or not a lossy linear DNG.</exception>
    public static LinearDngReader Open(Stream stream)
    {
        var tiff = TiffReader.Open(stream) ?? throw new DngFormatException("This is not a DNG file.");
        var root = tiff.ReadIfd(tiff.FirstIfd) ?? throw new DngFormatException("The file is damaged or incomplete.");

        var ifds = new List<TiffIfd> { root };
        foreach (var offset in tiff.ReadValues(root, TagSubIfds))
        {
            if (tiff.ReadIfd(offset) is { } sub)
                ifds.Add(sub);
        }

        TiffIfd? mainIfd = null;
        var reduced = new List<DngLevel>();
        foreach (var ifd in ifds)
        {
            // Absent means 0, the full-resolution image.
            tiff.TryReadScalar(ifd, TagNewSubfileType, out var subfileType);
            if (subfileType == 0 && ifd.Has(TagImageWidth))
            {
                mainIfd ??= ifd;
            }
            else if (subfileType == 1 && IsLossyLinear(tiff, ifd))
            {
                try
                {
                    reduced.Add(ReadLevel(tiff, ifd));
                }
                catch (DngFormatException)
                {
                    // A reduced copy is only a shortcut; the full image still serves.
                }
            }
        }

        if (mainIfd == null)
            throw new DngFormatException("The file is damaged or holds no full-size image.");
        if (!IsLossyLinear(tiff, mainIfd))
            throw new DngFormatException(UnsupportedHint);

        return new LinearDngReader(
            tiff, root, ReadLevel(tiff, mainIfd), reduced.OrderBy(level => level.Width).ToList());
    }

    /// <summary>
    /// The smallest copy whose longer side is at least <paramref name="minimum"/>
    /// pixels, or the full image when none is stored.
    /// </summary>
    public DngLevel LevelAtLeast(int minimum) =>
        Reduced.FirstOrDefault(level => Math.Max(level.Width, level.Height) >= minimum) ?? Main;

    /// <summary>
    /// A copy no larger than needed for screen use: the best stored level, shrunk by a
    /// whole factor if the file only had the full-size one to offer.
    /// </summary>
    public LinearImage DecodeForDisplay(int minimum, CancellationToken cancellationToken = default)
    {
        var level = LevelAtLeast(minimum);
        var image = Decode(level, new PixelRect(0, 0, level.Width, level.Height), cancellationToken);
        var factor = Math.Max(level.Width, level.Height) / minimum;
        return factor > 1 ? Shrink(image, factor) : image;
    }

    /// <summary>Decodes part of a level, reading only the tiles that part touches.</summary>
    public LinearImage Decode(DngLevel level, PixelRect region, CancellationToken cancellationToken = default)
    {
        if (region.Width <= 0 || region.Height <= 0 || region.X < 0 || region.Y < 0 ||
            region.Right > level.Width || region.Bottom > level.Height)
            throw new ArgumentOutOfRangeException(nameof(region));

        var pixels = new byte[checked(region.Width * region.Height * 3)];
        var tilesAcross = (level.Width + level.TileWidth - 1) / level.TileWidth;

        for (var tileY = region.Y / level.TileHeight; tileY * level.TileHeight < region.Bottom; tileY++)
        {
            for (var tileX = region.X / level.TileWidth; tileX * level.TileWidth < region.Right; tileX++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                using var tile = DecodeTile(level, tileY * tilesAcross + tileX);
                CopyTile(tile, tileX * level.TileWidth, tileY * level.TileHeight, level, region, pixels);
            }
        }

        return new LinearImage(region.Width, region.Height, pixels, level.Linear);
    }

    private Image<Rgb24> DecodeTile(DngLevel level, int index)
    {
        var size = level.TileByteCounts[index];
        var data = size <= MaxTileBytes ? _reader.ReadAt(level.TileOffsets[index], (int)size) : null;
        if (data == null)
            throw new DngFormatException("The file is damaged or incomplete.");

        try
        {
            // Check the size the JPEG claims before letting it allocate anything.
            var info = Image.Identify(data);
            if (info.Width > level.TileWidth || info.Height > level.TileHeight)
                throw new DngFormatException("The file is damaged: a tile is the wrong size.");

            return Image.Load<Rgb24>(data);
        }
        catch (Exception ex) when (ex is ImageFormatException or NotSupportedException)
        {
            throw new DngFormatException("The file is damaged: part of the image cannot be decoded.", ex);
        }
    }

    private static void CopyTile(
        Image<Rgb24> tile, int tileLeft, int tileTop, DngLevel level, PixelRect region, byte[] target)
    {
        var left = Math.Max(tileLeft, region.X);
        var right = Math.Min(tileLeft + level.TileWidth, region.Right);
        var top = Math.Max(tileTop, region.Y);
        var bottom = Math.Min(tileTop + level.TileHeight, region.Bottom);

        if (right - tileLeft > tile.Width || bottom - tileTop > tile.Height)
            throw new DngFormatException("The file is damaged: a tile is the wrong size.");

        tile.ProcessPixelRows(rows =>
        {
            for (var y = top; y < bottom; y++)
            {
                var source = rows.GetRowSpan(y - tileTop).Slice(left - tileLeft, right - left);
                var offset = ((y - region.Y) * region.Width + (left - region.X)) * 3;
                System.Runtime.InteropServices.MemoryMarshal.AsBytes(source).CopyTo(target.AsSpan(offset));
            }
        });
    }

    /// <summary>Averages whole blocks. The codes are gamma-like, so averaging them
    /// directly is close enough for a picture that is only looked at.</summary>
    private static LinearImage Shrink(LinearImage image, int factor)
    {
        var width = Math.Max(1, image.Width / factor);
        var height = Math.Max(1, image.Height / factor);
        var pixels = new byte[width * height * 3];
        var blockWidth = Math.Min(factor, image.Width);
        var blockHeight = Math.Min(factor, image.Height);

        for (var y = 0; y < height; y++)
        for (var x = 0; x < width; x++)
        for (var c = 0; c < 3; c++)
        {
            var sum = 0;
            for (var by = 0; by < blockHeight; by++)
            for (var bx = 0; bx < blockWidth; bx++)
                sum += image.Pixels[((y * factor + by) * image.Width + x * factor + bx) * 3 + c];
            pixels[(y * width + x) * 3 + c] = (byte)(sum / (blockWidth * blockHeight));
        }

        return new LinearImage(width, height, pixels, image.Linear);
    }

    private static bool IsLossyLinear(TiffReader tiff, TiffIfd ifd) =>
        tiff.TryReadScalar(ifd, TagCompression, out var compression) && compression == CompressionLossyJpeg &&
        tiff.TryReadScalar(ifd, TagPhotometric, out var photometric) && photometric == PhotometricLinearRaw;

    private static DngLevel ReadLevel(TiffReader tiff, TiffIfd ifd)
    {
        if (!tiff.TryReadScalar(ifd, TagImageWidth, out var width) ||
            !tiff.TryReadScalar(ifd, TagImageLength, out var height) ||
            !tiff.TryReadScalar(ifd, TagTileWidth, out var tileWidth) ||
            !tiff.TryReadScalar(ifd, TagTileLength, out var tileHeight) ||
            width is 0 or > MaxDimension || height is 0 or > MaxDimension ||
            (long)width * height > MaxPixels ||
            tileWidth is 0 or > MaxDimension || tileHeight is 0 or > MaxDimension)
            throw new DngFormatException("The file is damaged: its image size makes no sense.");

        var offsets = tiff.ReadValues(ifd, TagTileOffsets, MaxTiles);
        var counts = tiff.ReadValues(ifd, TagTileByteCounts, MaxTiles);
        var expected = (long)((width + tileWidth - 1) / tileWidth) * ((height + tileHeight - 1) / tileHeight);
        if (offsets.Count != expected || counts.Count != expected)
            throw new DngFormatException("The file is damaged: some of its image is missing.");

        if (!tiff.TryReadScalar(ifd, TagSamplesPerPixel, out var samples))
            samples = 1;
        if (samples is not (1 or 3))
            throw new DngFormatException(UnsupportedHint);

        var linear = BuildLinearTables(tiff, ifd, (int)samples, width, height);
        return new DngLevel(
            (int)width, (int)height, (int)tileWidth, (int)tileHeight, offsets, counts, linear);
    }

    /// <summary>
    /// Works out the linear light behind each 8-bit code, following the order the DNG
    /// specification lays down: linearisation table, then black and white level, then
    /// the second opcode list.
    /// </summary>
    private static float[][] BuildLinearTables(TiffReader tiff, TiffIfd ifd, int samples, uint width, uint height)
    {
        var table = tiff.ReadValues(ifd, TagLinearizationTable, 65536);
        var blacks = tiff.ReadNumbers(ifd, TagBlackLevel);
        var whites = tiff.ReadNumbers(ifd, TagWhiteLevel);

        var linear = new double[3][];
        for (var channel = 0; channel < 3; channel++)
        {
            var sample = samples == 1 ? 0 : channel;

            // Black levels run (row, column, sample), so the samples are interleaved.
            // A repeating pattern means nothing once demosaiced; take its average.
            var own = blacks.Where((_, index) => index % samples == sample).ToList();
            var black = own.Count > 0 ? own.Average() : 0;
            var white = whites.Count > sample ? whites[sample] : whites.Count > 0 ? whites[0] : 255;
            if (white <= black)
                throw new DngFormatException("The file is damaged: its black and white levels make no sense.");

            linear[channel] = new double[256];
            for (var code = 0; code < 256; code++)
            {
                double value = table.Count > 0 ? table[Math.Min(code, table.Count - 1)] : code;
                linear[channel][code] = Math.Clamp((value - black) / (white - black), 0, 1);
            }
        }

        // Nothing we know how to apply belongs in the first list, so this only checks it.
        ApplyOpcodes(tiff.ReadBytes(ifd, TagOpcodeList1, 1 << 20), linear, samples, width, height, false);
        ApplyOpcodes(tiff.ReadBytes(ifd, TagOpcodeList2, 1 << 20), linear, samples, width, height, true);

        return linear.Select(channel => channel.Select(value => (float)value).ToArray()).ToArray();
    }

    /// <summary>
    /// Runs an opcode list over the tables. Opcodes are big-endian whatever the file is.
    /// An unfamiliar one is skipped only if the file marks it optional: ignoring a
    /// mandatory one would silently produce the wrong tones.
    /// </summary>
    private static void ApplyOpcodes(
        byte[]? list, double[][] linear, int samples, uint width, uint height, bool allowPolynomial)
    {
        if (list == null)
            return;

        try
        {
            var data = list.AsSpan();
            var count = BinaryPrimitives.ReadUInt32BigEndian(data);
            data = data[4..];

            for (var i = 0u; i < count; i++)
            {
                var id = BinaryPrimitives.ReadUInt32BigEndian(data);
                var flags = BinaryPrimitives.ReadUInt32BigEndian(data[8..]);
                var size = checked((int)BinaryPrimitives.ReadUInt32BigEndian(data[12..]));
                var body = data.Slice(16, size);
                data = data[(16 + size)..];

                if (id == OpcodeMapPolynomial && allowPolynomial)
                    ApplyPolynomial(body, linear, samples, width, height);
                else if ((flags & OpcodeFlagOptional) == 0)
                    throw new DngFormatException(
                        "This DNG needs a correction Photonize does not know how to apply.");
            }
        }
        catch (Exception ex) when (ex is ArgumentOutOfRangeException or OverflowException)
        {
            throw new DngFormatException("The file is damaged: its tone information is incomplete.", ex);
        }
    }

    private static void ApplyPolynomial(
        ReadOnlySpan<byte> body, double[][] linear, int samples, uint width, uint height)
    {
        var header = new uint[9];
        for (var i = 0; i < header.Length; i++)
            header[i] = BinaryPrimitives.ReadUInt32BigEndian(body[(i * 4)..]);

        var (top, left, bottom, right) = (header[0], header[1], header[2], header[3]);
        var (plane, planes, rowPitch, columnPitch, degree) = (header[4], header[5], header[6], header[7], header[8]);

        // A table per channel can only describe a curve that covers the whole picture.
        if (top != 0 || left != 0 || bottom < height || right < width || rowPitch != 1 || columnPitch != 1)
            throw new DngFormatException("This DNG needs a correction Photonize does not know how to apply.");
        if (degree > 8)
            throw new DngFormatException("The file is damaged: its tone information is incomplete.");

        var coefficients = new double[degree + 1];
        for (var i = 0; i < coefficients.Length; i++)
            coefficients[i] = BinaryPrimitives.ReadDoubleBigEndian(body[(36 + i * 8)..]);

        for (var channel = 0; channel < 3; channel++)
        {
            var sample = samples == 1 ? 0 : channel;
            if (sample < plane || sample >= (long)plane + planes)
                continue;

            for (var code = 0; code < 256; code++)
            {
                var x = linear[channel][code];
                var y = 0.0;
                for (var i = coefficients.Length - 1; i >= 0; i--)
                    y = y * x + coefficients[i];
                linear[channel][code] = double.IsFinite(y) ? Math.Clamp(y, 0, 1) : 0;
            }
        }
    }
}
