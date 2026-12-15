using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using Microsoft.Win32;

namespace PrintRx
{
    // Windows prompts for one plugin request. The host abandons a tool call after its own timeout,
    // so every prompt closes itself at the request deadline or when the host cancels or disconnects.
    // A closed prompt always means that nothing was changed.
    internal sealed class ChatPrompts : IDisposable
    {
        delegate bool EnumWindowsProc(IntPtr window, IntPtr parameter);
        [DllImport("user32.dll")] static extern bool EnumThreadWindows(uint thread, EnumWindowsProc callback, IntPtr parameter);
        [DllImport("user32.dll")] static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder name, int size);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
        const uint WM_CLOSE = 0x0010;
        const int Open = 0, Expired = 1, Canceled = 2, Finished = 3;

        readonly System.Diagnostics.Stopwatch elapsed = System.Diagnostics.Stopwatch.StartNew();
        readonly Timer expiry;
        readonly CancellationTokenSource stop = new CancellationTokenSource();
        readonly HashSet<IntPtr> windows = new HashSet<IntPtr>();
        readonly object sync = new object();
        Timer closer;
        uint thread;
        volatile int state;

        internal ChatPrompts(TimeSpan budget)
        {
            Budget = budget;
            expiry = new Timer(delegate { Stop(Expired); }, null, budget, Timeout.InfiniteTimeSpan);
        }

        internal TimeSpan Budget { get; private set; }
        internal bool TimedOut { get { return state == Expired; } }
        internal CancellationToken Token { get { return stop.Token; } }
        internal TimeSpan Remaining
        {
            get { var left = Budget - elapsed.Elapsed; return left > TimeSpan.Zero ? left : TimeSpan.Zero; }
        }

        // Called on the request's STA thread before any prompt appears.
        internal void Bind() { thread = GetCurrentThreadId(); }

        internal void Cancel() { Stop(Canceled); }

        // Timer callbacks can race with Dispose, so stopping and disposing share one lock.
        void Stop(int reason)
        {
            lock (sync)
            {
                if (state != Open) return;
                state = reason;
                stop.Cancel();
                // A prompt can be opening while the request stops. Keep closing until the request ends.
                closer = new Timer(delegate { CloseWindows(); }, null, 0, 200);
            }
        }

        void CloseWindows()
        {
            if (thread == 0) return;
            IntPtr[] owned;
            lock (windows) { owned = new IntPtr[windows.Count]; windows.CopyTo(owned); }
            EnumThreadWindows(thread, delegate(IntPtr window, IntPtr parameter) {
                var name = new StringBuilder(64);
                GetClassName(window, name, name.Capacity);
                // #32770 is the Windows dialog class used by the open and save file dialogs.
                if (name.ToString() == "#32770" || Array.IndexOf(owned, window) >= 0) PostMessage(window, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
                return true;
            }, IntPtr.Zero);
        }

        internal void ThrowIfStopped()
        {
            if (Remaining == TimeSpan.Zero) Stop(Expired);
            if (state != Open) throw new OperationCanceledException();
        }

        void Track(Window window)
        {
            window.SourceInitialized += delegate {
                lock (windows) windows.Add(new WindowInteropHelper(window).Handle);
                if (state != Open) CloseWindows();
            };
        }

        // Ask a yes/no question. No, closing the window, or running out of time cancels the request.
        internal void Confirm(string message)
        {
            ThrowIfStopped();
            var text = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, MaxWidth = 440, Margin = new Thickness(0, 0, 0, 8) };
            var limit = new TextBlock { TextWrapping = TextWrapping.Wrap, MaxWidth = 440, Opacity = 0.8,
                Text = "If nobody answers within " + (int)Math.Ceiling(Remaining.TotalSeconds) + " seconds, PrintRx cancels this request and changes nothing." };
            var yes = new Button { Content = "_Yes", MinWidth = 88, Margin = new Thickness(0, 0, 8, 0) };
            var no = new Button { Content = "_No", MinWidth = 88, IsDefault = true, IsCancel = true };
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 12, 0, 0) };
            buttons.Children.Add(yes);
            buttons.Children.Add(no);
            var body = new StackPanel { Margin = new Thickness(16) };
            body.Children.Add(text);
            body.Children.Add(limit);
            body.Children.Add(buttons);
            var window = new Window { Title = "PrintRx · ChatGPT request", Content = body, SizeToContent = SizeToContent.WidthAndHeight,
                ResizeMode = ResizeMode.NoResize, Topmost = true, WindowStartupLocation = WindowStartupLocation.CenterScreen };
            yes.Click += delegate { window.DialogResult = true; };
            window.ContentRendered += delegate { window.Activate(); no.Focus(); };
            Track(window);
            bool? answer = window.ShowDialog();
            ThrowIfStopped();
            if (answer != true) throw new OperationCanceledException();
        }

        internal string OpenFile(string title, string filter)
        {
            return Pick(new OpenFileDialog { Title = title, Filter = filter, CheckFileExists = true });
        }

        internal string SaveFile(string title, string name, string filter)
        {
            return Pick(new SaveFileDialog { Title = title, FileName = name, Filter = filter });
        }

        string Pick(FileDialog dialog)
        {
            ThrowIfStopped();
            // A hidden topmost owner brings the dialog in front of the chat window.
            var owner = new Window { Width = 0, Height = 0, WindowStyle = WindowStyle.None, ShowInTaskbar = false, ShowActivated = true,
                Topmost = true, AllowsTransparency = true, Opacity = 0, WindowStartupLocation = WindowStartupLocation.CenterScreen };
            owner.Show();
            bool? picked;
            try { picked = dialog.ShowDialog(owner); }
            finally { owner.Close(); }
            ThrowIfStopped();
            if (picked != true) throw new OperationCanceledException();
            return dialog.FileName;
        }

        public void Dispose()
        {
            lock (sync)
            {
                if (state == Open) state = Finished;
                expiry.Dispose();
                if (closer != null) closer.Dispose();
                stop.Dispose();
            }
        }
    }
}
