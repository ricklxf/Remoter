using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace RemoterWinClient.UI;

/// <summary>
/// Shared native Windows 10/11 clean light-mode (white) palette and DWM titlebar helper.
/// </summary>
public static class DarkTheme
{
    /// <summary>Windows 应用深色模式开关（注册表 AppsUseLightTheme == 0），进程启动时读取一次。</summary>
    public static readonly bool IsDark = ReadAppsUseDarkTheme();

    private static bool ReadAppsUseDarkTheme()
    {
        try
        {
            using var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            return key?.GetValue("AppsUseLightTheme") is int v && v == 0;
        }
        catch
        {
            return false;
        }
    }

    private static Color Pick(Color light, Color dark) => IsDark ? dark : light;

    // Web global.css (:root / [data-theme="dark"]) tokens, following the Windows light/dark app setting.
    public static readonly Color WindowBg     = Pick(Color.FromArgb(230, 230, 232), Color.FromArgb(15, 15, 26));   // --bg      #E6E6E8 / #0F0F1A
    public static readonly Color SurfaceBg    = Pick(Color.FromArgb(250, 250, 250), Color.FromArgb(26, 26, 46));   // --bg2     #FAFAFA / #1A1A2E
    public static readonly Color InputBg      = Pick(Color.FromArgb(238, 238, 239), Color.FromArgb(22, 33, 62));   // --ov-input-bg #EEEEEF / #16213E
    public static readonly Color HoverBg      = Pick(Color.FromArgb(225, 225, 226), Color.FromArgb(22, 33, 62));   // hover     #E1E1E2 / #16213E
    public static readonly Color BorderColor  = Pick(Color.FromArgb(225, 225, 226), Color.FromArgb(51, 51, 68));   // --border  #E1E1E2 / #333344
    public static readonly Color Accent       = Color.FromArgb(13, 148, 136);  // --primary #0D9488
    public static readonly Color AccentHover  = Color.FromArgb(15, 118, 110);  // #0F766E
    public static readonly Color ActiveBg     = Pick(Color.FromArgb(204, 251, 241), Color.FromArgb(19, 78, 74)); // toggle "on" fill
    public static readonly Color Danger       = Color.FromArgb(220, 38, 38);   // #DC2626
    public static readonly Color DangerHover  = Color.FromArgb(185, 28, 28);   // #B91C1C
    public static readonly Color TextPrimary  = Pick(Color.FromArgb(26, 26, 28),    Color.FromArgb(234, 234, 234)); // --text  #1A1A1C / #EAEAEA
    public static readonly Color TextMuted    = Pick(Color.FromArgb(114, 114, 115), Color.FromArgb(160, 160, 176)); // --text2 #727273 / #A0A0B0
    public static readonly Color VideoBg      = Pick(Color.FromArgb(230, 230, 232), Color.Black);                  // --canvas-surround #E6E6E8 / #000000

    private const int DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1 = 19;
    private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(nint hwnd, int attr, ref int attrValue, int attrSize);

    /// <summary>
    /// Ensures Windows 10/11 uses the native light (white) title bar on the given window handle.
    /// </summary>
    public static void EnableDarkTitleBar(nint hwnd, bool useDark = false)
    {
        if (hwnd == nint.Zero) return;
        int dark = useDark ? 1 : 0;
        if (DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref dark, sizeof(int)) != 0)
        {
            DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1, ref dark, sizeof(int));
        }
    }

    public static void StyleButton(Button btn, bool primary = false, bool danger = false)
    {
        btn.FlatStyle = FlatStyle.Flat;
        btn.Cursor = Cursors.Hand;
        if (primary)
        {
            btn.BackColor = Accent;
            btn.ForeColor = Color.White;
            btn.FlatAppearance.BorderSize = 0;
            btn.FlatAppearance.MouseOverBackColor = AccentHover;
        }
        else if (danger)
        {
            btn.BackColor = Danger;
            btn.ForeColor = Color.White;
            btn.FlatAppearance.BorderSize = 0;
            btn.FlatAppearance.MouseOverBackColor = DangerHover;
        }
        else
        {
            btn.BackColor = InputBg;
            btn.ForeColor = TextPrimary;
            btn.FlatAppearance.BorderColor = BorderColor;
            btn.FlatAppearance.BorderSize = 1;
            btn.FlatAppearance.MouseOverBackColor = HoverBg;
        }
    }
}
