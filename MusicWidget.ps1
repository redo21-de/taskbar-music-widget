# Keep this file plain ASCII: Windows PowerShell 5.1 misreads other characters.
trap {
    Add-Type -AssemblyName System.Windows.Forms
    [void][System.Windows.Forms.MessageBox]::Show("$_", 'Music widget failed')
    exit 1
}
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms, System.Drawing, System.Runtime.WindowsRuntime, UIAutomationClient, UIAutomationTypes, WindowsBase

$refs = 'System.Windows.Forms', 'System.Drawing'
# UI Automation needs full paths to compile against
$refs += [System.Windows.Automation.AutomationElement].Assembly.Location
$refs += [System.Windows.Automation.ControlType].Assembly.Location
$refs += [System.Windows.Rect].Assembly.Location

Add-Type -ReferencedAssemblies $refs -TypeDefinition @"
using System;
using System.IO;
using System.Text;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Diagnostics;
using System.Threading;
using System.Windows.Forms;
using System.Windows.Automation;
using System.Runtime.InteropServices;

public class MusicCard : Form {
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] struct PT { public int X, Y; public PT(int x, int y) { X = x; Y = y; } }
    [StructLayout(LayoutKind.Sequential)] struct SZ { public int W, H; public SZ(int w, int h) { W = w; H = h; } }
    [StructLayout(LayoutKind.Sequential, Pack = 1)] struct BLEND { public byte Op, Flags, Alpha, Format; }

    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    [DllImport("user32.dll")] static extern IntPtr FindWindow(string c, string n);
    [DllImport("user32.dll")] static extern IntPtr FindWindowEx(IntPtr p, IntPtr a, string c, string n);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern int GetClassName(IntPtr h, StringBuilder s, int max);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int max);
    [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr h);
    [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr h, IntPtr dc);
    [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr dc, IntPtr o);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr o);
    [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr dc);
    [DllImport("user32.dll")] static extern bool UpdateLayeredWindow(IntPtr h, IntPtr screen, ref PT pos, ref SZ size, IntPtr src, ref PT srcPos, int key, ref BLEND blend, int flags);

    // Buttons, also used as hit-test results
    const int NONE = -1, LIKE = 0, PREV = 1, PLAY = 2, NEXT = 3, SHUFFLE = 4, SEEK = 5;

    public event Action<string, double> Command;
    public bool Wanted;

    string title = "", artist = "";
    double position, length;
    bool playing, liked;
    float scale = 1, amp = 0, phase = 0, scroll = 0;
    Stopwatch sinceTimeline = Stopwatch.StartNew(), sinceSeek = new Stopwatch(), frame = Stopwatch.StartNew();
    Image art; Bitmap backdrop;
    System.Windows.Forms.Timer anim = new System.Windows.Forms.Timer();
    int hover = NONE, down = NONE, flash = NONE, ticks = 0;
    Stopwatch flashTime = new Stopwatch();
    double dragFraction = -1;
    Point location, grab; bool moving, moved, onRight, placed, hidden;
    int offset; // distance from the taskbar's left edge after dragging
    string settings = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "MusicWidgetTaskbar.txt");

    // Never steal focus, stay out of Alt+Tab, stay on top, per-pixel transparency
    protected override CreateParams CreateParams {
        get { CreateParams p = base.CreateParams; p.ExStyle |= 0x08000000 | 0x80 | 0x8 | 0x80000; return p; }
    }
    protected override bool ShowWithoutActivation { get { return true; } }

    public MusicCard() {
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        LoadSettings();

        ContextMenuStrip menu = new ContextMenuStrip();
        menu.Items.Add("Move left / right", null, delegate { onRight = !moved && !onRight; moved = false; placed = false; SaveSettings(); });
        menu.Items.Add("Exit", null, delegate { Close(); });
        ContextMenuStrip = menu;

        anim.Interval = 33;
        anim.Tick += delegate { Step(); };
    }

    protected override void OnShown(EventArgs e) { base.OnShown(e); anim.Start(); }

    void LoadSettings() {
        try {
            string[] p = File.ReadAllText(settings).Split(',');
            onRight = p[0] == "1"; moved = p[1] == "1"; offset = int.Parse(p[2]);
        } catch { }
    }
    void SaveSettings() {
        try { File.WriteAllText(settings, (onRight ? "1," : "0,") + (moved ? "1," : "0,") + offset); } catch { }
    }

    // ---------- data from PowerShell ----------
    public void SetTrack(string t, string a) {
        t = t ?? ""; a = a ?? "";
        if (t == title && a == artist) return;
        title = t; artist = a; scroll = 0; liked = false;
        sinceSeek.Reset();
        RunPlayer(null);
    }
    public void SetTimeline(double pos, double len, bool isPlaying) {
        playing = isPlaying;
        // Right after a seek the app still reports the old position for a moment
        if (sinceSeek.IsRunning && sinceSeek.ElapsedMilliseconds < 1500) return;
        position = pos; length = len; sinceTimeline.Restart();
    }
    public void SetArt(Image img) {
        if (art != null) art.Dispose();
        art = img; backdrop = null;
    }

    double Now() {
        double p = position + (playing ? sinceTimeline.Elapsed.TotalSeconds : 0);
        return Math.Max(0, Math.Min(length, p));
    }

    public static void Key(byte key) {
        keybd_event(key, 0, 1, UIntPtr.Zero);
        keybd_event(key, 0, 3, UIntPtr.Zero);
    }

    // ---------- like and shuffle: press YT Music's own buttons ----------
    static IntPtr PlayerWindow() {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            StringBuilder s = new StringBuilder(512);
            if (IsWindowVisible(h)) GetWindowText(h, s, 512);
            if (s.ToString().Contains("YouTube Music")) found = h;
            return found == IntPtr.Zero;
        }, IntPtr.Zero);
        return found;
    }
    public static bool HasPlayer() { return PlayerWindow() != IntPtr.Zero; }

    // press = button to click, or null to only read the Like state
    void RunPlayer(string press) {
        Thread t = new Thread(delegate() {
            try {
                IntPtr h = PlayerWindow();
                if (h == IntPtr.Zero) return;
                if (press == null) Thread.Sleep(800);
                AutomationElement root = AutomationElement.FromHandle(h);
                if (press != null) {
                    AutomationElement b = FindButton(root, press);
                    if (b == null) return;
                    object pattern;
                    if (b.TryGetCurrentPattern(TogglePattern.Pattern, out pattern)) ((TogglePattern)pattern).Toggle();
                    else if (b.TryGetCurrentPattern(InvokePattern.Pattern, out pattern)) ((InvokePattern)pattern).Invoke();
                    Thread.Sleep(300);
                }
                AutomationElement like = FindButton(root, "Like");
                object state;
                if (like != null && like.TryGetCurrentPattern(TogglePattern.Pattern, out state))
                    liked = ((TogglePattern)state).Current.ToggleState == ToggleState.On;
            } catch { }
        });
        t.IsBackground = true;
        t.Start();
    }
    // Song lists have Like buttons too, so take the lowest one: the player bar
    static AutomationElement FindButton(AutomationElement root, string name) {
        AutomationElement best = null; double bottom = double.MinValue;
        Condition c = new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button);
        foreach (AutomationElement e in root.FindAll(TreeScope.Descendants, c)) {
            if (!string.Equals(e.Current.Name, name, StringComparison.OrdinalIgnoreCase)) continue;
            System.Windows.Rect r = e.Current.BoundingRectangle;
            double y = r.IsEmpty ? -1 : r.Bottom;
            if (best == null || y >= bottom) { best = e; bottom = y; }
        }
        return best;
    }

    // ---------- layout, in units of 1/48 of the taskbar height ----------
    const float CardW = 370, CardH = 48;
    RectangleF SeekLine { get { return new RectangleF(44, 34, 122, 3); } }
    RectangleF Hit(int id) { return new RectangleF(204 + id * 32, 9, 30, 30); }
    int HitTest(PointF p) {
        for (int i = LIKE; i <= SHUFFLE; i++) if (Hit(i).Contains(p)) return i;
        RectangleF s = SeekLine;
        if (length > 0 && new RectangleF(s.X - 6, s.Y - 9, s.Width + 12, s.Height + 18).Contains(p)) return SEEK;
        return NONE;
    }

    // ---------- mouse ----------
    PointF Logical(MouseEventArgs e) { return new PointF(e.X / scale, e.Y / scale); }
    double Fraction(MouseEventArgs e) {
        RectangleF s = SeekLine;
        return Math.Max(0, Math.Min(1, (e.X / scale - s.X) / s.Width));
    }
    protected override void OnMouseDown(MouseEventArgs e) {
        if (e.Button != MouseButtons.Left) return;
        down = HitTest(Logical(e));
        if (down == SEEK) dragFraction = Fraction(e);
        if (down == NONE) { moving = true; grab = e.Location; }
    }
    protected override void OnMouseMove(MouseEventArgs e) {
        hover = HitTest(Logical(e));
        Cursor = hover == NONE ? Cursors.Default : Cursors.Hand;
        if (moving && (Math.Abs(e.X - grab.X) > 2 || moved)) {
            RECT t; GetWindowRect(FindWindow("Shell_TrayWnd", null), out t);
            offset = Math.Max(0, Math.Min(t.R - t.L - Width, Cursor.Position.X - grab.X - t.L));
            location.X = t.L + offset;
            moved = true;
        }
        if (down == SEEK) dragFraction = Fraction(e);
    }
    protected override void OnMouseLeave(EventArgs e) { hover = NONE; }
    protected override void OnMouseUp(MouseEventArgs e) {
        base.OnMouseUp(e);
        if (e.Button != MouseButtons.Left) return;
        int was = down; down = NONE;
        if (moving) { moving = false; SaveSettings(); return; }
        if (was == SEEK) {
            position = dragFraction * length; sinceTimeline.Restart(); sinceSeek.Restart();
            dragFraction = -1;
            Send("seek", position);
            return;
        }
        if (was == NONE || HitTest(Logical(e)) != was) return;
        flash = was; flashTime.Restart();
        if (was == PREV) Send("prev", 0);
        if (was == PLAY) {
            position = Now(); sinceTimeline.Restart(); playing = !playing;
            Send("play", 0);
        }
        if (was == NEXT) Send("next", 0);
        if (was == LIKE) RunPlayer("Like");
        if (was == SHUFFLE) RunPlayer("Shuffle");
    }
    void Send(string name, double value) { if (Command != null) Command(name, value); }

    // ---------- animation and window ----------
    void Step() {
        float dt = (float)Math.Min(0.1, frame.Elapsed.TotalSeconds); frame.Restart();
        phase += playing ? dt * 4 : 0;
        amp += ((playing ? 1 : 0) - amp) * Math.Min(1, dt * 6);
        scroll += dt * 30;
        if (ticks++ % 3 == 0 || !placed) {
            bool hide = !Wanted || FullScreenInFront();
            if (hide && !hidden) SetWindowPos(Handle, IntPtr.Zero, 0, 0, 0, 0, 0x0080 | 0x0013);
            if (!hide) SetWindowPos(Handle, new IntPtr(-1), 0, 0, 0, 0, 0x0040 | 0x0013);
            hidden = hide;
            Place();
        }
        if (hidden) return;
        using (Bitmap b = Render()) Push(b);
    }
    bool FullScreenInFront() {
        IntPtr fg = GetForegroundWindow();
        StringBuilder cls = new StringBuilder(64); GetClassName(fg, cls, 64);
        string c = cls.ToString();
        if (c == "Progman" || c == "WorkerW" || c == "Shell_TrayWnd" || fg == Handle) return false;
        RECT f; GetWindowRect(fg, out f);
        Rectangle s = Screen.PrimaryScreen.Bounds;
        return f.L <= s.Left && f.T <= s.Top && f.R >= s.Right && f.B >= s.Bottom;
    }
    void Place() {
        IntPtr bar = FindWindow("Shell_TrayWnd", null);
        RECT t; GetWindowRect(bar, out t);
        scale = (t.B - t.T) / 48f;
        int w = (int)(CardW * scale), h = (int)(CardH * scale);
        if (Width != w || Height != h) Size = new Size(w, h);
        int x = t.L + offset;
        if (!moved) {
            x = t.L;
            if (onRight) {
                RECT n;
                IntPtr tray = FindWindowEx(bar, IntPtr.Zero, "TrayNotifyWnd", null);
                x = tray != IntPtr.Zero && GetWindowRect(tray, out n) ? n.L - w : t.R - w - h * 6;
            }
        }
        location = new Point(Math.Max(t.L, Math.Min(t.R - w, x)), t.T);
        placed = true;
    }
    void Push(Bitmap b) {
        IntPtr screen = GetDC(IntPtr.Zero), mem = CreateCompatibleDC(screen);
        IntPtr hbmp = b.GetHbitmap(Color.FromArgb(0)), old = SelectObject(mem, hbmp);
        PT pos = new PT(location.X, location.Y), zero = new PT(0, 0);
        SZ size = new SZ(b.Width, b.Height);
        BLEND blend = new BLEND(); blend.Alpha = 255; blend.Format = 1;
        UpdateLayeredWindow(Handle, screen, ref pos, ref size, mem, ref zero, 0, ref blend, 2);
        SelectObject(mem, old); DeleteObject(hbmp); DeleteDC(mem); ReleaseDC(IntPtr.Zero, screen);
    }

    // ---------- drawing ----------
    static GraphicsPath Round(RectangleF r, float radius) {
        float d = radius * 2;
        GraphicsPath p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
    Bitmap MakeBackdrop(int w, int h) {
        Bitmap b = new Bitmap(w, h, PixelFormat.Format32bppPArgb);
        using (Graphics g = Graphics.FromImage(b)) {
            g.Clear(Color.FromArgb(38, 36, 34));
            if (art != null) {
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                float k = Math.Max((float)w / art.Width, (float)h / art.Height);
                g.DrawImage(art, (w - art.Width * k) / 2, (h - art.Height * k) / 2, art.Width * k, art.Height * k);
            }
            using (LinearGradientBrush shade = new LinearGradientBrush(new Rectangle(0, 0, w, h),
                    Color.FromArgb(125, 0, 0, 0), Color.FromArgb(185, 0, 0, 0), 90f))
                g.FillRectangle(shade, 0, 0, w, h);
        }
        return b;
    }

    public Bitmap Render() {
        int w = (int)(CardW * scale), h = (int)(CardH * scale);
        if (backdrop == null || backdrop.Width != w || backdrop.Height != h) backdrop = MakeBackdrop(w, h);
        Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppPArgb);
        using (Graphics g = Graphics.FromImage(bmp)) {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            using (TextureBrush tex = new TextureBrush(backdrop))
            using (GraphicsPath card = Round(new RectangleF(0, 0, w - 1, h - 1), 10 * scale))
                g.FillPath(tex, card);
            g.ScaleTransform(scale, scale);
            DrawText(g);
            DrawSeek(g);
            DrawButtons(g);
        }
        return bmp;
    }

    void DrawText(Graphics g) {
        using (Font font = new Font("Segoe UI", 13, FontStyle.Bold, GraphicsUnit.Pixel)) {
            string line = title.Length == 0 ? "Nothing playing"
                        : (artist.Length == 0 ? title : title + "  \u2022  " + artist);
            float width = g.MeasureString(line, font).Width;
            GraphicsState state = g.Save();
            g.SetClip(new RectangleF(10, 5, 186, 20));
            if (width <= 186) g.DrawString(line, font, Brushes.White, 10, 6);
            else {
                float loop = width + 40;
                float x = 10 - Math.Max(0, scroll % (loop + 45) - 45); // pause, then slide
                g.DrawString(line, font, Brushes.White, x, 6);
                g.DrawString(line, font, Brushes.White, x + loop, 6);
            }
            g.Restore(state);
        }
    }

    void DrawSeek(Graphics g) {
        RectangleF s = SeekLine;
        double f = dragFraction >= 0 ? dragFraction : (length > 0 ? Now() / length : 0);
        float x = s.X + (float)(s.Width * f), mid = s.Y + s.Height / 2;
        Color red = Color.FromArgb(237, 65, 72);

        // Decorative waves over the played part: they flatten when paused
        if (x - s.X > 8) {
            Color[] colors = { Color.FromArgb(130, 20, 10, 15), Color.FromArgb(150, 255, 140, 150), Color.FromArgb(215, red) };
            for (int k = 0; k < 3; k++) {
                int n = 48;
                PointF[] pts = new PointF[n + 2];
                for (int i = 0; i <= n; i++) {
                    float u = (float)i / n, px = s.X + (x - s.X) * u;
                    double wave = 0.55 + 0.45 * Math.Sin((px - s.X) / (13.0 + k * 5) - phase * (1 + k * 0.35) + k * 2.1);
                    double envelope = Math.Sin(Math.PI * u);
                    pts[i] = new PointF(px, mid - (float)(amp * envelope * wave * (8 - k)));
                }
                pts[n + 1] = new PointF(x, mid);
                pts[0] = new PointF(s.X, mid);
                using (SolidBrush b = new SolidBrush(colors[k])) g.FillPolygon(b, pts);
            }
        }

        float gap = 6;
        using (SolidBrush rest = new SolidBrush(Color.FromArgb(120, 255, 255, 255)))
        using (SolidBrush done = new SolidBrush(red)) {
            if (s.Right - x - gap > s.Height)
                using (GraphicsPath p = Round(new RectangleF(x + gap, s.Y, s.Right - x - gap, s.Height), s.Height / 2)) g.FillPath(rest, p);
            using (GraphicsPath p = Round(new RectangleF(s.X, s.Y, Math.Max(s.Height, x - s.X), s.Height), s.Height / 2)) g.FillPath(done, p);
            float r = down == SEEK || hover == SEEK ? 6 : 5;
            using (SolidBrush glow = new SolidBrush(Color.FromArgb(70, red))) g.FillEllipse(glow, x - r - 4, mid - r - 4, (r + 4) * 2, (r + 4) * 2);
            g.FillEllipse(Brushes.White, x - r, mid - r, r * 2, r * 2);
            g.FillEllipse(done, x - r + 2, mid - r + 2, r * 2 - 4, r * 2 - 4);
        }

        using (Font time = new Font("Segoe UI", 9, FontStyle.Regular, GraphicsUnit.Pixel))
        using (SolidBrush grey = new SolidBrush(Color.FromArgb(190, 255, 255, 255))) {
            g.DrawString(Clock(length > 0 ? f * length : 0), time, grey, 9, 29);
            g.DrawString(Clock(length), time, grey, 171, 29);
        }
    }
    static string Clock(double seconds) {
        int t = (int)Math.Max(0, seconds);
        return t >= 3600 ? (t / 3600) + ":" + (t / 60 % 60).ToString("00") + ":" + (t % 60).ToString("00")
                         : (t / 60).ToString("00") + ":" + (t % 60).ToString("00");
    }

    void DrawButtons(Graphics g) {
        for (int i = LIKE; i <= SHUFFLE; i++) {
            RectangleF r = Hit(i);
            bool pressed = down == i || (flash == i && flashTime.ElapsedMilliseconds < 180);
            bool round = i >= PREV && i <= NEXT;
            int alpha = pressed ? 100 : (hover == i ? 65 : (round ? 32 : 0));
            if (alpha > 0) using (SolidBrush b = new SolidBrush(Color.FromArgb(alpha, 255, 255, 255))) g.FillEllipse(b, r);
            float x = r.X + r.Width / 2, y = r.Y + r.Height / 2;
            GraphicsState icon = g.Save();
            g.TranslateTransform(x, y); g.ScaleTransform(0.75f, 0.75f); g.TranslateTransform(-x, -y);
            if (i == PLAY) {
                if (playing) { g.FillRectangle(Brushes.White, x - 7, y - 8, 5, 16); g.FillRectangle(Brushes.White, x + 2, y - 8, 5, 16); }
                else g.FillPolygon(Brushes.White, new PointF[] { new PointF(x - 5, y - 9), new PointF(x + 9, y), new PointF(x - 5, y + 9) });
            }
            if (i == PREV || i == NEXT) {
                float d = i == NEXT ? 1 : -1;
                g.FillPolygon(Brushes.White, new PointF[] { new PointF(x - 7 * d, y - 8), new PointF(x + 4 * d, y), new PointF(x - 7 * d, y + 8) });
                g.FillRectangle(Brushes.White, i == NEXT ? x + 4 : x - 7, y - 8, 3, 16);
            }
            if (i == LIKE) DrawThumb(g, x, y);
            if (i == SHUFFLE) DrawShuffle(g, x, y);
            g.Restore(icon);
        }
    }
    // Outline thumbs-up; filled once YT Music says the song is liked
    void DrawThumb(Graphics g, float x, float y) {
        using (GraphicsPath p = new GraphicsPath())
        using (Pen pen = new Pen(Color.White, 2)) {
            pen.LineJoin = LineJoin.Round;
            p.AddPolygon(new PointF[] { new PointF(x - 4, y - 1), new PointF(x, y - 10), new PointF(x + 3, y - 9), new PointF(x + 2, y - 2),
                new PointF(x + 10, y - 2), new PointF(x + 10, y + 2), new PointF(x + 7, y + 9), new PointF(x - 4, y + 9) });
            if (liked) g.FillPath(Brushes.White, p);
            g.DrawPath(pen, p);
            g.DrawRectangle(pen, x - 10, y - 1, 3, 10);
        }
    }
    void DrawShuffle(Graphics g, float x, float y) {
        using (Pen pen = new Pen(Color.White, 2)) {
            pen.LineJoin = LineJoin.Round;
            g.DrawLines(pen, new PointF[] { new PointF(x - 10, y - 6), new PointF(x - 5, y - 6), new PointF(x + 4, y + 6), new PointF(x + 9, y + 6) });
            g.DrawLines(pen, new PointF[] { new PointF(x - 10, y + 6), new PointF(x - 5, y + 6), new PointF(x + 4, y - 6), new PointF(x + 9, y - 6) });
            g.DrawLines(pen, new PointF[] { new PointF(x + 6, y - 9), new PointF(x + 10, y - 6), new PointF(x + 6, y - 3) });
            g.DrawLines(pen, new PointF[] { new PointF(x + 6, y + 3), new PointF(x + 10, y + 6), new PointF(x + 6, y + 9) });
        }
    }
}
"@

