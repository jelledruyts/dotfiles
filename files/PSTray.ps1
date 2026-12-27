<#
    A tiny AutoHotkey-style system tray app, written in PowerShell with inline C#.

    Run with Windows PowerShell 5.1 (powershell.exe, built into Windows), not PowerShell 7:
        powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ".\PSTray.ps1"

    Hotkeys:
        Win+V          Paste clipboard as plain text (strips formatting)
        Win+Shift+D    Type today's date as YYYY-MM-DD
        Win+Shift+E    Type email address
        Win+Shift+B    Toggle "keep awake" (prevents sleep and display-off)

    To add a hotkey: add a line to the "HOTKEY DEFINITIONS" section in the C# code below.
#>

$ErrorActionPreference = 'Stop'

$source = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace PSTray
{
    [Flags]
    public enum Mods { None = 0, Win = 1, Shift = 2, Ctrl = 4, Alt = 8 }

    public class Hotkey
    {
        public Mods Modifiers;
        public Keys Key;
        public string Description;
        public Action Action;
        public bool WaitForModifierRelease;

        public Hotkey(Mods modifiers, Keys key, string description, bool waitForModifierRelease, Action action)
        {
            Modifiers = modifiers; Key = key; Description = description;
            WaitForModifierRelease = waitForModifierRelease; Action = action;
        }

        public override string ToString()
        {
            var sb = new StringBuilder();
            if ((Modifiers & Mods.Win) != 0) sb.Append("Win+");
            if ((Modifiers & Mods.Ctrl) != 0) sb.Append("Ctrl+");
            if ((Modifiers & Mods.Alt) != 0) sb.Append("Alt+");
            if ((Modifiers & Mods.Shift) != 0) sb.Append("Shift+");
            sb.Append(Key);
            return sb.ToString() + "  -  " + Description;
        }
    }

    public class App : ApplicationContext
    {
        // ---------------------------------------------------------------- Win32 interop

        private delegate IntPtr LowLevelKeyboardProc(int nCode, IntPtr wParam, IntPtr lParam);

        [StructLayout(LayoutKind.Sequential)]
        private struct KBDLLHOOKSTRUCT { public uint vkCode; public uint scanCode; public uint flags; public uint time; public IntPtr dwExtraInfo; }

        [StructLayout(LayoutKind.Sequential)]
        private struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }

        [StructLayout(LayoutKind.Sequential)]
        private struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }

        [StructLayout(LayoutKind.Explicit)]
        private struct InputUnion { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }

        [StructLayout(LayoutKind.Sequential)]
        private struct INPUT { public uint type; public InputUnion u; }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr SetWindowsHookEx(int idHook, LowLevelKeyboardProc lpfn, IntPtr hMod, uint dwThreadId);
        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool UnhookWindowsHookEx(IntPtr hhk);
        [DllImport("user32.dll")]
        private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr GetModuleHandle(string lpModuleName);
        [DllImport("user32.dll")]
        private static extern short GetAsyncKeyState(int vKey);
        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
        [DllImport("kernel32.dll")]
        private static extern uint SetThreadExecutionState(uint esFlags);

        private const int WH_KEYBOARD_LL = 13;
        private const int WM_KEYDOWN = 0x0100, WM_KEYUP = 0x0101, WM_SYSKEYDOWN = 0x0104, WM_SYSKEYUP = 0x0105;
        private const uint LLKHF_INJECTED = 0x10;
        private const uint INPUT_KEYBOARD = 1;
        private const uint KEYEVENTF_KEYUP = 0x2, KEYEVENTF_UNICODE = 0x4;
        private const uint ES_CONTINUOUS = 0x80000000, ES_SYSTEM_REQUIRED = 0x1, ES_DISPLAY_REQUIRED = 0x2;
        private const ushort VK_MASK = 0xE8; // unassigned key, used to stop the Start menu from opening

        // ---------------------------------------------------------------- State

        private readonly List<Hotkey> hotkeys = new List<Hotkey>();
        private readonly HashSet<uint> swallowedKeys = new HashSet<uint>();
        private readonly LowLevelKeyboardProc hookProc; // keep a reference so the GC doesn't collect it
        private readonly IntPtr hookHandle;
        private readonly NotifyIcon tray;
        private readonly ToolStripMenuItem keepAwakeItem;
        private readonly Icon normalIcon, awakeIcon;
        private bool keepAwake;

        public App()
        {
            // ============================================================ HOTKEY DEFINITIONS
            hotkeys.Add(new Hotkey(Mods.Win, Keys.V, "Paste as plain text", true, PastePlainText));
            hotkeys.Add(new Hotkey(Mods.Win | Mods.Shift, Keys.D, "Type today's date (YYYY-MM-DD)", true,
                delegate { TypeText(DateTime.Now.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)); }));
            hotkeys.Add(new Hotkey(Mods.Win | Mods.Shift, Keys.E, "Type email address", true,
                delegate { TypeText("jelle.druyts@outlook.com"); }));
            hotkeys.Add(new Hotkey(Mods.Win | Mods.Shift, Keys.B, "Toggle keep awake", false, ToggleKeepAwake));
            // ===============================================================================

            normalIcon = MakeIcon(Color.FromArgb(0x2B, 0x6C, 0xB0));
            awakeIcon = MakeIcon(Color.FromArgb(0xDD, 0x6B, 0x20));

            var menu = new ContextMenuStrip();
            keepAwakeItem = new ToolStripMenuItem("Keep awake", null, delegate { ToggleKeepAwake(); });
            menu.Items.Add(keepAwakeItem);
            menu.Items.Add("Show hotkeys", null, delegate { ShowHotkeys(); });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("Exit", null, delegate { ExitThread(); });

            tray = new NotifyIcon { Icon = normalIcon, Text = "PSTray", ContextMenuStrip = menu, Visible = true };
            tray.MouseClick += delegate(object sender, MouseEventArgs e) {
                if (e.Button == MouseButtons.Left) ToggleKeepAwake();
            };
            tray.DoubleClick += delegate { ShowHotkeys(); };

            hookProc = HookCallback;
            hookHandle = SetWindowsHookEx(WH_KEYBOARD_LL, hookProc, GetModuleHandle(null), 0);
            if (hookHandle == IntPtr.Zero)
                throw new InvalidOperationException("Could not install keyboard hook (error " + Marshal.GetLastWin32Error() + ").");
        }

        protected override void ExitThreadCore()
        {
            UnhookWindowsHookEx(hookHandle);
            SetThreadExecutionState(ES_CONTINUOUS);
            tray.Visible = false;
            tray.Dispose();
            base.ExitThreadCore();
        }

        // ---------------------------------------------------------------- Keyboard hook

        private static bool IsDown(int vk) { return (GetAsyncKeyState(vk) & 0x8000) != 0; }

        private static Mods CurrentMods()
        {
            Mods m = Mods.None;
            if (IsDown(0x5B) || IsDown(0x5C)) m |= Mods.Win;   // LWin / RWin
            if (IsDown(0x10)) m |= Mods.Shift;
            if (IsDown(0x11)) m |= Mods.Ctrl;
            if (IsDown(0x12)) m |= Mods.Alt;
            return m;
        }

        private IntPtr HookCallback(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0)
            {
                var info = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(KBDLLHOOKSTRUCT));
                int msg = wParam.ToInt32();
                bool injected = (info.flags & LLKHF_INJECTED) != 0;

                if (!injected)
                {
                    if (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN)
                    {
                        if (swallowedKeys.Contains(info.vkCode))
                            return (IntPtr)1; // auto-repeat of a hotkey that is being held down

                        Mods mods = CurrentMods();
                        foreach (var hk in hotkeys)
                        {
                            if ((uint)hk.Key == info.vkCode && hk.Modifiers == mods)
                            {
                                swallowedKeys.Add(info.vkCode);
                                if ((mods & (Mods.Win | Mods.Alt)) != 0)
                                    SendKeys_(new[] { Key(VK_MASK, false), Key(VK_MASK, true) });
                                Trigger(hk);
                                return (IntPtr)1; // swallow the key so the OS / app doesn't see it
                            }
                        }
                    }
                    else if ((msg == WM_KEYUP || msg == WM_SYSKEYUP) && swallowedKeys.Remove(info.vkCode))
                    {
                        return (IntPtr)1;
                    }
                }
            }
            return CallNextHookEx(hookHandle, nCode, wParam, lParam);
        }

        // Runs the action outside the hook callback (which must return quickly). Actions that send
        // keystrokes first wait until Win/Shift/Ctrl/Alt are released, otherwise Ctrl+V would become Win+Ctrl+V.
        private void Trigger(Hotkey hk)
        {
            var timer = new System.Windows.Forms.Timer { Interval = 15 };
            var sw = Stopwatch.StartNew();
            timer.Tick += delegate
            {
                if (hk.WaitForModifierRelease && CurrentMods() != Mods.None && sw.ElapsedMilliseconds < 3000)
                    return;
                timer.Stop();
                timer.Dispose();
                try { hk.Action(); }
                catch (Exception ex) { tray.ShowBalloonTip(3000, "Hotkey failed", hk.Description + ": " + ex.Message, ToolTipIcon.Error); }
            };
            timer.Start();
        }

        // ---------------------------------------------------------------- Actions

        private void PastePlainText()
        {
            bool clipboardUpdated = false;
            for (int i = 0; i < 10; i++)
            {
                try
                {
                    using (var textBox = new TextBox())
                    {
                        textBox.Paste();
                        if (textBox.TextLength == 0) return;
                        textBox.SelectAll();
                        textBox.Copy();
                    }
                    clipboardUpdated = true;
                    break;
                }
                catch (ExternalException) { Thread.Sleep(50); }
            }
            if (!clipboardUpdated) return;

            // Send Ctrl down, V down, V up, Ctrl up so the target app receives a Ctrl+V paste.
            SendKeys_(new[] { Key(0x11, false), Key((ushort)Keys.V, false), Key((ushort)Keys.V, true), Key(0x11, true) });
        }

        private void TypeText(string text)
        {
            var inputs = new List<INPUT>();
            foreach (char c in text)
            {
                inputs.Add(Unicode(c, false));
                inputs.Add(Unicode(c, true));
            }
            SendKeys_(inputs.ToArray());
        }

        private void ToggleKeepAwake()
        {
            keepAwake = !keepAwake;
            SetThreadExecutionState(keepAwake ? ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED : ES_CONTINUOUS);
            keepAwakeItem.Checked = keepAwake;
            tray.Icon = keepAwake ? awakeIcon : normalIcon;
            tray.Text = keepAwake ? "PSTray - keeping awake" : "PSTray";
            //tray.ShowBalloonTip(1500, "Keep awake", keepAwake ? "ON - system will not sleep" : "OFF - normal power settings", ToolTipIcon.Info);
        }

        private void ShowHotkeys()
        {
            var sb = new StringBuilder();
            foreach (var hk in hotkeys) sb.AppendLine(hk.ToString());
            MessageBox.Show(sb.ToString(), "PSTray", MessageBoxButtons.OK, MessageBoxIcon.Information);
        }

        // ---------------------------------------------------------------- Helpers

        private static INPUT Key(ushort vk, bool up)
        {
            var i = new INPUT { type = INPUT_KEYBOARD };
            i.u.ki.wVk = vk;
            i.u.ki.dwFlags = up ? KEYEVENTF_KEYUP : 0;
            return i;
        }

        private static INPUT Unicode(char c, bool up)
        {
            var i = new INPUT { type = INPUT_KEYBOARD };
            i.u.ki.wScan = c;
            i.u.ki.dwFlags = KEYEVENTF_UNICODE | (up ? KEYEVENTF_KEYUP : 0);
            return i;
        }

        private static void SendKeys_(INPUT[] inputs)
        {
            SendInput((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(INPUT)));
        }

        private static Icon MakeIcon(Color background)
        {
            using (var bmp = new Bitmap(16, 16))
            using (var g = Graphics.FromImage(bmp))
            using (var brush = new SolidBrush(background))
            using (var font = new Font("Segoe UI", 8f, FontStyle.Bold, GraphicsUnit.Pixel))
            {
                g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
                g.FillEllipse(brush, 0, 0, 15, 15);
                var fmt = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center };
                g.DrawString("HK", font, Brushes.White, new RectangleF(0, 0, 16, 16), fmt);
                return Icon.FromHandle(bmp.GetHicon());
            }
        }

        // ---------------------------------------------------------------- Entry point

        public static void Run()
        {
            bool createdNew;
            using (var mutex = new Mutex(true, "Local\\PSTray-SingleInstance", out createdNew))
            {
                if (!createdNew)
                {
                    MessageBox.Show("PSTray is already running (see the system tray).", "PSTray");
                    return;
                }

                // WinForms, the clipboard and the hook all need an STA thread with a message loop.
                Exception error = null;
                var thread = new Thread(delegate ()
                {
                    try
                    {
                        Application.EnableVisualStyles();
                        Application.Run(new App());
                    }
                    catch (Exception ex) { error = ex; }
                });
                thread.SetApartmentState(ApartmentState.STA);
                thread.Start();
                thread.Join();
                if (error != null) throw error;
            }
        }
    }
}
'@

if (-not ('PSTray.App' -as [type])) {
    Add-Type -TypeDefinition $source -ReferencedAssemblies System.Windows.Forms, System.Drawing
}

try {
    [PSTray.App]::Run()
}
catch {
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.MessageBox]::Show("PSTray crashed:`n`n$($_.Exception.Message)", 'PSTray') | Out-Null
    throw
}
