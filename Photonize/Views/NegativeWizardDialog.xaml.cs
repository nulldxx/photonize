using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Photonize.Helpers;
using Photonize.Services;

namespace Photonize.Views;

/// <summary>
/// Reviews a set of negatives before they are converted. Every frame opens with an
/// automatic crop and levels, so the common case is a glance through and Convert.
///
/// Code-behind rather than MVVM, following every other dialog in the app, with the
/// result in <see cref="Jobs"/>, meaningful only once DialogResult is true.
/// </summary>
public partial class NegativeWizardDialog : Window
{
    /// <summary>One negative being reviewed.</summary>
    private sealed class Frame
    {
        public required string FilePath { get; init; }
        public required LinearImage Small { get; init; }

        /// <summary>What Reset goes back to.</summary>
        public required NegativeSettings Automatic { get; init; }
        public required NegativeSettings Settings { get; set; }
        public required bool NeedsCropCheck { get; set; }

        public string FileName => Path.GetFileName(FilePath);
    }

    private readonly IReadOnlyList<string> _filePaths;
    private readonly CancellationTokenSource _closing = new();
    private readonly List<Frame> _frames = new();
    private readonly List<string> _unreadable = new();

    private int _index;
    private LinearImage? _preview;
    private CancellationTokenSource? _previewLoad;

    // Set while the controls are being filled in, so that does not count as editing.
    private bool _updatingControls;

    // Slider and drag events arrive far faster than frames can be drawn.
    private bool _renderQueued;

    /// <summary>The frames to convert. Only meaningful when DialogResult is true.</summary>
    public IReadOnlyList<NegativeJob> Jobs { get; private set; } = Array.Empty<NegativeJob>();

    /// <summary>Files that could not be read, with the reason.</summary>
    public IReadOnlyList<string> Unreadable => _unreadable;

    public NegativeWizardDialog(IReadOnlyList<string> filePaths)
    {
        InitializeComponent();
        _filePaths = filePaths;

        Canvas.CropChanged += Canvas_CropChanged;
        Canvas.PointPicked += Canvas_PointPicked;
        Loaded += Dialog_Loaded;
        Closed += (_, _) => _closing.Cancel();
        UpdateNavigation();
    }

    private Frame Current => _frames[_index];

    private async void Dialog_Loaded(object sender, RoutedEventArgs e)
    {
        try
        {
            await AnalyseAsync(_closing.Token);
        }
        catch (OperationCanceledException)
        {
            return;
        }

        if (_frames.Count == 0)
        {
            FrameText.Text = "Nothing to convert";
            BusyText.Text = string.Join("\n\n", _unreadable.Take(5)) +
                            (_unreadable.Count > 5 ? $"\n\n...and {_unreadable.Count - 5} more" : "");
            return;
        }

        Controls.IsEnabled = true;
        ConvertButton.IsEnabled = true;
        ConvertButton.Content = _frames.Count == 1 ? "Convert" : $"Convert {_frames.Count} frames";
        await ShowFrameAsync(0);
    }

    /// <summary>Finds the frame in every file, then compares them with one another.</summary>
    private async Task AnalyseAsync(CancellationToken cancellationToken)
    {
        var found = new List<(string Path, NegativeAnalysis Analysis)>();
        for (var i = 0; i < _filePaths.Count; i++)
        {
            var path = _filePaths[i];
            BusyText.Text = $"Reading negatives... {i + 1} of {_filePaths.Count}";
            try
            {
                found.Add((path, await Task.Run(() => NegativeConverter.Analyse(path, cancellationToken), cancellationToken)));
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                _unreadable.Add($"{Path.GetFileName(path)}: {ex.Message}");
            }

            cancellationToken.ThrowIfCancellationRequested();
        }

        var frames = await Task.Run(() =>
        {
            var reconciled = NegativeFrameDetector.Reconcile(found.Select(item => item.Analysis.Frame).ToList());
            return found.Select((item, i) =>
            {
                var settings = NegativeConverter.AutomaticSettings(item.Analysis, reconciled[i]);
                return new Frame
                {
                    FilePath = item.Path,
                    Small = item.Analysis.Image,
                    Automatic = settings,
                    Settings = settings,
                    NeedsCropCheck = reconciled[i].Doubtful
                };
            }).ToList();
        }, cancellationToken);

        cancellationToken.ThrowIfCancellationRequested();
        _frames.AddRange(frames);
    }

    // ------------------------------------------------------------------ navigation

    private async void Previous_Click(object sender, RoutedEventArgs e) => await ShowFrameAsync(_index - 1);

    private async void Next_Click(object sender, RoutedEventArgs e) => await ShowFrameAsync(_index + 1);

