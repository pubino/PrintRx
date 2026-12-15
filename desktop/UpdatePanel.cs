using System;
using System.IO;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using Microsoft.Win32;

namespace PrintRx
{
    // A single per-user DWORD records both choices atomically across app versions.
    internal sealed class UpdatePreferences
    {
        const string Value = "UpdatePreferences";
        readonly string path;
        internal bool FirstLaunch, Check = true, Download;

        internal UpdatePreferences(string path)
        {
            this.path = path;
            try
            {
                using (var key = Registry.CurrentUser.OpenSubKey(path))
                {
                    object raw = key == null ? null : key.GetValue(Value);
                    FirstLaunch = raw == null;
                    if (!(raw is int) || (int)raw < 0 || (int)raw > 3) return;
                    Check = ((int)raw & 1) != 0;
                    Download = ((int)raw & 2) != 0;
                }
            }
            catch (Exception) { } // Unknown first launch. Keep checks on and downloads off.
        }

        internal bool Save(bool check, bool download)
        {
            FirstLaunch = false;
            Check = check;
            Download = download;
            try
            {
                using (var key = Registry.CurrentUser.CreateSubKey(path))
                    key.SetValue(Value, (check ? 1 : 0) | (download ? 2 : 0), RegistryValueKind.DWord);
                return true;
            }
            catch (Exception) { return false; } // Apply the choice for this session.
        }
    }

    public sealed partial class Desktop
    {
        UpdatePreferences preferences = new UpdatePreferences(@"Software\PrintRx");
        bool checking, allowed, startupHandled;
        Version available;
        Updates.Package downloaded;

        bool CanUpdate
        {
            get { return allowed && (!elevated || technician) && Updates.CanInstall(typeof(Desktop).Assembly.Location, elevated); }
        }

        void InitializeUpdates()
        {
            string version = "v" + Updates.Current.ToString(3);
            Find<TextBlock>("AppVersion").Text = version;
            Find<TextBlock>("InstalledVersion").Text = "PrintRx " + version;
            Find<TextBlock>("UpdateStatus").Text = "Check for a newer release.";
            Button("CheckUpdates").Click += delegate { CheckForUpdates(true); };
            Button("CheckNow").Click += delegate { CheckForUpdates(true); };
            Button("DismissUpdate").Click += delegate { Find<Border>("UpdateBar").Visibility = Visibility.Collapsed; };
            Button("InstallUpdate").Click += async delegate { await InstallUpdate(); };
            Button("AllowChecks").Click += delegate { AnswerUpdateQuestion(true); };
            Button("DeclineChecks").Click += delegate { AnswerUpdateQuestion(false); };
            Find<CheckBox>("AutoCheck").Click += delegate { SavePreferences(Find<CheckBox>("AutoCheck").IsChecked == true, preferences.Download); };
            Find<CheckBox>("AutoDownload").Click += delegate {
                SavePreferences(preferences.Check, Find<CheckBox>("AutoDownload").IsChecked == true);
                if (preferences.Download && available != null && !checking && !busy) CheckForUpdates(true);
            };
        }

        void AnswerUpdateQuestion(bool check)
        {
            SavePreferences(check, preferences.Download);
            if (check) CheckForUpdates(true);
        }

        void SavePreferences(bool check, bool download)
        {
            if (!allowed) return;
            Find<Border>("UpdateQuestion").Visibility = Visibility.Collapsed;
            bool saved = preferences.Save(check, download);
            Find<TextBlock>("PreferenceStatus").Text = saved ? "Saved for this Windows account." :
                "Windows could not save your choices. They apply until you close PrintRx.";
            RefreshUpdateControls();
        }

        void RefreshUpdateActions()
        {
            Button("CheckNow").IsEnabled = allowed && !checking && !busy;
            Button("CheckUpdates").IsEnabled = !checking && !busy;
            Button("InstallUpdate").IsEnabled = allowed && !busy && !checking;
        }

        void RefreshUpdateControls()
        {
            string reason = "IT manages updates on this PC.";
            try { allowed = Updates.Enabled; }
            catch (InvalidOperationException ex) { allowed = false; reason = ex.Message; }
            var check = Find<CheckBox>("AutoCheck");
            var download = Find<CheckBox>("AutoDownload");
            check.IsEnabled = allowed;
            check.IsChecked = allowed && preferences.Check;
            download.IsEnabled = CanUpdate;
            download.IsChecked = download.IsEnabled && preferences.Download;
            Find<TextBlock>("DownloadHint").Text = !allowed ? reason :
                !download.IsEnabled ? "Ask IT to update this copy of PrintRx." :
                "Download a newer release in the background after a check. It stays ready until you close PrintRx.";
            if (!allowed)
            {
                Find<Border>("UpdateQuestion").Visibility = Visibility.Collapsed;
                Find<Border>("UpdateBar").Visibility = Visibility.Collapsed;
                Find<TextBlock>("UpdateStatus").Text = reason;
            }
            else if (!checking && available != null && Find<Border>("UpdateBar").Visibility == Visibility.Visible)
                ShowRelease(available, false);
            RefreshUpdateActions();
        }

