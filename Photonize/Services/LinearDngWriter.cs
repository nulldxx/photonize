using System.Buffers.Binary;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;

namespace Photonize.Services;

/// <summary>
/// Writes a finished picture as a lossy-compressed linear DNG, the same kind
/// <see cref="LinearDngReader"/> reads: 8-bit JPEG tiles that raw editors treat as
/// linear light.
///
/// Two things make editors show the picture as intended rather than as camera data in
/// need of developing: a colour matrix describing plain sRGB primaries, and an embedded
/// profile with a straight tone curve, which replaces the contrast curve Lightroom and
/// Camera Raw would otherwise add on top.
/// </summary>
public static class LinearDngWriter
{
    private const int TileSize = 512;
    private const int TileQuality = 90;
    private const int PreviewSize = 2048;
    private const int PreviewQuality = 85;

    private const ushort Byte = 1, Ascii = 2, Short = 3, Long = 4, Rational = 5, Undefined = 7, SignedRational = 10, Float = 11;

    private const ushort TagExifIfd = 34665;
    private const ushort TagGpsIfd = 34853;

    // Descriptions of the photograph that stay true of the positive.
    private static readonly ushort[] RootTagsToKeep =
    {
        270,   // ImageDescription
        271,   // Make
        272,   // Model
        306,   // DateTime
        315,   // Artist
        33432  // Copyright
    };

    // MakerNote and the interoperability IFD hold offsets into the original file.
    private static readonly ushort[] ExifTagsToDrop = { 37500, 40965, 40962, 40963 };

    /// <summary>
    /// The code (0-1) to store for a linear value. A square root spends the 8 bits
    /// evenly on what the eye sees, and its inverse is exactly the kind of polynomial a
    /// DNG can carry.
    /// </summary>
    public static double EncodeLinear(double linear) => Math.Sqrt(Math.Clamp(linear, 0, 1));

    /// <summary>
    /// Writes the DNG.
    /// </summary>
    /// <param name="pixels">Interleaved RGB, encoded with <see cref="EncodeLinear"/>, upright.</param>
    /// <param name="previewTable">Turns those codes into ordinary screen values, for the
    /// embedded preview that Explorer and Photonize display.</param>
    /// <param name="source">Where to copy the camera details from, if anywhere.</param>
    public static void Write(
        Stream output,
        byte[] pixels,
        int width,
        int height,
        byte[] previewTable,
        LinearDngReader? source = null,
        CancellationToken cancellationToken = default)
    {
        var preview = EncodePreview(pixels, width, height, previewTable, out var previewWidth, out var previewHeight);
        var tiles = EncodeTiles(pixels, width, height, cancellationToken);

        var exif = source == null ? null : CopyIfd(source, TagExifIfd, ExifTagsToDrop);
        exif?.Numbers(40962, Long, (uint)width);
        exif?.Numbers(40963, Long, (uint)height);
        var gps = source == null ? null : CopyIfd(source, TagGpsIfd, Array.Empty<ushort>());

        var root = BuildRoot(source, preview.Length, previewWidth, previewHeight);
        var image = BuildImage(width, height, tiles);

        // The offsets are filled in below; their size does not depend on their value, so
        // everything can be laid out first.
        root.Numbers(273, Long, 0);
        root.Numbers(330, Long, 0);
        if (exif != null)
            root.Numbers(TagExifIfd, Long, 0);
        if (gps != null)
            root.Numbers(TagGpsIfd, Long, 0);

        var rootAt = 8;
        var imageAt = rootAt + root.Size;
        var exifAt = imageAt + image.Size;
        var gpsAt = exifAt + (exif?.Size ?? 0);
        var previewAt = gpsAt + (gps?.Size ?? 0);
        var tilesAt = previewAt + Even(preview.Length);

        root.Numbers(273, Long, (uint)previewAt);
        root.Numbers(330, Long, (uint)imageAt);
        if (exif != null)
            root.Numbers(TagExifIfd, Long, (uint)exifAt);
        if (gps != null)
            root.Numbers(TagGpsIfd, Long, (uint)gpsAt);

        var offsets = new uint[tiles.Length];
        var next = (long)tilesAt;
        for (var i = 0; i < tiles.Length; i++)
        {
            offsets[i] = checked((uint)next);
            next += Even(tiles[i].Length);
        }

        image.Numbers(324, Long, offsets);

        output.Write(new byte[] { 0x49, 0x49, 42, 0, (byte)rootAt, 0, 0, 0 });
        root.WriteTo(output, rootAt);
        image.WriteTo(output, imageAt);
        exif?.WriteTo(output, exifAt);
        gps?.WriteTo(output, gpsAt);
        WritePadded(output, preview);
        foreach (var tile in tiles)
        {
            cancellationToken.ThrowIfCancellationRequested();
            WritePadded(output, tile);
        }
    }