    private async Task ShowFrameAsync(int index)
    {
        if (index < 0 || index >= _frames.Count)
            return;

        // Moving on from a frame says its crop is fine; the warning was on screen.
        if (index != _index)
            Current.NeedsCropCheck = false;

        _index = index;
        PickBaseButton.IsChecked = false;
        FillControls();
        UpdateNavigation();

        // The small copy is already in memory, so show that until the sharper one is read.
        _preview = Current.Small;
        BusyText.Visibility = Visibility.Collapsed;
        Render();

        _previewLoad?.Cancel();
        var load = _previewLoad = CancellationTokenSource.CreateLinkedTokenSource(_closing.Token);
        var path = Current.FilePath;
        try
        {
            var preview = await Task.Run(() => NegativeConverter.LoadPreview(path, load.Token), load.Token);

            // Another frame may have been opened while this one was being read.
            if (load.IsCancellationRequested)
                return;

            _preview = preview;
            Render();
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            if (!load.IsCancellationRequested)
                NoteText.Text = $"Only a rough preview is available: {ex.Message}";
        }
    }

    private void UpdateNavigation()
    {
        PreviousButton.IsEnabled = _index > 0;
        NextButton.IsEnabled = _index < _frames.Count - 1;
        ApplyAllButton.IsEnabled = _frames.Count > 1;
        if (_frames.Count == 0)
            return;

        FrameText.Text = $"{Current.FileName} ({_index + 1} of {_frames.Count})";

        var notes = new List<string>();
        if (Current.NeedsCropCheck)
            notes.Add("⚠ Check the crop: the edges of this frame were hard to find.");

        var others = _frames.Count(frame => frame.NeedsCropCheck && frame != Current);
        if (others > 0)
            notes.Add($"{others} other frame{(others == 1 ? "" : "s")} to check.");
        if (_unreadable.Count > 0)
            notes.Add($"{_unreadable.Count} file{(_unreadable.Count == 1 ? "" : "s")} cannot be converted (hover for why).");

        NoteText.Text = notes.Count > 0 ? string.Join("  ", notes) : "Drag the frame's edges to adjust the crop.";
        NoteText.ToolTip = _unreadable.Count > 0 ? string.Join("\n", _unreadable.Take(15)) : null;
    }

    // --------------------------------------------------------------------- editing

    /// <summary>Copies the current frame's settings into the controls.</summary>
    private void FillControls()
    {
        _updatingControls = true;
        var settings = Current.Settings;
        MonoButton.IsChecked = settings.Film == FilmType.BlackAndWhite;
        ColourButton.IsChecked = settings.Film == FilmType.Colour;
        ColourPanel.Visibility = settings.Film == FilmType.Colour ? Visibility.Visible : Visibility.Collapsed;
        ExposureSlider.Value = settings.Exposure;
        ContrastSlider.Value = settings.Contrast;
        BlacksSlider.Value = settings.Blacks;
        WhitesSlider.Value = settings.Whites;
        WarmthSlider.Value = settings.Warmth;
        TintSlider.Value = settings.Tint;
        Canvas.Crop = settings.Orientation.ToView(settings.Crop);
        _updatingControls = false;
    }

    private void Tone_Changed(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_updatingControls || _frames.Count == 0)
            return;

