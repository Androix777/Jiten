using Microsoft.Extensions.Configuration;

namespace Jiten.Api.Local;

/// <summary>
/// Local-fork overrides for the few hard-coded parse limits that are not already config-driven.
/// </summary>
/// <remarks>
/// Each method returns the corresponding upstream constant by default, so behaviour is unchanged
/// unless the matching key is set in configuration (e.g. in Shared/sharedsettings.json):
/// <code>
/// "LocalParseLimits": { "ReaderMaxChars": 5000000, ... }
/// </code>
/// Keeping every local change behind this single new file plus three one-line call sites means
/// upstream merges only ever touch the same comparison lines upstream already edits, and resolving
/// a conflict is always "keep the LocalParseLimits call". After that, tuning is config-only — no
/// recompile, no further merge friction.
/// </remarks>
public static class LocalParseLimits
{
    /// <summary>Upstream default: <see cref="Controllers.ReaderController"/> per-request cap of 81 000 characters.</summary>
    public static int ReaderMaxChars(IConfiguration configuration) =>
        configuration.GetValue("LocalParseLimits:ReaderMaxChars", 81_000);

    /// <summary>Upstream default: ParseCustomDeck per-request cap of 200 000 characters.</summary>
    public static int CustomDeckMaxChars(IConfiguration configuration) =>
        configuration.GetValue("LocalParseLimits:CustomDeckMaxChars", 200_000);

    /// <summary>Upstream default: <see cref="Services.ParseThrottleService"/> budget of 200 000 chars / minute / user.</summary>
    public static int ThrottleBudgetPerWindow(IConfiguration configuration) =>
        configuration.GetValue("LocalParseLimits:ThrottleBudgetPerWindow", 200_000);
}
