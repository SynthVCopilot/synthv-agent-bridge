import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

test("one-shot Bridge startup respects existing sessions, focus, stop and shortcut ownership", async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), "bridge-start-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const probe = String.raw`
    $ErrorActionPreference = 'Stop'
    . ./scripts/start-bridge-once.ps1
    $prefix = Join-Path $env:SYNTHV_AGENT_BRIDGE_DIR 'synthv-agent-bridge'
    $settingsFile = Join-Path $env:APPDATA 'Dreamtonics\Synthesizer V Studio 2\settings\settings.xml'
    $null = New-Item -ItemType Directory -Path (Split-Path $settingsFile)
    $start = '<ScriptItem name="Start SynthV Agent Bridge" keyMapping="ctrl + alt + shift + F12"/>'
    $binding = 'Ctrl+Alt+Shift+F12'
    $editor = [pscustomobject]@{
        Id = 21
        StartTime = (Get-Date).AddMinutes(-2)
        MainWindowHandle = 42
        MainWindowTitle = 'Synthesizer V Studio 2 Pro'
    }
    function Set-FixtureSettings([string]$Extra) {
        Set-Content -LiteralPath $settingsFile -Value "<Scripts>$start$Extra</Scripts>" -Encoding UTF8
        (Get-Item -LiteralPath $settingsFile).LastWriteTime = $editor.StartTime.AddMinutes(-1)
    }
    function Set-FixtureHeartbeat([string]$State, [string]$Token, [int]$AgeSeconds = 0) {
        $now = [DateTimeOffset]::UtcNow.AddSeconds(-$AgeSeconds).ToUnixTimeMilliseconds()
        @{ token = $Token; startedAtEpochMs = $now - 500 } |
            ConvertTo-Json | Set-Content -LiteralPath "$prefix.session.json" -Encoding UTF8
        @{ protocolVersion = 3; state = $State; updatedAtEpochMs = $now
           sessionToken = 'active'; ipcDirectory = $env:SYNTHV_AGENT_BRIDGE_DIR } |
            ConvertTo-Json | Set-Content -LiteralPath "$prefix.status.json" -Encoding UTF8
    }
    function Assert-StartFails([string]$Pattern) {
        try { Invoke-BridgeStartOnce $binding 1 }
        catch {
            if ($_.Exception.Message -notmatch $Pattern) { throw }
            return
        }
        throw "Expected failure matching $Pattern"
    }
    # Only exercise the decision logic. Replace every desktop-facing operation.
    function Initialize-BridgeKeyboard {}
    function Get-Process { $editor; if ($multiple) { $editor } }
    function Test-BridgeForeground { $foreground }
    function Send-BridgeShortcut($Target, $Key) {
        if ($Key -ne 0x7B -or $Target.Id -ne 21) { throw 'Unexpected key or target.' }
        $script:presses += 1
        if ($confirm) { Set-FixtureHeartbeat 'running' 'active' }
    }
    $script:presses = 0
    $multiple = $true
    $foreground = $false
    Set-FixtureSettings
    Assert-StartFails 'Multiple SynthV'
    $multiple = $false
    Assert-StartFails 'timeout'
    $foreground = $true
    Set-FixtureSettings '<ScriptItem name="Stop SynthV Agent Bridge" keyMapping="Shift+Ctrl+Alt+F12"/>'
    Assert-StartFails 'Bind this shortcut only'
    Set-FixtureSettings
    Set-Content -LiteralPath "$prefix.stop" -Value 'stop'
    Assert-StartFails 'stop request'
    Remove-Item -LiteralPath "$prefix.stop"
    if ($script:presses -ne 0) { throw 'Sent an unsafe shortcut.' }
    $confirm = $false
    Assert-StartFails 'timeout'
    if ($script:presses -ne 1) { throw 'Expected one attempt without a heartbeat.' }
    $confirm = $true
    Set-FixtureHeartbeat 'running' 'different' 240
    Assert-StartFails 'timeout'
    Set-FixtureHeartbeat 'running' 'active' 240
    Invoke-BridgeStartOnce $binding 3
    Invoke-BridgeStartOnce $binding 3
    Set-FixtureHeartbeat 'running' 'different'
    Assert-StartFails 'timeout'
    Set-FixtureHeartbeat 'stopped' 'active'
    Assert-StartFails 'stopped'
    if ($script:presses -ne 2) { throw 'Retried or restarted a Bridge session.' }
  `;
  const shell = process.platform === "win32" ? "powershell.exe" : "pwsh";
  const result = spawnSync(shell, [
    "-NoProfile", "-NonInteractive", "-EncodedCommand", Buffer.from(probe, "utf16le").toString("base64"),
  ], {
    env: { ...process.env, APPDATA: directory, SYNTHV_AGENT_BRIDGE_DIR: directory },
    encoding: "utf8",
    windowsHide: true,
    timeout: 30_000,
  });
  if (process.platform !== "win32" && (result.error as NodeJS.ErrnoException)?.code === "ENOENT") {
    t.skip("PowerShell unavailable for the optional Windows helper");
    return;
  }
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /Protocol v3 heartbeat confirmed/u);
});
