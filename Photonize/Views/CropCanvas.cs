using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Photonize.Helpers;

namespace Photonize.Views;

/// <summary>
/// Shows a picture fitted to the space available, with a crop rectangle to drag over
/// it. In picking mode a click reports the point under it instead.
///
/// It draws the picture itself, rather than sitting over an Image, so the crop and the
/// pixels cannot disagree about where the picture is.
/// </summary>
public sealed class CropCanvas : FrameworkElement
{
    private const double HandleTolerance = 10;

    private static readonly Brush Shade = Frozen(new SolidColorBrush(Color.FromArgb(150, 0, 0, 0)));
    private static readonly Brush HandleFill = Frozen(new SolidColorBrush(Color.FromRgb(0x00, 0x7A, 0xCC)));
    private static readonly Pen Outline = Frozen(new Pen(Frozen(new SolidColorBrush(Color.FromRgb(0xF1, 0xF1, 0xF1))), 1.5));
    private static readonly Pen Thirds = Frozen(new Pen(Frozen(new SolidColorBrush(Color.FromArgb(70, 255, 255, 255))), 1));

    private BitmapSource? _picture;
    private CropRect _crop = CropRect.Full;
    private bool _isPicking;
    private CropHandle _dragging;
    private Point _dragOrigin;
    private CropRect _dragStart;

    /// <summary>Raised throughout a drag, with the new crop already in <see cref="Crop"/>.</summary>
    public event EventHandler? CropChanged;

    /// <summary>Raised by a click in picking mode, with the point as fractions of the picture.</summary>
    public event EventHandler<Point>? PointPicked;

    public BitmapSource? Picture
    {
        get => _picture;
        set
        {
            _picture = value;
            InvalidateVisual();
        }
    }

    /// <summary>The crop, relative to the picture as shown.</summary>
    public CropRect Crop
    {
        get => _crop;
        set
        {
            _crop = value;
            InvalidateVisual();
        }
    }

    public bool IsPicking
    {
        get => _isPicking;
        set
        {
            _isPicking = value;
            Cursor = value ? Cursors.Cross : null;
        }
    }

    private Rect PictureArea
    {
        get
        {
            if (_picture == null || ActualWidth <= 0 || ActualHeight <= 0)
                return Rect.Empty;

            // Pixel counts, not Width and Height, which depend on the bitmap's DPI.
            var scale = Math.Min(ActualWidth / _picture.PixelWidth, ActualHeight / _picture.PixelHeight);
            var size = new Size(_picture.PixelWidth * scale, _picture.PixelHeight * scale);
            return new Rect(new Point((ActualWidth - size.Width) / 2, (ActualHeight - size.Height) / 2), size);
        }
    }

    protected override void OnRender(DrawingContext context)
    {
        // Something has to be drawn everywhere for the mouse to be noticed everywhere.
        context.DrawRectangle(Brushes.Transparent, null, new Rect(RenderSize));

        var area = PictureArea;
        if (area.IsEmpty)
            return;

        context.DrawImage(_picture, area);

        var crop = new Rect(
            new Point(area.X + _crop.Left * area.Width, area.Y + _crop.Top * area.Height),
            new Point(area.X + _crop.Right * area.Width, area.Y + _crop.Bottom * area.Height));

        context.DrawGeometry(
            Shade, null, new CombinedGeometry(GeometryCombineMode.Exclude, new RectangleGeometry(area), new RectangleGeometry(crop)));

        if (_dragging != CropHandle.None)
        {
            for (var i = 1; i < 3; i++)
            {
                var x = crop.X + crop.Width * i / 3;
                var y = crop.Y + crop.Height * i / 3;
                context.DrawLine(Thirds, new Point(x, crop.Top), new Point(x, crop.Bottom));
                context.DrawLine(Thirds, new Point(crop.Left, y), new Point(crop.Right, y));
            }
        }

        context.DrawRectangle(null, Outline, crop);

        foreach (var x in new[] { crop.Left, crop.X + crop.Width / 2, crop.Right })
        foreach (var y in new[] { crop.Top, crop.Y + crop.Height / 2, crop.Bottom })
        {
            if (x != crop.X + crop.Width / 2 || y != crop.Y + crop.Height / 2)
                context.DrawRectangle(HandleFill, Outline, new Rect(x - 4, y - 4, 8, 8));
        }
    }

    protected override void OnRenderSizeChanged(SizeChangedInfo sizeInfo)
    {
        base.OnRenderSizeChanged(sizeInfo);
        InvalidateVisual();
    }

    protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        base.OnMouseLeftButtonDown(e);
        var area = PictureArea;
        if (area.IsEmpty)
            return;

        var position = e.GetPosition(this);
        if (IsPicking)
        {
            if (area.Contains(position))
                PointPicked?.Invoke(this, ToFraction(position, area));
            return;
        }

        _dragging = HandleAt(position, area);
        if (_dragging == CropHandle.None)
            return;

        _dragOrigin = position;
        _dragStart = _crop;
        CaptureMouse();
        InvalidateVisual();
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        base.OnMouseMove(e);
        var area = PictureArea;
        if (area.IsEmpty || IsPicking)
            return;

        var position = e.GetPosition(this);
        if (_dragging == CropHandle.None)
        {
            Cursor = CursorFor(HandleAt(position, area));
            return;
        }

        // Always from where the drag began, so pushing past an edge and coming back
        // returns the crop to the pointer.
        Crop = _dragStart.Drag(
            _dragging,
            (position.X - _dragOrigin.X) / area.Width,
            (position.Y - _dragOrigin.Y) / area.Height);
        CropChanged?.Invoke(this, EventArgs.Empty);
    }

    protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        base.OnMouseLeftButtonUp(e);
        ReleaseMouseCapture();
    }

    protected override void OnLostMouseCapture(MouseEventArgs e)
    {
        base.OnLostMouseCapture(e);
        _dragging = CropHandle.None;
        InvalidateVisual();
    }

    private CropHandle HandleAt(Point position, Rect area)
    {
        var point = ToFraction(position, area);
        return _crop.HitTest(point.X, point.Y, HandleTolerance / area.Width, HandleTolerance / area.Height);
    }

    private static Point ToFraction(Point position, Rect area) =>
        new((position.X - area.X) / area.Width, (position.Y - area.Y) / area.Height);

    private static Cursor? CursorFor(CropHandle handle) => handle switch
    {
        CropHandle.None => null,
        CropHandle.Move => Cursors.SizeAll,
        CropHandle.Left or CropHandle.Right => Cursors.SizeWE,
        CropHandle.Top or CropHandle.Bottom => Cursors.SizeNS,
        CropHandle.Left | CropHandle.Top or CropHandle.Right | CropHandle.Bottom => Cursors.SizeNWSE,
        _ => Cursors.SizeNESW
    };

    private static T Frozen<T>(T value) where T : Freezable
    {
        value.Freeze();
        return value;
    }
}
