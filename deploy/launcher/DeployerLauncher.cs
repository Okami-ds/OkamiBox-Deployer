// OkamiBox Deployer - native launcher (compiled with csc.exe, no SDK needed).
//
// Why a launcher at all: Deployer.ps1 is a WPF script that needs Windows
// PowerShell 5.1 in STA mode with a permissive execution policy. Double
// clicking a .cmd flashes a console window; this exe starts it silently.
//
// Keep this file ASCII-only. The compiled binary must run on a machine with no
// .NET SDK, no NuGet, no external dependencies - only the .NET Framework that
// ships with Windows 10/11.
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Windows.Forms;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        string baseDir = AppDomain.CurrentDomain.BaseDirectory;
        string script = FindScript(baseDir);

        if (script == null)
        {
            Fail("deploy\\ui\\Deployer.ps1 was not found in this folder or up to three levels above.\r\n\r\n"
                 + "Keep OkamiBoxDeployer.exe inside the repository (for example in dist\\) "
                 + "or next to ui\\Deployer.ps1.");
            return 2;
        }

        string dir = Path.GetDirectoryName(script);

        string ps = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.System),
            Path.Combine("WindowsPowerShell", Path.Combine("v1.0", "powershell.exe")));
        if (!File.Exists(ps)) ps = "powershell.exe";

        string execArgs = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"";

        // Forward our own switches (used by the self-check in Deployer.ps1).
        if (args != null && args.Length > 0)
        {
            StringBuilder extra = new StringBuilder();
            for (int i = 0; i < args.Length; i++)
            {
                extra.Append(' ');
                extra.Append(args[i]);
            }
            execArgs += extra.ToString();
        }

        var psi = new ProcessStartInfo(ps, execArgs);
        psi.UseShellExecute = true;              // do not inherit our std handles
        psi.WorkingDirectory = baseDir;
        psi.WindowStyle = ProcessWindowStyle.Hidden;

        try
        {
            Process.Start(psi);
            return 0;
        }
        catch (Exception ex)
        {
            Fail(ex.Message);
            return 3;
        }
    }

    // Walk up from the exe looking for ui\Deployer.ps1 (exe next to it) or
    // deploy\ui\Deployer.ps1 (exe in dist\ or in the repository root).
    private static string FindScript(string startDir)
    {
        string dir = startDir;
        for (int depth = 0; depth < 4 && dir != null; depth++)
        {
            string direct = Path.Combine(Path.Combine(dir, "ui"), "Deployer.ps1");
            if (File.Exists(direct)) return direct;

            string nested = Path.Combine(Path.Combine(Path.Combine(dir, "deploy"), "ui"), "Deployer.ps1");
            if (File.Exists(nested)) return nested;

            DirectoryInfo parent = Directory.GetParent(dir.TrimEnd(Path.DirectorySeparatorChar));
            dir = parent == null ? null : parent.FullName;
        }
        return null;
    }

    private static void Fail(string message)
    {
        try
        {
            string log = Path.Combine(Path.GetTempPath(), "okamibox-deployer-crash.log");
            File.AppendAllText(
                log,
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "\r\n" + message + "\r\n\r\n",
                new UTF8Encoding(true));
        }
        catch { }

        MessageBox.Show(
            "OkamiBox Deployer could not start.\r\n\r\n" + message,
            "OkamiBox Deployer",
            MessageBoxButtons.OK,
            MessageBoxIcon.Error);
    }
}
