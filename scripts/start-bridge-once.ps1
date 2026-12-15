param(
    [string]$Shortcut,
    [ValidateRange(1, 300)][int]$WaitSeconds = 60
)

function Get-BridgeShortcutKey([string]$Binding) {
    $parts = ($Binding -replace '\s', '').ToUpperInvariant().Split('+')
    if ($parts.Count -eq 4 -and $parts -contains 'CTRL' -and $parts -contains 'ALT' -and
        $parts -contains 'SHIFT' -and $parts[-1] -cmatch '^([A-Z]|F([1-9]|1[0-2]))$') {
        return $parts[-1]
    }
}

function Confirm-BridgeShortcut([string]$Key, [datetime]$Started) {
    $file = Join-Path $env:APPDATA 'Dreamtonics\Synthesizer V Studio 2\settings\settings.xml'
    if ((Get-Item -LiteralPath $file).LastWriteTime -gt $Started) {
        throw 'SynthV settings changed since launch. Restart SynthV or start the Bridge manually.'
    }
    $settings = New-Object System.Xml.XmlDocument
    $settings.XmlResolver = $null
    $settings.Load($file)
    $start = @($settings.SelectNodes('//Scripts/ScriptItem[@name="Start SynthV Agent Bridge"]'))
    $matchesKey = @($settings.SelectNodes('//ScriptItem[@keyMapping]') | Where-Object {
        (Get-BridgeShortcutKey $_.GetAttribute('keyMapping')) -eq $Key
    })
    if ($start.Count -ne 1 -or $matchesKey.Count -ne 1 -or $matchesKey[0] -ne $start[0]) {
        throw 'Bind this shortcut only to Start SynthV Agent Bridge, save settings and restart SynthV.'
    }
    foreach ($keyboard in $settings.SelectNodes('//Keyboard[@keyMapping]')) {
        $mapping = $keyboard.GetAttribute('keyMapping')
        if (-not $mapping) { continue }
        $commands = New-Object System.Xml.XmlDocument
        $commands.XmlResolver = $null
        $commands.LoadXml($mapping)
        foreach ($attribute in $commands.SelectNodes('//@*')) {
            if ((Get-BridgeShortcutKey $attribute.Value) -eq $Key) {
                throw 'This shortcut also occurs in the SynthV keyboard settings. Start the Bridge manually.'
            }
        }
    }
}

function Get-BridgeStartState([string]$Prefix, [long]$ProcessStartMs) {
    if (Test-Path -LiteralPath "$Prefix.stop") {
        throw 'A stop request is pending. Start the Bridge manually.'
    }
    $session = $null
    if (Test-Path -LiteralPath "$Prefix.session.json") {
        $session = Get-Content -LiteralPath "$Prefix.session.json" -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $session.token -or $session.startedAtEpochMs -isnot [long] -or $session.startedAtEpochMs -le 0) {
            return 'uncertain'
        }
    }
    if (Test-Path -LiteralPath "$Prefix.status.json") {
        $status = Get-Content -LiteralPath "$Prefix.status.json" -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($status.protocolVersion -ne 3 -or $status.updatedAtEpochMs -isnot [long] -or $status.updatedAtEpochMs -le 0 -or
            [IO.Path]::GetFullPath($status.ipcDirectory).TrimEnd('\', '/') -ne (Split-Path $Prefix).TrimEnd('\', '/')) {
            throw 'Unrecognized Bridge status. Check the IPC directory and start manually.'
        }
        # Lua timestamps have one-second resolution. Treat the whole launch second as current.
        if ($status.updatedAtEpochMs -ge $ProcessStartMs) {
            if ($status.state -eq 'stopped') { throw 'The Bridge was stopped. Start it manually to resume.' }
            $age = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $status.updatedAtEpochMs
            if ($status.state -eq 'running' -and $age -ge 0 -and $age -le 5000 -and
                $session -and $session.token -ceq $status.sessionToken -and
                $session.startedAtEpochMs -ge $ProcessStartMs -and
                $session.startedAtEpochMs -le $status.updatedAtEpochMs) { return 'ready' }
            return 'uncertain'
        }
        # A previous editor can exit without clearing its session and last heartbeat.
        if ($session -and $session.token -ceq $status.sessionToken -and
            $session.startedAtEpochMs -le $status.updatedAtEpochMs) { return 'start' }
    }
    if ($session) { return 'uncertain' }
    return 'start'
}

