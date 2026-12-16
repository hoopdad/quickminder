using System;
using System.IO;

namespace Quickminder;

public sealed record AppPreferences(
    string NotesDirectory,
    bool PlayCopySound = true,
    bool StartWithWindows = true,
    bool AlwaysShowTrayIcon = true);

public sealed record LaunchOptions(bool IsDemo, bool StartInBackground, string? ScreenshotDirectory)
{
    public const string Usage = "Usage: Quickminder.exe [--background | --demo [--screenshots <absolute output folder>]]";

    public static bool TryParse(string[] args, out LaunchOptions? options)
    {
        ArgumentNullException.ThrowIfNull(args);
        if (args.Length == 0)
        {
            options = new LaunchOptions(IsDemo: false, StartInBackground: false, ScreenshotDirectory: null);
            return true;
        }
        if (args.Length == 1 && args[0] == "--background")
        {
            options = new LaunchOptions(IsDemo: false, StartInBackground: true, ScreenshotDirectory: null);
            return true;
        }
        if (args[0] == "--demo")
        {
            if (args.Length == 1)
            {
                options = new LaunchOptions(IsDemo: true, StartInBackground: false, ScreenshotDirectory: null);
                return true;
            }
            if (args.Length == 3 && args[1] == "--screenshots" && Path.IsPathFullyQualified(args[2]))
            {
                options = new LaunchOptions(IsDemo: true, StartInBackground: false, ScreenshotDirectory: args[2]);
                return true;
            }
        }
        options = null;
        return false;
    }
}
