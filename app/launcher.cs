// USBrain.exe: arranca el servidor (oculto), abre el chat en ventana propia y lo apaga todo al cerrarla.
// Recompilar (Windows ya trae el compilador), desde la raiz del pendrive:
//   C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /codepage:65001 /target:winexe /win32icon:app\icono.ico /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /out:USBrain.exe app\launcher.cs
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.Threading;
using System.Windows.Forms;

class Launcher {
    const string Url = "http://localhost:8080/";   // el servidor solo acepta "localhost"

    // ¿Responde el servidor?
    static bool Up() {
        try {
            var r = (HttpWebRequest)WebRequest.Create(Url + "api/status");
            r.Timeout = 1000;
            using (r.GetResponse()) return true;
        } catch { return false; }
    }
    // Pide al servidor que se apague
    static void Quit() {
        try { var r = WebRequest.Create(Url + "api/quit"); r.Timeout = 2000; r.GetResponse().Close(); } catch { }
    }

    [STAThread]
    // Punto de entrada: solo puede haber un USBrain abierto a la vez
    static void Main() {
        bool first;
        using (var mutex = new Mutex(true, "USBrain-unica-instancia", out first)) {
            if (!first) return;   // ya hay un USBrain abierto: no duplicar ni romper su ventana
            Run();
        }
    }

    // Pantalla de inicio, arrancar el servidor, abrir la ventana del chat y esperar a que se cierre
    static void Run() {
        string root = AppDomain.CurrentDomain.BaseDirectory;
        Application.EnableVisualStyles();
        var splash = Splash(root);
        splash.Show(); Application.DoEvents();

        // Si quedo un servidor abandonado (cierre forzado, pruebas...), se apaga: este exe siempre arranca el suyo.
        if (Up()) { Quit(); for (int i = 0; i < 20 && Up(); i++) Thread.Sleep(250); }

        // Servidor en PowerShell, sin ventana
        var server = Process.Start(new ProcessStartInfo("powershell.exe",
            "-NoProfile -ExecutionPolicy Bypass -File \"" + Path.Combine(root, @"app\server.ps1") + "\"") {
            UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = root });
        // Hasta 30 s esperando a que responda
        for (int i = 0; i < 120 && !Up() && !server.HasExited; i++) { Thread.Sleep(250); Application.DoEvents(); }
        splash.Close();

        if (!Up()) {
            MessageBox.Show("No se pudo arrancar USBrain.\n\nPrueba a cerrar otros programas que usen el puerto 8080 y vuelve a abrirlo.",
                "USBrain", MessageBoxButtons.OK, MessageBoxIcon.Error);
            if (!server.HasExited) server.Kill();
            return;
        }

        // Ventana propia (modo app de Edge o Chrome, con un perfil aparte); si no hay ninguno, el navegador normal
        string browser = FindBrowser();
        if (browser != null) {
            // No se espera al proceso de Edge: puede seguir vivo en segundo plano o pasar la ventana a otro proceso.
            // Es la propia pagina la que avisa al servidor al cerrarse; aqui solo esperamos a que el servidor termine.
            string profile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "USBrain");
            Process.Start(browser, "--app=" + Url + " --user-data-dir=\"" + profile + "\" --no-first-run --window-size=1200,820");
            server.WaitForExit();
        } else {
            Process.Start(Url);
            MessageBox.Show("USBrain se ha abierto en tu navegador.\n\nPulsa Aceptar cuando quieras apagarlo.", "USBrain");
            Quit();
            if (!server.WaitForExit(5000)) server.Kill();
        }
    }

    // Pantalla de inicio: logo y "Iniciando…"
    static Form Splash(string root) {
        var f = new Form {
            FormBorderStyle = FormBorderStyle.None, StartPosition = FormStartPosition.CenterScreen,
            Size = new Size(460, 210), BackColor = Color.Black, ShowInTaskbar = true, Text = "USBrain", TopMost = true
        };
        try { f.Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
        try {
            f.Controls.Add(new PictureBox {   // wordmark 764x244: a 400 de ancho -> 128 de alto
                Image = Image.FromFile(Path.Combine(root, @"app\wordmark.png")), SizeMode = PictureBoxSizeMode.Zoom,
                Location = new Point(30, 22), Size = new Size(400, 128) });
        } catch { }
        f.Controls.Add(new Label {
            Text = "Iniciando…", ForeColor = Color.FromArgb(160, 157, 150), Font = new Font("Segoe UI", 11),
            Location = new Point(0, 165), Size = new Size(460, 26), TextAlign = ContentAlignment.MiddleCenter });
        return f;
    }

    // Edge o Chrome instalados, en este orden; null si no hay ninguno
    static string FindBrowser() {
        string[] candidates = {
            @"%ProgramFiles(x86)%\Microsoft\Edge\Application\msedge.exe",
            @"%ProgramFiles%\Microsoft\Edge\Application\msedge.exe",
            @"%ProgramFiles%\Google\Chrome\Application\chrome.exe",
            @"%ProgramFiles(x86)%\Google\Chrome\Application\chrome.exe",
            @"%LocalAppData%\Google\Chrome\Application\chrome.exe",
        };
        foreach (var c in candidates) {
            var p = Environment.ExpandEnvironmentVariables(c);
            if (File.Exists(p)) return p;
        }
        return null;
    }
}
