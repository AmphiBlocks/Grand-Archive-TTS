// tts-publish: publish Tabletop Simulator saves to the Steam Workshop without opening TTS.
//
// Uses the legacy ISteamRemoteStorage single-file Workshop API, which is what TTS itself uses:
// the item's content is one Steam Cloud file named "WorkshopUpload" (BSON of the save).
// Runs under the logged-in Steam desktop client as app 286160 (Tabletop Simulator).
//
// Commands (run `tts-publish help` for details):
//   info     --item <id>                                   item details + cloud quota (read-only)
//   download --item <id> --out <path>                      fetch the item's current file (read-only)
//   create   --file <bson> --title <t> --preview <png> [--description <d>] [--visibility private|friends|unlisted|public]
//   update   --item <id> --file <bson> --note <text> [--backup-dir <dir>] [--no-backup]
//   verify   --item <id> --file <bson> [--min-updated <unix>]
// Common flags: --dry-run (create/update: init, quota, details, no writes), --yes (skip confirm), --json <path>
//
// Exit codes: 0 ok, 1 Steam/verification failure, 2 usage error, 3 refused (TTS running, not owner, declined).

using System.Diagnostics;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using Steamworks;

namespace TtsPublish;

internal sealed class UsageException(string message) : Exception(message);
internal sealed class RefusedException(string message) : Exception(message);

internal static class Program
{
    private const uint TtsAppId = 286160;
    private const string CloudFileName = "WorkshopUpload";         // same name TTS uses
    private const string CloudPreviewName = "WorkshopImageUpload.png"; // same name TTS uses
    private static readonly TimeSpan CallTimeout = TimeSpan.FromMinutes(5);

    private static int Main(string[] argv)
    {
        Console.OutputEncoding = Encoding.UTF8;
        Args a;
        try
        {
            a = Args.Parse(argv);
        }
        catch (UsageException e)
        {
            Console.Error.WriteLine($"usage error: {e.Message}");
            Console.Error.WriteLine("run `tts-publish help` for usage");
            return 2;
        }

        if (a.Command is "help" or "--help" or "-h")
        {
            PrintHelp();
            return 0;
        }

        var summary = new Dictionary<string, object?> { ["command"] = a.Command };
        int rc;
        try
        {
            rc = Run(a, summary);
        }
        catch (UsageException e)
        {
            Console.Error.WriteLine($"usage error: {e.Message}");
            rc = 2;
        }
        catch (RefusedException e)
        {
            Console.Error.WriteLine($"REFUSED: {e.Message}");
            rc = 3;
        }
        catch (Exception e)
        {
            Console.Error.WriteLine($"ERROR: {e.Message}");
            rc = 1;
        }
        finally
        {
            if (_steamUp) SteamAPI.Shutdown();
        }

        summary["exit_code"] = rc;
        if (a.Get("json") is { } jsonPath)
        {
            File.WriteAllText(jsonPath, JsonSerializer.Serialize(summary, new JsonSerializerOptions { WriteIndented = true }));
        }
        return rc;
    }

    private static bool _steamUp;

