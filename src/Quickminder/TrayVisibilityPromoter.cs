using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Security;
using System.Threading;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace Quickminder;

public sealed class TrayVisibilityPromoter : IDisposable
{
    public const string DefaultNotifyIconSettingsKeyPath = @"Control Panel\NotifyIconSettings";
    private const int RegNotifyChangeName = 0x00000001;
    private const int RegNotifyChangeLastSet = 0x00000004;

    private readonly string executablePath;
    private readonly string settingsKeyPath;
    private readonly Action? onPromoted;
    private readonly Func<Guid, string?>? resolveKnownFolder;
    private readonly int debounceMilliseconds;
    private readonly RegistryKey? watchedKey;
    private readonly AutoResetEvent? changeEvent;
    private readonly ManualResetEvent? stopEvent;
    private readonly Thread? watchThread;
    private int disposed;

    public TrayVisibilityPromoter(
        string executablePath,
        Action? onPromoted = null,
        string settingsKeyPath = DefaultNotifyIconSettingsKeyPath,
        Func<Guid, string?>? resolveKnownFolder = null,
        int debounceMilliseconds = 150)
    {
        if (string.IsNullOrWhiteSpace(executablePath) || !Path.IsPathFullyQualified(executablePath))
            throw new ArgumentException("Executable path must be a fully qualified path.", nameof(executablePath));
        this.executablePath = NormalizePath(executablePath) ?? throw new ArgumentException("Invalid executable path.", nameof(executablePath));
        this.settingsKeyPath = settingsKeyPath;
        this.onPromoted = onPromoted;
        this.resolveKnownFolder = resolveKnownFolder;
        this.debounceMilliseconds = Math.Max(0, debounceMilliseconds);

        try { watchedKey = Registry.CurrentUser.OpenSubKey(this.settingsKeyPath, writable: false); }
        catch (Exception ex) when (ex is UnauthorizedAccessException or SecurityException or IOException) { watchedKey = null; }

        if (watchedKey is not null)
        {
            changeEvent = new AutoResetEvent(false);
            stopEvent = new ManualResetEvent(false);
            watchThread = new Thread(WatchLoop) { IsBackground = true, Name = "Quickminder.TrayVisibilityWatcher" };
            watchThread.Start();
        }
    }

    public static int PromoteMatchingSubkeys(
        string executablePath,
        string settingsKeyPath = DefaultNotifyIconSettingsKeyPath,
        Func<Guid, string?>? resolveKnownFolder = null)
    {
        var normalizedTarget = NormalizePath(executablePath);
        if (normalizedTarget is null) return 0;

        RegistryKey? root;
        try { root = Registry.CurrentUser.OpenSubKey(settingsKeyPath, writable: false); }
        catch (Exception ex) when (ex is UnauthorizedAccessException or SecurityException or IOException) { return 0; }
        if (root is null) return 0;

        var promoted = 0;
        using (root)
        {
            foreach (var subkeyName in root.GetSubKeyNames())
            {
                try
                {
                    using var readSubkey = root.OpenSubKey(subkeyName, writable: false);
                    if (readSubkey is null) continue;
                    var storedPath = readSubkey.GetValue("ExecutablePath") as string;
                    if (!MatchesExecutablePath(storedPath, normalizedTarget, resolveKnownFolder)) continue;
                    if (readSubkey.GetValue("IsPromoted") is int current && current == 1) continue;

                    using var writeSubkey = root.OpenSubKey(subkeyName, writable: true);
                    if (writeSubkey is null) continue;
                    writeSubkey.SetValue("IsPromoted", 1, RegistryValueKind.DWord);
                    promoted++;
                }
                catch (Exception ex) when (ex is UnauthorizedAccessException or SecurityException or IOException)
                {
                    // Skip inaccessible per-icon subkeys without disrupting the app.
                }
            }
        }
        return promoted;
    }

