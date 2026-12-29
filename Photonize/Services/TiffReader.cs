using System.Buffers.Binary;
using System.IO;

namespace Photonize.Services;

/// <summary>One IFD entry: the tag, its type, how many values, and the 4 value bytes
/// (which hold the value itself when it fits, or an offset to it when it does not).</summary>
public readonly record struct TiffEntry(ushort Tag, ushort Type, uint Count, byte[] Value);

/// <summary>One image file directory, and the offset of the one chained after it (0 for none).</summary>
public sealed record TiffIfd(IReadOnlyDictionary<ushort, TiffEntry> Entries, long Next)
{
    public bool Has(ushort tag) => Entries.ContainsKey(tag);
}

/// <summary>
/// A bounded reader for the TIFF structure underneath a DNG. Everything it returns has
/// been checked against the length of the file and a sanity ceiling, so a malformed or
/// hostile file yields nulls and empty lists rather than a chase around a 100 MB buffer.
///
/// Only the ranges asked for are read, never the whole file.
/// </summary>
public sealed class TiffReader
{
    private const int MaxEntriesPerIfd = 512;

    private readonly Stream _stream;

    private TiffReader(Stream stream, bool littleEndian, long firstIfd)
    {
        _stream = stream;
        LittleEndian = littleEndian;
        FirstIfd = firstIfd;
        Length = stream.Length;
    }

    public bool LittleEndian { get; }

    public long FirstIfd { get; }

    public long Length { get; }

    /// <summary>Reads the 8-byte header, or returns null when this is not a classic TIFF.</summary>
    public static TiffReader? Open(Stream stream)
    {
        if (stream is not { CanRead: true, CanSeek: true } || stream.Length < 8)
            return null;

        stream.Position = 0;
        var header = new byte[8];
        stream.ReadExactly(header);

        // "II" little-endian or "MM" big-endian, then the magic 42.
        bool littleEndian;
        if (header[0] == 0x49 && header[1] == 0x49)
            littleEndian = true;
        else if (header[0] == 0x4D && header[1] == 0x4D)
            littleEndian = false;
        else
            return null;

        if (ToUInt16(header, 2, littleEndian) != 42)
            return null;

        return new TiffReader(stream, littleEndian, ToUInt32(header, 4, littleEndian));
    }

    public TiffIfd? ReadIfd(long offset)
    {
        var countBytes = ReadAt(offset, 2);
        if (countBytes == null)
            return null;

        int count = ToUInt16(countBytes, 0, LittleEndian);
        if (count is <= 0 or > MaxEntriesPerIfd)
            return null;

        var table = ReadAt(offset + 2, count * 12 + 4);
        if (table == null)
            return null;

        var entries = new Dictionary<ushort, TiffEntry>(count);
        for (var i = 0; i < count; i++)
        {
            var p = i * 12;
            var entry = new TiffEntry(
                ToUInt16(table, p, LittleEndian),
                ToUInt16(table, p + 2, LittleEndian),
                ToUInt32(table, p + 4, LittleEndian),
                table[(p + 8)..(p + 12)]);
            entries[entry.Tag] = entry;
        }

        return new TiffIfd(entries, ToUInt32(table, count * 12, LittleEndian));
    }

    /// <summary>
    /// All values of an integer tag, widened to uint. Returns empty for an absent tag, a
    /// type that is not an integer, more than <paramref name="maxValues"/> values, or a
    /// value block that does not fit inside the file.
    /// </summary>
    public IReadOnlyList<uint> ReadValues(TiffIfd ifd, ushort tag, int maxValues = 256)
    {
        if (!ifd.Entries.TryGetValue(tag, out var entry) || !IsInteger(entry.Type))
            return Array.Empty<uint>();

        var data = ReadBytes(ifd, tag, maxValues);
        if (data == null)
            return Array.Empty<uint>();

        var size = TypeSize(entry.Type);
        var values = new uint[entry.Count];
        for (var i = 0; i < values.Length; i++)
        {
            values[i] = size switch
            {
                1 => data[i],
                2 => ToUInt16(data, i * 2, LittleEndian),
                _ => ToUInt32(data, i * 4, LittleEndian)
            };
        }

        return values;
    }

    /// <summary>All values of a numeric tag as doubles, including the rational types.</summary>
    public IReadOnlyList<double> ReadNumbers(TiffIfd ifd, ushort tag, int maxValues = 256)
    {
        if (!ifd.Entries.TryGetValue(tag, out var entry))
            return Array.Empty<double>();

        if (entry.Type is not (5 or 10))
            return ReadValues(ifd, tag, maxValues).Select(value => (double)value).ToArray();

        var data = ReadBytes(ifd, tag, maxValues);
        if (data == null)
            return Array.Empty<double>();

        var values = new double[entry.Count];
        for (var i = 0; i < values.Length; i++)
        {
            var top = ToUInt32(data, i * 8, LittleEndian);
            var bottom = ToUInt32(data, i * 8 + 4, LittleEndian);
            if (bottom != 0)
                values[i] = entry.Type == 5 ? (double)top / bottom : (double)(int)top / (int)bottom;
        }

        return values;
    }

    public bool TryReadScalar(TiffIfd ifd, ushort tag, out uint value)
    {
        var values = ReadValues(ifd, tag);
        value = values.Count > 0 ? values[0] : 0;
        return values.Count > 0;
    }

    /// <summary>A tag's value bytes exactly as stored, in the file's own byte order.</summary>
    public byte[]? ReadBytes(TiffIfd ifd, ushort tag, int maxValues)
    {
        if (!ifd.Entries.TryGetValue(tag, out var entry))
            return null;

        var size = TypeSize(entry.Type);
        if (size == 0 || entry.Count == 0 || entry.Count > maxValues)
            return null;

        var total = (long)size * entry.Count;
        if (total <= 4)
            return entry.Value[..(int)total];

        return total > int.MaxValue ? null : ReadAt(ToUInt32(entry.Value, 0, LittleEndian), (int)total);
    }

    /// <summary>Reads exactly <paramref name="count"/> bytes at <paramref name="offset"/>,
    /// or null when that range falls outside the file.</summary>
    public byte[]? ReadAt(long offset, int count)
    {
        if (offset < 0 || count <= 0 || offset + count > Length)
            return null;

        _stream.Position = offset;
        var buffer = new byte[count];
        _stream.ReadExactly(buffer);
        return buffer;
    }

    /// <summary>Bytes per value for each TIFF type; 0 for one that does not exist.</summary>
    public static int TypeSize(ushort type) => type switch
    {
        1 or 2 or 6 or 7 => 1,   // BYTE, ASCII, SBYTE, UNDEFINED
        3 or 8 => 2,             // SHORT, SSHORT
        4 or 9 or 11 or 13 => 4, // LONG, SLONG, FLOAT, IFD
        5 or 10 or 12 => 8,      // RATIONAL, SRATIONAL, DOUBLE
        _ => 0
    };

    private static bool IsInteger(ushort type) => type is 1 or 2 or 3 or 4 or 6 or 7 or 8 or 9 or 13;

    private static ushort ToUInt16(byte[] bytes, int index, bool littleEndian) =>
        littleEndian
            ? BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(index))
            : BinaryPrimitives.ReadUInt16BigEndian(bytes.AsSpan(index));

    private static uint ToUInt32(byte[] bytes, int index, bool littleEndian) =>
        littleEndian
            ? BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(index))
            : BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(index));
}