    private static int Run(Args a, Dictionary<string, object?> summary)
    {
        switch (a.Command)
        {
            case "info":
            {
                var item = a.RequireItem();
                Init(summary, requireTtsClosed: false);
                var d = GetDetails(item);
                Print(d, summary, "item");
                return d.Result == EResult.k_EResultOK ? 0 : 1;
            }
            case "download":
            {
                var item = a.RequireItem();
                var outPath = a.Require("out");
                Init(summary, requireTtsClosed: false);
                var d = GetDetails(item);
                Print(d, summary, "item");
                if (d.Result != EResult.k_EResultOK) return 1;
                var bytes = DownloadUgc(d.File);
                Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(outPath))!);
                File.WriteAllBytes(outPath, bytes);
                Console.WriteLine($"downloaded {bytes.Length} bytes -> {outPath}");
                summary["downloaded"] = outPath;
                return bytes.LongLength == d.FileSize ? 0 : 1;
            }
            case "create": return Create(a, summary);
            case "update": return Update(a, summary);
            case "verify":
            {
                var item = a.RequireItem();
                var file = ReadSaveBson(a.Require("file"));
                long? minUpdated = a.Get("min-updated") is { } s ? long.Parse(s) : null;
                Init(summary, requireTtsClosed: false);
                return Verify(item, file, minUpdated, summary) ? 0 : 1;
            }
            default:
                throw new UsageException($"unknown command '{a.Command}'");
        }
    }

    // ------------------------------------------------------------------ commands

    private static int Create(Args a, Dictionary<string, object?> summary)
    {
        var file = ReadSaveBson(a.Require("file"));
        var title = a.Require("title");
        var previewPath = a.Require("preview");
        var preview = File.ReadAllBytes(previewPath);
        var description = a.Get("description") ?? "";
        var visibility = ParseVisibility(a.Get("visibility") ?? "private");
        var tags = (a.Get("tags") ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

        Init(summary, requireTtsClosed: true);
        Console.WriteLine($"CREATE new Workshop item for app {TtsAppId}");
        Console.WriteLine($"  title      : {title}");
        Console.WriteLine($"  visibility : {visibility}");
        Console.WriteLine($"  file       : {a.Require("file")} ({file.Length} bytes)");
        Console.WriteLine($"  preview    : {previewPath} ({preview.Length} bytes)");
        Console.WriteLine($"  tags       : {string.Join(", ", tags)}");
        CheckQuota(file.Length + preview.Length);

        if (a.Has("dry-run"))
        {
            Console.WriteLine("dry-run: nothing written.");
            summary["dry_run"] = true;
            return 0;
        }
        Confirm(a, $"Publish a NEW {visibility} Workshop item titled \"{title}\"?");

        CloudWrite(CloudFileName, file);
        CloudWrite(CloudPreviewName, preview);
        var call = SteamRemoteStorage.PublishWorkshopFile(CloudFileName, CloudPreviewName, new AppId_t(TtsAppId),
            title, description, visibility, tags, EWorkshopFileType.k_EWorkshopFileTypeCommunity);
        var r = Await<RemoteStoragePublishFileResult_t>(call, "PublishWorkshopFile");
        Console.WriteLine($"PublishWorkshopFile: {r.m_eResult}  id={r.m_nPublishedFileId.m_PublishedFileId}  needsLegalAgreement={r.m_bUserNeedsToAcceptWorkshopLegalAgreement}");
        summary["result"] = r.m_eResult.ToString();
        summary["published_file_id"] = r.m_nPublishedFileId.m_PublishedFileId.ToString();
        if (r.m_eResult != EResult.k_EResultOK) return 1;
        Console.WriteLine($"https://steamcommunity.com/sharedfiles/filedetails/?id={r.m_nPublishedFileId.m_PublishedFileId}");

        return Verify(r.m_nPublishedFileId.m_PublishedFileId, file, null, summary) ? 0 : 1;
    }

    private static int Update(Args a, Dictionary<string, object?> summary)
    {
        var item = a.RequireItem();
        var filePath = a.Require("file");
        var file = ReadSaveBson(filePath);
        var note = a.Require("note");

        Init(summary, requireTtsClosed: true);
        var before = GetDetails(item);
        Print(before, summary, "before");
        if (before.Result != EResult.k_EResultOK)
            throw new InvalidOperationException($"cannot read item {item}: {before.Result}");
        var me = SteamUser.GetSteamID().m_SteamID;
        if (before.Owner != me)
            throw new RefusedException($"item {item} is owned by {before.Owner}, logged-in user is {me}");
        if (before.ConsumerAppId != TtsAppId)
            throw new RefusedException($"item {item} belongs to app {before.ConsumerAppId}, not {TtsAppId}");
        if (before.FileName != CloudFileName)
            throw new RefusedException($"item {item} file is '{before.FileName}', expected legacy single-file '{CloudFileName}'");

        Console.WriteLine();
        Console.WriteLine($"UPDATE item {item} \"{before.Title}\" ({before.Visibility})");
        Console.WriteLine($"  current : {before.FileSize} bytes, updated {Fmt(before.TimeUpdated)}");
        Console.WriteLine($"  new     : {filePath} ({file.Length} bytes)");
        Console.WriteLine($"  note    : {note}");
        CheckQuota(file.Length);

        if (a.Has("dry-run"))
        {
            Console.WriteLine("dry-run: nothing written.");
            summary["dry_run"] = true;
            return 0;
        }

        if (!a.Has("no-backup"))
        {
            var dir = a.Get("backup-dir") ?? Path.Combine(AppContext.BaseDirectory, "backups");
            dir = Path.Combine(dir, item.ToString());
            Directory.CreateDirectory(dir);
            var old = DownloadUgc(before.File);
            if (old.LongLength != before.FileSize)
                throw new InvalidOperationException($"backup size {old.Length} != listed file_size {before.FileSize}; aborting");
            var bpath = Path.Combine(dir, $"{item}_{before.TimeUpdated}_{before.File.m_UGCHandle}.bson");
            File.WriteAllBytes(bpath, old);
            Console.WriteLine($"backup  : {bpath} ({old.Length} bytes)");
            summary["backup"] = bpath;
        }

        Confirm(a, $"Upload this file to LIVE item {item} \"{before.Title}\" ({before.Visibility})?");

        CloudWrite(CloudFileName, file);
        var h = SteamRemoteStorage.CreatePublishedFileUpdateRequest(new PublishedFileId_t(item));
        if (h == PublishedFileUpdateHandle_t.Invalid)
            throw new InvalidOperationException("CreatePublishedFileUpdateRequest returned an invalid handle");
        if (!SteamRemoteStorage.UpdatePublishedFileFile(h, CloudFileName))
            throw new InvalidOperationException("UpdatePublishedFileFile failed");
        if (!SteamRemoteStorage.UpdatePublishedFileSetChangeDescription(h, note))
            throw new InvalidOperationException("UpdatePublishedFileSetChangeDescription failed");
        var r = Await<RemoteStorageUpdatePublishedFileResult_t>(SteamRemoteStorage.CommitPublishedFileUpdate(h), "CommitPublishedFileUpdate");
        Console.WriteLine($"CommitPublishedFileUpdate: {r.m_eResult}  needsLegalAgreement={r.m_bUserNeedsToAcceptWorkshopLegalAgreement}");
        summary["result"] = r.m_eResult.ToString();
        if (r.m_eResult != EResult.k_EResultOK) return 1;

        return Verify(item, file, before.TimeUpdated + 1, summary) ? 0 : 1;
    }

    /// <summary>Checks file_size, time_updated, and byte-compares the content Steam now serves
    /// (via the SDK UGC download, and via the public web API file_url when the item is visible to it).</summary>
    private static bool Verify(ulong item, byte[] expected, long? minUpdated, Dictionary<string, object?> summary)
    {
        // Steam can take a moment to reflect a fresh commit; poll briefly.
        Details d = GetDetails(item);
        for (int i = 0; i < 10 && minUpdated is { } m0 && d.TimeUpdated < m0; i++)
        {
            Thread.Sleep(3000);
            d = GetDetails(item);
        }
        Print(d, summary, "after");
        bool ok = d.Result == EResult.k_EResultOK;
        void Check(string name, bool pass, string detail)
        {
            Console.WriteLine($"  [{(pass ? "PASS" : "FAIL")}] {name}: {detail}");
            summary[$"check_{name}"] = pass;
            ok &= pass;
        }

        Console.WriteLine("verify:");
        Check("file_size", d.FileSize == expected.LongLength, $"{d.FileSize} vs local {expected.Length}");
        if (minUpdated is { } m)
            Check("time_updated", d.TimeUpdated >= m, $"{Fmt(d.TimeUpdated)} (need >= {Fmt(m)})");

        var got = DownloadUgc(d.File);
        Check("sdk_download_bytes", got.AsSpan().SequenceEqual(expected), $"{got.Length} bytes from UGC handle {d.File.m_UGCHandle}");

        var web = TryWebApiDownload(item, out var webNote);
        if (web is not null)
        {
            Check("file_url_bytes", web.AsSpan().SequenceEqual(expected), $"{web.Length} bytes from {webNote}");
        }
        else
        {
            // Private/friends-only items are hidden from the anonymous web API, but the CDN URL has the
            // fixed form ugc/<UGC handle>/<SHA1 of content>/ (same as file_url for public items), so
            // fetch the URL the expected content must live at. A 404 means Steam holds other content.
            var sha = Convert.ToHexString(System.Security.Cryptography.SHA1.HashData(expected));
            var url = $"https://cdn.steamusercontent.com/ugc/{d.File.m_UGCHandle}/{sha}/";
            summary["file_url"] = url;
            try
            {
                using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(60) };
                var resp = http.GetAsync(url).GetAwaiter().GetResult();
                var body = resp.IsSuccessStatusCode ? resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult() : [];
                Check("cdn_bytes", resp.IsSuccessStatusCode && body.AsSpan().SequenceEqual(expected),
                    $"HTTP {(int)resp.StatusCode}, {body.Length} bytes from {url} ({webNote})");
            }
            catch (Exception e)
            {
                Check("cdn_bytes", false, $"{url}: {e.Message}");
            }
        }

        Console.WriteLine(ok ? "VERIFY OK" : "VERIFY FAILED");
        summary["verified"] = ok;
        return ok;
    }

    // ------------------------------------------------------------------ steam helpers

    private static void Init(Dictionary<string, object?> summary, bool requireTtsClosed)
    {
        var tts = Process.GetProcessesByName("Tabletop Simulator");
        if (tts.Length > 0)
        {
            if (requireTtsClosed)
                throw new RefusedException("Tabletop Simulator is running (pid " + string.Join(",", tts.Select(p => p.Id)) +
                                           "). Close it first: it shares the WorkshopUpload cloud file and the Steam app session.");
            throw new RefusedException("Tabletop Simulator is running; close it before using tts-publish (two processes cannot hold app 286160's Steam API session).");
        }
        if (Process.GetProcessesByName("steam").Length == 0)
            throw new RefusedException("Steam client is not running. Start Steam and log in as the item owner.");

        // steam_api reads the app id from steam_appid.txt in the *working directory* or from these env vars.
        Environment.SetEnvironmentVariable("SteamAppId", TtsAppId.ToString());
        Environment.SetEnvironmentVariable("SteamGameId", TtsAppId.ToString());

        if (!SteamAPI.Init())
            throw new InvalidOperationException("SteamAPI.Init failed (is Steam running and logged in, and does this account own Tabletop Simulator?)");
        _steamUp = true;

        var appId = SteamUtils.GetAppID().m_AppId;
        var user = SteamUser.GetSteamID().m_SteamID;
        var name = SteamFriends.GetPersonaName();
        SteamRemoteStorage.GetQuota(out ulong total, out ulong avail);
        bool cloudAccount = SteamRemoteStorage.IsCloudEnabledForAccount();
        bool cloudApp = SteamRemoteStorage.IsCloudEnabledForApp();
        Console.WriteLine($"steam: app={appId} user={name} ({user}) cloud(account={cloudAccount}, app={cloudApp}) quota: {avail:N0} free of {total:N0} bytes");
        summary["app_id"] = appId;
        summary["steam_id"] = user.ToString();
        summary["quota_total"] = total;
        summary["quota_available"] = avail;
        summary["cloud_enabled_account"] = cloudAccount;
        summary["cloud_enabled_app"] = cloudApp;
        if (appId != TtsAppId)
            throw new InvalidOperationException($"Steam reports app id {appId}, expected {TtsAppId}");
    }

    private static void CheckQuota(long needed)
    {
        SteamRemoteStorage.GetQuota(out ulong total, out ulong avail);
        if ((ulong)needed > avail)
            throw new InvalidOperationException($"Steam Cloud quota too low: need {needed:N0} bytes, {avail:N0} free of {total:N0}");
        if (!SteamRemoteStorage.IsCloudEnabledForAccount())
            Console.WriteLine("warning: Steam Cloud is disabled for this account; legacy Workshop uploads go through Steam Cloud and may fail.");
    }

    private static void CloudWrite(string name, byte[] data)
    {
        if (!SteamRemoteStorage.FileWrite(name, data, data.Length))
            throw new InvalidOperationException($"SteamRemoteStorage.FileWrite('{name}', {data.Length} bytes) failed");
        int size = SteamRemoteStorage.GetFileSize(name);
        if (size != data.Length)
            throw new InvalidOperationException($"cloud file '{name}' is {size} bytes after write, expected {data.Length}");
        Console.WriteLine($"cloud write: {name} ({data.Length} bytes)");
    }

    private sealed record Details(
        EResult Result, ulong Id, string Title, ulong Owner, uint ConsumerAppId,
        ERemoteStoragePublishedFileVisibility Visibility, UGCHandle_t File, string FileName,
        long FileSize, long TimeCreated, long TimeUpdated, bool Banned, string Tags);

    private static Details GetDetails(ulong item)
    {
        var r = Await<RemoteStorageGetPublishedFileDetailsResult_t>(
            SteamRemoteStorage.GetPublishedFileDetails(new PublishedFileId_t(item), 0), "GetPublishedFileDetails");
        return new Details(r.m_eResult, r.m_nPublishedFileId.m_PublishedFileId, r.m_rgchTitle ?? "",
            r.m_ulSteamIDOwner, r.m_nConsumerAppID.m_AppId, r.m_eVisibility, r.m_hFile, r.m_pchFileName ?? "",
            r.m_nFileSize, r.m_rtimeCreated, r.m_rtimeUpdated, r.m_bBanned, r.m_rgchTags ?? "");
    }

    private static void Print(Details d, Dictionary<string, object?> summary, string key)
    {
        Console.WriteLine($"item {d.Id}: result={d.Result} title=\"{d.Title}\" owner={d.Owner} app={d.ConsumerAppId} " +
                          $"visibility={d.Visibility} file={d.FileName} size={d.FileSize} updated={Fmt(d.TimeUpdated)} ({d.TimeUpdated}) banned={d.Banned}");
        summary[key] = new Dictionary<string, object?>
        {
            ["result"] = d.Result.ToString(), ["id"] = d.Id.ToString(), ["title"] = d.Title, ["owner"] = d.Owner.ToString(),
            ["consumer_app_id"] = d.ConsumerAppId, ["visibility"] = d.Visibility.ToString(), ["filename"] = d.FileName,
            ["file_size"] = d.FileSize, ["time_created"] = d.TimeCreated, ["time_updated"] = d.TimeUpdated,
            ["ugc_handle"] = d.File.m_UGCHandle.ToString(), ["tags"] = d.Tags, ["banned"] = d.Banned,
        };
    }

    private static byte[] DownloadUgc(UGCHandle_t h)
    {
        var r = Await<RemoteStorageDownloadUGCResult_t>(SteamRemoteStorage.UGCDownload(h, 0), "UGCDownload");
        if (r.m_eResult != EResult.k_EResultOK)
            throw new InvalidOperationException($"UGCDownload failed: {r.m_eResult}");
        var buf = new byte[r.m_nSizeInBytes];
        int read = SteamRemoteStorage.UGCRead(h, buf, buf.Length, 0, EUGCReadAction.k_EUGCRead_ContinueReadingUntilFinished);
        if (read != buf.Length)
            throw new InvalidOperationException($"UGCRead returned {read} of {buf.Length} bytes");
        return buf;
    }

    /// <summary>Public web API path (what TTS players' clients effectively fetch). Works for public/unlisted
    /// items; private and friends-only items are not returned to anonymous callers, so this is skipped.</summary>
    private static byte[]? TryWebApiDownload(ulong item, out string note)
    {
        try
        {
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(60) };
            var form = new FormUrlEncodedContent(new Dictionary<string, string>
            {
                ["itemcount"] = "1",
                ["publishedfileids[0]"] = item.ToString(),
            });
            var resp = http.PostAsync("https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/", form).GetAwaiter().GetResult();
            using var doc = JsonDocument.Parse(resp.Content.ReadAsStringAsync().GetAwaiter().GetResult());
            var det = doc.RootElement.GetProperty("response").GetProperty("publishedfiledetails")[0];
            if (det.GetProperty("result").GetInt32() != 1 || !det.TryGetProperty("file_url", out var urlEl))
            {
                note = $"web API result={det.GetProperty("result").GetInt32()} (item not public)";
                return null;
            }
            var url = urlEl.GetString()!;
            note = url;
            return http.GetByteArrayAsync(url).GetAwaiter().GetResult();
        }
        catch (Exception e)
        {
            note = "web API error: " + e.Message;
            return null;
        }
    }

    private static T Await<T>(SteamAPICall_t call, string what) where T : struct
    {
        if (call == SteamAPICall_t.Invalid)
            throw new InvalidOperationException($"{what}: Steam returned an invalid call handle");
        T? result = null;
        bool ioFailure = false;
        using var cr = CallResult<T>.Create((r, fail) => { result = r; ioFailure = fail; });
        cr.Set(call);
        var sw = Stopwatch.StartNew();
        while (result is null)
        {
            SteamAPI.RunCallbacks();
            if (sw.Elapsed > CallTimeout)
                throw new TimeoutException($"{what}: no response from Steam after {CallTimeout.TotalSeconds:0}s");
            Thread.Sleep(50);
        }
        if (ioFailure)
            throw new InvalidOperationException($"{what}: Steam reported an IO failure");
        return result.Value;
    }

    // ------------------------------------------------------------------ misc

    private static byte[] ReadSaveBson(string path)
    {
        var b = File.ReadAllBytes(path);
        if (b.Length < 5) throw new UsageException($"{path}: too small to be BSON");
        int n = BitConverter.ToInt32(b, 0);
        if (n != b.Length || b[^1] != 0)
            throw new UsageException($"{path}: not a BSON document (length header {n}, file {b.Length}). Did you pass the .json instead of the encoded file?");
        if (b.AsSpan().IndexOf("\u0004ObjectStates\0"u8) < 0)
            throw new UsageException($"{path}: BSON has no ObjectStates array; not a TTS save");
        return b;
    }

    private static ERemoteStoragePublishedFileVisibility ParseVisibility(string s) => s.ToLowerInvariant() switch
    {
        "private" => ERemoteStoragePublishedFileVisibility.k_ERemoteStoragePublishedFileVisibilityPrivate,
        "friends" or "friendsonly" => ERemoteStoragePublishedFileVisibility.k_ERemoteStoragePublishedFileVisibilityFriendsOnly,
        "unlisted" => ERemoteStoragePublishedFileVisibility.k_ERemoteStoragePublishedFileVisibilityUnlisted,
        "public" => ERemoteStoragePublishedFileVisibility.k_ERemoteStoragePublishedFileVisibilityPublic,
        _ => throw new UsageException($"bad --visibility '{s}' (private|friends|unlisted|public)"),
    };

    private static void Confirm(Args a, string question)
    {
        if (a.Has("yes")) return;
        if (Console.IsInputRedirected)
            throw new RefusedException("confirmation needed but stdin is not interactive; pass --yes to proceed");
        Console.Write($"{question} Type 'yes' to continue: ");
        var answer = Console.ReadLine();
        if (!string.Equals(answer?.Trim(), "yes", StringComparison.OrdinalIgnoreCase))
            throw new RefusedException("not confirmed");
    }

    private static string Fmt(long unix) =>
        unix <= 0 ? "-" : DateTimeOffset.FromUnixTimeSeconds(unix).ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss zzz");

    private static void PrintHelp() => Console.WriteLine("""
        tts-publish - publish Tabletop Simulator saves to Steam Workshop (legacy single-file items) without TTS.
        Needs the Steam client running and logged in as the item owner, and Tabletop Simulator closed.

          tts-publish info     --item <id>
          tts-publish download --item <id> --out <file>
          tts-publish create   --file <save.bson> --title <title> --preview <image.png>
                               [--description <text>] [--visibility private|friends|unlisted|public] [--tags a,b]
          tts-publish update   --item <id> --file <save.bson> --note <change note>
                               [--backup-dir <dir>] [--no-backup]
          tts-publish verify   --item <id> --file <save.bson> [--min-updated <unix time>]

        Common: --dry-run (create/update: init + quota + details, no writes)  --yes (skip the confirm prompt)
                --json <path> (write a machine-readable summary)
        The file must be BSON (python tts_bson.py encode save.json out.bson). Default visibility for create is private.
        update backs up the item's current file to <backup-dir>/<id>/ (default: <exe dir>/backups) before uploading.
        Exit codes: 0 ok, 1 failure, 2 usage, 3 refused.
        """);
}

