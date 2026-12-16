using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Security;
using System.Text.Json;
using System.Threading;
using System.Windows;
using Quickminder.Core;
using Forms = System.Windows.Forms;

namespace Quickminder;

public partial class App : Application
{
    private const string NormalTrayText = "Quickminder - click for notes";
    private const string DemoTrayText = "Quickminder - sample notes";

    private Mutex? mutex;
    private EventWaitHandle? activation;
    private RegisteredWaitHandle? activationWait;
    private Forms.NotifyIcon? tray;
    private Icon? trayIcon;
    private TrayVisibilityPromoter? trayPromoter;
    private MainWindow? popup;
    private bool isDemo;
    private bool startWithWindows = true;
    private bool alwaysShowTrayIcon = true;
    private string? executablePath;
    private readonly string settingsPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Quickminder", "settings.json");

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        if (!LaunchOptions.TryParse(e.Args, out var options) || options is null)
        {
            MessageBox.Show(LaunchOptions.Usage, "Quickminder", MessageBoxButton.OK, MessageBoxImage.Error);
            Shutdown(1);
            return;
        }
        isDemo = options.IsDemo;
        executablePath = Environment.ProcessPath;
        var instanceName = isDemo ? "Quickminder.Demo" : "Quickminder";
        mutex = new Mutex(true, $@"Local\{instanceName}.App", out var first);
        activation = new EventWaitHandle(false, EventResetMode.AutoReset, $@"Local\{instanceName}.Open");
        if (!first)
        {
            if (!options.StartInBackground) activation.Set();
            Shutdown();
            return;
        }