    public static bool MatchesExecutablePath(string? storedPath, string executablePath, Func<Guid, string?>? resolveKnownFolder = null)
    {
        var normalizedTarget = NormalizePath(executablePath);
        var normalizedStored = NormalizePath(ExpandKnownFolderPrefix(storedPath, resolveKnownFolder));
        return normalizedTarget is not null && normalizedStored is not null &&
            string.Equals(normalizedStored, normalizedTarget, StringComparison.OrdinalIgnoreCase);
    }

    public static string? ExpandKnownFolderPrefix(string? storedPath, Func<Guid, string?>? resolveKnownFolder = null)
    {
        if (string.IsNullOrWhiteSpace(storedPath)) return null;
        var trimmed = storedPath.Trim();
        if (trimmed.Length >= 38 && trimmed[0] == '{')
        {
            var closing = trimmed.IndexOf('}');
            if (closing == 37 &&
                (trimmed.Length == 38 || trimmed[38] == Path.DirectorySeparatorChar || trimmed[38] == Path.AltDirectorySeparatorChar) &&
                Guid.TryParse(trimmed[..38], out var folderId))
            {
                var resolver = resolveKnownFolder ?? ResolveWindowsKnownFolder;
                var folderPath = resolver(folderId);
                if (string.IsNullOrWhiteSpace(folderPath)) return null;
                var remainder = trimmed[38..].TrimStart(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                return remainder.Length == 0 ? folderPath : Path.Combine(folderPath, remainder);
            }
        }
        return trimmed;
    }

    private void WatchLoop()
    {
        var handles = new WaitHandle[] { stopEvent!, changeEvent! };
        while (Volatile.Read(ref disposed) == 0)
        {
            try
            {
                // Subscribe before scanning so entries created concurrently by Explorer are never missed.
                var status = RegNotifyChangeKeyValue(
                    watchedKey!.Handle,
                    bWatchSubtree: true,
                    RegNotifyChangeName | RegNotifyChangeLastSet,
                    changeEvent!.SafeWaitHandle,
                    fAsynchronous: true);
                if (status != 0) return;

                if (PromoteMatchingSubkeys(executablePath, settingsKeyPath, resolveKnownFolder) > 0 &&
                    Volatile.Read(ref disposed) == 0)
                {
                    onPromoted?.Invoke();
                }

                if (WaitHandle.WaitAny(handles) == 0) return;
                if (debounceMilliseconds > 0 && stopEvent!.WaitOne(debounceMilliseconds)) return;
            }
            catch (Exception ex) when (ex is ObjectDisposedException or UnauthorizedAccessException or SecurityException or IOException)
            {
                return;
            }
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        stopEvent?.Set();
        if (watchThread is not null && watchThread.IsAlive && watchThread != Thread.CurrentThread)
            watchThread.Join(TimeSpan.FromSeconds(2));
        watchedKey?.Dispose();
        changeEvent?.Dispose();
        stopEvent?.Dispose();
    }

    private static string? NormalizePath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path) || !Path.IsPathFullyQualified(path)) return null;
        try
        {
            return Path.GetFullPath(path).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return null;
        }
    }

    private static string? ResolveWindowsKnownFolder(Guid folderId)
    {
        if (SHGetKnownFolderPath(ref folderId, 0, IntPtr.Zero, out var pointer) != 0 || pointer == IntPtr.Zero)
            return null;
        try { return Marshal.PtrToStringUni(pointer); }
        finally { Marshal.FreeCoTaskMem(pointer); }
    }

    [DllImport("advapi32.dll")]
    private static extern int RegNotifyChangeKeyValue(
        SafeRegistryHandle hKey,
        [MarshalAs(UnmanagedType.Bool)] bool bWatchSubtree,
        int dwNotifyFilter,
        SafeWaitHandle hEvent,
        [MarshalAs(UnmanagedType.Bool)] bool fAsynchronous);

    [DllImport("shell32.dll")]
    private static extern int SHGetKnownFolderPath(
        ref Guid rfid,
        uint dwFlags,
        IntPtr hToken,
        out IntPtr ppszPath);
}
