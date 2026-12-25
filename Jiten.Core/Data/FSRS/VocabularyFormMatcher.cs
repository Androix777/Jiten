using Jiten.Core.Data.JMDict;

namespace Jiten.Core.Data.FSRS;

public static class VocabularyFormMatcher
{
    public static JmDictWordForm? Match(FsrsCardExportDto card, IEnumerable<JmDictWordForm> forms)
    {
        // ReadingIndex is local to one server. Kana disambiguates homographs with the same surface.
        var matches = forms.Where(f => f.Text == card.Text).ToList();
        if (string.IsNullOrEmpty(card.Reading)) return matches.Count == 1 ? matches[0] : null;
        var kana = JapaneseTextHelper.KatakanaToHiragana(card.Reading);
        var exact = matches.Where(f =>
        {
            var reading = f.FormType == JmDictFormType.KanaForm ? f.Text : RubyTextHelper.KanaFromRubyText(f.RubyText);
            return reading != null && JapaneseTextHelper.KatakanaToHiragana(reading) == kana;
        }).ToList();
        if (exact.Count == 1) return exact[0];
        // A kanji surface has one card even if the two dictionaries choose different
        // default furigana. Accept the exported reading only if this word also lists it.
        if (matches.Count == 1 && matches[0].FormType == JmDictFormType.KanjiForm &&
            forms.Any(f => f.FormType == JmDictFormType.KanaForm && JapaneseTextHelper.KatakanaToHiragana(f.Text) == kana))
            return matches[0];
        return null;
    }
}
