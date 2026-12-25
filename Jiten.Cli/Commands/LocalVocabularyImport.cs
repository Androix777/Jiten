using System.Text.Json;
using System.Xml;
using Jiten.Core;
using Jiten.Core.Data;
using Jiten.Core.Data.FSRS;
using Jiten.Core.Data.JMDict;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Configuration;

namespace Jiten.Cli.Commands;

/// <summary>Copy the live word collection exactly, including separately marked sibling forms.</summary>
internal static class LocalVocabularyImport
{
    public static async Task Run(CliContext context, CliOptions options)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(options.Email);
        await using var file = File.OpenRead(options.ReplaceVocabulary!);
        var export = await JsonSerializer.DeserializeAsync<FsrsExportDto>(file, JsonSerializerOptions.Web);
        if (export?.Cards is not { Count: > 0 } cards || cards.Count != export.TotalCards ||
            cards.Sum(c => c.ReviewLogs.Count) != export.TotalReviews ||
            cards.Any(c => c.WordId <= 0 || string.IsNullOrWhiteSpace(c.Text) || !Enum.IsDefined(c.State)))
            throw new InvalidDataException("Expected a complete, nonempty vocabulary export with Include word readings enabled.");

        await using var dictionary = await context.ContextFactory.CreateDbContextAsync();
        var ids = cards.Select(c => c.WordId).Distinct().ToArray();
        var forms = await dictionary.WordForms.AsNoTracking().Where(f => ids.Contains(f.WordId)).ToListAsync();
        var aliases = await ResolveNames(dictionary, options.NameDictionaryPath, ids.Except(forms.Select(f => f.WordId)));
        if (aliases.Count > 0)
        {
            var extra = aliases.Values.Except(ids).ToArray();
            forms.AddRange(await dictionary.WordForms.AsNoTracking().Where(f => extra.Contains(f.WordId)).ToListAsync());
        }
        RubyTextHelper.EnrichForms(forms);
        var byWord = forms.ToLookup(f => f.WordId);

        await using var users = new UserDbContext(new DbContextOptionsBuilder<UserDbContext>()
            .UseNpgsql(context.Configuration.GetConnectionString("JitenDatabase")).Options);
        var email = options.Email.ToUpperInvariant();
        var userId = await users.Users.Where(u => u.NormalizedEmail == email).Select(u => u.Id).SingleAsync();
        var scheduler = new FsrsScheduler(enableFuzzing: false);
        var mapped = new Dictionary<(int, byte), FsrsCard>();
        int changed = 0, failures = 0;
        foreach (var dto in cards)
        {
            var wordId = aliases.GetValueOrDefault(dto.WordId, dto.WordId);
            var form = VocabularyFormMatcher.Match(dto, byWord[wordId]);
            if (form == null || !mapped.TryAdd((wordId, checked((byte)form.ReadingIndex)), ToCard(userId, dto, form, scheduler)))
            {
                if (++failures <= 20)
                    Console.Error.WriteLine($"Missing, ambiguous or duplicate form: {dto.WordId}/{dto.ReadingIndex} {dto.Text} [{dto.Reading}]");
                continue;
            }
            if (wordId != dto.WordId || form.ReadingIndex != dto.ReadingIndex) changed++;
        }

        var current = users.WordCards.Where(c => c.UserId == userId);
        Console.WriteLine($"Current: {await current.CountAsync()}, input: {cards.Count}, mapped: {mapped.Count}, remapped: {changed}, unresolved: {failures}.");
        if (failures != 0) throw new InvalidDataException("Resolve all mismatches before replacing the collection.");
        if (options.DryRun) return;