        void UpdateNotice(string message, bool offer)
        {
            Find<TextBlock>("UpdateStatus").Text = Find<TextBlock>("UpdateMessage").Text = message;
            Button("InstallUpdate").Visibility = offer ? Visibility.Visible : Visibility.Collapsed;
            Find<Border>("UpdateBar").Visibility = Visibility.Visible;
        }

        internal async void CheckForUpdates(bool manual)
        {
            RefreshUpdateControls();
            if (!allowed)
            {
                if (manual) UpdateNotice(Find<TextBlock>("UpdateStatus").Text, false);
                return;
            }
            if (!manual)
            {
                if (startupHandled) return;
                startupHandled = true;
                if (preferences.FirstLaunch)
                {
                    // Record the default now so closing without answering does not repeat the question.
                    SavePreferences(true, false);
                    Find<Border>("UpdateQuestion").Visibility = Visibility.Visible;
                    return;
                }
                if (!preferences.Check) return;
            }
            if (checking || busy) return;
            checking = true;
            RefreshUpdateActions();
            try
            {
                Find<TextBlock>("UpdateStatus").Text = "Checking for updates…";
                if (manual) UpdateNotice("Checking for updates…", false);
                var latest = await Task.Run(() => Updates.Latest());
                if (!Window.IsVisible || !Updates.Enabled) return;
                available = latest > Updates.Current ? latest : null;
                if (downloaded != null && downloaded.Version != latest) downloaded = null;
                if (available != null && preferences.Download && CanUpdate && downloaded == null)
                {
                    UpdateNotice("Downloading PrintRx v" + latest.ToString(3) + "…", false);
                    try { downloaded = await Task.Run(() => Updates.Download(latest)); }
                    catch (Exception)
                    {
                        if (Window.IsVisible && CanUpdate) UpdateNotice("Download failed. Choose Update and restart to retry.", true);
                        return;
                    }
                    if (!Window.IsVisible || !Updates.Enabled) return;
                }
                ShowRelease(latest, manual);
            }
            catch (Exception)
            {
                string message = "Could not check for updates. Check your connection and try again.";
                Find<TextBlock>("UpdateStatus").Text = message;
                if (manual) UpdateNotice(message, false);
            }
            finally { checking = false; RefreshUpdateActions(); }
        }

        internal void ShowRelease(Version latest, bool manual)
        {
            if (latest <= Updates.Current)
            {
                Find<TextBlock>("UpdateStatus").Text = "PrintRx is up to date.";
                if (manual) UpdateNotice("PrintRx is up to date.", false);
                return;
            }
            available = latest;
            bool install = CanUpdate;
            bool ready = install && downloaded != null && downloaded.Version == latest;
            string message = "PrintRx v" + latest.ToString(3) + (ready ? " is ready to install." : " is available.");
            UpdateNotice(install ? message : message + " Ask IT to update this copy.", install);
        }

        async Task InstallUpdate()
        {
            if (available == null || busy || checking || !CanUpdate) return;
            if (comparison != null && comparison.IsBusy) { UpdateNotice("Finish the case comparison first.", true); return; }
            if (MessageBox.Show(Window, "Restart PrintRx to install v" + available.ToString(3) +
                "? Save any test results or comparisons you need before continuing. Saved cases stay on this PC.",
                "Update PrintRx", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
            busy = true;
            UpdateControls();
            Find<TabControl>("TechTabs").IsEnabled = false;
            Button("DismissUpdate").IsEnabled = false;
            UpdateNotice(downloaded == null ? "Downloading and verifying PrintRx…" : "Verifying PrintRx…", false);
            try
            {
                await Task.Run(() => Updates.Install(available, downloaded));
                busy = false;
                Window.Close();
            }
            catch (Exception ex)
            {
                downloaded = null;
                busy = false;
                UpdateControls();
                Button("DismissUpdate").IsEnabled = true;
                Find<TabControl>("TechTabs").IsEnabled = true;
                UpdateNotice(ex is InvalidDataException ? ex.Message : "Update failed. Try again or ask IT for help.", true);
            }
        }
    }
}
