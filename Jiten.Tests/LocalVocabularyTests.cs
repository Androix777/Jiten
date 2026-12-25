using Jiten.Core.Data.FSRS;
using Jiten.Core.Data.JMDict;

namespace Jiten.Tests;

public class LocalVocabularyTests
{
    private static JmDictWordForm Form(short index, string text, string? ruby = null) =>
        new() { ReadingIndex = index, Text = text, RubyText = ruby ?? text,
                FormType = ruby == null ? JmDictFormType.KanaForm : JmDictFormType.KanjiForm };

    private static FsrsCardExportDto Card(string text, string? kana) =>
        new() { WordId = 1, ReadingIndex = 0, Text = text, Reading = kana };

    [Fact]
    public void UsesSpellingEvenWhenRemoteIndexIsValidLocally()
    {
        var target = Form(1, "はずだ");
        Assert.Same(target, VocabularyFormMatcher.Match(Card("はずだ", "ハズダ"), [Form(0, "はずです"), target]));
    }

    [Fact]
    public void RequiresUnambiguousSurfaceWhenReadingIsMissing()
    {
        var target = Form(0, "四", "四[し]");
        Assert.Same(target, VocabularyFormMatcher.Match(Card("四", null), [target]));
        Assert.Null(VocabularyFormMatcher.Match(Card("四", null), [target, Form(1, "四", "四[よん]")]));
        Assert.Null(VocabularyFormMatcher.Match(Card("五", "ご"), [target]));
    }

    [Fact]
    public void AcceptsAlternateReadingOnlyWhenTheSameWordListsIt()
    {
        var target = Form(0, "四", "四[し]");
        Assert.Same(target, VocabularyFormMatcher.Match(Card("四", "よん"), [target, Form(1, "よん")]));
        Assert.Null(VocabularyFormMatcher.Match(Card("四", "ご"), [target, Form(1, "よん")]));
    }

    [Fact]
    public void KanaDisambiguatesIdenticalSurfaces()
    {
        var target = Form(1, "四", "四[よん]");
        Assert.Same(target, VocabularyFormMatcher.Match(Card("四", "よん"), [Form(0, "四", "四[し]"), target]));
    }

    [Fact]
    public void BootstrapDeduplicatesNormalizedFormsWithoutLeavingIndexGaps()
    {
        List<JmDictWordForm> forms = [Form(0, "ではでは"), Form(1, "でわでわ"), Form(2, "でゎでゎ"), Form(3, "あ")];
        JmDictHelper.NormalizeImportForms(forms);
        Assert.Equal(new[] { "ではでは", "でわでわ", "あ" }, forms.Select(f => f.Text));
        Assert.Equal(new short[] { 0, 1, 2 }, forms.Select(f => f.ReadingIndex));
    }
}