        try
        {
            string? directory = null;
            var playCopySound = true;
            if (!isDemo && File.Exists(settingsPath))
            {
                var preferences = JsonSerializer.Deserialize<AppPreferences>(File.ReadAllText(settingsPath));
                directory = preferences?.NotesDirectory;
                playCopySound = preferences?.PlayCopySound ?? true;
                startWithWindows = preferences?.StartWithWindows ?? true;
                alwaysShowTrayIcon = preferences?.AlwaysShowTrayIcon ?? true;
            }
            directory ??= isDemo
                ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Quickminder", "Demo", "Notes")
                : NoteStore.FindDefaultDirectory();
            if (directory is null)
            {
                MessageBox.Show("No local OneDrive folder was found. Choose your synced Quickminder folder. Notes stay on this computer unless the selected folder is synced.", "Quickminder", MessageBoxButton.OK, MessageBoxImage.Information);
                directory = PickDirectory();
            }
            if (directory is null)
            {
                Shutdown();
                return;
            }
            var store = new NoteStore(directory);
            if (isDemo) SampleNotes.SeedIfEmpty(store);
            popup = new MainWindow(store, isDemo, options.ScreenshotDirectory) { PlayCopySound = playCopySound };
            MainWindow = popup;
            SavePreferences(directory);
            if (!isDemo && !string.IsNullOrWhiteSpace(executablePath))
            {
                try { WindowsStartup.Reconcile(startWithWindows, executablePath); }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or SecurityException or ArgumentException)
                {
                    // Keep Quickminder running if Windows policy restricts per-user Run key writes.
                }
            }
            CreateTray();
            activationWait = ThreadPool.RegisterWaitForSingleObject(activation, (_, _) =>
                Dispatcher.BeginInvoke(() => popup.ShowPopup()), null, Timeout.Infinite, false);
            if (!options.StartInBackground) popup.ShowPopup();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or ArgumentException)
        {
            MessageBox.Show($"Quickminder could not start:\n\n{ex.Message}\n\nSettings: {settingsPath}", "Quickminder", MessageBoxButton.OK, MessageBoxImage.Error);
            Shutdown(1);
        }
    }

    private void CreateTray()
    {
        trayIcon = CreateIcon();
        tray = new Forms.NotifyIcon { Icon = trayIcon, Text = isDemo ? DemoTrayText : NormalTrayText, Visible = true };
        tray.MouseClick += (_, e) =>
        {
            if (e.Button == Forms.MouseButtons.Left)
            {
                if (popup!.IsVisible) popup.HideSafely();
                else popup.ShowPopup();
            }
        };
        var menu = new Forms.ContextMenuStrip();
        menu.Items.Add("Open Quickminder", null, (_, _) => popup!.ShowPopup());
        menu.Items.Add("Open notes folder", null, (_, _) => OpenFolder());
        menu.Items.Add("Choose notes folder...", null, (_, _) => ChangeDirectory()).Enabled = !isDemo;
        var startup = new Forms.ToolStripMenuItem("Start at Windows sign-in") { Checked = !isDemo && startWithWindows, CheckOnClick = true, Enabled = !isDemo };
        startup.Click += (_, _) =>
        {
            var previous = startWithWindows;
            var next = startup.Checked;
            if (string.IsNullOrWhiteSpace(executablePath))
            {
                startup.Checked = previous;
                ShowError("Could not determine the Quickminder executable path.");
                return;
            }
            startWithWindows = next;
            var registryUpdated = false;
            try
            {
                WindowsStartup.SetEnabled(next, executablePath);
                registryUpdated = true;
                SavePreferences(popup!.NotesDirectory);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or SecurityException or ArgumentException)
            {
                startWithWindows = previous;
                startup.Checked = previous;
                if (registryUpdated)
                {
                    try { WindowsStartup.SetEnabled(previous, executablePath); }
                    catch (Exception rollbackEx) when (rollbackEx is IOException or UnauthorizedAccessException or SecurityException or ArgumentException) { }
                }
                ShowError($"Could not update the sign-in startup preference:\n\n{ex.Message}");
            }
        };
        menu.Items.Add(startup);
        var alwaysShow = new Forms.ToolStripMenuItem("Always show in tray") { Checked = !isDemo && alwaysShowTrayIcon, CheckOnClick = true, Enabled = !isDemo };
        alwaysShow.Click += (_, _) =>
        {
            var previous = alwaysShowTrayIcon;
            alwaysShowTrayIcon = alwaysShow.Checked;
            try
            {
                SavePreferences(popup!.NotesDirectory);
                if (alwaysShowTrayIcon) StartTrayPromoter();
                else StopTrayPromoter();
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                alwaysShowTrayIcon = previous;
                alwaysShow.Checked = previous;
                ShowError($"Could not save the tray visibility preference:\n\n{ex.Message}");
            }
        };
        menu.Items.Add(alwaysShow);
        var sound = new Forms.ToolStripMenuItem("Sound on copy and hide") { Checked = popup!.PlayCopySound, CheckOnClick = true };
        sound.Click += (_, _) =>
        {
            var previous = popup.PlayCopySound;
            popup.PlayCopySound = sound.Checked;
            try { SavePreferences(popup.NotesDirectory); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                popup.PlayCopySound = previous;
                sound.Checked = previous;
                ShowError($"Could not save the sound preference:\n\n{ex.Message}");
            }
        };
        menu.Items.Add(sound);
        menu.Items.Add("Tray visibility settings", null, (_, _) => OpenShell("ms-settings:taskbar"));
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("Exit", null, (_, _) => { if (popup!.CanLeave()) Shutdown(); });
        tray.ContextMenuStrip = menu;

        if (!isDemo && alwaysShowTrayIcon) StartTrayPromoter();
    }

    private void StartTrayPromoter()
    {
        StopTrayPromoter();
        if (string.IsNullOrWhiteSpace(executablePath)) return;
        try { trayPromoter = new TrayVisibilityPromoter(executablePath, () => Dispatcher.BeginInvoke(RefreshTrayIcon)); }
        catch (ArgumentException) { trayPromoter = null; }
    }

    private void StopTrayPromoter()
    {
        trayPromoter?.Dispose();
        trayPromoter = null;
    }

    private void RefreshTrayIcon()
    {
        if (tray is null) return;
        // Toggle tooltip text briefly so WinForms issues Shell_NotifyIcon(NIM_MODIFY) and Explorer refreshes placement.
        var text = isDemo ? DemoTrayText : NormalTrayText;
        tray.Text = text + " ";
        tray.Text = text;
    }

    private void ShowError(string message)
    {
        if (popup is { IsVisible: true })
            MessageBox.Show(popup, message, "Quickminder", MessageBoxButton.OK, MessageBoxImage.Error);
        else
            MessageBox.Show(message, "Quickminder", MessageBoxButton.OK, MessageBoxImage.Error);
    }

    private static Icon CreateIcon()
    {
        using var bitmap = new Bitmap(32, 32);
        using var graphics = Graphics.FromImage(bitmap);
        graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        graphics.Clear(Color.Transparent);
        using var background = new SolidBrush(Color.FromArgb(19, 124, 112));
        graphics.FillEllipse(background, 1, 1, 30, 30);
        using var pen = new Pen(Color.White, 2.5f);
        graphics.DrawRectangle(pen, 9, 7, 14, 18);
        graphics.DrawLine(pen, 12, 12, 20, 12);
        graphics.DrawLine(pen, 12, 17, 20, 17);
        var handle = bitmap.GetHicon();
        try { return (Icon)Icon.FromHandle(handle).Clone(); }
        finally { DestroyIcon(handle); }
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    private static extern bool DestroyIcon(IntPtr handle);

    private void OpenFolder() => OpenShell(popup!.NotesDirectory);

    private static void OpenShell(string target)
    {
        try { Process.Start(new ProcessStartInfo(target) { UseShellExecute = true }); }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or InvalidOperationException)
        {
            MessageBox.Show(ex.Message, "Quickminder", MessageBoxButton.OK, MessageBoxImage.Error);
        }
    }

    private static string? PickDirectory()
    {
        using var picker = new Forms.FolderBrowserDialog { Description = "Choose the Quickminder notes folder", UseDescriptionForTitle = true };
        return picker.ShowDialog() == Forms.DialogResult.OK ? picker.SelectedPath : null;
    }

    private void ChangeDirectory()
    {
        popup!.ShowPopup();
        if (!popup.CanLeave()) return;
        var directory = PickDirectory();
        if (directory is null) return;
        try
        {
            var store = new NoteStore(directory);
            _ = store.List();
            SavePreferences(directory);
            popup.ChangeStore(store);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        {
            MessageBox.Show(ex.Message, "Cannot change folder", MessageBoxButton.OK, MessageBoxImage.Error);
        }
    }

    private void SavePreferences(string directory)
    {
        if (isDemo) return;
        Directory.CreateDirectory(Path.GetDirectoryName(settingsPath)!);
        var temporary = settingsPath + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(new AppPreferences(
            directory,
            popup?.PlayCopySound ?? true,
            startWithWindows,
            alwaysShowTrayIcon)));
        File.Move(temporary, settingsPath, overwrite: true);
    }

    protected override void OnExit(ExitEventArgs e)
    {
        StopTrayPromoter();
        activationWait?.Unregister(null);
        popup?.DisposeWatcher();
        tray?.ContextMenuStrip?.Dispose();
        tray?.Dispose();
        tray = null;
        trayIcon?.Dispose();
        trayIcon = null;
        activation?.Dispose();
        mutex?.Dispose();
        base.OnExit(e);
    }
}