    private static IfdBuilder BuildRoot(LinearDngReader? source, int previewBytes, int previewWidth, int previewHeight)
    {
        var root = new IfdBuilder();
        if (source != null)
        {
            foreach (var tag in RootTagsToKeep)
                Copy(source, source.Root, tag, root);
        }

        // The embedded preview is an ordinary JPEG in the first IFD.
        root.Numbers(254, Long, 1);
        root.Numbers(256, Long, (uint)previewWidth);
        root.Numbers(257, Long, (uint)previewHeight);
        root.Numbers(258, Short, 8, 8, 8);
        root.Numbers(259, Short, 7);
        root.Numbers(262, Short, 6);
        root.Numbers(274, Short, 1);
        root.Numbers(277, Short, 3);
        root.Numbers(278, Long, (uint)previewHeight);
        root.Numbers(279, Long, (uint)previewBytes);
        root.Numbers(284, Short, 1);
        root.Text(305, "Photonize");
        root.Numbers(530, Short, 1, 1);

        root.Numbers(50706, Byte, 1, 4, 0, 0);          // DNGVersion
        root.Numbers(50707, Byte, 1, 4, 0, 0);          // DNGBackwardVersion

        // Not the camera's own name, or editors would apply that camera's colour profile.
        root.Text(50708, "Photonize Positive");         // UniqueCameraModel

        root.Rationals(50721, SignedRational,           // ColorMatrix1: XYZ to linear sRGB
            3.2404542, -1.5371385, -0.4985314,
            -0.9692660, 1.8760108, 0.0415560,
            0.0556434, -0.2040259, 1.0572252);
        root.Rationals(50964, SignedRational,           // ForwardMatrix1: linear sRGB to XYZ under D50
            0.4360747, 0.3850649, 0.1430804,
            0.2225045, 0.7168786, 0.0606169,
            0.0139322, 0.0971045, 0.7141733);
        root.Numbers(50778, Short, 21);                 // CalibrationIlluminant1: D65
        root.Rationals(50728, Rational, 1, 1, 1);       // AsShotNeutral
        root.Rationals(50730, SignedRational, 0);       // BaselineExposure
        root.Text(50936, "Photonize Linear");           // ProfileName
        root.Floats(50940, 0, 0, 1, 1);                 // ProfileToneCurve: a straight line
        root.Numbers(50941, Long, 0);                   // ProfileEmbedPolicy: allow copying
        root.Numbers(51110, Long, 1);                   // DefaultBlackRender: none
        return root;
    }

    private static IfdBuilder BuildImage(int width, int height, byte[][] tiles)
    {
        var image = new IfdBuilder();
        image.Numbers(254, Long, 0);
        image.Numbers(256, Long, (uint)width);
        image.Numbers(257, Long, (uint)height);
        image.Numbers(258, Short, 8, 8, 8);
        image.Numbers(259, Short, 34892);               // lossy JPEG
        image.Numbers(262, Short, 34892);               // linear raw
        image.Numbers(277, Short, 3);
        image.Numbers(284, Short, 1);
        image.Numbers(322, Long, TileSize);
        image.Numbers(323, Long, TileSize);
        image.Numbers(324, Long, new uint[tiles.Length]);
        image.Numbers(325, Long, tiles.Select(tile => (uint)tile.Length).ToArray());
        image.Numbers(50713, Short, 1, 1);              // BlackLevelRepeatDim
        image.Rationals(50714, Rational, 0, 0, 0);      // BlackLevel
        image.Numbers(50717, Short, 255, 255, 255);     // WhiteLevel
        image.Rationals(50718, Rational, 1, 1);         // DefaultScale
        image.Rationals(50719, Rational, 0, 0);         // DefaultCropOrigin
        image.Rationals(50720, Rational, width, height); // DefaultCropSize
        image.Raw(51009, Undefined, SquareOpcodes(width, height));
        return image;
    }