[void][MusicCard]::SetProcessDPIAware()

# Only one copy at a time (same name as the old widget, so they never overlap)
$first = $false
$mutex = New-Object System.Threading.Mutex($true, 'MusicWidgetSingle', [ref]$first)
if (-not $first) {
    [void][System.Windows.Forms.MessageBox]::Show('A music widget is already running. Right-click it, choose Exit, then start this one.', 'Music widget')
    exit
}

# Windows media session API: cover art, title, play state, seeking
$null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType=WindowsRuntime]
$null = [Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType=WindowsRuntime]
$asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1

function Await($op, [type]$type) {
    $task = $asTask.MakeGenericMethod($type).Invoke($null, @($op))
    if (-not $task.Wait(2000)) { throw 'timeout' }
    $task.Result
}

$manager = Await ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])

# Prefer YT Music; otherwise use whatever Windows says is current
function Get-Session {
    $yt = $manager.GetSessions() | Where-Object { $_.SourceAppUserModelId -match 'youtube|ytmusic|cinhimbnk' } | Select-Object -First 1
    if ($yt) { $yt } else { $manager.GetCurrentSession() }
}

function New-Art($thumb) {
    $ras = Await ($thumb.OpenReadAsync()) ([Windows.Storage.Streams.IRandomAccessStreamWithContentType])
    $method = [System.IO.WindowsRuntimeStreamExtensions].GetMethod('AsStreamForRead', [type[]]@([Windows.Storage.Streams.IInputStream]))
    $stream = $method.Invoke($null, @($ras))
    $src = [System.Drawing.Image]::FromStream($stream)
    $copy = New-Object System.Drawing.Bitmap $src
    $src.Dispose(); $stream.Dispose()
    $copy
}

