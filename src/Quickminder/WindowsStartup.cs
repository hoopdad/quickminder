using System;
using System.IO;
using Microsoft.Win32;

namespace Quickminder;

public static class WindowsStartup
{
    public const string DefaultRunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    public const string ValueName = "Quickminder";

    public static string FormatCommand(string executablePath)
    {
        if (string.IsNullOrWhiteSpace(executablePath) || !Path.IsPathFullyQualified(executablePath))
            throw new ArgumentException("Executable path must be a fully qualified path.", nameof(executablePath));
        return $"\"{Path.GetFullPath(executablePath)}\" --background";
    }

    public static string? TryExtractExecutablePath(string? command)
    {
        if (string.IsNullOrWhiteSpace(command)) return null;
        var trimmed = command.Trim();
        if (trimmed[0] == '"')
        {
            var closing = trimmed.IndexOf('"', 1);
            if (closing <= 1) return null;
            return trimmed[1..closing];
        }
        var space = trimmed.IndexOfAny(new[] { ' ', '\t' });
        return space < 0 ? trimmed : trimmed[..space];
    }

    public static bool IsEnabled(string runKeyPath = DefaultRunKeyPath)
    {
        using var key = Registry.CurrentUser.OpenSubKey(runKeyPath, writable: false);
        return key?.GetValue(ValueName) is string value && !string.IsNullOrWhiteSpace(value);
    }

    public static void SetEnabled(bool enabled, string executablePath, string runKeyPath = DefaultRunKeyPath)
    {
        if (enabled)
        {
            var command = FormatCommand(executablePath);
            using var key = Registry.CurrentUser.CreateSubKey(runKeyPath, writable: true)
                ?? throw new IOException($"Could not open startup registry key: HKCU\\{runKeyPath}");
            key.SetValue(ValueName, command, RegistryValueKind.String);
        }
        else
        {
            using var key = Registry.CurrentUser.OpenSubKey(runKeyPath, writable: true);
            key?.DeleteValue(ValueName, throwOnMissingValue: false);
        }
    }

    public static void Reconcile(
        bool enabled,
        string executablePath,
        string runKeyPath = DefaultRunKeyPath,
        Func<string, bool>? fileExists = null)
    {
        if (!enabled)
        {
            SetEnabled(false, executablePath, runKeyPath);
            return;
        }
        var expected = FormatCommand(executablePath);
        using var key = Registry.CurrentUser.OpenSubKey(runKeyPath, writable: false);
        var current = key?.GetValue(ValueName) as string;
        if (string.IsNullOrWhiteSpace(current))
        {
            SetEnabled(true, executablePath, runKeyPath);
            return;
        }
        var existingPath = TryExtractExecutablePath(current);
        var exists = fileExists ?? File.Exists;
        if (string.IsNullOrWhiteSpace(existingPath) || !Path.IsPathFullyQualified(existingPath) || !exists(existingPath))
        {
            SetEnabled(true, executablePath, runKeyPath);
            return;
        }
        if (PathsEqual(existingPath, executablePath) && !string.Equals(current, expected, StringComparison.OrdinalIgnoreCase))
        {
            SetEnabled(true, executablePath, runKeyPath);
        }
    }

    private static bool PathsEqual(string left, string right)
    {
        try
        {
            return string.Equals(
                Path.GetFullPath(left).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
                Path.GetFullPath(right).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
                StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return false;
        }
    }
}
