<#
    RustDesk Installer (rustdesk-installer)
    Installs the latest self-hosted RustDesk Server (hbbs + hbbr) on Windows and
    runs it as Windows services. It installs no extra tools: the small service
    wrapper is compiled on the spot with the C# compiler that ships with the
    .NET Framework on every Windows.

    Run it straight from the web (PowerShell 3.0 or later):
        irm https://<host>/rustdesk-installer.ps1 | iex
        & ([scriptblock]::Create((irm https://<host>/rustdesk-installer.ps1))) --uninstall
    or from a file:
        powershell -ExecutionPolicy Bypass -File .\rustdesk-installer.ps1 [--uninstall]

    --uninstall is the only option. Everything else is asked interactively.
    Run it as a normal user: it asks for administrator rights through UAC.

    The whole installer lives in one script block that runs on the last lines,
    so a download cut short by the network never runs half a script.
#>

$RustDeskInstaller = {
    $RdiArgs = @($args)
    $RdiSelf = $RustDeskInstaller
    if (-not ($RdiSelf -is [scriptblock])) { $RdiSelf = $MyInvocation.MyCommand.ScriptBlock }
    $RdiIsChild = [bool]($PSCommandPath -and ([IO.Path]::GetFileName($PSCommandPath) -like 'rustdesk-installer-elevated-*.ps1'))
    $RdiForcedMode = $RdiMode   # set to 'update' by the auto-update task

    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    $AppId = 'rustdesk-installer'
    $AppVersion = '1.0.0'
    $UA = "$AppId/$AppVersion"

    $Pkg = 'rustdesk-server'
    $GhRepo = 'rustdesk/rustdesk-server'
    $GhUrl = "https://github.com/$GhRepo"
    $GhApi = "https://api.github.com/repos/$GhRepo/releases/latest"

    $ProgramFiles = if ($env:ProgramW6432) { $env:ProgramW6432 } elseif ($env:ProgramFiles) { $env:ProgramFiles } else { 'C:\Program Files' }
    $ProgramData = if ($env:ProgramData) { $env:ProgramData } else { 'C:\ProgramData' }
    $WinDir = if ($env:WINDIR) { $env:WINDIR } else { 'C:\Windows' }
    $InstallDir = [IO.Path]::Combine($ProgramFiles, 'RustDesk Server')
    $StateFile = [IO.Path]::Combine($InstallDir, 'installer.json')
    $ServiceExe = [IO.Path]::Combine($InstallDir, 'rustdesk-service.exe')
    $UpdaterScript = [IO.Path]::Combine($InstallDir, 'rustdesk-updater.ps1')
    $BackupDir = [IO.Path]::Combine($InstallDir, 'backup')
    $DataDir = [IO.Path]::Combine($ProgramData, 'RustDesk Server')
    $LogDir = [IO.Path]::Combine($DataDir, 'logs')
    $InstallerLog = [IO.Path]::Combine($ProgramData, 'rustdesk-installer.log')
    $PsExe = [IO.Path]::Combine($WinDir, 'System32\WindowsPowerShell\v1.0\powershell.exe')
    $SvcHbbs = 'rustdesk-hbbs'
    $SvcHbbr = 'rustdesk-hbbr'
    $TaskName = 'RustDesk Server Auto Update'
    $TcpPorts = '21115-21119'
    $UdpPorts = '21116'
    $FwRuleTcp = 'RustDesk Server (TCP)'
    $FwRuleUdp = 'RustDesk Server (UDP)'
    $Marker = 'Managed by rustdesk-installer'

    $S = @{
        Mode = 'install'; Interactive = $true; Quiet = $false; Cols = 80; TW = 52
        CandyLast = -1; CandyMouth = 0; Work = $null; Mutex = $null; Locked = $false
        Installed = $false; State = $null; Arch = 'x86_64'
        Latest = $null; Asset = $null; AssetUrl = $null; AssetSize = 0; AssetSha = $null
        Address = $null; Firewall = $false; AutoUpdate = $false; Action = 'install'; Code = 0
    }

    # The service wrapper: runs hbbs.exe or hbbr.exe as a Windows service, restarts
    # it when it exits and keeps its output in a log. C# 5, so the csc.exe of
    # every .NET Framework 4.x can build it.
    $ServiceSource = @'
// RustDesk Server service wrapper. Managed by rustdesk-installer.
using System;
using System.Diagnostics;
using System.IO;
using System.ServiceProcess;
using System.Threading;

namespace RustDeskInstaller
{
    public sealed class Supervisor
    {
        private readonly string name;
        private readonly string exe;
        private readonly string argsFile;
        private readonly string workDir;
        private readonly string logFile;
        private readonly object logLock = new object();
        private readonly ManualResetEvent stopEvent = new ManualResetEvent(false);
        private volatile bool stopping;
        private Process child;
        private Thread worker;

        public Supervisor(string baseDir, string name, string workDir)
        {
            this.name = name;
            this.exe = Path.Combine(baseDir, name + ".exe");
            this.argsFile = Path.Combine(baseDir, name + ".args");
            this.workDir = workDir;
            string logDir = Path.Combine(workDir, "logs");
            Directory.CreateDirectory(logDir);
            this.logFile = Path.Combine(logDir, name + ".log");
        }

        public void Start()
        {
            stopping = false;
            stopEvent.Reset();
            worker = new Thread(Loop);
            worker.IsBackground = true;
            worker.Start();
        }

        public void Stop()
        {
            stopping = true;
            stopEvent.Set();
            KillChild();
            if (worker != null) worker.Join(15000);
            Log("service stopped");
        }

        private void KillChild()
        {
            Process p = child;
            if (p == null) return;
            try
            {
                if (!p.HasExited)
                {
                    p.Kill();
                    p.WaitForExit(10000);
                }
            }
            catch (Exception) { }
        }

        // A program left behind by a wrapper that crashed would hold the ports
        private void KillStale()
        {
            foreach (Process p in Process.GetProcessesByName(name))
            {
                try
                {
                    if (string.Equals(p.MainModule.FileName, exe, StringComparison.OrdinalIgnoreCase))
                    {
                        p.Kill();
                        p.WaitForExit(5000);
                    }
                }
                catch (Exception) { }
            }
        }

        // hbbs creates the key pair on its first start, hbbr reads the same files
        private void WaitForKey()
        {
            string pub = Path.Combine(workDir, "id_ed25519.pub");
            for (int i = 0; i < 60 && !stopping; i++)
            {
                if (File.Exists(pub) && new FileInfo(pub).Length > 0) return;
                stopEvent.WaitOne(250);
            }
        }

        private void Loop()
        {
            KillStale();
            if (name == "hbbr") WaitForKey();
            while (!stopping)
            {
                string arguments = "";
                try
                {
                    if (File.Exists(argsFile)) arguments = File.ReadAllText(argsFile).Trim();
                }
                catch (Exception) { }
                Rotate();
                Log("starting " + exe + " " + arguments);
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo(exe, arguments);
                    psi.WorkingDirectory = workDir;
                    psi.UseShellExecute = false;
                    psi.CreateNoWindow = true;
                    psi.RedirectStandardOutput = true;
                    psi.RedirectStandardError = true;
                    Process p = new Process();
                    p.StartInfo = psi;
                    p.OutputDataReceived += OnData;
                    p.ErrorDataReceived += OnData;
                    p.Start();
                    child = p;
                    p.BeginOutputReadLine();
                    p.BeginErrorReadLine();
                    p.WaitForExit();
                    Log(name + " exited with code " + p.ExitCode);
                }
                catch (Exception e)
                {
                    Log("could not start " + name + ": " + e.Message);
                }
                child = null;
                if (stopping) break;
                stopEvent.WaitOne(5000);
            }
        }

        private void OnData(object sender, DataReceivedEventArgs e)
        {
            if (e.Data != null) Log(e.Data);
        }

        private void Rotate()
        {
            lock (logLock)
            {
                try
                {
                    FileInfo f = new FileInfo(logFile);
                    if (f.Exists && f.Length > 10L * 1024 * 1024)
                    {
                        string old = logFile + ".1";
                        if (File.Exists(old)) File.Delete(old);
                        File.Move(logFile, old);
                    }
                }
                catch (Exception) { }
            }
        }

        private void Log(string line)
        {
            lock (logLock)
            {
                try
                {
                    File.AppendAllText(logFile, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + line + Environment.NewLine);
                }
                catch (Exception) { }
            }
        }
    }

    public sealed class RdiService : ServiceBase
    {
        private readonly Supervisor supervisor;

        public RdiService(string name, Supervisor supervisor)
        {
            this.ServiceName = "rustdesk-" + name;
            this.CanStop = true;
            this.CanShutdown = true;
            this.supervisor = supervisor;
        }

        protected override void OnStart(string[] args) { supervisor.Start(); }
        protected override void OnStop() { supervisor.Stop(); }
        protected override void OnShutdown() { supervisor.Stop(); }
    }

    public static class Program
    {
        public static int Main(string[] args)
        {
            if (args.Length < 2)
            {
                Console.Error.WriteLine("usage: rustdesk-service <hbbs|hbbr> <data directory>");
                return 2;
            }
            if (Environment.UserInteractive)
            {
                Console.Error.WriteLine("This program runs as the rustdesk-" + args[0] + " Windows service.");
                return 1;
            }
            string baseDir = AppDomain.CurrentDomain.BaseDirectory;
            ServiceBase.Run(new RdiService(args[0], new Supervisor(baseDir, args[0], args[1])));
            return 0;
        }
    }
}
'@

    # ------------------------------------------------------------------------
    #  Output, pacman style
    # ------------------------------------------------------------------------

    function Msg([string]$t) { if ($S.Quiet) { return }; Write-Host '::' -ForegroundColor Blue -NoNewline; Write-Host " $t" -ForegroundColor White }
    function Msg2([string]$t) { if ($S.Quiet) { return }; Write-Host '==>' -ForegroundColor Green -NoNewline; Write-Host " $t" -ForegroundColor White }
    function Plain([string]$t) { if ($S.Quiet) { return }; Write-Host $t }
    function Warn([string]$t) { Add-RdiLog "warning: $t"; if ($S.Quiet) { return }; Write-Host 'warning:' -ForegroundColor Yellow -NoNewline; Write-Host " $t" }
    function Err([string]$t) { Add-RdiLog "error: $t"; if ($S.Quiet) { return }; Write-Host 'error:' -ForegroundColor Red -NoNewline; Write-Host " $t" }
    function Die([string]$t) { Err $t; throw 'RDI_ABORT' }
    function Quit([int]$code) { $S.Code = $code; throw 'RDI_QUIT' }

    function Add-RdiLog([string]$t) {
        try { Add-Content -LiteralPath $InstallerLog -Value ('[{0}] [RDI] {1}' -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'), $t) } catch { }
    }

    # "RustDesk" in blue, "Installer" in white (each line splits at column 34),
    # with the version at the end of the last line
    function Show-Banner {
        $art = @'
 ___         _   ___         _     ___         _        _ _
| _ \_  _ __| |_|   \ ___ __| |__ |_ _|_ _  __| |_ __ _| | |___ _ _
|   / || (_-<  _| |) / -_|_-< / /  | || ' \(_-<  _/ _` | | / -_) '_|
|_|_\\_,_/__/\__|___/\___/__/_\_\ |___|_||_/__/\__\__,_|_|_\___|_|
'@
        Write-Host ''
        $lines = @($art -split "`r?`n")
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $l = $lines[$i]
            Write-Host $l.Substring(0, [math]::Min(34, $l.Length)) -ForegroundColor Blue -NoNewline
            if ($l.Length -gt 34) { Write-Host $l.Substring(34) -ForegroundColor White -NoNewline }
            if ($i -eq $lines.Count - 1) { Write-Host "  v$AppVersion" -ForegroundColor Green -NoNewline }
            Write-Host ''
        }
        Write-Host ''
        Write-Host ' Self-hosted RustDesk Server (hbbs + hbbr) for Windows'
        Write-Host ''
    }

    function Update-Cols {
        $c = 80
        try { $c = [int]$Host.UI.RawUI.WindowSize.Width } catch { }
        if ($c -lt 50) { $c = 50 }
        if ($c -gt 110) { $c = 110 }
        $S.Cols = $c
        $S.TW = [int][math]::Floor($c * 65 / 100)
    }

    function Format-Size([double]$b, [int]$Decimals = 2) {
        $f = '{0:F' + $Decimals + '} {1}'
        if ($b -ge 1GB) { return $f -f ($b / 1GB), 'GiB' }
        if ($b -ge 1MB) { return $f -f ($b / 1MB), 'MiB' }
        if ($b -ge 1KB) { return $f -f ($b / 1KB), 'KiB' }
        return ('{0} B' -f [int64]$b)
    }

    function Hide-Cursor { try { [Console]::CursorVisible = $false } catch { } }
    function Show-Cursor { try { [Console]::CursorVisible = $true } catch { } }

    # ILoveCandy progress bar: Pac-Man eats the dots
    function Write-Bar([string]$Left, [int]$Pct) {
        if ($S.Quiet) { return }
        if ($Pct -gt 100) { $Pct = 100 }
        $tw = $S.TW
        $w = $S.Cols - $tw - 9
        if ($Left.Length -gt $tw) { $Left = $Left.Substring(0, $tw) } else { $Left = $Left.PadRight($tw) }
        $hash = [int][math]::Floor($Pct * $w / 100)
        if ($hash -ne $S.CandyLast) { $S.CandyLast = $hash; $S.CandyMouth = 1 - $S.CandyMouth }
        Write-Host ("`r" + $Left + ' [' + ('-' * $hash)) -NoNewline
        if ($hash -lt $w) {
            $mouth = if ($S.CandyMouth -eq 1) { 'C' } else { 'c' }
            Write-Host $mouth -ForegroundColor Yellow -NoNewline
            $dots = New-Object Text.StringBuilder
            for ($i = $w - $hash - 1; $i -gt 0; $i--) {
                if ($i % 3 -eq 0) { [void]$dots.Append('o') } else { [void]$dots.Append(' ') }
            }
            Write-Host $dots.ToString() -ForegroundColor Gray -NoNewline
        }
        Write-Host ('] {0,3}%' -f $Pct) -NoNewline
    }

    # Runs a block behind a progress bar line; returns $true on success
    function Invoke-Step([string]$Label, [scriptblock]$Block) {
        $S.CandyLast = -1
        if (-not $S.Quiet) { Hide-Cursor; Write-Bar $Label 0 }
        $ok = $true
        $why = ''
        try { & $Block | Out-Null } catch { $ok = $false; $why = $_.Exception.Message }
        if (-not $S.Quiet) {
            if ($ok) { foreach ($p in 20, 40, 60, 80, 100) { Write-Bar $Label $p; Start-Sleep -Milliseconds 20 } }
            Write-Host ''
            Show-Cursor
            if (-not $ok) { Write-Host "    $why" -ForegroundColor DarkGray }
        }
        if (-not $ok) { Add-RdiLog "failed: $Label : $why" }
        return $ok
    }

    # A post-transaction hook line; returns $true on success
    function Invoke-Hook([string]$Text, [scriptblock]$Block) {
        Plain $Text
        try { & $Block | Out-Null; return $true }
        catch {
            if (-not $S.Quiet) { Write-Host "    $($_.Exception.Message)" -ForegroundColor DarkGray }
            Add-RdiLog "failed: $Text : $($_.Exception.Message)"
            return $false
        }
    }

    # Runs a program, logs its output, throws when it fails
    function Invoke-Native([string]$Exe, [string[]]$Arguments, [switch]$NoThrow) {
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $out = & $Exe @Arguments 2>&1 | ForEach-Object { "$_" }
            $code = $LASTEXITCODE
        } finally { $ErrorActionPreference = $old }
        $text = ($out | Where-Object { $_ }) -join "`n"
        if ($text) { Add-RdiLog ("{0} {1}: {2}" -f [IO.Path]::GetFileName($Exe), ($Arguments -join ' '), $text) }
        if ($code -ne 0 -and -not $NoThrow) {
            $last = ($out | Where-Object { $_ } | Select-Object -Last 3) -join ' '
            throw ("{0} {1} failed (exit code {2}) {3}" -f [IO.Path]::GetFileName($Exe), ($Arguments -join ' '), $code, $last)
        }
        return $code
    }

    # ------------------------------------------------------------------------
    #  Prompts
    # ------------------------------------------------------------------------

    function Read-Answer {
        if (-not $S.Interactive) { Write-Host ''; return '' }
        try { $a = Read-Host } catch { Write-Host ''; return '' }
        if ($null -eq $a) { return '' }
        return $a.Trim()
    }

    function Read-YesNo([string]$Question, [bool]$DefaultYes) {
        $hint = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
        Write-Host '::' -ForegroundColor Blue -NoNewline
        Write-Host " $Question $hint " -ForegroundColor White -NoNewline
        $a = Read-Answer
        if ($a -eq '') { return $DefaultYes }
        return ($a -match '^(y|yes)$')
    }

    function Read-Input([string]$Question, [string]$Default) {
        Write-Host '::' -ForegroundColor Blue -NoNewline
        if ($Default) { Write-Host " $Question [$Default]: " -ForegroundColor White -NoNewline }
        else { Write-Host " ${Question}: " -ForegroundColor White -NoNewline }
        $a = Read-Answer
        if ($a -eq '') { return $Default }
        return $a
    }

    function Read-Number([int]$Default, [int]$Max) {
        while ($true) {
            Write-Host ''
            Write-Host "Enter a number (default=$Default): " -ForegroundColor White -NoNewline
            $a = Read-Answer
            if ($a -eq '') { return $Default }
            $n = 0
            if ([int]::TryParse($a, [ref]$n) -and $n -ge 1 -and $n -le $Max) { return $n }
            Err "invalid value: $a is not between 1 and $Max"
            if (-not $S.Interactive) { return $Default }
        }
    }

    # ------------------------------------------------------------------------
    #  Administrator rights, locking
    # ------------------------------------------------------------------------

    function Test-Admin {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }

    # The whole installer as script text, rebuilt from its own script block
    # (works for "irm | iex" too, where there is no file)
    function Get-SelfText([string]$Prefix) {
        return $Prefix + '$RustDeskInstaller = {' + $RdiSelf.ToString() + "}`r`n" + '& $RustDeskInstaller @args' + "`r`n" + 'exit $global:LASTEXITCODE' + "`r`n"
    }

    function Invoke-Elevated {
        Msg 'Administrator privileges are required, requesting them with UAC...'
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ('rustdesk-installer-elevated-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [IO.File]::WriteAllText($tmp, (Get-SelfText ''), (New-Object Text.UTF8Encoding $true))
        $exe = if ($PSVersionTable.PSEdition -eq 'Core') { Join-Path $PSHOME 'pwsh.exe' } else { Join-Path $PSHOME 'powershell.exe' }
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$tmp`"") + $RdiArgs
        try {
            $p = Start-Process -FilePath $exe -ArgumentList $argList -Verb RunAs -Wait -PassThru
        } catch {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            Die 'you cannot perform this operation unless you are an administrator (the UAC prompt was declined)'
        }
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        if ($null -eq $p.ExitCode) { return 0 }
        return [int]$p.ExitCode
    }

    function Lock-Db {
        $S.Mutex = New-Object Threading.Mutex($false, 'Global\rustdesk-installer')
        try { $S.Locked = $S.Mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $S.Locked = $true }
        return $S.Locked
    }

    function Unlock-Db {
        if ($S.Locked) { try { $S.Mutex.ReleaseMutex() } catch { } }
        if ($S.Mutex) { $S.Mutex.Close() }
        $S.Mutex = $null
        $S.Locked = $false
    }

    function New-WorkDir {
        $S.Work = Join-Path ([IO.Path]::GetTempPath()) ('rustdesk-installer-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $S.Work -Force | Out-Null
    }

    function Remove-WorkDir {
        if ($S.Work -and (Test-Path -LiteralPath $S.Work)) { Remove-Item -LiteralPath $S.Work -Recurse -Force -ErrorAction SilentlyContinue }
        $S.Work = $null
    }

    # ------------------------------------------------------------------------
    #  Network
    # ------------------------------------------------------------------------

    function Enable-Tls12 {
        # 3072 = TLS 1.2, by number so that .NET 4.0 accepts it too
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]3072 } catch { }
    }

    function Get-RedirectTag {
        try {
            $req = [Net.HttpWebRequest]::Create("$GhUrl/releases/latest")
            $req.AllowAutoRedirect = $false
            $req.UserAgent = $UA
            $req.Method = 'HEAD'
            $resp = $req.GetResponse()
            $loc = $resp.Headers['Location']
            $resp.Close()
            if ($loc -match '/tag/([^/]+)$') { return $Matches[1] }
        } catch { }
        return $null
    }

    function Get-RemoteSize([string]$Url) {
        try {
            $req = [Net.HttpWebRequest]::Create($Url)
            $req.Method = 'HEAD'
            $req.UserAgent = $UA
            $resp = $req.GetResponse()
            $len = $resp.ContentLength
            $resp.Close()
            return [int64]$len
        } catch { return [int64]-1 }
    }

    function Get-LatestRelease {
        $rel = $null
        try { $rel = Invoke-RestMethod -Uri $GhApi -UserAgent $UA -TimeoutSec 30 -UseBasicParsing } catch { $rel = $null }
        if ($rel -and $rel.tag_name) {
            $asset = $rel.assets | Where-Object { $_.name -match '^rustdesk-server-windows-x86_64(-unsigned)?\.zip$' } |
                Sort-Object { $_.name.Length } | Select-Object -First 1
            if ($asset) {
                $S.Latest = [string]$rel.tag_name
                $S.Asset = [string]$asset.name
                $S.AssetUrl = [string]$asset.browser_download_url
                $S.AssetSize = [int64]$asset.size
                $S.AssetSha = $null
                if ($asset.digest -and ([string]$asset.digest).StartsWith('sha256:')) { $S.AssetSha = ([string]$asset.digest).Substring(7).ToLower() }
                return
            }
        }
        # API rate limit (60 requests/hour): fall back to the release page redirect
        $tag = Get-RedirectTag
        if (-not $tag) { throw "failed retrieving file '$Pkg.db' from api.github.com" }
        foreach ($name in 'rustdesk-server-windows-x86_64.zip', 'rustdesk-server-windows-x86_64-unsigned.zip') {
            $url = "$GhUrl/releases/download/$tag/$name"
            $size = Get-RemoteSize $url
            if ($size -ge 0) {
                $S.Latest = $tag; $S.Asset = $name; $S.AssetUrl = $url; $S.AssetSize = $size; $S.AssetSha = $null
                return
            }
        }
        throw "no Windows package found in release $tag"
    }

    function Get-PublicIP {
        foreach ($u in 'https://api.ipify.org', 'https://ifconfig.me/ip', 'https://icanhazip.com') {
            try {
                $ip = ([string](Invoke-RestMethod -Uri $u -UserAgent $UA -TimeoutSec 6 -UseBasicParsing)).Trim()
                if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') { return $ip }
            } catch { }
        }
        return Get-LocalIP
    }

    function Get-LocalIP {
        try {
            $u = New-Object Net.Sockets.UdpClient
            $u.Connect('1.1.1.1', 53)
            $ip = $u.Client.LocalEndPoint.Address.ToString()
            $u.Close()
            return $ip
        } catch { return '' }
    }

    function Get-DownloadLine([string]$Name, [int64]$Cur, [double]$Rate, [string]$Eta) {
        $info = ' {0,9} {1,11} {2,5}' -f (Format-Size $Cur 1), ((Format-Size $Rate 1) + '/s'), $Eta
        $w = $S.TW - $info.Length
        if ($w -lt 1) { $w = 1 }
        $n = " $Name"
        if ($n.Length -gt $w) { $n = $n.Substring(0, $w) } else { $n = $n.PadRight($w) }
        return $n + $info
    }

    # Downloads a file behind a pacman download line
    function Get-RemoteFile([string]$Url, [string]$Dest, [string]$Name, [int64]$Total) {
        $S.CandyLast = -1
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $cur = [int64]0
        $pct = 0
        $resp = $null; $in = $null; $out = $null
        if (-not $S.Quiet) { Hide-Cursor }
        try {
            $req = [Net.HttpWebRequest]::Create($Url)
            $req.UserAgent = $UA
            $req.Timeout = 30000
            $req.ReadWriteTimeout = 60000
            $resp = $req.GetResponse()
            if ($Total -le 0) { $Total = $resp.ContentLength }
            $in = $resp.GetResponseStream()
            $out = [IO.File]::Create($Dest)
            $buf = New-Object byte[] 65536
            $last = -1000
            while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                $out.Write($buf, 0, $n)
                $cur += $n
                if (-not $S.Quiet -and $sw.ElapsedMilliseconds - $last -ge 100) {
                    $last = $sw.ElapsedMilliseconds
                    $sec = [math]::Max($sw.Elapsed.TotalSeconds, 0.001)
                    $rate = $cur / $sec
                    $eta = '--:--'
                    if ($Total -gt 0) {
                        $pct = [int][math]::Floor($cur * 100 / $Total)
                        if ($rate -gt 0) { $r = [int](($Total - $cur) / $rate); $eta = '{0:00}:{1:00}' -f [math]::Floor($r / 60), ($r % 60) }
                    }
                    Write-Bar (Get-DownloadLine $Name $cur $rate $eta) $pct
                }
            }
        } catch {
            if (-not $S.Quiet) { Write-Host ''; Show-Cursor }
            throw "failed retrieving file '$([IO.Path]::GetFileName($Url))' from $(([Uri]$Url).Host): $($_.Exception.Message)"
        } finally {
            if ($out) { $out.Close() }
            if ($in) { $in.Close() }
            if ($resp) { $resp.Close() }
        }
        if (-not $S.Quiet) {
            $sec = [math]::Max($sw.Elapsed.TotalSeconds, 0.001)
            $el = [int]$sw.Elapsed.TotalSeconds
            Write-Bar (Get-DownloadLine $Name $cur ($cur / $sec) ('{0:00}:{1:00}' -f [math]::Floor($el / 60), ($el % 60))) 100
            Write-Host ''
            Show-Cursor
        }
    }

    function Get-Sha256([string]$Path) {
        $sha = [Security.Cryptography.SHA256]::Create()
        $fs = [IO.File]::OpenRead($Path)
        try { return ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLower() }
        finally { $fs.Close(); $sha.Dispose() }
    }

    # Unpacks the named files from a zip with nothing but DeflateStream (.NET 4.0)
    function Expand-ZipEntry([string]$Zip, [string]$Dest, [string[]]$Names) {
        if (-not (Test-Path -LiteralPath $Dest)) { New-Item -ItemType Directory -Path $Dest -Force | Out-Null }
        $done = @()
        $fs = [IO.File]::OpenRead($Zip)
        try {
            $br = New-Object IO.BinaryReader($fs)
            $tail = [int][math]::Min($fs.Length, 65558)
            $fs.Position = $fs.Length - $tail
            $buf = $br.ReadBytes($tail)
            $p = -1
            for ($i = $buf.Length - 22; $i -ge 0; $i--) {
                if ($buf[$i] -eq 0x50 -and $buf[$i + 1] -eq 0x4b -and $buf[$i + 2] -eq 5 -and $buf[$i + 3] -eq 6) { $p = $i; break }
            }
            if ($p -lt 0) { throw 'not a zip file' }
            $count = [BitConverter]::ToUInt16($buf, $p + 10)
            $cdSize = [BitConverter]::ToUInt32($buf, $p + 12)
            $cdOff = [BitConverter]::ToUInt32($buf, $p + 16)
            $fs.Position = $cdOff
            $cd = $br.ReadBytes([int]$cdSize)
            $o = 0
            for ($e = 0; $e -lt $count; $e++) {
                if ([BitConverter]::ToUInt32($cd, $o) -ne 0x02014b50) { throw 'corrupted zip directory' }
                $method = [BitConverter]::ToUInt16($cd, $o + 10)
                $csize = [BitConverter]::ToUInt32($cd, $o + 20)
                $usize = [BitConverter]::ToUInt32($cd, $o + 24)
                $nl = [BitConverter]::ToUInt16($cd, $o + 28)
                $xl = [BitConverter]::ToUInt16($cd, $o + 30)
                $cl = [BitConverter]::ToUInt16($cd, $o + 32)
                $lho = [BitConverter]::ToUInt32($cd, $o + 42)
                $name = [Text.Encoding]::UTF8.GetString($cd, $o + 46, $nl)
                $o += 46 + $nl + $xl + $cl
                $base = $name.Substring($name.LastIndexOf('/') + 1)
                if ($Names -notcontains $base) { continue }
                $fs.Position = $lho
                $lh = $br.ReadBytes(30)
                if ([BitConverter]::ToUInt32($lh, 0) -ne 0x04034b50) { throw "corrupted zip entry $name" }
                $fs.Position = $lho + 30 + [BitConverter]::ToUInt16($lh, 26) + [BitConverter]::ToUInt16($lh, 28)
                $data = $br.ReadBytes([int]$csize)
                $target = Join-Path $Dest $base
                $out = [IO.File]::Create($target)
                try {
                    if ($method -eq 0) { $out.Write($data, 0, $data.Length) }
                    elseif ($method -eq 8) {
                        $ms = New-Object IO.MemoryStream(, $data)
                        $ds = New-Object IO.Compression.DeflateStream($ms, [IO.Compression.CompressionMode]::Decompress)
                        $ds.CopyTo($out)
                        $ds.Close()
                    } else { throw "unsupported compression in $name" }
                } finally { $out.Close() }
                if ((Get-Item -LiteralPath $target).Length -ne $usize) { throw "$base is damaged (size mismatch)" }
                $done += $base
            }
        } finally { $fs.Close() }
        foreach ($n in $Names) { if ($done -notcontains $n) { throw "$n is missing from the package" } }
    }

    # Runs "EXE --version"; returns its output, or $null when it does not run here
    function Get-BinaryVersion([string]$Exe) {
        $psi = New-Object Diagnostics.ProcessStartInfo($Exe, '--version')
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        try { $p = [Diagnostics.Process]::Start($psi) } catch { return $null }
        if (-not $p.WaitForExit(20000)) { try { $p.Kill() } catch { }; return $null }
        if ($p.ExitCode -ne 0) { return $null }
        return $p.StandardOutput.ReadToEnd().Trim()
    }

    # ------------------------------------------------------------------------
    #  State of an existing install
    # ------------------------------------------------------------------------

    function Read-State {
        $S.Installed = $false
        $S.State = $null
        if (Test-Path -LiteralPath $StateFile) {
            try { $S.State = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json } catch { $S.State = $null }
            $S.Installed = $true
        } elseif ((Test-Path -LiteralPath (Join-Path $InstallDir 'hbbs.exe')) -or (Get-Service -Name $SvcHbbs -ErrorAction SilentlyContinue)) {
            $S.Installed = $true
        }
        if ($S.Installed -and -not $S.State) {
            $S.State = [pscustomobject]@{ Version = ''; Address = ''; Firewall = $false; AutoUpdate = $false; Date = ''; Key = '' }
            $exe = Join-Path $InstallDir 'hbbs.exe'
            if (Test-Path -LiteralPath $exe) {
                $v = Get-BinaryVersion $exe
                if ($v -match '\s(\S+)$') { $S.State.Version = $Matches[1] }
            }
        }
    }

    function Get-StateValue([string]$Name) {
        if ($S.State -and ($S.State.PSObject.Properties.Name -contains $Name)) { return $S.State.$Name }
        return $null
    }

    # Writes the state file, keeping the saved values that are not given
    function Save-State([hashtable]$Values) {
        $o = [ordered]@{ Version = ''; Address = ''; Firewall = $false; AutoUpdate = $false; Date = ''; Key = '' }
        foreach ($k in @($o.Keys)) {
            $v = Get-StateValue $k
            if ($null -ne $v) { $o[$k] = $v }
        }
        foreach ($k in $Values.Keys) { $o[$k] = $Values[$k] }
        $o['Date'] = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        ($o | ConvertTo-Json) | Set-Content -LiteralPath $StateFile -Encoding ASCII
        $S.State = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
    }

    # ------------------------------------------------------------------------
    #  Services
    # ------------------------------------------------------------------------

    function Get-SvcLine([string]$Name) {
        $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if (-not $svc) { return @("$Name ", 'not installed', 'Red', '') }
        $start = ''
        try { $start = " ($($svc.StartType) start)" } catch { }
        $color = if ($svc.Status -eq 'Running') { 'Green' } else { 'Red' }
        return @("$Name ", [string]$svc.Status, $color, $start)
    }

    function Get-RdiProcess([string]$Name) {
        $path = Join-Path $InstallDir "$Name.exe"
        return @(Get-Process -Name $Name -ErrorAction SilentlyContinue | Where-Object {
                try { $_.Path -eq $path } catch { $false }
            })
    }

    function Stop-RdiServices {
        foreach ($n in $SvcHbbr, $SvcHbbs) {
            $svc = Get-Service -Name $n -ErrorAction SilentlyContinue
            if ($svc -and $svc.Status -ne 'Stopped') {
                Stop-Service -Name $n -Force -ErrorAction SilentlyContinue
                try { $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30)) } catch { }
            }
        }
        foreach ($n in 'hbbs', 'hbbr', 'rustdesk-service', 'hbbs-service', 'hbbr-service') {
            Get-RdiProcess $n | Stop-Process -Force -ErrorAction SilentlyContinue
        }
        Start-Sleep -Milliseconds 500
    }

    # Compiles the service wrapper with the .NET Framework's own C# compiler
    function Build-ServiceWrapper([string]$OutFile) {
        $fw = if ([Environment]::Is64BitOperatingSystem) { 'Framework64' } else { 'Framework' }
        $csc = [IO.Path]::Combine($WinDir, 'Microsoft.NET', $fw, 'v4.0.30319', 'csc.exe')
        if (-not (Test-Path -LiteralPath $csc)) { throw ".NET Framework 4 is required (no $csc)" }
        $src = Join-Path $S.Work 'rustdesk-service.cs'
        [IO.File]::WriteAllText($src, $ServiceSource, (New-Object Text.UTF8Encoding $false))
        Invoke-Native $csc @('/nologo', '/target:exe', '/optimize+', "/out:$OutFile", '/reference:System.ServiceProcess.dll', $src) | Out-Null
        if (-not (Test-Path -LiteralPath $OutFile)) { throw 'the service wrapper was not built' }
    }

    function Register-RdiService([string]$Name, [string]$Description) {
        $svcName = "rustdesk-$Name"
        $bin = '"{0}" {1} "{2}"' -f $ServiceExe, $Name, $DataDir
        if (Get-Service -Name $svcName -ErrorAction SilentlyContinue) {
            Set-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName" -Name ImagePath -Value $bin
            Set-Service -Name $svcName -StartupType Automatic -DisplayName "RustDesk Server ($Name)" -Description $Description
        } else {
            New-Service -Name $svcName -BinaryPathName $bin -DisplayName "RustDesk Server ($Name)" -Description $Description -StartupType Automatic | Out-Null
        }
        # The wrapper restarts the program itself; these restart the wrapper
        Invoke-Native 'sc.exe' @('failure', $svcName, 'reset=', '3600', 'actions=', 'restart/5000/restart/10000/restart/30000') | Out-Null
    }

    function Start-RdiServices {
        Start-Service -Name $SvcHbbs
        $pub = Join-Path $DataDir 'id_ed25519.pub'
        for ($i = 0; $i -lt 60; $i++) {
            if ((Test-Path -LiteralPath $pub) -and (Get-Item -LiteralPath $pub).Length -gt 0) { break }
            Start-Sleep -Milliseconds 250
        }
        Start-Service -Name $SvcHbbr
    }

    # The services run, and so do hbbs.exe and hbbr.exe (the same processes for a few seconds)
    function Test-RdiServices {
        Start-Sleep -Seconds 3
        $before = @{}
        foreach ($n in 'hbbs', 'hbbr') {
            $svc = Get-Service -Name "rustdesk-$n"
            if ($svc.Status -ne 'Running') { throw "rustdesk-$n is $($svc.Status)" }
            $procs = Get-RdiProcess $n
            if ($procs.Count -eq 0) { throw "$n.exe is not running (see $LogDir\$n.log)" }
            $before[$n] = $procs[0].Id
        }
        Start-Sleep -Seconds 2
        foreach ($n in 'hbbs', 'hbbr') {
            if (-not (Get-Process -Id $before[$n] -ErrorAction SilentlyContinue)) { throw "$n.exe did not stay running (see $LogDir\$n.log)" }
        }
    }

    function Remove-RdiServices {
        Stop-RdiServices
        foreach ($n in $SvcHbbs, $SvcHbbr) {
            if (Get-Service -Name $n -ErrorAction SilentlyContinue) { Invoke-Native 'sc.exe' @('delete', $n) -NoThrow | Out-Null }
        }
    }

    function Write-ArgsFiles {
        [IO.File]::WriteAllText((Join-Path $InstallDir 'hbbs.args'), "-r $($S.Address) -k _", (New-Object Text.UTF8Encoding $false))
        [IO.File]::WriteAllText((Join-Path $InstallDir 'hbbr.args'), '-k _', (New-Object Text.UTF8Encoding $false))
    }

    # ------------------------------------------------------------------------
    #  Automatic updates: a scheduled task (SYSTEM, every 30 minutes)
    # ------------------------------------------------------------------------

    function Get-TaskFolder {
        $svc = New-Object -ComObject Schedule.Service
        $svc.Connect()
        return @($svc, $svc.GetFolder('\'))
    }

    function Register-UpdateTask {
        [IO.File]::WriteAllText($UpdaterScript, (Get-SelfText "`$RdiMode = 'update'`r`n"), (New-Object Text.UTF8Encoding $true))
        $ts = Get-TaskFolder
        $def = $ts[0].NewTask(0)
        $def.RegistrationInfo.Description = "Checks for a new RustDesk Server release every 30 minutes and installs it. $Marker."
        $def.RegistrationInfo.Author = $AppId
        $def.Principal.LogonType = 5
        $def.Principal.RunLevel = 1
        $def.Settings.Enabled = $true
        $def.Settings.StartWhenAvailable = $true
        $def.Settings.DisallowStartIfOnBatteries = $false
        $def.Settings.StopIfGoingOnBatteries = $false
        $def.Settings.ExecutionTimeLimit = 'PT30M'
        $def.Settings.MultipleInstances = 2
        $t = $def.Triggers.Create(1)
        $t.StartBoundary = (Get-Date).AddMinutes(2).ToString('s')
        $t.Repetition.Interval = 'PT30M'
        $t.Enabled = $true
        $b = $def.Triggers.Create(8)
        $b.Delay = 'PT5M'
        $b.Enabled = $true
        $a = $def.Actions.Create(0)
        $a.Path = $PsExe
        $a.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $UpdaterScript + '"'
        $a.WorkingDirectory = $InstallDir
        [void]$ts[1].RegisterTaskDefinition($TaskName, $def, 6, 'SYSTEM', $null, 5)
    }

    function Unregister-UpdateTask {
        try { $ts = Get-TaskFolder; $ts[1].DeleteTask($TaskName, 0) } catch { }
        if (Test-Path -LiteralPath $UpdaterScript) { Remove-Item -LiteralPath $UpdaterScript -Force -ErrorAction SilentlyContinue }
    }

    function Get-UpdateTaskState {
        try {
            $ts = Get-TaskFolder
            $task = $ts[1].GetTask($TaskName)
            if (-not $task.Enabled) { return 'disabled task' }
            return ('next check {0}' -f ([datetime]$task.NextRunTime).ToString('yyyy-MM-dd HH:mm'))
        } catch { return $null }
    }

    # One update check: installs the latest release when it is newer, and goes
    # back to the previous binaries when the new ones do not start.
    function Invoke-AutoUpdate {
        $S.Quiet = $true
        $S.Interactive = $false
        Read-State
        if (-not $S.Installed -or -not (Get-StateValue 'AutoUpdate')) { return 0 }
        if (-not (Lock-Db)) { return 0 }
        try {
            Enable-Tls12
            New-WorkDir
            Get-LatestRelease
            $cur = [string](Get-StateValue 'Version')
            if (-not (Test-Newer $S.Latest $cur)) { return 0 }
            Add-RdiLog "auto-update: $Pkg $cur -> $($S.Latest), upgrading"
            $zip = Join-Path $S.Work $S.Asset
            $pkgDir = Join-Path $S.Work 'pkg'
            Get-RemoteFile $S.AssetUrl $zip "$Pkg-$($S.Latest)" $S.AssetSize
            if ($S.AssetSha -and (Get-Sha256 $zip) -ne $S.AssetSha) { throw "$($S.Asset): sha256 mismatch" }
            Expand-ZipEntry $zip $pkgDir @('hbbs.exe', 'hbbr.exe', 'rustdesk-utils.exe')
            if (-not (Get-BinaryVersion (Join-Path $pkgDir 'hbbs.exe'))) { throw 'the new hbbs.exe does not run on this machine' }

            if (Test-Path -LiteralPath $BackupDir) { Remove-Item -LiteralPath $BackupDir -Recurse -Force }
            New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
            foreach ($f in 'hbbs.exe', 'hbbr.exe', 'rustdesk-utils.exe') {
                $p = Join-Path $InstallDir $f
                if (Test-Path -LiteralPath $p) { Copy-Item -LiteralPath $p -Destination $BackupDir -Force }
            }
            Stop-RdiServices
            try {
                foreach ($f in 'hbbs.exe', 'hbbr.exe', 'rustdesk-utils.exe') { Copy-Item -LiteralPath (Join-Path $pkgDir $f) -Destination $InstallDir -Force }
                Start-RdiServices
                Test-RdiServices
            } catch {
                Add-RdiLog "auto-update: $Pkg $($S.Latest) did not start ($($_.Exception.Message)), going back to $cur"
                Stop-RdiServices
                Get-ChildItem -LiteralPath $BackupDir -File | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $InstallDir -Force }
                Start-RdiServices
                return 1
            }
            Save-State @{ Version = $S.Latest }
            Add-RdiLog "auto-update: upgraded $Pkg $cur -> $($S.Latest)"
            return 0
        } catch {
            Add-RdiLog "auto-update: $($_.Exception.Message)"
            return 1
        } finally {
            if (Test-Path -LiteralPath $BackupDir) { Remove-Item -LiteralPath $BackupDir -Recurse -Force -ErrorAction SilentlyContinue }
            Remove-WorkDir
            Unlock-Db
        }
    }

    # ------------------------------------------------------------------------
    #  Firewall (Windows Defender Firewall)
    # ------------------------------------------------------------------------

    function Test-FirewallService {
        $fw = Get-Service -Name 'MpsSvc' -ErrorAction SilentlyContinue
        return [bool]($fw -and $fw.Status -eq 'Running')
    }

    function Open-Firewall {
        Close-Firewall
        Invoke-Native 'netsh.exe' @('advfirewall', 'firewall', 'add', 'rule', "name=$FwRuleTcp", 'dir=in', 'action=allow', 'protocol=TCP', "localport=$TcpPorts", 'profile=any') | Out-Null
        Invoke-Native 'netsh.exe' @('advfirewall', 'firewall', 'add', 'rule', "name=$FwRuleUdp", 'dir=in', 'action=allow', 'protocol=UDP', "localport=$UdpPorts", 'profile=any') | Out-Null
    }

    function Close-Firewall {
        foreach ($r in $FwRuleTcp, $FwRuleUdp) {
            Invoke-Native 'netsh.exe' @('advfirewall', 'firewall', 'delete', 'rule', "name=$r") -NoThrow | Out-Null
        }
    }

    # ------------------------------------------------------------------------
    #  Conflicts
    # ------------------------------------------------------------------------

    # "port/proto  program (pid N)" for every RustDesk port held by another program
    function Get-PortConflicts {
        $list = @()
        $tcp = @(); $udp = @()
        try {
            $tcp = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.LocalPort -ge 21115 -and $_.LocalPort -le 21119 })
            $udp = @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue | Where-Object { $_.LocalPort -eq 21116 })
        } catch { return @() }
        foreach ($pair in @(@($tcp, 'tcp'), @($udp, 'udp'))) {
            foreach ($c in $pair[0]) {
                if (-not $c) { continue }
                $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
                $path = ''
                try { $path = $p.Path } catch { }
                if ($path -and $path.StartsWith($InstallDir, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $pname = if ($p) { $p.ProcessName } else { 'unknown program' }
                $list += ('{0}/{1}  {2} (pid {3})' -f $c.LocalPort, $pair[1], $pname, $c.OwningProcess)
            }
        }
        return @($list | Sort-Object -Unique)
    }

    function Get-ServicePath([string]$Name) {
        try {
            $v = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$Name" -Name ImagePath -ErrorAction Stop
            return [string]$v.ImagePath
        } catch { return $null }
    }

    function Test-Conflicts {
        Plain 'looking for conflicting packages...'
        foreach ($n in $SvcHbbs, $SvcHbbr) {
            $path = Get-ServicePath $n
            if ($path -and ($path.IndexOf($InstallDir, [StringComparison]::OrdinalIgnoreCase) -lt 0)) {
                Err 'failed to prepare transaction (conflicting packages)'
                Plain ":: $Pkg and the service '$n' ($path) are in conflict"
                Plain '   remove the existing RustDesk Server installation first'
                throw 'RDI_ABORT'
            }
        }
        $c = Get-PortConflicts
        if ($c.Count -gt 0) {
            Warn 'the RustDesk ports are already in use by other programs:'
            foreach ($l in $c) { Plain "    $l" }
            if (-not (Read-YesNo 'Continue anyway?' $false)) { Quit 1 }
        }
    }

    # ------------------------------------------------------------------------
    #  Install
    # ------------------------------------------------------------------------

    function Test-Newer([string]$A, [string]$B) {
        if (-not $B) { return $true }
        try { return ([version]($A -replace '[^0-9.]', '')) -gt ([version]($B -replace '[^0-9.]', '')) } catch { return $false }
    }

    function Show-InstalledMenu {
        $cur = [string](Get-StateValue 'Version')
        if (-not $cur) { $cur = '(unknown version)' }
        if ($S.Latest -and (Test-Newer $S.Latest $cur)) {
            Msg "$Pkg $cur is installed, $($S.Latest) is available"
            Plain ':: There are 4 actions available:'
            Plain "   1) upgrade to $($S.Latest)  2) show info  3) uninstall  4) quit"
            $def = 1
        } else {
            Msg "$Pkg $cur is already installed and up to date"
            Plain ':: There are 4 actions available:'
            Plain '   1) reinstall  2) show info  3) uninstall  4) quit'
            $def = 2
        }
        if (-not $S.Latest) { Plain '   (the latest release could not be checked, reinstall is unavailable)' }
        switch (Read-Number $def 4) {
            1 { if (-not $S.Latest) { Die 'cannot reinstall without the release information' } }
            2 { Write-Host ''; Show-Info; Quit 0 }
            3 { $S.Mode = 'uninstall'; Invoke-Uninstall; Quit 0 }
            4 { Quit 0 }
        }
    }

    function Read-Config {
        Write-Host ''
        $def = [string](Get-StateValue 'Address')
        if (-not $def) { $def = Get-PublicIP }
        while ($true) {
            $a = Read-Input 'Server address (public IP or domain name clients will connect to)' $def
            if (-not $a) { Err 'an address is required' }
            elseif ($a -notmatch '^[A-Za-z0-9._:\[\]-]+$' -or $a.StartsWith('-')) { Err "invalid address: '$a' (use an IP address or a domain name)" }
            else { $S.Address = $a; break }
            if (-not $S.Interactive) { throw 'RDI_ABORT' }
        }
        $S.Firewall = $false
        if (Test-FirewallService) {
            $S.Firewall = Read-YesNo "Open ports $TcpPorts/tcp and $UdpPorts/udp in Windows Firewall?" $true
        } else {
            Warn 'Windows Firewall is not running; if another firewall is installed, open the ports in it'
        }
    }

    function Show-Summary {
        Write-Host ''
        Write-Host 'Packages (1) ' -ForegroundColor White -NoNewline
        Plain "$Pkg-$($S.Latest)-x86_64"
        Write-Host ''
        $rows = @()
        if ($S.AssetSize -gt 0) { $rows += , @('Total Download Size:', (Format-Size $S.AssetSize)) }
        $rows += , @('Install Path:', $InstallDir)
        $rows += , @('Data Path:', $DataDir)
        $rows += , @('Services:', "$SvcHbbs, $SvcHbbr (Windows services)")
        $rows += , @('Server Address:', $S.Address)
        if ($S.Firewall) { $rows += , @('Firewall:', "Windows Firewall (open $TcpPorts/tcp, $UdpPorts/udp)") }
        foreach ($r in $rows) { Write-Host ('{0,-24}' -f $r[0]) -ForegroundColor White -NoNewline; Plain $r[1] }
        $verb = 'installation'
        $S.Action = 'install'
        if ($S.Installed) {
            if ([string](Get-StateValue 'Version') -eq $S.Latest) { $verb = 'reinstallation'; $S.Action = 'reinstall' }
            else { $verb = 'upgrade'; $S.Action = 'upgrade' }
        }
        Write-Host ''
        return (Read-YesNo "Proceed with ${verb}?" $true)
    }

    function Invoke-Install {
        Msg 'Synchronizing package databases...'
        $synced = Invoke-Step " $Pkg" { Get-LatestRelease }
        if (-not $synced) {
            if (-not $S.Installed) { Die 'failed to synchronize all databases' }
            Warn 'failed to synchronize all databases'
            $S.Latest = $null
        }
        if ($S.Installed) { Show-InstalledMenu }

        Read-Config
        Write-Host ''
        Plain 'resolving dependencies...'
        Test-Conflicts
        if (-not (Show-Summary)) { Quit 0 }

        $zip = Join-Path $S.Work $S.Asset
        $pkgDir = Join-Path $S.Work 'pkg'
        $wrapper = Join-Path $S.Work 'rustdesk-service.exe'
        Msg 'Retrieving packages...'
        try { Get-RemoteFile $S.AssetUrl $zip "$Pkg-$($S.Latest)" $S.AssetSize }
        catch {
            Err $_.Exception.Message
            Die 'failed to commit transaction (failed to retrieve some files)'
        }

        $ok = Invoke-Step '(1/5) checking package integrity' {
            if ($S.AssetSha -and (Get-Sha256 $zip) -ne $S.AssetSha) { throw "$($S.Asset): sha256 mismatch" }
        }
        if (-not $ok) { Die 'failed to commit transaction (invalid or corrupted package)' }

        $ok = Invoke-Step '(2/5) loading package files' {
            Expand-ZipEntry $zip $pkgDir @('hbbs.exe', 'hbbr.exe', 'rustdesk-utils.exe')
            if (-not (Get-BinaryVersion (Join-Path $pkgDir 'hbbs.exe'))) {
                throw 'hbbs.exe does not run on this version of Windows (RustDesk Server needs Windows 10 / Server 2016 or newer)'
            }
        }
        if (-not $ok) { Die 'failed to commit transaction (could not load the package files)' }

        $ok = Invoke-Step '(3/5) building the service wrapper' { Build-ServiceWrapper $wrapper }
        if (-not $ok) { Die 'failed to commit transaction (could not build the service wrapper)' }

        $ok = Invoke-Step '(4/5) checking for file conflicts' {
            foreach ($f in 'hbbs.exe', 'hbbr.exe') {
                $p = Join-Path $InstallDir $f
                if ((Test-Path -LiteralPath $p) -and -not $S.Installed) { throw "$p exists in filesystem (not created by $AppId)" }
            }
        }
        if (-not $ok) { Die 'failed to commit transaction (conflicting files)' }

        $ok = Invoke-Step '(5/5) checking available disk space' {
            $need = (Get-ChildItem -LiteralPath $pkgDir -Recurse -File | Measure-Object -Property Length -Sum).Sum
            $drive = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($InstallDir))
            if ($drive.AvailableFreeSpace -lt ($need + 20MB)) { throw "not enough free disk space on $($drive.Name)" }
        }
        if (-not $ok) { Die 'failed to commit transaction (not enough free disk space)' }

        if ($S.Installed) {
            Msg 'Running pre-transaction hooks...'
            [void](Invoke-Hook '(1/1) Stopping RustDesk Server services...' { Stop-RdiServices })
        }

        Msg 'Processing package changes...'
        $verb = switch ($S.Action) { 'upgrade' { 'upgrading' } 'reinstall' { 'reinstalling' } default { 'installing' } }
        $ok = Invoke-Step "(1/1) $verb $Pkg" {
            foreach ($d in $InstallDir, $DataDir, $LogDir) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
            $files = @(Get-ChildItem -LiteralPath $pkgDir -File) + @(Get-Item -LiteralPath $wrapper)
            foreach ($src in $files) {
                $dst = Join-Path $InstallDir $src.Name
                for ($i = 0; ; $i++) {
                    try { Copy-Item -LiteralPath $src.FullName -Destination $dst -Force; break }
                    catch { if ($i -ge 10) { throw }; Start-Sleep -Milliseconds 500 }
                }
            }
            # Files left by earlier WinSW based versions
            foreach ($f in 'hbbs-service.exe', 'hbbs-service.xml', 'hbbr-service.exe', 'hbbr-service.xml') {
                $p = Join-Path $InstallDir $f
                if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
            }
        }
        if (-not $ok) { Die 'failed to commit transaction (could not install the files)' }
        Add-RdiLog "$($S.Action) $Pkg ($($S.Latest))"

        Msg 'Running post-transaction hooks...'
        $hooks = @('acl', 'services')
        if ($S.Firewall) { $hooks += 'firewall' }
        elseif (Get-StateValue 'Firewall') { $hooks += 'oldfirewall' }
        $hooks += 'start'
        $n = $hooks.Count
        for ($i = 0; $i -lt $n; $i++) {
            $label = '({0}/{1})' -f ($i + 1), $n
            switch ($hooks[$i]) {
                'acl' {
                    $ok = Invoke-Hook "$label Securing the data directory..." {
                        # Keys and database: SYSTEM and Administrators only (by SID, any language)
                        Invoke-Native 'icacls.exe' @($DataDir, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', '/T', '/C', '/Q') | Out-Null
                    }
                    if (-not $ok) { Warn "could not restrict access to $DataDir" }
                }
                'services' {
                    $ok = Invoke-Hook "$label Registering Windows services..." {
                        Write-ArgsFiles
                        Register-RdiService 'hbbs' "RustDesk ID/Rendezvous Server. $Marker."
                        Register-RdiService 'hbbr' "RustDesk Relay Server. $Marker."
                    }
                    if (-not $ok) { Die 'could not register the Windows services' }
                }
                'firewall' {
                    $ok = Invoke-Hook "$label Opening firewall ports (Windows Firewall)..." { Open-Firewall }
                    if (-not $ok) { Warn 'could not add the firewall rules, add them manually'; $S.Firewall = $false }
                }
                'oldfirewall' { [void](Invoke-Hook "$label Removing old firewall rules (Windows Firewall)..." { Close-Firewall }) }
                'start' {
                    Save-State @{ Version = $S.Latest; Address = $S.Address; Firewall = $S.Firewall }
                    $ok = Invoke-Hook "$label Starting services..." { Start-RdiServices; Test-RdiServices }
                    if (-not $ok) { Die "the services failed to start (see: $LogDir)" }
                }
            }
        }
        $key = ''
        $pub = Join-Path $DataDir 'id_ed25519.pub'
        if (Test-Path -LiteralPath $pub) { $key = (Get-Content -LiteralPath $pub -Raw).Trim() }
        Save-State @{ Key = $key }
        Add-RdiLog "services started, address $($S.Address)"

        # Automatic updates, asked at the end
        Write-Host ''
        $def = (-not $S.Installed) -or [bool](Get-StateValue 'AutoUpdate')
        if (Read-YesNo 'Keep RustDesk Server updated automatically (checks for a new release every 30 minutes)?' $def) {
            $ok = Invoke-Hook '(1/1) Enabling automatic updates...' { Register-UpdateTask }
            if ($ok) { Save-State @{ AutoUpdate = $true }; Add-RdiLog 'automatic updates enabled' }
            else { Warn 'could not enable automatic updates' }
        } else {
            [void](Invoke-Hook '(1/1) Disabling automatic updates...' { Unregister-UpdateTask })
            Save-State @{ AutoUpdate = $false }
        }

        Read-State
        Write-Host ''
        Msg2 "RustDesk Server $($S.Latest) is up and running"
        Write-Host ''
        Show-Info
    }

    # ------------------------------------------------------------------------
    #  Info
    # ------------------------------------------------------------------------

    function Get-ImportString([string]$Address, [string]$Key) {
        $json = '{"host":"' + $Address + '","relay":"' + $Address + '","api":"","key":"' + $Key + '"}'
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)).Replace('+', '-').Replace('/', '_')
        $chars = $b64.ToCharArray()
        [array]::Reverse($chars)
        return -join $chars
    }

    function Write-Field([string]$Name, [string]$Value) {
        Write-Host ('{0,-16}' -f $Name) -ForegroundColor White -NoNewline
        Write-Host ": $Value"
    }

    function Show-Info {
        $ver = [string](Get-StateValue 'Version')
        $addr = [string](Get-StateValue 'Address')
        $key = [string](Get-StateValue 'Key')
        if (-not $key) {
            try { $key = (Get-Content -LiteralPath (Join-Path $DataDir 'id_ed25519.pub') -Raw -ErrorAction Stop).Trim() } catch { $key = '' }
        }
        Write-Field 'Name' $Pkg
        Write-Field 'Version' $(if ($ver) { $ver } else { 'unknown' })
        Write-Field 'Architecture' $S.Arch
        Write-Field 'URL' $GhUrl
        Write-Field 'Install Path' $InstallDir
        Write-Field 'Data Path' "$DataDir (keys and database)"
        $first = $true
        foreach ($n in $SvcHbbs, $SvcHbbr) {
            $l = Get-SvcLine $n
            if ($first) { Write-Host ('{0,-16}' -f 'Services') -ForegroundColor White -NoNewline; Write-Host ': ' -NoNewline; $first = $false }
            else { Write-Host (' ' * 18) -NoNewline }
            Write-Host $l[0] -NoNewline
            Write-Host $l[1] -ForegroundColor $l[2] -NoNewline
            Write-Host $l[3]
        }
        Write-Field 'Run As' 'LocalSystem'
        Write-Field 'Ports' "$TcpPorts/tcp  $UdpPorts/udp"
        if (Get-StateValue 'Firewall') { Write-Field 'Firewall' 'Windows Firewall (ports opened)' }
        else { Write-Field 'Firewall' 'not managed (make sure the ports above are reachable)' }
        if (Get-StateValue 'AutoUpdate') {
            $t = Get-UpdateTaskState
            if ($t) { Write-Field 'Auto Update' "enabled, checks every 30 minutes ($t)" }
            else { Write-Field 'Auto Update' "enabled, checks every 30 minutes (task '$TaskName')" }
        } else {
            Write-Field 'Auto Update' 'disabled (re-run the installer to enable it)'
        }
        $date = [string](Get-StateValue 'Date')
        Write-Field 'Install Date' $(if ($date) { $date } else { 'unknown' })
        Write-Field 'Logs' "$LogDir, $InstallerLog"
        Write-Host ''
        Msg 'Client settings (RustDesk > Settings > Network > ID/Relay server)'
        Write-Field 'ID Server' $(if ($addr) { $addr } else { 'unknown' })
        Write-Field 'Relay Server' $(if ($addr) { $addr } else { 'unknown' })
        Write-Field 'API Server' '(leave empty)'
        Write-Field 'Key' $(if ($key) { $key } else { 'not generated yet (start the services)' })
        if ($key -and $addr) {
            Write-Host ''
            Msg 'Import string (copy it, then use "Import server config" in the same settings page)'
            Write-Host (Get-ImportString $addr $key) -ForegroundColor Cyan
        }
        Write-Host ''
    }

    # ------------------------------------------------------------------------
    #  Uninstall
    # ------------------------------------------------------------------------

    function Invoke-Uninstall {
        if (-not $S.Installed) { Err "target not found: $Pkg"; Quit 1 }
        Plain 'checking dependencies...'
        $size = 0
        if (Test-Path -LiteralPath $InstallDir) {
            $size = (Get-ChildItem -LiteralPath $InstallDir -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
        }
        $ver = [string](Get-StateValue 'Version')
        if (-not $ver) { $ver = 'unknown' }
        Write-Host ''
        Write-Host 'Packages (1) ' -ForegroundColor White -NoNewline
        Plain "$Pkg-$ver"
        Write-Host ''
        Write-Host ('{0,-24}' -f 'Total Removed Size:') -ForegroundColor White -NoNewline
        Plain (Format-Size $size)
        Write-Host ''
        if (-not (Read-YesNo 'Do you want to remove these packages?' $true)) { Quit 0 }
        $purge = $false
        if (Test-Path -LiteralPath $DataDir) {
            Warn "$DataDir holds the server key; without it every client needs the new key"
            $purge = Read-YesNo "Also delete the keys and database in ${DataDir}?" $false
        }

        Msg 'Processing package changes...'
        $ok = Invoke-Step "(1/1) removing $Pkg" {
            Unregister-UpdateTask
            Remove-RdiServices
            for ($i = 0; ; $i++) {
                try {
                    if (Test-Path -LiteralPath $InstallDir) { Remove-Item -LiteralPath $InstallDir -Recurse -Force }
                    break
                } catch { if ($i -ge 20) { throw }; Start-Sleep -Milliseconds 500 }
            }
        }
        if (-not $ok) { Warn "could not remove $InstallDir completely, delete it after a reboot" }
        Add-RdiLog "removed $Pkg ($ver)"

        $hooks = @()
        if (Get-StateValue 'Firewall') { $hooks += 'firewall' }
        if ($purge) { $hooks += 'purge' }
        if ($hooks.Count -gt 0) {
            Msg 'Running post-transaction hooks...'
            $n = $hooks.Count
            for ($i = 0; $i -lt $n; $i++) {
                $label = '({0}/{1})' -f ($i + 1), $n
                switch ($hooks[$i]) {
                    'firewall' { [void](Invoke-Hook "$label Removing firewall rules (Windows Firewall)..." { Close-Firewall }) }
                    'purge' { [void](Invoke-Hook "$label Deleting keys and database..." { Remove-Item -LiteralPath $DataDir -Recurse -Force }) }
                }
            }
        }
        if (-not $purge) { Warn "$DataDir was kept (key and database), reinstalling will reuse it" }
        $S.Installed = $false
        Write-Host ''
        Msg2 'RustDesk Server has been removed'
        Write-Host ''
    }

    # ------------------------------------------------------------------------
    #  Main
    # ------------------------------------------------------------------------

    function Invoke-RdiMain {
        # The scheduled update task runs this same script in update mode
        if ($RdiForcedMode -eq 'update') { return (Invoke-AutoUpdate) }

        foreach ($a in $RdiArgs) {
            if ($a -eq '--uninstall') { $S.Mode = 'uninstall' }
            else {
                Err "unrecognized option '$a'"
                Plain "usage:  $AppId [--uninstall]"
                return 1
            }
        }
        Show-Banner
        if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
            Err 'this script is for Windows, use rustdesk-installer.sh on Linux'
            return 1
        }
        if ($PSVersionTable.PSVersion.Major -lt 3) {
            Err 'PowerShell 3.0 or newer is required'
            return 1
        }
        try { if ([Console]::IsInputRedirected) { $S.Interactive = $false } } catch { }
        if (-not [Environment]::UserInteractive) { $S.Interactive = $false }
        Update-Cols
        Enable-Tls12

        $arch = $env:PROCESSOR_ARCHITECTURE
        if ($env:PROCESSOR_ARCHITEW6432) { $arch = $env:PROCESSOR_ARCHITEW6432 }
        switch ($arch) {
            'AMD64' { }
            'ARM64' { Warn 'RustDesk Server is built for x86_64, it runs here through x64 emulation (Windows 11 on ARM)' }
            default { Err "unsupported architecture: $arch (RustDesk Server for Windows is built for x86_64)"; return 1 }
        }
        $os = [Environment]::OSVersion.Version
        if ($os.Major -lt 10) {
            Warn "RustDesk Server supports Windows 10 / Server 2016 and newer, this is Windows $($os.Major).$($os.Minor); the installer checks that it runs here"
        }

        if (-not (Test-Admin)) {
            try { $code = Invoke-Elevated } catch { return 1 }
            if ($code -ne 0) {
                Err "the elevated installer exited with code $code"
                return $code
            }
            Read-State
            if ($S.Installed) {
                Write-Host ''
                Msg2 'RustDesk Server info (also shown in the elevated window)'
                Write-Host ''
                Show-Info
            }
            return 0
        }

        # Keep Windows from showing "entry point not found" dialogs when the
        # test run of hbbs.exe meets an old Windows
        if ($os.Major -lt 10) {
            try {
                Add-Type -Namespace RdiNative -Name Kernel32 -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetErrorMode(uint mode);'
                [void][RdiNative.Kernel32]::SetErrorMode(0x8003)
            } catch { }
        }

        try {
            if (-not (Lock-Db)) {
                Err 'failed to init transaction (unable to lock database)'
                Err 'could not lock database: another rustdesk-installer is running'
                return 1
            }
            New-WorkDir
            if (-not $S.Interactive) { Warn 'no interactive console, using the default answers' }
            Add-RdiLog "$AppId $AppVersion started ($($S.Mode))"
            Read-State
            if ($S.Mode -eq 'uninstall') { Invoke-Uninstall } else { Invoke-Install }
            return 0
        } catch {
            $m = $_.Exception.Message
            if ($m -eq 'RDI_QUIT') { return $S.Code }
            if ($m -ne 'RDI_ABORT') { Err $m }
            return 1
        } finally {
            Show-Cursor
            Remove-WorkDir
            Unlock-Db
        }
    }

    $code = 1
    try { $code = [int](Invoke-RdiMain | Select-Object -Last 1) } catch { Err $_.Exception.Message }
    if ($RdiIsChild) {
        Write-Host ''
        Write-Host '==>' -ForegroundColor Green -NoNewline
        Write-Host ' Press Enter to close this window...' -ForegroundColor White -NoNewline
        try { [void](Read-Host) } catch { }
    }
    $global:LASTEXITCODE = [int]$code
}

& $RustDeskInstaller @args
if ($MyInvocation.MyCommand.CommandType -eq 'ExternalScript' -and $MyInvocation.MyCommand.Name -like 'rustdesk-installer*.ps1') {
    exit $global:LASTEXITCODE
}
