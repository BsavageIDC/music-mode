# Installs Music Mode for the current Windows user (no admin needed).
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
function Show-Msg($text, $icon = 'Information') { [void][System.Windows.MessageBox]::Show($text, 'Music Mode', 'OK', $icon) }

try {
  $src = $PSScriptRoot
  if (-not (Test-Path (Join-Path $src 'MusicMode.ps1'))) {
    Show-Msg "Unzip the whole Music Mode folder first (right-click the zip > Extract All), then run 'Install Music Mode' from the extracted folder." 'Warning'; exit 1
  }
  $dst = Join-Path $env:LOCALAPPDATA 'MusicMode'

  # files downloaded from the internet are blocked by Windows until unblocked
  Get-ChildItem $src -Recurse -File | Unblock-File

  # close a copy that's already running (reinstall / update)
  Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.CommandLine -match 'MusicMode\.ps1' -and $_.ProcessId -ne $PID } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Milliseconds 800

  New-Item -ItemType Directory -Force $dst | Out-Null
  foreach ($f in 'MusicMode.ps1', 'Music Mode.vbs', 'MusicMode.ico', 'uninstall.ps1') { Copy-Item -Force (Join-Path $src $f) (Join-Path $dst $f) }
  Copy-Item -Recurse -Force (Join-Path $src 'webview2') $dst
  Get-ChildItem $dst -Recurse -File | Unblock-File

  # shortcuts: start with Windows (opens music mode), Start menu, desktop
  $sh = New-Object -ComObject WScript.Shell
  $wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
  $vbs = '"' + (Join-Path $dst 'Music Mode.vbs') + '"'
  $ico = (Join-Path $dst 'MusicMode.ico') + ',0'
  foreach ($folder in 'Startup', 'Programs', 'Desktop') {
    $l = $sh.CreateShortcut((Join-Path ([Environment]::GetFolderPath($folder)) 'Music Mode.lnk'))
    $l.TargetPath = $wscript; $l.Arguments = "$vbs -open"; $l.WorkingDirectory = $dst
    $l.IconLocation = $ico; $l.Description = 'Music Mode'; $l.Save()
  }

  # the in-app YouTube player needs the WebView2 runtime (built into Windows 11 and up-to-date Windows 10)
  $wv = $false
  foreach ($k in 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
                 'HKLM:\SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
                 'HKCU:\SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}') {
    try { $pv = (Get-ItemProperty $k -Name pv -ErrorAction Stop).pv; if ($pv -and $pv -ne '0.0.0.0') { $wv = $true } } catch {}
  }

  Start-Process $wscript -ArgumentList "$vbs -open"

  $msg = "Music Mode is installed!`n`n" +
         "- It opens now and every time your PC starts.`n" +
         "- Press Esc (or the X) to go back to your desktop; the music button stays in the top-right corner.`n" +
         "- Pin it: Start > type 'Music Mode' > right-click > Pin to taskbar.`n" +
         "- Right-click the corner button to turn off 'Start with Windows' or quit."
  if (-not $wv) { $msg += "`n`nNote: the in-app YouTube player needs Microsoft Edge WebView2. Get it from https://go.microsoft.com/fwlink/p/?LinkId=2124703" }
  Show-Msg $msg
} catch {
  Show-Msg "Install failed: $($_.Exception.Message)" 'Error'; exit 1
}