    /// <summary>An opcode list squaring every value: the inverse of <see cref="EncodeLinear"/>.
    /// One opcode per channel, as Adobe's own converter writes them.</summary>
    private static byte[] SquareOpcodes(int width, int height)
    {
        using var stream = new MemoryStream();

        void Put(uint value)
        {
            Span<byte> bytes = stackalloc byte[4];
            BinaryPrimitives.WriteUInt32BigEndian(bytes, value);
            stream.Write(bytes);
        }

        Put(3);
        for (var plane = 0u; plane < 3; plane++)
        {
            Put(8);                                     // MapPolynomial
            Put(0x01030000);                            // introduced in DNG 1.3
            Put(0);                                     // mandatory
            Put(36 + 3 * 8);
            Put(0);
            Put(0);
            Put((uint)height);
            Put((uint)width);
            Put(plane);
            Put(1);
            Put(1);
            Put(1);
            Put(2);                                     // degree
            foreach (var coefficient in new[] { 0.0, 0.0, 1.0 })
            {
                Span<byte> bytes = stackalloc byte[8];
                BinaryPrimitives.WriteDoubleBigEndian(bytes, coefficient);
                stream.Write(bytes);
            }
        }

        return stream.ToArray();
    }

    private static byte[] EncodePreview(
        byte[] pixels, int width, int height, byte[] table, out int previewWidth, out int previewHeight)
    {
        using var full = Image.WrapMemory<Rgb24>(pixels, width, height);
        var scale = Math.Min(1.0, (double)PreviewSize / Math.Max(width, height));
        var target = new Size(Math.Max(1, (int)Math.Round(width * scale)), Math.Max(1, (int)Math.Round(height * scale)));
        using var small = full.Clone(context => context.Resize(target));

        small.ProcessPixelRows(rows =>
        {
            for (var y = 0; y < rows.Height; y++)
            {
                foreach (ref var value in MemoryMarshal.AsBytes(rows.GetRowSpan(y)))
                    value = table[value];
            }
        });

        (previewWidth, previewHeight) = (small.Width, small.Height);
        return EncodeJpeg(small, PreviewQuality);
    }

    private static byte[][] EncodeTiles(byte[] pixels, int width, int height, CancellationToken cancellationToken)
    {
        var across = (width + TileSize - 1) / TileSize;
        var down = (height + TileSize - 1) / TileSize;
        var tiles = new byte[across * down][];

        for (var index = 0; index < tiles.Length; index++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var left = index % across * TileSize;
            var top = index / across * TileSize;

            using var tile = new Image<Rgb24>(TileSize, TileSize);
            tile.ProcessPixelRows(rows =>
            {
                var columns = Math.Min(TileSize, width - left);
                for (var y = 0; y < TileSize; y++)
                {
                    // Past the edge of the picture, repeat its last row and column: a hard
                    // edge there would leave compression noise in the visible part.
                    var from = (Math.Min(top + y, height - 1) * width + left) * 3;
                    var row = rows.GetRowSpan(y);
                    MemoryMarshal.Cast<byte, Rgb24>(pixels.AsSpan(from, columns * 3)).CopyTo(row);
                    row[columns..].Fill(row[columns - 1]);
                }
            });
            tiles[index] = EncodeJpeg(tile, TileQuality);
        }

        return tiles;
    }

    private static byte[] EncodeJpeg(Image<Rgb24> image, int quality)
    {
        using var stream = new MemoryStream();
        image.SaveAsJpeg(stream, new JpegEncoder
        {
            Quality = quality,
            ColorType = JpegEncodingColor.YCbCrRatio444,
            SkipMetadata = true
        });
        return stream.ToArray();
    }

