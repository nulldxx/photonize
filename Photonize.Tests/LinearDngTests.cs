using System.Buffers.Binary;
using Photonize.Services;
using Xunit;

namespace Photonize.Tests;

/// <summary>
/// The DNG reader and writer. Files are made with the writer and then altered in place
/// to pose the awkward cases, since a real DNG is megabytes long.
/// </summary>
public class LinearDngTests
{
    private const ushort TagCompression = 259;
    private const ushort TagSubIfds = 330;
    private const ushort TagBlackLevel = 50714;
    private const ushort TagOpcodeList2 = 51009;

    private static readonly byte[] PlainTable = Enumerable.Range(0, 256).Select(i => (byte)i).ToArray();

    [Theory]
    [InlineData(64, 48)]      // smaller than a tile
    [InlineData(512, 512)]    // exactly one
    [InlineData(700, 530)]    // partial tiles on both edges
    public void WhatIsWrittenCanBeReadBack(int width, int height)
    {
        var pixels = Gradient(width, height);
        var reader = Open(Write(pixels, width, height));

        var image = reader.Decode(reader.Main, new PixelRect(0, 0, width, height));

        Assert.Equal((width, height), (image.Width, image.Height));
        AssertClose(pixels, image.Pixels);
    }

    [Fact]
    public void ARegionAcrossTileEdgesMatchesTheSamePartOfTheWhole()
    {
        var reader = Open(Write(Gradient(700, 600), 700, 600));
        var whole = reader.Decode(reader.Main, new PixelRect(0, 0, 700, 600));

        var part = reader.Decode(reader.Main, new PixelRect(500, 490, 60, 50));

        for (var y = 0; y < 50; y++)
        {
            Assert.Equal(
                whole.Pixels.AsSpan(((y + 490) * 700 + 500) * 3, 180).ToArray(),
                part.Pixels.AsSpan(y * 180, 180).ToArray());
        }
    }

    [Fact]
    public void StoredCodesReadAsTheLinearLightTheyWereEncodedFrom()
    {
        var linear = Open(Write(Gradient(64, 64), 64, 64)).Main.Linear;

        foreach (var light in new[] { 0.0, 0.05, 0.18, 0.5, 1.0 })
        {
            var code = (int)Math.Round(LinearDngWriter.EncodeLinear(light) * 255);
            Assert.All(linear, channel => Assert.Equal(light, channel[code], 0.005));
        }
    }

    [Fact]
    public void BlackLevelIsTakenOffBeforeTheCurve()
    {
        var dng = Write(Gradient(64, 64), 64, 64);
        var at = ValueOffset(dng, TagBlackLevel);
        BinaryPrimitives.WriteInt32LittleEndian(dng.AsSpan(at), 51 * 10000); // red only

        var linear = Open(dng).Main.Linear;

        Assert.Equal(0, linear[0][51]);
        Assert.Equal(0.25, linear[0][153], 0.001); // halfway from 51 to 255, squared
        Assert.Equal(0.04, linear[1][51], 0.001);  // untouched
    }

    [Fact]
    public void AnUnknownMandatoryCorrectionIsRefused()
    {
        var dng = Write(Gradient(64, 64), 64, 64);
        dng[ValueOffset(dng, TagOpcodeList2) + 7] = 99; // id of the first opcode

        Assert.Throws<DngFormatException>(() => Open(dng));
    }

    [Fact]
    public void AnUnknownOptionalCorrectionIsSkipped()
    {
        var dng = Write(Gradient(64, 64), 64, 64);
        var at = ValueOffset(dng, TagOpcodeList2);
        dng[at + 7] = 99;
        dng[at + 15] = 1; // flags: optional

        // Red loses its curve; the others keep theirs.
        var linear = Open(dng).Main.Linear;
        Assert.Equal(0.5, linear[0][128], 0.01);
        Assert.Equal(0.25, linear[1][128], 0.01);
    }

