using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Xml;
using Microsoft.Win32;

namespace Printenician
{
    internal sealed class ComparisonPanel
    {
        readonly Window window;
        readonly List<SavedCase> imported = new List<SavedCase>();
        readonly ObservableCollection<SavedCase> cases = new ObservableCollection<SavedCase>();
        readonly string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "PrintDr", "Incidents");
        readonly ComboBox left, right, before, after;
        readonly Button compare;
        readonly TextBlock status;
        readonly DataGrid grid;
        readonly StackPanel body;
        bool loading;
        CaseComparison displayed;
        internal bool IsBusy { get { return loading; } }

        internal ComparisonPanel(Window window)
        {
            this.window = window;
            left = Find<ComboBox>("BaselineCase"); right = Find<ComboBox>("IncidentCase");
            before = Find<ComboBox>("BaselineCapture"); after = Find<ComboBox>("IncidentCapture");
            compare = Find<Button>("Compare"); grid = Find<DataGrid>("CompareRows");
            status = Find<TextBlock>("CompareStatus"); body = Find<StackPanel>("CompareBody");
            left.ItemsSource = right.ItemsSource = cases;
            left.SelectionChanged += delegate { SelectCaptures(left, before); };
            right.SelectionChanged += delegate { SelectCaptures(right, after); };
            before.SelectionChanged += delegate { Clear(); };
            after.SelectionChanged += delegate { Clear(); };
            Find<Button>("OpenBaseline").Click += async delegate { await Browse(left); };
            Find<Button>("OpenIncident").Click += async delegate { await Browse(right); };
            compare.Click += async delegate { await Compare(); };
            Find<Button>("ClearComparison").Click += delegate {
                left.SelectedIndex = right.SelectedIndex = -1;
                Clear();
                status.Text = "Comparison cleared. Choose two cases to compare.";
                left.Focus();
            };
            Find<Button>("ExportComparison").Click += delegate { Export(); };
            var panel = Find<TabItem>("Comparison");
            var tabs = Find<TabControl>("TechTabs");
            tabs.SelectionChanged += async delegate(object sender, SelectionChangedEventArgs args) {
                if (args.OriginalSource == tabs && panel.IsSelected && left.SelectedItem == null && right.SelectedItem == null)
                    await Refresh();
            };
            Find<Button>("RefreshCases").Click += async delegate { await Refresh(); };
        }

        T Find<T>(string name) where T : FrameworkElement { return (T)window.FindName(name); }

        void Clear()
        {
            displayed = null;
            Find<Button>("ExportComparison").IsEnabled = false;
            Find<Button>("ClearComparison").IsEnabled = left.SelectedItem != null || right.SelectedItem != null;
            grid.ItemsSource = null;
            grid.Visibility = Visibility.Collapsed;
            status.Text = "";
            compare.IsEnabled = before.SelectedItem != null && after.SelectedItem != null;
        }

        void SelectCaptures(ComboBox source, ComboBox captures)
        {
            var selected = source.SelectedItem as SavedCase;
            captures.ItemsSource = selected == null ? null : selected.Captures;
            captures.SelectedIndex = captures.Items.Count - 1;
            Clear();
        }

        async Task Run(string message, Func<Task> work)
        {
            if (loading) return;
            loading = true;
            body.IsEnabled = false;
            status.Text = message;
            try { await work(); }
            catch (Exception ex) { Clear(); status.Text = ex.GetBaseException().Message; }
            finally { body.IsEnabled = true; loading = false; }
        }