    private static IfdBuilder? CopyIfd(LinearDngReader source, ushort pointer, ushort[] except)
    {
        if (!source.Tiff.TryReadScalar(source.Root, pointer, out var offset) ||
            source.Tiff.ReadIfd(offset) is not { } ifd)
            return null;

        var copy = new IfdBuilder();
        foreach (var tag in ifd.Entries.Keys.Except(except))
            Copy(source, ifd, tag, copy);
        return copy.IsEmpty ? null : copy;
    }

    private static void Copy(LinearDngReader source, TiffIfd ifd, ushort tag, IfdBuilder target)
    {
        if (source.Tiff.ReadBytes(ifd, tag, 65536) is not { } bytes)
            return;

        var type = ifd.Entries[tag].Type;
        if (!source.Tiff.LittleEndian)
        {
            // Rationals are two 4-byte halves, each swapped on its own.
            var unit = type is 5 or 10 ? 4 : TiffReader.TypeSize(type);
            for (var i = 0; i < bytes.Length; i += unit)
                Array.Reverse(bytes, i, unit);
        }

        target.Raw(tag, type, bytes);
    }

    private static int Even(int length) => length + (length & 1);

    private static void WritePadded(Stream output, byte[] data)
    {
        output.Write(data);
        if ((data.Length & 1) == 1)
            output.WriteByte(0);
    }

    /// <summary>Collects tags and lays them out as a little-endian IFD.</summary>
    private sealed class IfdBuilder
    {
        // TIFF requires entries in ascending tag order.
        private readonly SortedDictionary<ushort, (ushort Type, byte[] Data)> _entries = new();

        public bool IsEmpty => _entries.Count == 0;

        public int Size =>
            6 + _entries.Count * 12 + _entries.Values.Where(entry => entry.Data.Length > 4).Sum(entry => Even(entry.Data.Length));

        public void Raw(ushort tag, ushort type, byte[] data) => _entries[tag] = (type, data);

        public void Text(ushort tag, string text) => Raw(tag, Ascii, Encoding.ASCII.GetBytes(text + "\0"));

        public void Numbers(ushort tag, ushort type, params uint[] values)
        {
            var size = TiffReader.TypeSize(type);
            var data = new byte[values.Length * size];
            for (var i = 0; i < values.Length; i++)
            for (var b = 0; b < size; b++)
                data[i * size + b] = (byte)(values[i] >> (8 * b));
            Raw(tag, type, data);
        }

        public void Floats(ushort tag, params float[] values) =>
            Raw(tag, Float, values.SelectMany(BitConverter.GetBytes).ToArray());

        public void Rationals(ushort tag, ushort type, params double[] values)
        {
            const int denominator = 10000;
            Raw(tag, type, values
                .SelectMany(value => BitConverter.GetBytes((int)Math.Round(value * denominator))
                    .Concat(BitConverter.GetBytes(denominator)))
                .ToArray());
        }

        public void WriteTo(Stream output, int position)
        {
            var table = new byte[6 + _entries.Count * 12];
            BinaryPrimitives.WriteUInt16LittleEndian(table, (ushort)_entries.Count);
            var overflow = new MemoryStream();
            var at = 2;
            foreach (var (tag, (type, data)) in _entries)
            {
                BinaryPrimitives.WriteUInt16LittleEndian(table.AsSpan(at), tag);
                BinaryPrimitives.WriteUInt16LittleEndian(table.AsSpan(at + 2), type);
                BinaryPrimitives.WriteUInt32LittleEndian(table.AsSpan(at + 4), (uint)(data.Length / TiffReader.TypeSize(type)));
                if (data.Length <= 4)
                {
                    data.CopyTo(table, at + 8);
                }
                else
                {
                    BinaryPrimitives.WriteUInt32LittleEndian(
                        table.AsSpan(at + 8), (uint)(position + table.Length + overflow.Length));
                    WritePadded(overflow, data);
                }

                at += 12;
            }

            output.Write(table);
            overflow.WriteTo(output);
        }
    }
}
