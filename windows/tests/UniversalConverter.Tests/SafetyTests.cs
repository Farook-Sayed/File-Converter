using UniversalConverter.Core;
using Xunit;

namespace UniversalConverter.Tests;

/// <summary>Failures found by a review: deleting what is not ours, reaching outside the chosen file, and sending
/// lossless sound through MP3.</summary>
public class SafetyTests
{
    private static ToolFeature Fonts => ToolFeature.All.First(f => f.Id == "fonts");

    private static string Write(TempFolder folder, string name, string text)
    {
        var path = folder.File_(name);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, text);
        return path;
    }

    private static Task Remove(string environment) =>
        // Even a plan that says to delete it must not delete a folder the app did not create.
        ToolRemoval.UninstallAsync(Fonts, new ToolLocator(), new RemovalPlan { FontEnvironment = true }, _ => { }, fontEnvironment: environment);

    [Fact]
    public async Task AFontEnvironmentThatWasAlreadyThereIsNeverDeleted()
    {
        using var folder = new TempFolder();
        var sentinel = Write(folder, "theirs/pyvenv.cfg", "keep me");
        var theirs = Path.GetDirectoryName(sentinel)!;
        ToolFeature.ClaimFontEnvironment(theirs);
        Assert.False(ToolFeature.OwnsFontEnvironment(theirs));
        await Remove(theirs);
        Assert.True(File.Exists(sentinel));
    }

    [Fact]
    public async Task AFontEnvironmentTheAppCreatedIsRemoved()
    {
        using var folder = new TempFolder();
        var ours = folder.File_("ours");
        ToolFeature.ClaimFontEnvironment(ours);
        Assert.True(ToolFeature.OwnsFontEnvironment(ours));
        await Remove(ours);
        Assert.False(Directory.Exists(ours));
    }

    [Fact]
    public void TheConfirmationSaysWhatIsLeftBehind()
    {
        var plan = ToolRemoval.Plan(Fonts, new HashSet<string> { "Python.Python.3.12" }, [], fontEnvironmentExists: true, typeScriptInstalled: false);
        Assert.False(plan.FontEnvironment);
        Assert.Equal(ToolFeature.FontEnvironment, plan.UnownedFontEnvironment);
        Assert.Contains("Not removed: " + ToolFeature.FontEnvironment, plan.Confirmation);
        Assert.Contains("stops working without Python 3.12", plan.Confirmation);
    }

    [SkippableFact]
    public async Task ADocumentCannotPullOtherFilesIntoTheResult()
    {
        Skip.If(new ToolLocator().Locate("pandoc") is null, "Pandoc is not installed");
        using var folder = new TempFolder();
        var outside = Write(folder, "outside/secret.html", "x");
        var page = Write(folder, "in/page.html", $"<html><body><p>hello</p><iframe src=\"{outside}\"></iframe><img src=\"{outside}\"></body></html>");
        var detected = new FileDetector().Detect(page);
        var route = FormatCatalog.TargetsFor(detected).First(r => r.Id == "docx" && r.Engine == Engine.Pandoc);
        var result = await new Converter().ConvertAsync(new ConversionRequest(detected, route, folder.File_("out")));
        Assert.Contains(result.Log, line => line.StartsWith("pandoc --sandbox "));
        Assert.Contains(Converter.LinkedContentNote, result.Notes);
    }

    [Fact]
    public void VideoSoundGoesStraightToEveryAudioFormat()
    {
        var video = new DetectedFile("a.mov", MediaCategory.Video, "mov", "video/quicktime", DetectionMethod.MagicBytes, false);
        var routes = FormatCatalog.TargetsFor(video);
        foreach (var id in Converter.AudioOnlyTargets)
            Assert.Single(routes.First(r => r.Id == id).Steps);
    }

    [SkippableFact]
    public async Task VideoSoundCanBeSavedInTheAddedFormats()
    {
        Skip.If(new ToolLocator().Locate("ffmpeg") is null, "FFmpeg is not installed");
        using var folder = new TempFolder();
        var video = new FileDetector().Detect(Samples.Path_("video/sample.mp4"));
        foreach (var id in new[] { "flac", "m4a", "ogg" })
        {
            var route = FormatCatalog.TargetsFor(video).First(r => r.Id == id);
            var result = await new Converter().ConvertAsync(new ConversionRequest(video, route, folder.File_("out")));
            Assert.True(new FileInfo(result.OutputPath).Length > 0, id);
            Assert.Equal(id, new FileDetector().Detect(result.OutputPath).FormatId);
        }
    }
}