function Initialize-BridgeKeyboard {
    if ('SynthVBridgeKey' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class SynthVBridgeKey {
    [StructLayout(LayoutKind.Sequential)]
    struct Keyboard {
        public ushort key, scan;
        public uint flags, time;
        public UIntPtr extra;
        // INPUT also reserves room for the larger mouse payload on both x86 and x64.
        public uint padding1, padding2;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Input { public uint type; public Keyboard keyboard; }
    [DllImport("user32.dll")] static extern uint SendInput(uint count, Input[] inputs, int size);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr window);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();

    public static void Press(IntPtr window, uint processId, ushort key) {
        ushort[] keys = { 0x11, 0x12, 0x10, key };
        Input[] inputs = new Input[8];
        for (int i = 0; i < keys.Length; i++) {
            inputs[i].type = inputs[7-i].type = 1;
            inputs[i].keyboard.key = inputs[7-i].keyboard.key = keys[i];
            inputs[7-i].keyboard.flags = 2;
        }
        for (int i = 1; i < 255; i++)
            if (GetAsyncKeyState(i) < 0) throw new InvalidOperationException("Release all keys and try again.");
        uint owner;
        if (GetWindowThreadProcessId(window, out owner) == 0 || owner != processId ||
            !IsWindowEnabled(window) || GetForegroundWindow() != window)
            throw new InvalidOperationException("SynthV lost focus. Start the Bridge manually.");
        if (SendInput(8, inputs, Marshal.SizeOf(typeof(Input))) != 8)
            throw new InvalidOperationException("Windows did not accept the shortcut. Check SynthV manually.");
    }
}
'@
}

function Get-BridgeEditor {
    $editors = @(Get-Process -Name 'synthv-studio','Synthesizer V Studio 2 Pro' -ErrorAction SilentlyContinue)
    if ($editors.Count -gt 1) { throw 'Multiple SynthV processes. Start the Bridge manually.' }
    if ($editors.Count -eq 1 -and $editors[0].MainWindowHandle -ne 0 -and
        $editors[0].MainWindowTitle -like 'Synthesizer V Studio 2 Pro*') { return $editors[0] }
}

function Test-BridgeForeground($Editor) {
    return [SynthVBridgeKey]::GetForegroundWindow() -eq $Editor.MainWindowHandle
}

function Send-BridgeShortcut($Editor, [int]$VirtualKey) {
    [SynthVBridgeKey]::Press($Editor.MainWindowHandle, $Editor.Id, $VirtualKey)
}

function Invoke-BridgeStartOnce([string]$Shortcut, [int]$WaitSeconds) {
    $ErrorActionPreference = 'Stop'
    $key = Get-BridgeShortcutKey $Shortcut
    if (-not $key) { throw 'Use -Shortcut Ctrl+Alt+Shift+F12 or your bound Ctrl+Alt+Shift plus F1-F12 or A-Z.' }
    $directory = $env:SYNTHV_AGENT_BRIDGE_DIR
    if (-not $directory) { $directory = $env:TEMP }
    if (-not $directory) { $directory = $env:TMP }
    if (-not [IO.Path]::IsPathRooted($directory) -or
        ($env:OS -eq 'Windows_NT' -and $directory -notmatch '^[a-z]:[\\/]') -or
        -not (Test-Path -LiteralPath $directory -PathType Container)) {
        throw 'Specify an existing absolute local IPC directory in SYNTHV_AGENT_BRIDGE_DIR.'
    }
    $prefix = Join-Path ([IO.Path]::GetFullPath($directory)) 'synthv-agent-bridge'
    $virtualKey = if ($key.Length -eq 1) { [int][char]$key } else { 0x6F + [int]$key.Substring(1) }
    $created = $false
    $mutex = [Threading.Mutex]::new($false, 'Local\SynthVAgentBridgeStartOnce', [ref]$created)
    try {
        if (-not $created) { throw 'Another Bridge startup helper is running.' }
        Initialize-BridgeKeyboard
        Write-Output "Waiting up to $WaitSeconds seconds. Focus the SynthV Studio 2 Pro main window and release all keys."
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $target = $null
        $observeOnly = $false
        while ($clock.Elapsed.TotalSeconds -lt $WaitSeconds) {
            Start-Sleep -Milliseconds 300
            $editor = Get-BridgeEditor
            if ($target -and ($editor.Id -ne $target.Id -or $editor.StartTime -ne $target.StartTime -or
                $editor.MainWindowHandle -ne $target.MainWindowHandle)) {
                throw 'The SynthV window changed. Check the Bridge manually.'
            }
            if (-not $editor) { continue }
            $started = ([DateTimeOffset]$editor.StartTime).ToUnixTimeSeconds() * 1000
            $state = Get-BridgeStartState $prefix $started
            if ($state -eq 'ready') {
                Write-Output 'Bridge running. Protocol v3 heartbeat confirmed.'
                return
            }
            if ($state -eq 'uncertain') { $observeOnly = $true }
            if ($observeOnly) { continue }
            if (-not $target) {
                $target = $editor
                continue
            }
            if ((Get-Date) -lt $editor.StartTime.AddSeconds(5) -or -not (Test-BridgeForeground $editor)) { continue }
            Confirm-BridgeShortcut $key $editor.StartTime
            if ((Get-BridgeStartState $prefix $started) -ne 'start') {
                $observeOnly = $true
                continue
            }
            Send-BridgeShortcut $editor $virtualKey
            $observeOnly = $true
            Write-Output 'Shortcut sent once. Waiting for a Bridge heartbeat.'
        }
        throw 'No confirmed Bridge heartbeat before timeout. Check SynthV and the IPC directory, then start manually.'
    } finally {
        $mutex.Dispose()
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if ($env:OS -ne 'Windows_NT') { throw 'This shortcut helper requires Windows.' }
    Invoke-BridgeStartOnce $Shortcut $WaitSeconds
}