        Current.Settings = Current.Settings with
        {
            Exposure = ExposureSlider.Value,
            Contrast = ContrastSlider.Value,
            Blacks = BlacksSlider.Value,
            Whites = WhitesSlider.Value,
            Warmth = WarmthSlider.Value,
            Tint = TintSlider.Value
        };
        QueueRender();
    }

    private void Slider_DoubleClick(object sender, MouseButtonEventArgs e) => ((Slider)sender).Value = 0;

    private void Film_Checked(object sender, RoutedEventArgs e)
    {
        if (_updatingControls || _frames.Count == 0)
            return;

        Current.Settings = Current.Settings with
        {
            Film = ColourButton.IsChecked == true ? FilmType.Colour : FilmType.BlackAndWhite
        };
        FillControls();
        QueueRender();
    }

    private void Canvas_CropChanged(object? sender, EventArgs e)
    {
        if (_frames.Count == 0)
            return;

        // Whatever the crop now leaves out should no longer influence the levels.
        var settings = Current.Settings;
        Current.Settings = NegativeInversion.WithAutoLevels(
            settings with { Crop = settings.Orientation.ToStored(Canvas.Crop) }, Current.Small);

        if (Current.NeedsCropCheck)
        {
            Current.NeedsCropCheck = false;
            UpdateNavigation();
        }

        QueueRender();
    }

    private void PickBase_Changed(object sender, RoutedEventArgs e)
    {
        Canvas.IsPicking = PickBaseButton.IsChecked == true;
        if (Canvas.IsPicking)
            NoteText.Text = "Click a clear, unexposed part of the film, such as the gap between frames.";
        else
            UpdateNavigation();
    }

    private void Canvas_PointPicked(object? sender, Point point)
    {
        if (_frames.Count == 0)
            return;

        var (x, y) = Current.Settings.Orientation.ToStored(point.X, point.Y);
        Current.Settings = NegativeInversion.WithAutoLevels(
            Current.Settings with
            {
                FilmBase = NegativeInversion.SampleLight(Current.Small, x, y, radius: 2),
                BlackIsFilmBase = true
            },
            Current.Small);
        PickBaseButton.IsChecked = false;
        QueueRender();
    }

    private void RotateLeft_Click(object sender, RoutedEventArgs e) =>
        Turn(orientation => orientation.RotatedAnticlockwise());

    private void RotateRight_Click(object sender, RoutedEventArgs e) =>
        Turn(orientation => orientation.RotatedClockwise());

    private void Flip_Click(object sender, RoutedEventArgs e) => Turn(orientation => orientation.Flipped());

    private void Turn(Func<PictureOrientation, PictureOrientation> turn)
    {
        Current.Settings = Current.Settings with { Orientation = turn(Current.Settings.Orientation) };

        // At once rather than queued: the crop and the picture have to turn together.
        FillControls();
        Render();
    }

    private void Reset_Click(object sender, RoutedEventArgs e)
    {
        Current.Settings = Current.Automatic;
        FillControls();
        Render();
    }

    private void ShowNegative_Changed(object sender, RoutedEventArgs e) => QueueRender();

    private void ApplyAll_Click(object sender, RoutedEventArgs e)
    {
        var from = Current.Settings;
        var includeCrop = ApplyCropBox.IsChecked == true;
        foreach (var frame in _frames.Where(frame => frame != Current))
        {
            var settings = frame.Settings with
            {
                Film = from.Film,
                Orientation = from.Orientation,
                Exposure = from.Exposure,
                Contrast = from.Contrast,
                Blacks = from.Blacks,
                Whites = from.Whites,
                Warmth = from.Warmth,
                Tint = from.Tint
            };
            if (includeCrop)
            {
                settings = NegativeInversion.WithAutoLevels(settings with { Crop = from.Crop }, frame.Small);
                frame.NeedsCropCheck = false;
            }

            frame.Settings = settings;
        }

        UpdateNavigation();
        NoteText.Text = $"Applied to all {_frames.Count} frames.";
    }

    // --------------------------------------------------------------------- drawing

    private void QueueRender()
    {
        if (_renderQueued)
            return;

        _renderQueued = true;
        Dispatcher.BeginInvoke(() =>
        {
            _renderQueued = false;
            Render();
        }, System.Windows.Threading.DispatcherPriority.Render);
    }

    private void Render()
    {
        if (_preview == null || _frames.Count == 0)
            return;

        var settings = Current.Settings;
        byte[][] tables;
        IReadOnlyList<int> channels;
        if (ShowNegativeBox.IsChecked == true)
        {
            // Relative to the brightest film base channel, so an orange mask looks orange.
            var brightest = Math.Max(settings.FilmBase.Red, Math.Max(settings.FilmBase.Green, settings.FilmBase.Blue));
            tables = NegativeInversion.ToScreenTables(_preview.Linear
                .Select(table => table
                    .Select(light => NegativeInversion.LinearToScreen(Math.Min(1, light / brightest)))
                    .ToArray())
                .ToArray());
            channels = settings.Film == FilmType.Colour ? new[] { 0, 1, 2 } : new[] { 1, 1, 1 };
        }
        else
        {
            tables = NegativeInversion.ToScreenTables(NegativeInversion.BuildCurves(settings, _preview.Linear));
            channels = settings.SourceChannels;
        }

        var (pixels, width, height) = settings.Orientation.Apply(
            _preview.Pixels, _preview.Width, _preview.Height, tables, channels);
        var bitmap = BitmapSource.Create(width, height, 96, 96, PixelFormats.Rgb24, null, pixels, width * 3);
        bitmap.Freeze();
        Canvas.Picture = bitmap;
    }

    // --------------------------------------------------------------------- closing

    private void Convert_Click(object sender, RoutedEventArgs e)
    {
        var notChecked = _frames.Count(frame => frame.NeedsCropCheck && frame != Current);
        if (notChecked > 0)
        {
            var answer = MessageBox.Show(
                this,
                $"{notChecked} frame{(notChecked == 1 ? " has" : "s have")} a crop that was hard to find and has not been checked.\n\nConvert anyway?",
                "Crops Not Checked",
                MessageBoxButton.YesNo,
                MessageBoxImage.Question);
            if (answer != MessageBoxResult.Yes)
                return;
        }

        Jobs = _frames.Select(frame => new NegativeJob(frame.FilePath, frame.Settings)).ToList();
        DialogResult = true;
    }
}