        async Task Refresh()
        {
            await Run("Looking for saved cases…", async delegate
            {
                int skipped = 0;
                var local = await Task.Run(delegate {
                    var found = new List<SavedCase>();
                    if (Directory.Exists(root))
                        foreach (var dir in Directory.EnumerateDirectories(root))
                        {
                            try { found.Add(new SavedCase(Path.Combine(dir, "case.json"))); }
                            catch (IOException) { ++skipped; }
                            catch (InvalidDataException) { ++skipped; }
                            catch (UnauthorizedAccessException) { ++skipped; }
                            catch (XmlException) { ++skipped; }
                        }
                    return found.OrderByDescending(c => c.SavedAt).ToList();
                });
                // Preserve imported cases and selections. Reopening picks up newly saved captures.
                var oldLeft = left.SelectedItem as SavedCase; var oldRight = right.SelectedItem as SavedCase;
                string oldBefore = before.SelectedItem as string, oldAfter = after.SelectedItem as string;
                cases.Clear();
                foreach (var c in local.Concat(imported.Where(saved => !local.Any(c => SameFile(c, saved))))) cases.Add(c);
                left.SelectedItem = cases.FirstOrDefault(c => SameFile(c, oldLeft));
                right.SelectedItem = cases.FirstOrDefault(c => SameFile(c, oldRight));
                if (oldBefore != null && before.Items.Contains(oldBefore)) before.SelectedItem = oldBefore;
                if (oldAfter != null && after.Items.Contains(oldAfter)) after.SelectedItem = oldAfter;
                status.Text = cases.Count == 0 ? "Browse for an exported ZIP or a saved case.json." : "Choose a baseline and a post-incident case.";
                if (skipped > 0) status.Text += " Unreadable local cases: " + skipped + ".";
            });
        }

        static bool SameFile(SavedCase first, SavedCase second)
        {
            return second != null && string.Equals(first.SourcePath, second.SourcePath, StringComparison.OrdinalIgnoreCase);
        }

        async Task Browse(ComboBox target)
        {
            var dialog = new OpenFileDialog { Title = target == left ? "Open baseline case" : "Open post-incident case",
                Filter = "Printenician case (case.json or ZIP)|case.json;*.zip", CheckFileExists = true };
            if (Directory.Exists(root)) dialog.InitialDirectory = root;
            if (dialog.ShowDialog(window) != true) return;
            string file = dialog.FileName;
            await Run("Opening saved case…", async delegate {
                var opened = await Task.Run(() => new SavedCase(file));
                // Keep distinct copies selectable. The comparison checks the embedded case ID.
                imported.RemoveAll(c => SameFile(c, opened));
                imported.Add(opened);
                var existing = cases.FirstOrDefault(c => SameFile(c, opened));
                if (existing != null) cases[cases.IndexOf(existing)] = opened;
                else cases.Add(opened);
                target.SelectedItem = opened;
            });
        }

        void Export()
        {
            if (displayed == null) return;
            var dialog = new SaveFileDialog { Title = "Export comparison results", Filter = "Comparison report (*.json)|*.json",
                FileName = "Printenician-comparison.json", DefaultExt = ".json" };
            if (dialog.ShowDialog(window) != true) return;
            try { displayed.Export(dialog.FileName); status.Text = "Comparison exported to " + dialog.FileName + Environment.NewLine + displayed.CaptureTimes; }
            catch (Exception ex) { status.Text = ex.GetBaseException().Message; }
        }

        async Task Compare()
        {
            var baseline = (SavedCase)left.SelectedItem; var incident = (SavedCase)right.SelectedItem;
            string a = (string)before.SelectedItem, b = (string)after.SelectedItem;
            await Run("Comparing captures…", async delegate {
                var result = await Task.Run(() => CaseComparison.Compare(baseline, a, incident, b));
                displayed = result;
                Find<Button>("ExportComparison").IsEnabled = true;
                var rows = result.Rows;
                grid.ItemsSource = rows;
                grid.Visibility = Visibility.Visible;
                int changes = rows.Count(r => r.Result == "Changed"), incomplete = rows.Count(r => r.Result == "Incomplete");
                status.Text = changes + " changed · " + incomplete + " incomplete · " + (rows.Length - changes - incomplete) + " same";
                if (rows.Any(r => r.Field == "Queue key" && r.Result == "Changed"))
                    status.Text += ". These captures identify different queues.";
                status.Text += Environment.NewLine + result.CaptureTimes;
                grid.BringIntoView();
            });
        }
    }
}
