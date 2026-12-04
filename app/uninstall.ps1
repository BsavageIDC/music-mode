# Removes Music Mode, its shortcuts and its saved settings (Spotify link, history, YouTube player login).
Add-Type -AssemblyName PresentationFramework
$r = [System.Windows.MessageBox]::Show("Remove Music Mode and its saved settings from this PC?", 'Music Mode', 'YesNo', 'Question')
if ($r -ne 'Yes') { exit }

Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
  Where-Object { $_.CommandLine -match 'MusicMode\.ps1' -and $_.ProcessId -ne $PID } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Seconds 2   # let the player's WebView2 processes exit so its folder can be deleted

foreach ($folder in 'Startup', 'Programs', 'Desktop') {
  Remove-Item -Force (Join-Path ([Environment]::GetFolderPath($folder)) 'Music Mode.lnk') -ErrorAction SilentlyContinue
}
Remove-Item -Recurse -Force (Join-Path $env:LOCALAPPDATA 'MusicMode') -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force (Join-Path $env:APPDATA 'MusicMode') -ErrorAction SilentlyContinue
[void][System.Windows.MessageBox]::Show('Music Mode has been removed.', 'Music Mode')
