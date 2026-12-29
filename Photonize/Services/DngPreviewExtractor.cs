using System.IO;

namespace Photonize.Services;

/// <summary>
/// A JPEG preview lifted out of a DNG, together with the orientation that has to be
/// applied to it. DNG stores its previews in the raw image's own orientation, so a
/// portrait frame comes back sideways unless <see cref="Orientation"/> is honoured.
/// </summary>
/// <param name="JpegBytes">The preview, byte-for-byte as stored — a complete JPEG.</param>
/// <param name="Orientation">The EXIF/TIFF orientation value 1-8; 1 means upright.</param>
public sealed record DngPreview(byte[] JpegBytes, int Orientation);

/// <summary>
/// Pulls the embedded JPEG preview out of an Adobe DNG by walking the file's TIFF
/// IFDs. A DNG is a TIFF whose sub-IFDs hold the raw sensor data alongside one or
/// more ordinary JPEG previews; this reads the largest of those previews, which is
/// what Explorer, Finder and Lightroom's grid all display.
///
/// Doing it here rather than handing the file to WIC keeps the behaviour identical on
/// every machine. Windows ships a native DNG codec that reads exactly this preview,
/// but Microsoft's Raw Image Extension supersedes it when installed and demosaics the
/// full sensor instead — correct, but far too slow for a grid of tiles — and on a
/// machine with neither, decoding simply fails.
///
/// Deliberately free of WPF types, following <c>DragPayloadBuilder</c>, so the parsing
/// rules can be unit tested without a UI.
/// </summary>
public static class DngPreviewExtractor
{
    // TIFF 6.0 / DNG tags. Only the handful needed to find a preview.
    private const ushort TagNewSubfileType = 0x00FE;
    private const ushort TagImageWidth = 0x0100;
    private const ushort TagCompression = 0x0103;
    private const ushort TagPhotometricInterpretation = 0x0106;
    private const ushort TagStripOffsets = 0x0111;
    private const ushort TagOrientation = 0x0112;
    private const ushort TagStripByteCounts = 0x0117;
    private const ushort TagSubIfds = 0x014A;
    private const ushort TagJpegInterchangeFormat = 0x0201;
    private const ushort TagJpegInterchangeFormatLength = 0x0202;

    /// <summary>NewSubfileType bit meaning "a reduced-resolution version of another image".</summary>
    private const uint SubfileTypeReducedResolution = 1;

    private const ushort CompressionOldJpeg = 6;
    private const ushort CompressionJpeg = 7;

    private const ushort PhotometricRgb = 2;
    private const ushort PhotometricYCbCr = 6;

    // Sanity ceilings, on top of the per-tag ones TiffReader applies.
    private const int MaxIfds = 64;
    private const int MaxPreviewBytes = 64 * 1024 * 1024;

    /// <summary>
    /// Reads the largest embedded JPEG preview from a DNG, or null when the stream is
    /// not a TIFF-based file, is truncated or malformed, or holds no preview at all.
    /// Never throws.
    ///
    /// Only the IFD tables and the preview's own byte range are read, so this costs a
    /// few small seeks even on a 100 MB raw file.
    /// </summary>
    public static DngPreview? ExtractLargestPreview(Stream stream)
    {
        if (stream is not { CanRead: true, CanSeek: true })
            return null;

        try
        {
            var reader = TiffReader.Open(stream);
            if (reader == null)
                return null;

            var visited = new HashSet<long>();
            var pending = new Queue<long>();
            pending.Enqueue(reader.FirstIfd);

            var orientation = 1;
            var orientationFound = false;
            PreviewCandidate? best = null;

            while (pending.Count > 0 && visited.Count < MaxIfds)
            {
                var ifdOffset = pending.Dequeue();
                if (ifdOffset <= 0 || ifdOffset >= reader.Length || !visited.Add(ifdOffset))
                    continue;

                var ifd = reader.ReadIfd(ifdOffset);
                if (ifd == null)
                    continue;

                if (ifd.Next > 0)
                    pending.Enqueue(ifd.Next);

                foreach (var subIfd in reader.ReadValues(ifd, TagSubIfds))
                    pending.Enqueue(subIfd);

                // IFD0 is dequeued first, so the first orientation seen is the file's.
                if (!orientationFound && reader.TryReadScalar(ifd, TagOrientation, out var value))
                {
                    orientation = value is >= 1 and <= 8 ? (int)value : 1;
                    orientationFound = true;
                }

                var candidate = ReadPreviewCandidate(reader, ifd);
                if (candidate != null && (best == null || candidate.Width > best.Width))
                    best = candidate;
            }

            if (best == null)
                return null;

            var jpeg = reader.ReadAt(best.Offset, best.Length);
            return jpeg == null ? null : new DngPreview(jpeg, orientation);
        }
        catch (Exception)
        {
            // A corrupt or truncated DNG is a routine thing to meet on disk, not an
            // error worth propagating — the caller falls back to WIC.
            return null;
        }
    }

    /// <summary>The location and size of one candidate preview inside the file.</summary>
    private sealed record PreviewCandidate(long Offset, int Length, uint Width);

    /// <summary>
    /// Decides whether an IFD describes a usable preview. The NewSubfileType check is
    /// what keeps us off the raw sensor data: lossless-JPEG raw also reports
    /// compression 7, and it is frequently the widest image in the file, so picking on
    /// size alone would hand back something no JPEG decoder can read.
    /// </summary>
    private static PreviewCandidate? ReadPreviewCandidate(TiffReader reader, TiffIfd ifd)
    {
        if (!reader.TryReadScalar(ifd, TagNewSubfileType, out var subfileType) ||
            (subfileType & SubfileTypeReducedResolution) == 0)
            return null;

        if (!reader.TryReadScalar(ifd, TagCompression, out var compression) ||
            (compression != CompressionJpeg && compression != CompressionOldJpeg))
            return null;

        // Absent is tolerated; present and non-RGB means it is not a plain JPEG.
        if (reader.TryReadScalar(ifd, TagPhotometricInterpretation, out var photometric) &&
            photometric != PhotometricRgb && photometric != PhotometricYCbCr)
            return null;

        // TIFF/EP thumbnails use JPEGInterchangeFormat; DNG previews use a single strip.
        var offsets = reader.ReadValues(ifd, TagJpegInterchangeFormat);
        var lengths = reader.ReadValues(ifd, TagJpegInterchangeFormatLength);
        if (offsets.Count != 1 || lengths.Count != 1)
        {
            offsets = reader.ReadValues(ifd, TagStripOffsets);
            lengths = reader.ReadValues(ifd, TagStripByteCounts);
        }

        // A JPEG split across several strips is not something a decoder will take.
        if (offsets.Count != 1 || lengths.Count != 1)
            return null;

        long offset = offsets[0];
        long size = lengths[0];
        if (offset <= 0 || size <= 0 || size > MaxPreviewBytes || offset + size > reader.Length)
            return null;

        reader.TryReadScalar(ifd, TagImageWidth, out var width);
        return new PreviewCandidate(offset, (int)size, width);
    }
}