        await using var transaction = await users.Database.BeginTransactionAsync(System.Data.IsolationLevel.Serializable);
        // Review logs cascade on delete. Kanji, archives, word sets and user notes are independent.
        await current.ExecuteDeleteAsync();
        users.FsrsCards.AddRange(mapped.Values);
        var metadata = await users.UserMetadatas.SingleOrDefaultAsync(m => m.UserId == userId)
                       ?? users.UserMetadatas.Add(new UserMetadata { UserId = userId }).Entity;
        metadata.CoverageDirty = metadata.ReviewRollupDirty = true;
        metadata.CoverageDirtyAt = DateTime.UtcNow;
        await users.SaveChangesAsync();

        var saved = await current.AsNoTracking().Select(c => new { c.WordId, c.ReadingIndex, c.State }).ToListAsync();
        if (saved.Count != mapped.Count || saved.Any(c => mapped[(c.WordId!.Value, c.ReadingIndex)].State != c.State)
            || await users.ReviewLogsOf(CardType.Word).CountAsync(l => l.Card.UserId == userId) != export.TotalReviews)
            throw new InvalidDataException("Verification failed. Rolling back vocabulary replacement.");
        await transaction.CommitAsync();
        Console.WriteLine($"Replaced {saved.Count} word cards. Verified all keys, states and the review count.");
    }

    // JMnedict merges names by spelling. Different installations can pin different member IDs.
    private static async Task<Dictionary<int, int>> ResolveNames(JitenDbContext db, string? path, IEnumerable<int> missing)
    {
        var ids = missing.Where(id => id is >= 5000000 and < 8000000).ToHashSet();
        if (ids.Count == 0 || path == null) return [];
        var spellings = new Dictionary<int, string>();
        using var xml = XmlReader.Create(path, new XmlReaderSettings { DtdProcessing = DtdProcessing.Parse, XmlResolver = null });
        while (spellings.Count < ids.Count && xml.ReadToFollowing("ent_seq"))
        {
            var id = xml.ReadElementContentAsInt();
            if (!ids.Contains(id)) continue;
            while (xml.Read() && xml.Name != "entry")
            {
                if (xml.NodeType != XmlNodeType.Element || xml.Name is not ("keb" or "reb")) continue;
                spellings[id] = xml.ReadElementContentAsString();
                break;
            }
        }
        var texts = spellings.Values.ToArray();
        var names = await db.WordForms.AsNoTracking()
            .Where(f => f.WordId >= 5000000 && f.WordId < 8000000 && f.ReadingIndex == 0 &&
                        f.IsActiveInLatestSource && texts.Contains(f.Text)).Select(f => new { f.Text, f.WordId }).ToListAsync();
        var unique = names.GroupBy(n => n.Text).Where(g => g.Count() == 1).ToDictionary(g => g.Key, g => g.Single().WordId);
        return spellings.Where(p => unique.ContainsKey(p.Value)).ToDictionary(p => p.Key, p => unique[p.Value]);
    }

    private static FsrsCard ToCard(string userId, FsrsCardExportDto dto, JmDictWordForm form, FsrsScheduler scheduler)
    {
        static DateTime Utc(long seconds) => DateTimeOffset.FromUnixTimeSeconds(seconds).UtcDateTime;
        if (dto.ReviewLogs.Any(l => !l.Rating.IsValid())) throw new InvalidDataException("Invalid review rating.");
        var logs = dto.ReviewLogs.Select(l => new FsrsReviewLog(0, l.Rating, Utc(l.ReviewDateTime), l.ReviewDuration)
            { State = l.State }).ToList();
        return new FsrsCard(userId, form.WordId, checked((byte)form.ReadingIndex))
        {
            State = dto.State, Step = dto.Step, Stability = dto.Stability, Difficulty = dto.Difficulty,
            StabilityFast = dto.StabilityFast, Due = Utc(dto.Due), LastReview = dto.LastReview is long t ? Utc(t) : null,
            CreatedAt = dto.CreatedAt > 0 ? Utc(dto.CreatedAt) : DateTime.UtcNow,
            Source = dto.Source ?? CardSource.BackupRestore, ReviewLogs = logs,
            Lapses = FsrsReplay.CountLapses(logs, scheduler)
        };
    }
}
