namespace Photonize.Helpers;

/// <summary>Which part of a crop rectangle a drag is moving.</summary>
[Flags]
public enum CropHandle
{
    None = 0,
    Left = 1,
    Top = 2,
    Right = 4,
    Bottom = 8,
    Move = 16
}

/// <summary>
/// A crop, as fractions (0-1) of the picture, so it means the same thing on the small
/// copy shown in the wizard and the full-size one that gets exported.
/// </summary>
public readonly record struct CropRect(double Left, double Top, double Right, double Bottom)
{
    /// <summary>The smallest a crop may be dragged to, so it can always be grabbed again.</summary>
    public const double MinimumSize = 0.05;

    public static CropRect Full => new(0, 0, 1, 1);

    public double Width => Right - Left;
    public double Height => Bottom - Top;

    /// <summary>The handle under a point, or Move inside the crop, or None outside it.</summary>
    public CropHandle HitTest(double x, double y, double toleranceX, double toleranceY)
    {
        if (x < Left - toleranceX || x > Right + toleranceX || y < Top - toleranceY || y > Bottom + toleranceY)
            return CropHandle.None;

        var handle = CropHandle.None;
        if (Math.Abs(x - Left) <= toleranceX)
            handle |= CropHandle.Left;
        else if (Math.Abs(x - Right) <= toleranceX)
            handle |= CropHandle.Right;

        if (Math.Abs(y - Top) <= toleranceY)
            handle |= CropHandle.Top;
        else if (Math.Abs(y - Bottom) <= toleranceY)
            handle |= CropHandle.Bottom;

        return handle == CropHandle.None ? CropHandle.Move : handle;
    }

    /// <summary>The crop after dragging a handle. Edges stop at the picture and at each
    /// other; moving the whole crop keeps its size.</summary>
    public CropRect Drag(CropHandle handle, double dx, double dy)
    {
        if (handle == CropHandle.Move)
        {
            dx = Math.Clamp(dx, -Left, 1 - Right);
            dy = Math.Clamp(dy, -Top, 1 - Bottom);
            return new CropRect(Left + dx, Top + dy, Right + dx, Bottom + dy);
        }

        var (left, top, right, bottom) = this;
        if (handle.HasFlag(CropHandle.Left))
            left = Math.Max(0, Math.Min(left + dx, right - MinimumSize));
        if (handle.HasFlag(CropHandle.Right))
            right = Math.Min(1, Math.Max(right + dx, left + MinimumSize));
        if (handle.HasFlag(CropHandle.Top))
            top = Math.Max(0, Math.Min(top + dy, bottom - MinimumSize));
        if (handle.HasFlag(CropHandle.Bottom))
            bottom = Math.Min(1, Math.Max(bottom + dy, top + MinimumSize));
        return new CropRect(left, top, right, bottom);
    }

    /// <summary>The crop in whole pixels, always inside the picture and never empty.</summary>
    public Services.PixelRect ToPixels(int width, int height)
    {
        var x = Math.Clamp((int)Math.Round(Left * width), 0, width - 1);
        var y = Math.Clamp((int)Math.Round(Top * height), 0, height - 1);
        var right = Math.Clamp((int)Math.Round(Right * width), x + 1, width);
        var bottom = Math.Clamp((int)Math.Round(Bottom * height), y + 1, height);
        return new Services.PixelRect(x, y, right - x, bottom - y);
    }
}
