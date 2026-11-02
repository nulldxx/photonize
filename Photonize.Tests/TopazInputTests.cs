using Photonize.Services;
using Xunit;

namespace Photonize.Tests;

/// <summary>
/// Which files an upscale hands to tpai. A Select All over a mixed folder must keep
/// the images and drop everything Topaz would fail on.
/// </summary>
public class TopazInputTests
{
    [Theory]
    [InlineData(@"C:\photos\a.jpg")]
    [InlineData(@"C:\photos\a.JPG")]
    [InlineData(@"C:\photos\a.jpeg")]
    [InlineData(@"C:\photos\a.png")]
    [InlineData(@"C:\photos\a.webp")]
    [InlineData(@"C:\photos\a.tif")]
    [InlineData(@"C:\photos\a.TIFF")]
    public void AcceptsImages(string path) =>
        Assert.True(TopazPhotoAIService.IsSupportedInput(path));

    [Theory]
    [InlineData(@"C:\photos\a.mp4")]
    [InlineData(@"C:\photos\a.MOV")]
    [InlineData(@"C:\photos\a.m4v")]
    [InlineData(@"C:\photos\a.mkv")]
    [InlineData(@"C:\photos\a.dng")]
    [InlineData(@"C:\photos\a.txt")]
    [InlineData(@"C:\photos\noextension")]
    public void RejectsVideosRawAndOthers(string path) =>
        Assert.False(TopazPhotoAIService.IsSupportedInput(path));

    [Fact]
    public void EveryInputIsAnImageTheGridShows()
    {
        foreach (var ext in TopazPhotoAIService.SupportedExtensions)
        {
            var path = @"C:\photos\a" + ext;
            Assert.True(ThumbnailGenerator.IsImageFile(path));
            Assert.False(ThumbnailGenerator.IsRawFile(path));
        }
    }
}