internal sealed class Args
{
    public string Command { get; private init; } = "help";
    private readonly Dictionary<string, string?> _opts = new(StringComparer.OrdinalIgnoreCase);
    private static readonly HashSet<string> Flags = new(StringComparer.OrdinalIgnoreCase) { "dry-run", "yes", "no-backup" };
    private static readonly HashSet<string> Valued = new(StringComparer.OrdinalIgnoreCase)
        { "item", "file", "note", "out", "title", "preview", "description", "visibility", "tags", "backup-dir", "min-updated", "json" };

    public static Args Parse(string[] argv)
    {
        if (argv.Length == 0) return new Args { Command = "help" };
        var a = new Args { Command = argv[0].ToLowerInvariant() };
        for (int i = 1; i < argv.Length; i++)
        {
            var t = argv[i];
            if (!t.StartsWith("--")) throw new UsageException($"unexpected argument '{t}'");
            var name = t[2..];
            if (Flags.Contains(name)) a._opts[name] = null;
            else if (Valued.Contains(name))
            {
                if (i + 1 >= argv.Length) throw new UsageException($"--{name} needs a value");
                a._opts[name] = argv[++i];
            }
            else throw new UsageException($"unknown option --{name}");
        }
        return a;
    }

    public bool Has(string k) => _opts.ContainsKey(k);
    public string? Get(string k) => _opts.TryGetValue(k, out var v) ? v : null;
    public string Require(string k) => Get(k) is { Length: > 0 } v ? v : throw new UsageException($"--{k} is required");
    public ulong RequireItem() => ulong.TryParse(Require("item"), out var id) && id > 0 ? id : throw new UsageException("--item must be a numeric Workshop id");
}