    [Fact]
    public void OtherKindsOfCompressionAreRefusedWithAdvice()
    {
        var dng = Write(Gradient(64, 64), 64, 64);
        BinaryPrimitives.WriteUInt16LittleEndian(dng.AsSpan(EntryOffset(dng, TagCompression) + 8), 7);

        var error = Assert.Throws<DngFormatException>(() => Open(dng));
        Assert.Contains("lossy", error.Message);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(5)]
    [InlineData(200)]
    public void ATruncatedFileIsRefused(int length)
    {
        var dng = Write(Gradient(64, 64), 64, 64);

        Assert.Throws<DngFormatException>(() => Open(dng[..length]));
    }

    [Fact]
    public void MissingTileDataIsReportedWhenItIsNeeded()
    {
        var dng = Write(Gradient(64, 64), 64, 64);
        var reader = Open(dng[..^100]);

        Assert.Throws<DngFormatException>(() => reader.Decode(reader.Main, new PixelRect(0, 0, 64, 64)));
    }

    [Fact]
    public void TheGridFindsAnUprightPreviewInTheResult()
    {
        var dng = Write(Gradient(700, 530), 700, 530);

        var preview = DngPreviewExtractor.ExtractLargestPreview(new MemoryStream(dng));

        Assert.NotNull(preview);
        Assert.Equal(1, preview!.Orientation);
        Assert.Equal(new byte[] { 0xFF, 0xD8 }, preview.JpegBytes[..2]);
    }

    [Fact]
    public void ALargeFileWithNoSmallCopiesIsShrunkForDisplay()
    {
        var reader = Open(Write(Gradient(1300, 1000), 1300, 1000));

        var image = reader.DecodeForDisplay(400);

        Assert.Equal((433, 333), (image.Width, image.Height));
    }

    // ---------------------------------------------------------------------- helpers

    private static LinearDngReader Open(byte[] dng) => LinearDngReader.Open(new MemoryStream(dng));

    private static byte[] Write(byte[] pixels, int width, int height)
    {
        using var stream = new MemoryStream();
        LinearDngWriter.Write(stream, pixels, width, height, PlainTable);
        return stream.ToArray();
    }

    private static byte[] Gradient(int width, int height)
    {
        var pixels = new byte[width * height * 3];
        for (var y = 0; y < height; y++)
        for (var x = 0; x < width; x++)
        {
            var i = (y * width + x) * 3;
            pixels[i] = (byte)(x * 255 / width);
            pixels[i + 1] = (byte)(y * 255 / height);
            pixels[i + 2] = 90;
        }

        return pixels;
    }

    private static void AssertClose(byte[] expected, byte[] actual)
    {
        Assert.Equal(expected.Length, actual.Length);
        var worst = expected.Zip(actual, (a, b) => Math.Abs(a - b)).Max();
        Assert.True(worst <= 8, $"a pixel is off by {worst}");
    }

    /// <summary>Where a tag's 12-byte entry sits in the full-size image's IFD.</summary>
    private static int EntryOffset(byte[] dng, ushort tag)
    {
        static int Find(byte[] dng, int ifd, ushort tag)
        {
            var count = BinaryPrimitives.ReadUInt16LittleEndian(dng.AsSpan(ifd));
            return Enumerable.Range(0, count)
                .Select(i => ifd + 2 + i * 12)
                .First(at => BinaryPrimitives.ReadUInt16LittleEndian(dng.AsSpan(at)) == tag);
        }

        var image = BinaryPrimitives.ReadInt32LittleEndian(dng.AsSpan(Find(dng, 8, TagSubIfds) + 8));
        return Find(dng, image, tag);
    }

    private static int ValueOffset(byte[] dng, ushort tag) =>
        BinaryPrimitives.ReadInt32LittleEndian(dng.AsSpan(EntryOffset(dng, tag) + 8));
}