$form = New-Object MusicCard
$script:song = ''
$script:retries = 0

function Update-Card {
    try {
        $form.Wanted = [MusicCard]::HasPlayer()
        $session = Get-Session
        if (-not $session) {
            $form.SetArt($null); $form.SetTrack('', ''); $form.SetTimeline(0, 0, $false); $script:song = ''
            return
        }
        $playing = "$($session.GetPlaybackInfo().PlaybackStatus)" -eq 'Playing'
        $t = $session.GetTimelineProperties()
        $length = ($t.EndTime - $t.StartTime).TotalSeconds
        $position = ($t.Position - $t.StartTime).TotalSeconds
        # Apps report position only now and then, so count forward while playing
        if ($playing -and $length -gt 0) { $position += ([DateTimeOffset]::Now - $t.LastUpdatedTime).TotalSeconds }
        $info = Await ($session.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
        $form.SetTrack($info.Title, $info.Artist)
        $form.SetTimeline($position, $length, $playing)
        $key = "$($info.Title)|$($info.Artist)"
        # The cover can arrive after the title, so reload it a few times
        if ($key -ne $script:song) { $script:song = $key; $script:retries = 4 }
        if ($script:retries -gt 0) {
            $script:retries--
            if ($info.Thumbnail) { $form.SetArt((New-Art $info.Thumbnail)) }
            else { $form.SetArt($null) }
        }
    } catch { Write-Host $_ }
}

$form.add_Command({
    param($name, $value)
    try {
        $session = Get-Session
        if (-not $session) {
            $keys = @{ prev = 0xB1; play = 0xB3; next = 0xB0 }
            if ($keys[$name]) { [MusicCard]::Key([byte]$keys[$name]) }
            return
        }
        if ($name -eq 'prev') { $null = $session.TrySkipPreviousAsync() }
        elseif ($name -eq 'play') { $null = $session.TryTogglePlayPauseAsync() }
        elseif ($name -eq 'next') { $null = $session.TrySkipNextAsync() }
        elseif ($name -eq 'seek') {
            $start = $session.GetTimelineProperties().StartTime
            $ticks = [long]($start.Ticks + [TimeSpan]::FromSeconds($value).Ticks)
            $null = $session.TryChangePlaybackPositionAsync($ticks)
        }
    } catch { Write-Host $_ }
})

$poll = New-Object System.Windows.Forms.Timer
$poll.Interval = 1000
$poll.add_Tick({ Update-Card })
$poll.Start()

$ErrorActionPreference = 'Continue'
[System.Windows.Forms.Application]::Run($form)
