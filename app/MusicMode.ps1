# Music Mode - a top-right desktop button that switches the desktop into a
# music screen for Spotify and YouTube. Windows 10/11, Windows PowerShell 5.1.
# Start it with "Music Mode.vbs" (no console window).

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
Add-Type -AssemblyName System.Runtime.WindowsRuntime

$AppDir = Join-Path $env:APPDATA 'MusicMode'
New-Item -ItemType Directory -Force $AppDir | Out-Null
$LogPath = Join-Path $AppDir 'error.log'
function Write-Log($msg) { try { Add-Content -Encoding utf8 $LogPath ("[{0}] {1}" -f (Get-Date -Format s), $msg) } catch {} }

# one copy at a time
$created = $false
$script:Mutex = New-Object System.Threading.Mutex($true, 'Local\MusicModeWidget', [ref]$created)
# a second launch (taskbar / Start menu) asks the running copy to open music mode, then quits
$script:ShowSignal = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\MusicModeShow')
if (-not $created) { if ($args -contains '-open') { [void]$script:ShowSignal.Set() }; exit }

# ---------------------------------------------------------------- settings
$SettingsPath = Join-Path $AppDir 'settings.json'
$script:Settings = @{ wallpaper = ''; spotifyClientId = ''; spotifyRefresh = ''; spotifyScope = ''; hideInGames = '' }
if (Test-Path $SettingsPath) {
  try {
    $j = Get-Content $SettingsPath -Raw | ConvertFrom-Json
    foreach ($k in @($script:Settings.Keys)) { if ($j.$k) { $script:Settings[$k] = [string]$j.$k } }
  } catch {}
}
function Save-Settings { $script:Settings | ConvertTo-Json | Set-Content -Encoding utf8 $SettingsPath }

# ---------------------------------------------------------------- media (Windows media sessions)
Add-Type -Namespace MM -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, System.UIntPtr dwExtraInfo);'
function Send-MediaKey([byte]$vk) { [MM.Native]::keybd_event($vk, 0, 0, [UIntPtr]::Zero); [MM.Native]::keybd_event($vk, 0, 2, [UIntPtr]::Zero) }

# is a full-screen game (or any full-screen app) in front? Music Mode then goes easy on the game: background work
# pauses and the corner button drops its glow effects (or hides, if "Show button over games" is off)
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace MM {
  public static class Game {
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
    [DllImport("shell32.dll")] static extern int SHQueryUserNotificationState(out int state);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO mi);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
    public static bool Running() {
      int st;
      // 3 = Direct3D full-screen game, 2 = full-screen app / presentation, 4 = presentation mode
      if (SHQueryUserNotificationState(out st) == 0 && (st == 2 || st == 3 || st == 4)) return true;
      // borderless "full-screen windowed" games: the window in front covers its whole monitor
      IntPtr fg = GetForegroundWindow();
      if (fg == IntPtr.Zero) return false;
      uint pid; GetWindowThreadProcessId(fg, out pid);
      if (pid == (uint)System.Diagnostics.Process.GetCurrentProcess().Id) return false;
      var cls = new System.Text.StringBuilder(64); GetClassName(fg, cls, 64);
      string c = cls.ToString();
      if (c == "Progman" || c == "WorkerW" || c == "Shell_TrayWnd") return false;
      RECT r; if (!GetWindowRect(fg, out r)) return false;
      var mi = new MONITORINFO(); mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
      if (!GetMonitorInfo(MonitorFromWindow(fg, 2), ref mi)) return false;
      return r.L <= mi.rcMonitor.L && r.T <= mi.rcMonitor.T && r.R >= mi.rcMonitor.R && r.B >= mi.rcMonitor.B;
    }
  }
}
'@

$script:AsTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
$script:AsStreamForRead = [System.IO.WindowsRuntimeStreamExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsStreamForRead' -and $_.GetParameters().Count -eq 1 } | Select-Object -First 1
function Wait-Op($op, [Type]$type) {
  if ($null -eq $op) { return $null }
  $a = New-Object object[] 1; $a[0] = $op
  $task = $script:AsTask.MakeGenericMethod($type).Invoke($null, $a)
  if ($task.Wait(2500)) { return $task.Result }
  return $null
}

$script:Mgr = $null
try {
  $null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType = WindowsRuntime]
  $null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType = WindowsRuntime]
  $null = [Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType = WindowsRuntime]
  $script:Mgr = Wait-Op ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])
} catch { Write-Log "media sessions unavailable: $_" }

$MusicApps = 'spotify|chrome|msedge|firefox|brave|opera|vivaldi|youtube|powershell|webview'
function Get-MusicSession {
  if (-not $script:Mgr) { return $null }
  $ok = @($script:Mgr.GetSessions()) | Where-Object { $_.SourceAppUserModelId -match $MusicApps }
  if (-not $ok) { return $null }
  $playing = $ok | Where-Object { $_.GetPlaybackInfo().PlaybackStatus -eq 'Playing' } | Select-Object -First 1
  if ($playing) { return $playing }
  $cur = $script:Mgr.GetCurrentSession()
  if ($cur -and $cur.SourceAppUserModelId -match $MusicApps) { return $cur }
  return ($ok | Select-Object -First 1)
}

function Get-Art($props) {
  try {
    if (-not $props.Thumbnail) { return $null }
    $rs = Wait-Op ($props.Thumbnail.OpenReadAsync()) ([Windows.Storage.Streams.IRandomAccessStreamWithContentType])
    if (-not $rs) { return $null }
    return (ConvertTo-Bitmap $rs)
  } catch { return $null }
}
# a Windows image stream (IRandomAccessStream) -> WPF picture
function ConvertTo-Bitmap($rs) {
  $a = New-Object object[] 1; $a[0] = $rs
  $s = $script:AsStreamForRead.Invoke($null, $a)
  $ms = New-Object System.IO.MemoryStream
  $s.CopyTo($ms); $s.Dispose(); $ms.Position = 0
  $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
  $bmp.BeginInit(); $bmp.CacheOption = 'OnLoad'; $bmp.StreamSource = $ms; $bmp.EndInit(); $bmp.Freeze()
  return $bmp
}

# ---------------------------------------------------------------- system volume (Core Audio)
$script:HasAudio = $false
try {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace MM {
  [ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioEndpointVolume {
    int RegisterControlChangeNotify(IntPtr p);
    int UnregisterControlChangeNotify(IntPtr p);
    int GetChannelCount(out uint c);
    int SetMasterVolumeLevel(float l, ref Guid g);
    int SetMasterVolumeLevelScalar(float l, ref Guid g);
    int GetMasterVolumeLevel(out float l);
    int GetMasterVolumeLevelScalar(out float l);
    int SetChannelVolumeLevel(uint c, float l, ref Guid g);
    int SetChannelVolumeLevelScalar(uint c, float l, ref Guid g);
    int GetChannelVolumeLevel(uint c, out float l);
    int GetChannelVolumeLevelScalar(uint c, out float l);
    int SetMute([MarshalAs(UnmanagedType.Bool)] bool m, ref Guid g);
    int GetMute([MarshalAs(UnmanagedType.Bool)] out bool m);
  }
  [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDevice {
    int Activate(ref Guid iid, int ctx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o);
  }
  [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDeviceEnumerator {
    int EnumAudioEndpoints(int flow, int mask, out IntPtr devices);
    int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice d);
  }
  [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorCom { }
  public static class Audio {
    // reuse the endpoint for a few seconds (re-looked-up so a newly connected headset is picked up)
    static IAudioEndpointVolume cached; static DateTime cachedAt;
    static IAudioEndpointVolume Vol() {
      if (cached != null && (DateTime.UtcNow - cachedAt).TotalSeconds < 3) return cached;
      cached = Open(); cachedAt = DateTime.UtcNow; return cached;
    }
    static IAudioEndpointVolume Open() {
      var e = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom();
      IMMDevice d; Marshal.ThrowExceptionForHR(e.GetDefaultAudioEndpoint(0, 1, out d));
      Guid iid = typeof(IAudioEndpointVolume).GUID; object o;
      Marshal.ThrowExceptionForHR(d.Activate(ref iid, 23, IntPtr.Zero, out o));
      return (IAudioEndpointVolume)o;
    }
    public static float Volume {
      get { float v; Marshal.ThrowExceptionForHR(Vol().GetMasterVolumeLevelScalar(out v)); return v; }
      set { Guid g = Guid.Empty; Marshal.ThrowExceptionForHR(Vol().SetMasterVolumeLevelScalar(Math.Max(0f, Math.Min(1f, value)), ref g)); }
    }
    public static bool Mute {
      get { bool m; Marshal.ThrowExceptionForHR(Vol().GetMute(out m)); return m; }
      set { Guid g = Guid.Empty; Marshal.ThrowExceptionForHR(Vol().SetMute(value, ref g)); }
    }
  }
}
'@
  $null = [MM.Audio]::Volume
  $script:HasAudio = $true
} catch { Write-Log "volume unavailable: $_" }

# ---------------------------------------------------------------- browser history (SQLite built into Windows)
$script:HasSql = $false
try {
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
namespace MM {
  public static class Sql {
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int nByte, out IntPtr stmt, IntPtr tail);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_step(IntPtr stmt);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern IntPtr sqlite3_column_text(IntPtr stmt, int col);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_column_bytes(IntPtr stmt, int col);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_close_v2(IntPtr db);
    static byte[] Z(string s) { return Encoding.UTF8.GetBytes(s + "\0"); }
    public static List<string[]> Query(string path, string sql, int cols) {
      var rows = new List<string[]>();
      IntPtr db;
      if (sqlite3_open_v2(Z(path), out db, 1, IntPtr.Zero) != 0) { sqlite3_close_v2(db); throw new Exception("cannot open " + path); }
      try {
        IntPtr st;
        if (sqlite3_prepare_v2(db, Z(sql), -1, out st, IntPtr.Zero) != 0) throw new Exception("bad query");
        try {
          while (sqlite3_step(st) == 100) {
            var r = new string[cols];
            for (int i = 0; i < cols; i++) {
              IntPtr p = sqlite3_column_text(st, i);
              if (p == IntPtr.Zero) { r[i] = ""; continue; }
              int n = sqlite3_column_bytes(st, i);
              var b = new byte[n]; Marshal.Copy(p, b, 0, n);
              r[i] = Encoding.UTF8.GetString(b);
            }
            rows.Add(r);
          }
        } finally { sqlite3_finalize(st); }
      } finally { sqlite3_close_v2(db); }
      return rows;
    }
  }
}
'@
  $script:HasSql = $true
} catch { Write-Log "sqlite unavailable: $_" }

$YtWhere = "(url LIKE 'https://www.youtube.com/watch%' OR url LIKE 'https://m.youtube.com/watch%' OR url LIKE 'https://music.youtube.com/watch%' OR url LIKE 'https://www.youtube.com/shorts/%' OR url LIKE 'https://youtu.be/%')"
function Get-HistorySources {
  $out = @()
  $chromium = [ordered]@{
    'EDGE'   = Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data'
    'CHROME' = Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data'
    'BRAVE'  = Join-Path $env:LOCALAPPDATA 'BraveSoftware\Brave-Browser\User Data'
    'OPERA'  = Join-Path $env:APPDATA 'Opera Software\Opera Stable'
    'OPERA GX' = Join-Path $env:APPDATA 'Opera Software\Opera GX Stable'
  }
  foreach ($name in $chromium.Keys) {
    $root = $chromium[$name]
    if (-not (Test-Path $root)) { continue }
    if (Test-Path (Join-Path $root 'History')) { $out += [pscustomobject]@{ Browser = $name; File = (Join-Path $root 'History'); Kind = 'chromium' } }
    Get-ChildItem $root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' } | ForEach-Object {
      $f = Join-Path $_.FullName 'History'
      if (Test-Path $f) { $out += [pscustomobject]@{ Browser = $name; File = $f; Kind = 'chromium' } }
    }
  }
  $ff = Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles'
  if (Test-Path $ff) {
    Get-ChildItem $ff -Directory -ErrorAction SilentlyContinue | ForEach-Object {
      $f = Join-Path $_.FullName 'places.sqlite'
      if (Test-Path $f) { $out += [pscustomobject]@{ Browser = 'FIREFOX'; File = $f; Kind = 'firefox' } }
    }
  }
  return $out
}
function Copy-Shared([string]$from, [string]$to) {
  $in = [IO.File]::Open($from, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
  try { $o = [IO.File]::Create($to); try { $in.CopyTo($o) } finally { $o.Dispose() } } finally { $in.Dispose() }
}
$script:YtCache = $null; $script:YtCacheAt = [DateTime]::MinValue
function Get-YouTubeHistory([switch]$Fresh) {
  if (-not $Fresh -and $script:YtCache -and ((Get-Date) - $script:YtCacheAt).TotalSeconds -lt 60) { return $script:YtCache }
  if (-not $script:HasSql) { return @() }
  $tmp = Join-Path $env:TEMP 'MusicMode'
  New-Item -ItemType Directory -Force $tmp | Out-Null
  $seen = @{}
  $i = 0
  foreach ($src in Get-HistorySources) {
    $i++
    $copy = Join-Path $tmp "hist$i.sqlite"
    try {
      Copy-Shared $src.File $copy
      foreach ($ext in '-wal', '-journal') { Remove-Item "$copy$ext" -ErrorAction SilentlyContinue; if (Test-Path "$($src.File)$ext") { Copy-Shared "$($src.File)$ext" "$copy$ext" } }
      if ($src.Kind -eq 'chromium') {
        $rows = [MM.Sql]::Query($copy, "SELECT url, title, last_visit_time FROM urls WHERE $YtWhere ORDER BY last_visit_time DESC LIMIT 200", 3)
      } else {
        $rows = [MM.Sql]::Query($copy, "SELECT url, title, last_visit_date FROM moz_places WHERE $YtWhere AND last_visit_date IS NOT NULL ORDER BY last_visit_date DESC LIMIT 200", 3)
      }
      foreach ($r in $rows) {
        $m = [regex]::Match($r[0], '(?:[?&]v=|/shorts/|youtu\.be/)([\w-]{11})')
        if (-not $m.Success) { continue }
        $id = $m.Groups[1].Value
        $t = [long]0; [void][long]::TryParse($r[2], [ref]$t)
        if ($src.Kind -eq 'chromium') { $when = [DateTime]::FromFileTimeUtc($t * 10).ToLocalTime() }
        else { $when = [DateTimeOffset]::FromUnixTimeMilliseconds([long]($t / 1000)).LocalDateTime }
        $title = ($r[1] -replace '^\(\d+\)\s*', '') -replace '\s*-\s*YouTube( Music)?$', ''
        if (-not $title) { $title = 'YouTube video' }
        if (-not $seen.ContainsKey($id) -or $seen[$id].When -lt $when) {
          $seen[$id] = [pscustomobject]@{ Id = $id; Title = $title; Url = $r[0]; When = $when; Browser = $src.Browser }
        }
      }
    } catch { Write-Log "history $($src.Browser): $_" }
    finally { Remove-Item "$copy*" -ErrorAction SilentlyContinue }
  }
  $script:YtCache = @($seen.Values | Sort-Object When -Descending | Select-Object -First 50)
  $script:YtCacheAt = Get-Date
  return $script:YtCache
}

# ---------------------------------------------------------------- recently played on Spotify (kept by Music Mode)
$RecentPath = Join-Path $AppDir 'recent.json'
$script:Recent = New-Object System.Collections.ArrayList
if (Test-Path $RecentPath) { try { $j = Get-Content $RecentPath -Raw | ConvertFrom-Json; foreach ($x in $j) { [void]$script:Recent.Add($x) } } catch {} }
$script:RecentChanged = $false
function Add-Recent([string]$title, [string]$artist) {
  if (-not $title) { return }
  if ($script:Recent.Count -gt 0 -and $script:Recent[0].title -eq $title -and $script:Recent[0].artist -eq $artist) { return }
  $script:Recent.Insert(0, [pscustomobject]@{ title = $title; artist = $artist; at = (Get-Date).ToString('o') })
  while ($script:Recent.Count -gt 50) { $script:Recent.RemoveAt($script:Recent.Count - 1) }
  try { ConvertTo-Json -InputObject @($script:Recent) | Set-Content -Encoding utf8 $RecentPath } catch {}
  $script:RecentChanged = $true
}
function Watch-Spotify {
  try {
    $s = Get-MusicSession
    if ($s -and $s.SourceAppUserModelId -match 'spotify' -and $s.GetPlaybackInfo().PlaybackStatus -eq 'Playing') {
      $p = Wait-Op ($s.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
      if ($p) { Add-Recent $p.Title $p.Artist }
    }
  } catch {}
}

# ---------------------------------------------------------------- Spotify account (playlists, recently played)
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$RedirectUri = 'http://127.0.0.1:8888/callback'
$script:SpToken = $null; $script:SpTokenExp = [DateTime]::MinValue
$script:SpCache = $null; $script:SpCacheAt = [DateTime]::MinValue
function Protect-Text([string]$t) { ConvertTo-SecureString $t -AsPlainText -Force | ConvertFrom-SecureString }
function Unprotect-Text([string]$t) {
  $ss = ConvertTo-SecureString $t
  $p = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss)
  try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($p) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($p) }
}
function ConvertTo-B64Url([byte[]]$b) { [Convert]::ToBase64String($b).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
function New-RandomBytes([int]$n) { $b = New-Object byte[] $n; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b); return $b }
function Test-SpotifyLinked { [bool]($script:Settings.spotifyRefresh -and $script:Settings.spotifyClientId) }
function Save-SpotifyToken($r) {
  $script:SpToken = $r.access_token
  $script:SpTokenExp = [DateTime]::UtcNow.AddSeconds([int]$r.expires_in - 60)
  if ($r.refresh_token) { $script:Settings.spotifyRefresh = Protect-Text $r.refresh_token }
  if ($r.scope) { $script:Settings.spotifyScope = [string]$r.scope }
  if ($r.refresh_token -or $r.scope) { Save-Settings }
}
function Test-SpotifyPlayback { [bool]($script:Settings.spotifyScope -match 'user-modify-playback-state') }
function Test-SpotifyLiked { [bool]($script:Settings.spotifyScope -match 'user-library-read') }
$LikedImg = 'https://misc.scdn.co/liked-songs/liked-songs-300.png'
function Get-SpotifyToken {
  if ($script:SpToken -and [DateTime]::UtcNow -lt $script:SpTokenExp) { return $script:SpToken }
  if (-not (Test-SpotifyLinked)) { return $null }
  $body = @{ grant_type = 'refresh_token'; refresh_token = (Unprotect-Text $script:Settings.spotifyRefresh); client_id = $script:Settings.spotifyClientId }
  $r = Invoke-RestMethod -Method Post -Uri 'https://accounts.spotify.com/api/token' -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 10
  Save-SpotifyToken $r
  return $script:SpToken
}
function Invoke-SpotifyApi([string]$method, [string]$path, $body) {
  $t = Get-SpotifyToken
  if (-not $t) { throw 'Spotify is not linked.' }
  $uri = if ($path -like 'http*') { $path } else { "https://api.spotify.com/v1$path" }
  $p = @{ Method = $method; Uri = $uri; Headers = @{ Authorization = "Bearer $t" }; TimeoutSec = 12 }
  if ($null -ne $body) { $p.Body = ($body | ConvertTo-Json -Depth 6 -Compress); $p.ContentType = 'application/json' }
  elseif ($method -ne 'GET') { $p.Body = '' }
  Invoke-RestMethod @p
}
function Invoke-Spotify([string]$path) {
  if (-not (Get-SpotifyToken)) { return $null }
  Invoke-SpotifyApi 'GET' $path $null
}
function Get-ApiError($err) {
  try {
    $j = $err.ErrorDetails.Message | ConvertFrom-Json
    if ($j.error.reason) { return "$($j.error.message) [$($j.error.reason)]" }
    if ($j.error.message) { return [string]$j.error.message }
    if ($j.error_description) { return [string]$j.error_description }
  } catch {}
  return $err.Exception.Message
}

# songs of one playlist (newer API name first, older one as fallback)
$script:PlTracks = @{}
function Get-PlaylistTracks([string]$uri, [switch]$Fresh) {
  $c = $script:PlTracks[$uri]
  if (-not $Fresh -and $c -and ((Get-Date) - $c.At).TotalSeconds -lt 120) { return $c.Tracks }
  if ($uri -eq 'liked') {
    # Liked Songs (newest first), up to 500
    $out = New-Object System.Collections.ArrayList
    $page = Invoke-SpotifyApi 'GET' '/me/tracks?limit=50' $null
    if ($page.total -ne $null -and $script:PlInfo['liked']) { $script:PlInfo['liked'].Total = $page.total }
    while ($page) {
      foreach ($it in @($page.items)) { if ($it -and $it.track -and $it.track.uri -and -not $it.track.is_local) { [void]$out.Add($it.track) } }
      if ($page.next -and $out.Count -lt 500) { $page = Invoke-SpotifyApi 'GET' $page.next $null } else { $page = $null }
    }
    $script:PlTracks[$uri] = @{ Tracks = $out; At = Get-Date }
    return $out
  }
  $id = $uri.Split(':')[-1]
  $page = $null
  try { $page = Invoke-SpotifyApi 'GET' "/playlists/$id/items?limit=100" $null }
  catch {
    try { $page = Invoke-SpotifyApi 'GET' "/playlists/$id/tracks?limit=100" $null }
    catch {
      # Spotify only lists songs of playlists you made; for others use the public embed player page
      $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch {}
      if ($code -ne 403) { throw }
      $emb = Get-EmbedTracks $id
      $script:PlTracks[$uri] = @{ Tracks = $emb; At = Get-Date; Embed = $true }
      return $emb
    }
  }
  $out = New-Object System.Collections.ArrayList
  while ($page) {
    foreach ($it in @($page.items)) {
      if (-not $it) { continue }
      $t = if ($it.track) { $it.track } elseif ($it.item) { $it.item } else { $null }
      if ($t -and $t.uri -and -not $t.is_local) { [void]$out.Add($t) }
    }
    if ($page.next -and $out.Count -lt 300) { $page = Invoke-SpotifyApi 'GET' $page.next $null } else { $page = $null }
  }
  $script:PlTracks[$uri] = @{ Tracks = $out; At = Get-Date }
  return $out
}

function Get-EmbedTracks([string]$id) {
  $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36'
  $html = (Invoke-WebRequest -UseBasicParsing "https://open.spotify.com/embed/playlist/$id" -UserAgent $ua -TimeoutSec 12).Content
  $m = [regex]::Match($html, '<script id="__NEXT_DATA__" type="application/json">(.*?)</script>', 'Singleline')
  if (-not $m.Success) { throw 'Spotify embed page changed; song list unavailable.' }
  $list = @(($m.Groups[1].Value | ConvertFrom-Json).props.pageProps.state.data.entity.trackList)
  $out = New-Object System.Collections.ArrayList
  foreach ($r in $list) {
    if (-not $r -or -not $r.uri -or $r.uri -notlike 'spotify:track:*') { continue }
    $artists = @(([string]$r.subtitle) -split ',\s*' | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ name = $_ } })
    [void]$out.Add([pscustomobject]@{ name = $r.title; uri = $r.uri; duration_ms = $r.duration; artists = $artists; album = $null })
  }
  return $out
}

# play on the Spotify app in the background (no window pops up)
function Get-SpotifyDevice {
  $d = @((Invoke-SpotifyApi 'GET' '/me/player/devices' $null).devices | Where-Object { $_ -and -not $_.is_restricted })
  if ($d.Count -eq 0) { return $null }
  $active = $d | Where-Object { $_.is_active } | Select-Object -First 1
  if ($active) { return $active }
  $pc = $d | Where-Object { $_.type -eq 'Computer' } | Select-Object -First 1
  if ($pc) { return $pc }
  return $d[0]
}
function Start-SpotifyMinimized {
  foreach ($exe in (Join-Path $env:APPDATA 'Spotify\Spotify.exe'), (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\Spotify.exe')) {
    if (Test-Path $exe) { try { Start-Process $exe -ArgumentList '--minimized' -WindowStyle Minimized; return $true } catch {} }
  }
  return $false
}
function Disconnect-Spotify {
  $script:Settings.spotifyRefresh = ''; $script:Settings.spotifyScope = ''; Save-Settings
  $script:SpToken = $null; $script:SpCache = $null
}

# ---------------------------------------------------------------- in-app YouTube player (WebView2)
$script:HasWebView = $false
$WvDir = Join-Path $PSScriptRoot 'webview2'
try {
  Add-Type -Path (Join-Path $WvDir 'Microsoft.Web.WebView2.Core.dll')
  Add-Type -Path (Join-Path $WvDir 'Microsoft.Web.WebView2.Wpf.dll')
  [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::SetLoaderDllFolderPath($WvDir)
  $script:HasWebView = $true
} catch { Write-Log "webview2 unavailable: $_" }

# on watch pages, stretch the video over the whole player and hide the rest of YouTube
$YtScript = @'
(function () {
  if (window.__mmPlayer) return; window.__mmPlayer = true;
  var css = 'html,body{overflow:hidden!important;background:#000!important}' +
    '#masthead-container,#secondary,#below,#chat,#guide,tp-yt-app-drawer,ytd-mini-guide-renderer{display:none!important}' +
    '#movie_player{position:fixed!important;left:0!important;top:0!important;width:100vw!important;height:100vh!important;z-index:2147483646!important;background:#000!important}' +
    '#movie_player video{width:100vw!important;height:100vh!important;left:0!important;top:0!important;object-fit:contain!important}';
  var ytm = location.hostname === 'music.youtube.com', lastHref = '';
  function apply() {
    var on = location.pathname.indexOf('/watch') === 0 || location.pathname.indexOf('/shorts/') === 0;
    if (location.href !== lastHref) { lastHref = location.href; window.__mmStarted = false; }
    if (ytm) {
      // high quality: lock music videos to the best resolution the song has (the player would otherwise pick a
      // low one for this small frame). Audio already comes as Opus ~160 kbps, the top free YouTube Music format.
      var mp = document.getElementById('movie_player');
      if (mp && mp.getAvailableQualityLevels) {
        try {
          // capped at 1080p: the frame is ~680px wide, and decoding 1440p/4K video costs a lot of CPU for no visible gain
          var lv = mp.getAvailableQualityLevels().filter(function (q) { return q !== 'auto' && ['highres', 'hd2880', 'hd2160', 'hd1440'].indexOf(q) < 0; });
          if (lv.length && mp.getPlaybackQuality() !== lv[0]) mp.setPlaybackQualityRange(lv[0], lv[0]);
        } catch (e) {}
      }
      // YouTube Music keeps its own app layout; just make sure a song we opened actually starts
      var mv = document.querySelector('#movie_player video, video');
      if (mv && !mv.__mmHooked) { mv.__mmHooked = true; mv.addEventListener('playing', function () { window.__mmStarted = true; }); }
      if (on && mv && mv.paused && !window.__mmStarted && mv.readyState > 1) { mv.play().catch(function () {}); }
      return;
    }
    var s = document.getElementById('mm-css');
    if (on && !s) { s = document.createElement('style'); s.id = 'mm-css'; s.textContent = css; (document.head || document.documentElement).appendChild(s); window.dispatchEvent(new Event('resize')); }
    if (!on && s) { s.remove(); }
    if (on) {
      var v = document.querySelector('#movie_player video');
      if (v && !v.__mmHooked) { v.__mmHooked = true; v.addEventListener('playing', function () { window.__mmStarted = true; }); }
      // keep nudging until the video has really started once; after that, pausing is the user's choice
      if (v && v.paused && !window.__mmStarted && v.readyState > 1) { v.play().catch(function () {}); }
    }
  }
  document.addEventListener('DOMContentLoaded', apply);
  window.addEventListener('yt-navigate-finish', function () { window.__mmStarted = false; apply(); });
  setInterval(apply, 1000);
})();
'@

# ad blocker for the player: strips ads out of YouTube's video data, skips any ad that still gets through,
# and hides banner/feed ads. Runs before YouTube's own scripts.
$AdScript = @'
(function () {
  if (window.__mmAds) return; window.__mmAds = true;
  var KEYS = ['adPlacements', 'adSlots', 'playerAds', 'adBreakHeartbeatParams'];
  function strip(o) {
    try {
      if (o && typeof o === 'object') {
        for (var i = 0; i < KEYS.length; i++) { if (KEYS[i] in o) delete o[KEYS[i]]; }
        if (o.playerResponse) strip(o.playerResponse);
        if (Array.isArray(o)) { for (var j = 0; j < o.length; j++) { if (o[j] && o[j].playerResponse) strip(o[j].playerResponse); } }
      }
    } catch (e) {}
    return o;
  }
  var jp = JSON.parse; JSON.parse = function () { return strip(jp.apply(this, arguments)); };
  var rj = Response.prototype.json; Response.prototype.json = function () { return rj.apply(this, arguments).then(strip); };
  var ipr;
  try { Object.defineProperty(window, 'ytInitialPlayerResponse', { configurable: true, get: function () { return ipr; }, set: function (v) { ipr = strip(v); } }); } catch (e) {}
  var css = '#player-ads,#masthead-ad,.ytp-ad-overlay-container,.ytp-ad-overlay-slot,.ytp-ad-module,.video-ads,' +
    'ytd-ad-slot-renderer,ytd-in-feed-ad-layout-renderer,ytd-promoted-sparkles-web-renderer,ytd-promoted-video-renderer,' +
    'ytd-display-ad-renderer,ytd-banner-promo-renderer,ytd-statement-banner-renderer,ytd-companion-slot-renderer,' +
    'ytd-rich-item-renderer:has(ytd-ad-slot-renderer),ytd-enforcement-message-view-model,tp-yt-paper-dialog:has(ytd-enforcement-message-view-model),' +
    'ytmusic-mealbar-promo-renderer,ytmusic-statement-banner-renderer,ytmusic-enforcement-message-view-model' +
    '{display:none!important}';
  var mutedByUs = false;
  setInterval(function () {
    if (!document.getElementById('mm-ads') && (document.head || document.documentElement)) {
      var s = document.createElement('style'); s.id = 'mm-ads'; s.textContent = css; (document.head || document.documentElement).appendChild(s);
    }
    var skip = document.querySelector('.ytp-ad-skip-button,.ytp-ad-skip-button-modern,.ytp-skip-ad-button,button[id^="skip-button"]');
    if (skip) skip.click();
    var p = document.getElementById('movie_player'); if (!p) return;
    var v = p.querySelector('video');
    var ad = p.classList.contains('ad-showing') || p.classList.contains('ad-interrupting');
    if (ad && v) {
      if (!mutedByUs) { mutedByUs = true; v.muted = true; }
      v.playbackRate = 16;
      if (isFinite(v.duration) && v.duration > 0) v.currentTime = v.duration;
    } else if (mutedByUs && v) {
      mutedByUs = false; v.muted = false; v.playbackRate = 1;
    }
    // YouTube's "ad blockers are not allowed" popup pauses the video: hide it and keep playing
    if (document.querySelector('ytd-enforcement-message-view-model') && v && v.paused && !ad) { v.play().catch(function () {}); }
  }, 500);
})();
'@
# covers both www.youtube.com and music.youtube.com
# (don't block /ptracking: YouTube Music pauses a few seconds in when it can't report playback)
$AdHosts = @('*doubleclick.net/*', '*googlesyndication.com/*', '*googleadservices.com/*', '*youtube.com/pagead/*',
  '*youtube.com/api/stats/ads*', '*youtube.com/get_midroll_info*')

# ---------------------------------------------------------------- windows
function Read-Xaml([string]$x) { [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml]$x))) }

$ButtonXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Music Mode Button" Width="60" Height="60" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" Topmost="True" ShowInTaskbar="False" ShowActivated="False" ResizeMode="NoResize" Cursor="Hand"
        ToolTip="Music mode">
  <Grid Margin="6">
    <Polygon x:Name="Glow" Points="10,0 48,0 48,38 38,48 0,48 0,10" Fill="#FCEE0A" Opacity="0">
      <Polygon.Effect><BlurEffect Radius="12"/></Polygon.Effect>
    </Polygon>
    <Polygon x:Name="Disc" Points="10,0 48,0 48,38 38,48 0,48 0,10" Fill="#F20A0A0F" Stroke="#FF00F0FF" StrokeThickness="2">
      <Polygon.Effect><DropShadowEffect Color="#00F0FF" BlurRadius="12" ShadowDepth="0" Opacity="1"/></Polygon.Effect>
    </Polygon>
    <Rectangle Width="10" Height="3" Fill="#FCEE0A" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,5,5,0"/>
    <Rectangle Width="3" Height="8" Fill="#FF003C" HorizontalAlignment="Left" VerticalAlignment="Bottom" Margin="5,0,0,5"/>
    <TextBlock x:Name="Icon" Text="&#xE8D6;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="19"
               Foreground="#FFFCEE0A" HorizontalAlignment="Center" VerticalAlignment="Center"/>
  </Grid>
</Window>
'@

$OverlayXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Music Mode" WindowStyle="None" ResizeMode="NoResize" ShowInTaskbar="False"
        Background="#050508" Foreground="White" Opacity="0"
        FontFamily="Bahnschrift, Segoe UI">
  <Window.Resources>
    <Style x:Key="IconBtn" TargetType="Button">
      <Setter Property="Foreground" Value="#00F0FF"/>
      <Setter Property="FontFamily" Value="Segoe Fluent Icons, Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="15"/>
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="40"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Background" Value="#1A00F0FF"/>
      <Setter Property="BorderBrush" Value="#6600F0FF"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="B" Property="BorderBrush" Value="#FCEE0A"/>
                <Setter TargetName="B" Property="Opacity" Value="0.85"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.6"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="RowBtn" TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid x:Name="R" Background="Transparent" Margin="0,0,0,3">
              <Rectangle x:Name="Bar" Width="3" Fill="#FCEE0A" HorizontalAlignment="Left" Opacity="0"/>
              <ContentPresenter Margin="10,5,6,5"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="R" Property="Background" Value="#2200F0FF"/>
                <Setter TargetName="Bar" Property="Opacity" Value="1"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="R" Property="Background" Value="#44FCEE0A"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="PillBtn" TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="FontFamily" Value="Consolas"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="Bold"/>
      <Setter Property="Padding" Value="16,7"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid>
              <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                      BorderThickness="{TemplateBinding BorderThickness}" RenderTransformOrigin="0.5,0.5">
                <Border.RenderTransform><SkewTransform AngleX="-14"/></Border.RenderTransform>
              </Border>
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.75"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid>
    <!-- backdrop: wallpaper, dark tint, grid, scanlines -->
    <Image x:Name="Wall" Stretch="UniformToFill"/>
    <Rectangle>
      <Rectangle.Fill>
        <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
          <GradientStop Color="#EB050508" Offset="0"/>
          <GradientStop Color="#A60A0510" Offset="0.5"/>
          <GradientStop Color="#F0050508" Offset="1"/>
        </LinearGradientBrush>
      </Rectangle.Fill>
    </Rectangle>
    <Rectangle IsHitTestVisible="False">
      <Rectangle.Fill>
        <RadialGradientBrush Center="0.1,1" GradientOrigin="0.1,1" RadiusX="0.6" RadiusY="0.7">
          <GradientStop Color="#40FF003C" Offset="0"/>
          <GradientStop Color="#00FF003C" Offset="1"/>
        </RadialGradientBrush>
      </Rectangle.Fill>
    </Rectangle>
    <Rectangle IsHitTestVisible="False">
      <Rectangle.Fill>
        <RadialGradientBrush Center="0.95,0" GradientOrigin="0.95,0" RadiusX="0.5" RadiusY="0.6">
          <GradientStop Color="#3300F0FF" Offset="0"/>
          <GradientStop Color="#0000F0FF" Offset="1"/>
        </RadialGradientBrush>
      </Rectangle.Fill>
    </Rectangle>
    <Rectangle IsHitTestVisible="False" Opacity="0.14">
      <Rectangle.Fill>
        <DrawingBrush TileMode="Tile" Viewport="0,0,64,64" ViewportUnits="Absolute">
          <DrawingBrush.Drawing>
            <GeometryDrawing>
              <GeometryDrawing.Pen><Pen Brush="#00F0FF" Thickness="1"/></GeometryDrawing.Pen>
              <GeometryDrawing.Geometry><RectangleGeometry Rect="0,0,64,64"/></GeometryDrawing.Geometry>
            </GeometryDrawing>
          </DrawingBrush.Drawing>
        </DrawingBrush>
      </Rectangle.Fill>
      <Rectangle.OpacityMask>
        <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
          <GradientStop Color="#00000000" Offset="0.25"/>
          <GradientStop Color="#FF000000" Offset="1"/>
        </LinearGradientBrush>
      </Rectangle.OpacityMask>
    </Rectangle>
    <Rectangle IsHitTestVisible="False">
      <Rectangle.Fill>
        <LinearGradientBrush StartPoint="0,0" EndPoint="0,4" MappingMode="Absolute" SpreadMethod="Repeat">
          <GradientStop Color="#00000000" Offset="0"/>
          <GradientStop Color="#00000000" Offset="0.5"/>
          <GradientStop Color="#30000000" Offset="0.5"/>
          <GradientStop Color="#30000000" Offset="1"/>
        </LinearGradientBrush>
      </Rectangle.Fill>
    </Rectangle>

    <!-- HUD frame with corner brackets -->
    <Grid Margin="10" IsHitTestVisible="False">
      <Border BorderBrush="#5500F0FF" BorderThickness="1"/>
      <Grid>
        <Grid.Effect><DropShadowEffect Color="#FCEE0A" BlurRadius="16" ShadowDepth="0" Opacity="1"/></Grid.Effect>
        <Path Data="M2,50 L2,2 L50,2" Stroke="#FCEE0A" StrokeThickness="4" HorizontalAlignment="Left" VerticalAlignment="Top"/>
        <Path Data="M0,2 L48,2 L48,50" Stroke="#FCEE0A" StrokeThickness="4" HorizontalAlignment="Right" VerticalAlignment="Top"/>
        <Path Data="M2,0 L2,48 L50,48" Stroke="#FCEE0A" StrokeThickness="4" HorizontalAlignment="Left" VerticalAlignment="Bottom"/>
        <Path Data="M48,0 L48,48 L0,48" Stroke="#FCEE0A" StrokeThickness="4" HorizontalAlignment="Right" VerticalAlignment="Bottom"/>
        <Rectangle Width="140" Height="3" Fill="#FF003C" HorizontalAlignment="Center" VerticalAlignment="Top"/>
      </Grid>
    </Grid>

    <!-- everything below is laid out for a large screen and shrunk to fit smaller ones (see Set-Fit) -->
    <Viewbox Stretch="Uniform">
    <Grid x:Name="Content" Margin="64,40,64,36">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <!-- top bar -->
      <Grid Grid.Row="0">
        <StackPanel VerticalAlignment="Center" HorizontalAlignment="Left">
          <TextBlock Text="// MUSIC_MODE" FontFamily="Consolas" FontSize="18" FontWeight="Bold" Foreground="#FCEE0A">
            <TextBlock.Effect><DropShadowEffect Color="#FCEE0A" BlurRadius="12" ShadowDepth="0" Opacity="0.9"/></TextBlock.Effect>
          </TextBlock>
          <TextBlock FontFamily="Consolas" FontSize="11" Foreground="#00F0FF" Opacity="0.8" Margin="0,2,0,0"
                     Text="SYS.AUDIO &#x25AE; ONLINE   NET://LOCAL"/>
        </StackPanel>

        <Grid HorizontalAlignment="Center" Width="680" Height="50">
          <Border Background="#D9050508" BorderBrush="#FF00F0FF" BorderThickness="1">
            <Border.Effect><DropShadowEffect Color="#00F0FF" BlurRadius="16" ShadowDepth="0" Opacity="0.8"/></Border.Effect>
          </Border>
          <Rectangle Width="5" Fill="#FCEE0A" HorizontalAlignment="Left"/>
          <Grid Margin="20,0,10,0">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBlock Text="&gt;" FontFamily="Consolas" FontSize="18" FontWeight="Bold" Foreground="#FCEE0A" VerticalAlignment="Center"/>
            <Grid Grid.Column="1" Margin="12,0">
              <TextBlock x:Name="Placeholder" Text="SEARCH_TRACKS // ARTISTS // VIDEOS" FontFamily="Consolas" FontSize="14"
                         Foreground="#00F0FF" Opacity="0.5" VerticalAlignment="Center" IsHitTestVisible="False"/>
              <TextBox x:Name="Search" Background="Transparent" BorderThickness="0" Foreground="White" CaretBrush="#FCEE0A"
                       FontFamily="Consolas" FontSize="15" VerticalAlignment="Center"/>
            </Grid>
            <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
              <Button x:Name="SearchSpotify" Style="{StaticResource PillBtn}" Background="#1A00FF9C" BorderBrush="#00FF9C" BorderThickness="1.5"
                      Foreground="#00FF9C" Content="SPOTIFY" Margin="0,0,10,0" ToolTip="Search Spotify (Enter)"/>
              <Button x:Name="SearchYouTube" Style="{StaticResource PillBtn}" Background="#1AFF003C" BorderBrush="#FF003C" BorderThickness="1.5"
                      Foreground="#FF3366" Content="YOUTUBE" ToolTip="Search YouTube (Shift+Enter)" Margin="0,0,10,0"/>
              <Button x:Name="SearchYtMusic" Style="{StaticResource PillBtn}" Background="#1AFF00E5" BorderBrush="#FF00E5" BorderThickness="1.5"
                      Foreground="#FF5CF0" Content="YT MUSIC" ToolTip="Search YouTube Music (Ctrl+Enter)"/>
            </StackPanel>
          </Grid>
        </Grid>

        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,64,0">
          <Button x:Name="GameBtn" Style="{StaticResource PillBtn}" BorderThickness="1.5" Margin="0,0,10,0" Content="OVER GAMES: ON"
                  ToolTip="Show the music button on top of full-screen games (click to turn on or off)"/>
          <Button x:Name="WallBtn" Style="{StaticResource IconBtn}" Content="&#xE8B9;" ToolTip="Change background" Margin="0,0,8,0"/>
          <Button x:Name="CloseBtn" Style="{StaticResource IconBtn}" Content="&#xE8BB;" ToolTip="Leave music mode (Esc)"
                  Foreground="#FF3366" BorderBrush="#99FF003C" Background="#1AFF003C"/>
        </StackPanel>
      </Grid>

      <!-- middle -->
      <Grid Grid.Row="1">
        <StackPanel VerticalAlignment="Center" HorizontalAlignment="Left">
          <TextBlock x:Name="DateText" FontFamily="Consolas" FontSize="20" Foreground="#00F0FF" Margin="8,0,0,-8">
            <TextBlock.Effect><DropShadowEffect Color="#00F0FF" BlurRadius="12" ShadowDepth="0" Opacity="0.9"/></TextBlock.Effect>
          </TextBlock>
          <Grid HorizontalAlignment="Left">
            <TextBlock x:Name="ClockGlitchC" FontSize="190" FontWeight="SemiBold" Foreground="#9900F0FF"/>
            <TextBlock x:Name="ClockGlitchM" FontSize="190" FontWeight="SemiBold" Foreground="#99FF003C"/>
            <TextBlock x:Name="ClockText" FontSize="190" FontWeight="SemiBold" Foreground="#FCEE0A">
              <TextBlock.Effect><DropShadowEffect Color="#FCEE0A" BlurRadius="30" ShadowDepth="0" Opacity="0.8"/></TextBlock.Effect>
            </TextBlock>
          </Grid>

          <Grid x:Name="NowCard" HorizontalAlignment="Left" Margin="6,14,0,0">
            <Border Background="#D9050508" BorderBrush="#9900F0FF" BorderThickness="1" Padding="16,24,18,16">
              <Border.Effect><DropShadowEffect Color="#00F0FF" BlurRadius="14" ShadowDepth="0" Opacity="0.5"/></Border.Effect>
              <StackPanel Orientation="Horizontal">
                <Grid Width="132" Height="132">
                  <Border x:Name="ArtBox" BorderBrush="#FCEE0A" BorderThickness="1"/>
                  <TextBlock x:Name="ArtGlyph" Text="&#xE8D6;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="40"
                             Foreground="#FCEE0A" Opacity="0.7" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Grid>
                <StackPanel VerticalAlignment="Center" Margin="20,0,6,0" Width="400">
                  <Border x:Name="SourceChip" Padding="8,2" HorizontalAlignment="Left" Background="#00FF9C" Visibility="Collapsed">
                    <TextBlock x:Name="SourceText" Text="SPOTIFY" FontFamily="Consolas" FontSize="11" FontWeight="Bold"/>
                  </Border>
                  <TextBlock x:Name="TitleText" Text="Nothing playing" FontSize="28" FontWeight="SemiBold" Margin="0,6,0,0" TextTrimming="CharacterEllipsis"/>
                  <TextBlock x:Name="ArtistText" Text="Play something on Spotify or YouTube" FontFamily="Consolas" FontSize="15"
                             Foreground="#00F0FF" Opacity="0.85" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
                </StackPanel>
              </StackPanel>
            </Border>
            <Border Background="#FCEE0A" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="-1,-9,0,0" Padding="8,2">
              <TextBlock Text="NOW_PLAYING" FontFamily="Consolas" FontWeight="Bold" FontSize="12" Foreground="Black"/>
            </Border>
            <Rectangle Fill="#FF003C" Width="48" Height="3" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,-1,-1"/>
          </Grid>

          <!-- YouTube player (shown instead of the card while a video is on) -->
          <Grid x:Name="YtPanel" HorizontalAlignment="Left" Margin="6,16,0,0" Visibility="Collapsed">
            <Border x:Name="YtFrame" Width="600" Height="338" Background="Black" BorderBrush="#FF003C" BorderThickness="1.5" Padding="1">
              <Border.Effect><DropShadowEffect Color="#FF003C" BlurRadius="22" ShadowDepth="0" Opacity="0.8"/></Border.Effect>
              <Grid x:Name="YtHost"/>
            </Border>
            <Border x:Name="YtTag" Background="#FF003C" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="-1,-11,0,0" Padding="8,2">
              <TextBlock x:Name="YtLabel" Text="YOUTUBE_PLAYER" FontFamily="Consolas" FontWeight="Bold" FontSize="12" Foreground="White"/>
            </Border>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,-14,-1,0">
              <Button x:Name="YtBrowser" Style="{StaticResource IconBtn}" Content="&#xE8A7;" Width="28" Height="24" FontSize="11"
                      Background="#E6050508" ToolTip="Open this video in your browser" Margin="0,0,6,0"/>
              <Button x:Name="YtClose" Style="{StaticResource IconBtn}" Content="&#xE711;" Width="28" Height="24" FontSize="11"
                      Background="#E6050508" Foreground="#FF3366" BorderBrush="#FF003C" ToolTip="Stop and close the player"/>
            </StackPanel>
          </Grid>
        </StackPanel>

        <StackPanel VerticalAlignment="Bottom" HorizontalAlignment="Right" Margin="0,0,10,24">
          <!-- library: Spotify list / YouTube history -->
          <Grid Width="390" Height="370" Margin="0,0,0,20" HorizontalAlignment="Right">
            <Border Background="#D9050508" BorderBrush="#9900F0FF" BorderThickness="1">
              <Border.Effect><DropShadowEffect Color="#00F0FF" BlurRadius="14" ShadowDepth="0" Opacity="0.5"/></Border.Effect>
            </Border>
            <Rectangle Height="3" Width="120" Fill="#FCEE0A" HorizontalAlignment="Left" VerticalAlignment="Top"/>
            <Rectangle Height="3" Width="48" Fill="#FF003C" HorizontalAlignment="Right" VerticalAlignment="Bottom"/>
            <Grid Margin="14,14,10,10">
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>
              <Grid>
                <StackPanel Orientation="Horizontal">
                  <Button x:Name="TabSpotify" Style="{StaticResource PillBtn}" Content="SPOTIFY" BorderBrush="#00FF9C" BorderThickness="1.5" Margin="4,0,10,0"/>
                  <Button x:Name="TabYouTube" Style="{StaticResource PillBtn}" Content="YOUTUBE" BorderBrush="#FF003C" BorderThickness="1.5" Margin="0,0,10,0"/>
                  <Button x:Name="TabLocal" Style="{StaticResource PillBtn}" Content="LOCAL" BorderBrush="#FCEE0A" BorderThickness="1.5"/>
                </StackPanel>
                <Button x:Name="LibRefresh" Style="{StaticResource IconBtn}" Content="&#xE72C;" Width="32" Height="32" FontSize="12"
                        HorizontalAlignment="Right" ToolTip="Refresh"/>
              </Grid>
              <DockPanel Grid.Row="1" Margin="0,12,0,0">
                <StackPanel x:Name="SetupPanel" DockPanel.Dock="Top" Visibility="Collapsed" Margin="2,0,6,8">
                  <TextBlock Text="&gt; LINK SPOTIFY TO SEE YOUR PLAYLISTS" FontFamily="Consolas" FontSize="12" FontWeight="Bold" Foreground="#00FF9C"/>
                  <TextBlock TextWrapping="Wrap" FontFamily="Consolas" FontSize="11" Foreground="#CCFFFFFF" Margin="0,5,0,7"
                             Text="1. Open DASHBOARD, create an app, tick Web API.&#10;2. Redirect URI: http://127.0.0.1:8888/callback&#10;3. Paste the app's Client ID here:"/>
                  <TextBox x:Name="ClientIdBox" Height="28" FontFamily="Consolas" FontSize="12" Foreground="White" Background="#1A00F0FF"
                           BorderBrush="#9900F0FF" CaretBrush="#FCEE0A" VerticalContentAlignment="Center" Padding="4,0"/>
                  <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
                    <Button x:Name="DashBtn" Style="{StaticResource PillBtn}" Content="DASHBOARD" Background="#1A00F0FF" BorderBrush="#00F0FF"
                            BorderThickness="1.5" Foreground="#00F0FF" Padding="12,5" Margin="4,0,12,0"/>
                    <Button x:Name="ConnectBtn" Style="{StaticResource PillBtn}" Content="CONNECT" Background="#00FF9C" Foreground="Black" Padding="14,5"/>
                  </StackPanel>
                  <TextBlock x:Name="SetupStatus" FontFamily="Consolas" FontSize="11" Foreground="#FCEE0A" TextWrapping="Wrap" Margin="0,6,0,0"/>
                </StackPanel>
                <TextBlock x:Name="LibStatus" DockPanel.Dock="Top" FontFamily="Consolas" FontSize="11" Foreground="#FCEE0A"
                           TextWrapping="Wrap" Margin="2,0,6,6" Visibility="Collapsed"/>
                <ScrollViewer VerticalScrollBarVisibility="Hidden" HorizontalScrollBarVisibility="Disabled">
                  <StackPanel x:Name="LibList"/>
                </ScrollViewer>
              </DockPanel>
            </Grid>
          </Grid>
          <TextBlock Text="// QUICK_LINK" FontFamily="Consolas" FontSize="12" FontWeight="Bold" Foreground="#FCEE0A" Margin="0,0,0,10"
                     HorizontalAlignment="Right" Width="240"/>
          <Button x:Name="OpenSpotify" Style="{StaticResource PillBtn}" Width="240" Height="72" Margin="0,0,0,14" Padding="22,0" HorizontalAlignment="Right"
                  Background="#CC050508" BorderBrush="#00FF9C" BorderThickness="2" Foreground="#00FF9C">
            <Button.Effect><DropShadowEffect Color="#00FF9C" BlurRadius="20" ShadowDepth="0" Opacity="0.8"/></Button.Effect>
            <StackPanel>
              <TextBlock Text="SPOTIFY" FontFamily="Bahnschrift" FontSize="28" FontWeight="Bold"/>
              <TextBlock Text="&gt; LAUNCH_APP" FontSize="12" FontWeight="Normal" Opacity="0.85"/>
            </StackPanel>
          </Button>
          <Button x:Name="OpenYouTube" Style="{StaticResource PillBtn}" Width="240" Height="72" Margin="0,0,0,14" Padding="22,0" HorizontalAlignment="Right"
                  Background="#CC050508" BorderBrush="#FF003C" BorderThickness="2" Foreground="#FF3366">
            <Button.Effect><DropShadowEffect Color="#FF003C" BlurRadius="20" ShadowDepth="0" Opacity="0.8"/></Button.Effect>
            <StackPanel>
              <TextBlock Text="YOUTUBE" FontFamily="Bahnschrift" FontSize="26" FontWeight="Bold"/>
              <TextBlock Text="&gt; PLAY_HERE // NO_ADS" FontSize="12" FontWeight="Normal" Opacity="0.85"/>
            </StackPanel>
          </Button>
          <Button x:Name="OpenYtMusic" Style="{StaticResource PillBtn}" Width="240" Height="72" Padding="22,0" HorizontalAlignment="Right"
                  Background="#CC050508" BorderBrush="#FF00E5" BorderThickness="2" Foreground="#FF5CF0">
            <Button.Effect><DropShadowEffect Color="#FF00E5" BlurRadius="20" ShadowDepth="0" Opacity="0.8"/></Button.Effect>
            <StackPanel>
              <TextBlock Text="YT MUSIC" FontFamily="Bahnschrift" FontSize="26" FontWeight="Bold"/>
              <TextBlock Text="&gt; PLAY_HERE // NO_ADS" FontSize="12" FontWeight="Normal" Opacity="0.85"/>
            </StackPanel>
          </Button>
        </StackPanel>
      </Grid>

      <!-- player bar -->
      <Grid Grid.Row="2" HorizontalAlignment="Center" Width="920">
        <Border Background="#E6050508" BorderBrush="#99FCEE0A" BorderThickness="1" Padding="12,10,20,12">
          <Border.Effect><DropShadowEffect Color="#FCEE0A" BlurRadius="18" ShadowDepth="0" Opacity="0.45"/></Border.Effect>
          <Grid>
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <Border x:Name="MiniArt" Width="46" Height="46" BorderBrush="#00F0FF" BorderThickness="1" Background="#33FCEE0A"/>
            <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="14,0">
              <TextBlock x:Name="BarTitle" Text="Nothing playing" FontSize="16" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
              <TextBlock x:Name="BarArtist" Text="" FontFamily="Consolas" FontSize="12" Foreground="#00F0FF" Opacity="0.8" TextTrimming="CharacterEllipsis"/>
            </StackPanel>
            <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
              <Button x:Name="PrevBtn" Style="{StaticResource IconBtn}" Content="&#xE892;" Background="Transparent" BorderThickness="0"/>
              <Button x:Name="PlayBtn" Style="{StaticResource IconBtn}" Content="&#xE768;" Width="56" Height="44" FontSize="18" Margin="8,0"
                      Background="#FCEE0A" Foreground="Black" BorderThickness="0">
                <Button.Effect><DropShadowEffect Color="#FCEE0A" BlurRadius="22" ShadowDepth="0" Opacity="0.9"/></Button.Effect>
              </Button>
              <Button x:Name="NextBtn" Style="{StaticResource IconBtn}" Content="&#xE893;" Background="Transparent" BorderThickness="0"/>
            </StackPanel>
            <StackPanel x:Name="VolPanel" Grid.Column="3" Orientation="Horizontal" VerticalAlignment="Center" Margin="18,0,0,0" Background="Transparent">
              <Button x:Name="VolBtn" Style="{StaticResource IconBtn}" Content="&#xE767;" Background="Transparent" BorderThickness="0"
                      ToolTip="Mute / unmute (scroll to change volume)"/>
              <Grid x:Name="VolTrack" Width="110" Height="22" Margin="4,0,0,0" Background="Transparent" Cursor="Hand" VerticalAlignment="Center">
                <Rectangle Height="4" Fill="#3300F0FF" VerticalAlignment="Center"/>
                <Border x:Name="VolFill" Height="4" Background="#00F0FF" HorizontalAlignment="Left" VerticalAlignment="Center" Width="0"/>
                <Rectangle x:Name="VolKnob" Width="12" Height="12" Fill="#FCEE0A" HorizontalAlignment="Left" VerticalAlignment="Center"
                           RenderTransformOrigin="0.5,0.5">
                  <Rectangle.RenderTransform><RotateTransform Angle="45"/></Rectangle.RenderTransform>
                  <Rectangle.Effect><DropShadowEffect Color="#FCEE0A" BlurRadius="10" ShadowDepth="0" Opacity="1"/></Rectangle.Effect>
                </Rectangle>
              </Grid>
              <TextBlock x:Name="VolText" FontFamily="Consolas" FontSize="12" Foreground="#00F0FF" Width="40" Margin="6,0,0,0"
                         VerticalAlignment="Center" TextAlignment="Right"/>
            </StackPanel>
            <TextBlock x:Name="TimeText" Grid.Column="4" VerticalAlignment="Center" Margin="14,0,0,0" FontFamily="Consolas" FontSize="13"
                       Foreground="#FCEE0A" MinWidth="96" TextAlignment="Right"/>
            <Grid x:Name="ProgTrack" Grid.Row="1" Grid.ColumnSpan="5" Height="4" Margin="8,10,0,0">
              <Rectangle Fill="#22FCEE0A"/>
              <Border x:Name="ProgFill" HorizontalAlignment="Left" Width="0">
                <Border.Background>
                  <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                    <GradientStop Color="#FCEE0A" Offset="0"/>
                    <GradientStop Color="#FF003C" Offset="1"/>
                  </LinearGradientBrush>
                </Border.Background>
                <Border.Effect><DropShadowEffect Color="#FF003C" BlurRadius="10" ShadowDepth="0" Opacity="1"/></Border.Effect>
              </Border>
            </Grid>
          </Grid>
        </Border>
        <Rectangle Height="3" Width="180" Fill="#FCEE0A" VerticalAlignment="Top" HorizontalAlignment="Left"/>
        <Rectangle Height="3" Width="120" Fill="#00F0FF" VerticalAlignment="Bottom" HorizontalAlignment="Right"/>
      </Grid>

      <!-- HUD footer -->
      <Grid Grid.Row="3" Margin="0,12,0,0">
        <TextBlock Text="AUDIO.SUBSYS // LINK_STABLE // SRC: SPOTIFY + YOUTUBE + LOCAL" FontFamily="Consolas" FontSize="11"
                   Foreground="#00F0FF" Opacity="0.5" HorizontalAlignment="Left"/>
        <TextBlock Text="[ESC] EXIT" FontFamily="Consolas" FontSize="11" Foreground="#FCEE0A" Opacity="0.7" HorizontalAlignment="Right"/>
      </Grid>
    </Grid>
    </Viewbox>
  </Grid>
</Window>
'@

$Btn = Read-Xaml $ButtonXaml
$Ov = Read-Xaml $OverlayXaml
$names = 'GameBtn','Wall','Search','Placeholder','SearchSpotify','SearchYouTube','WallBtn','CloseBtn','DateText','ClockText','ArtBox','ArtGlyph',
         'SourceChip','SourceText','TitleText','ArtistText','OpenSpotify','OpenYouTube','MiniArt','BarTitle','BarArtist','PrevBtn','PlayBtn',
         'NextBtn','TimeText','ProgTrack','ProgFill','VolPanel','VolBtn','VolTrack','VolFill','VolKnob','VolText','ClockGlitchC','ClockGlitchM',
         'TabSpotify','TabYouTube','LibRefresh','SetupPanel','ClientIdBox','DashBtn','ConnectBtn','SetupStatus','LibList','LibStatus','NowCard','YtPanel','YtHost','YtBrowser','YtClose',
         'SearchYtMusic','OpenYtMusic','YtFrame','YtTag','YtLabel','TabLocal','Content'
$UI = @{}
foreach ($n in $names) { $UI[$n] = $Ov.FindName($n) }
$BtnGlow = $Btn.FindName('Glow'); $BtnDisc = $Btn.FindName('Disc'); $BtnIcon = $Btn.FindName('Icon')

# ---------------------------------------------------------------- helpers
function Open-Target([string]$target, [string]$fallback) {
  try { Start-Process $target } catch { if ($fallback) { try { Start-Process $fallback } catch { Write-Log "open failed: $_" } } }
}
function Test-SpotifyApp { Test-Path 'Registry::HKEY_CLASSES_ROOT\spotify' }

$script:Yt = $null; $script:YtPending = $null; $script:YtUrl = $null; $script:AdBlocked = 0
function Initialize-YtPlayer {
  if ($script:Yt) { return $true }
  if (-not $script:HasWebView) { return $false }
  try {
    $wv = New-Object Microsoft.Web.WebView2.Wpf.WebView2
    $cp = New-Object Microsoft.Web.WebView2.Wpf.CoreWebView2CreationProperties
    $cp.UserDataFolder = Join-Path $AppDir 'WebView2'
    $cp.AdditionalBrowserArguments = '--autoplay-policy=no-user-gesture-required'
    $wv.CreationProperties = $cp
    $wv.Add_CoreWebView2InitializationCompleted({
      param($sender, $e)
      if (-not $e.IsSuccess) { Write-Log "webview init: $($e.InitializationException)"; return }
      $core = $sender.CoreWebView2
      $null = $core.AddScriptToExecuteOnDocumentCreatedAsync($AdScript)
      $null = $core.AddScriptToExecuteOnDocumentCreatedAsync($YtScript)
      # block requests to ad servers outright
      try {
        foreach ($h in $AdHosts) { $core.AddWebResourceRequestedFilter($h, [Microsoft.Web.WebView2.Core.CoreWebView2WebResourceContext]::All) }
        $core.Add_WebResourceRequested({
          param($s5, $e5)
          try {
            $e5.Response = $script:Yt.CoreWebView2.Environment.CreateWebResourceResponse($null, 403, 'Blocked', '')
            $script:AdBlocked++
            if ($script:AdBlocked -le 3) { Write-Log "adblock: blocked $(([uri]$e5.Request.Uri).Host)$(([uri]$e5.Request.Uri).AbsolutePath)" }
          } catch { Write-Log "adblock: $_" }
        })
      } catch { Write-Log "adblock filter: $_" }
      $core.Add_DOMContentLoaded({ param($s2, $e2) try { $null = $script:Yt.CoreWebView2.ExecuteScriptAsync($YtScript) } catch {} })
      # links that want a new window open inside the player instead of a browser
      $core.Add_NewWindowRequested({ param($s3, $e3) $e3.Handled = $true; $script:Yt.CoreWebView2.Navigate($e3.Uri) })
      $core.Add_SourceChanged({ param($s4, $e4) $script:YtUrl = $script:Yt.CoreWebView2.Source; if ($script:YtUrl -ne 'about:blank') { Set-YtMode $script:YtUrl } })
      $core.Add_NavigationCompleted({ param($s6, $e6) if ($script:YtUrl -and $script:YtUrl -ne 'about:blank') { Set-YtMode $script:YtUrl } })
      if ($script:YtPending) { $core.Navigate($script:YtPending); $script:YtPending = $null }
    })
    [void]$UI.YtHost.Children.Add($wv)
    $script:Yt = $wv
    $null = $wv.EnsureCoreWebView2Async($null)
    return $true
  } catch { Write-Log "webview create: $_"; $script:HasWebView = $false; return $false }
}
# YouTube Music gets a bigger, magenta frame and a zoomed-out page so its whole app (queue, controls) fits
$script:YtMusicMode = $null
function Set-YtMode([string]$url) {
  $music = $url -match '^https?://music\.youtube\.com'
  # the player shrinks with the rest of the layout on small screens, so its page is zoomed out to match
  if ($script:Yt) { try { $z = 1.0; if ($music) { $z = 0.72 }; $z = $z * $script:FitScale; if ($script:Yt.ZoomFactor -ne $z) { $script:Yt.ZoomFactor = $z } } catch {} }
  if ($music -eq $script:YtMusicMode) { return }
  $script:YtMusicMode = $music
  if ($music) { $w = 680; $h = 430; $c = '#FF00E5'; $label = 'YT_MUSIC_PLAYER' }
  else { $w = 600; $h = 338; $c = '#FF003C'; $label = 'YOUTUBE_PLAYER' }
  $col = [System.Windows.Media.ColorConverter]::ConvertFromString($c)
  $UI.YtFrame.Width = $w; $UI.YtFrame.Height = $h
  $UI.YtFrame.BorderBrush = New-Object System.Windows.Media.SolidColorBrush $col
  $fx = New-Object System.Windows.Media.Effects.DropShadowEffect; $fx.Color = $col; $fx.BlurRadius = 22; $fx.ShadowDepth = 0; $fx.Opacity = 0.8
  $UI.YtFrame.Effect = $fx
  $UI.YtTag.Background = New-Object System.Windows.Media.SolidColorBrush $col
  $UI.YtLabel.Text = $label
}
function Open-YtUrl([string]$url) {
  Suspend-LocalPlay
  if (-not (Initialize-YtPlayer)) { Open-Target $url; return }
  Set-YtMode $url
  $UI.NowCard.Visibility = 'Collapsed'; $UI.YtPanel.Visibility = 'Visible'
  $script:YtUrl = $url
  if ($script:Yt.CoreWebView2) { $script:Yt.CoreWebView2.Navigate($url) } else { $script:YtPending = $url }
}
function Start-YouTubeVideo([string]$id) { Open-YtUrl "https://www.youtube.com/watch?v=$id" }
function Close-YtPlayer {
  if ($script:Yt -and $script:Yt.CoreWebView2) { $script:Yt.CoreWebView2.Navigate('about:blank') }
  $UI.YtPanel.Visibility = 'Collapsed'; $UI.NowCard.Visibility = 'Visible'
  $script:LastKey = $null
}
function Find-YouTubeVideo([string]$q) {
  $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36'
  try {
    $html = (Invoke-WebRequest -UseBasicParsing ("https://www.youtube.com/results?search_query=" + [uri]::EscapeDataString($q)) -UserAgent $ua -TimeoutSec 10).Content
    $m = [regex]::Match($html, '"videoRenderer":\{"videoId":"([\w-]{11})"')
    if ($m.Success) { return $m.Groups[1].Value }
  } catch { Write-Log "yt search: $_" }
  return $null
}

function Search-Music([string]$where) {
  $q = $UI.Search.Text.Trim()
  $enc = [uri]::EscapeDataString($q)
  if ($where -eq 'spotify') {
    if (Test-SpotifyApp) { if ($q) { Open-Target "spotify:search:$enc" "https://open.spotify.com/search/$enc" } else { Open-Target 'spotify:' 'https://open.spotify.com' } }
    else { if ($q) { Open-Target "https://open.spotify.com/search/$enc" } else { Open-Target 'https://open.spotify.com' } }
  } elseif ($where -eq 'ytmusic') {
    # YouTube Music: play the top match with its radio queue; nothing found → YT Music's own search page
    if ($q) {
      $vid = Find-YouTubeVideo $q
      if ($vid) { Open-YtUrl "https://music.youtube.com/watch?v=$vid" } else { Open-YtUrl "https://music.youtube.com/search?q=$enc" }
    } else { Open-YtUrl 'https://music.youtube.com' }
  } else {
    # plays the top result right here; if nothing is found, shows the results in the player
    if ($q) {
      $vid = Find-YouTubeVideo $q
      if ($vid) { Start-YouTubeVideo $vid } else { Open-YtUrl "https://www.youtube.com/results?search_query=$enc" }
    } else { Open-YtUrl 'https://www.youtube.com' }
  }
}

function Get-DefaultWallpaper {
  try { $p = (Get-ItemProperty 'HKCU:\Control Panel\Desktop' -Name WallPaper).WallPaper; if ($p -and (Test-Path $p)) { return $p } } catch {}
  $t = Join-Path $env:APPDATA 'Microsoft\Windows\Themes\TranscodedWallpaper'
  if (Test-Path $t) { return $t }
  return $null
}
function Set-Wall([string]$path) {
  if (-not $path -or -not (Test-Path $path)) { $UI.Wall.Source = $null; return }
  try {
    $b = New-Object System.Windows.Media.Imaging.BitmapImage
    $b.BeginInit(); $b.CacheOption = 'OnLoad'; $b.UriSource = New-Object System.Uri $path; $b.DecodePixelWidth = 2560; $b.EndInit(); $b.Freeze()
    $UI.Wall.Source = $b
  } catch { Write-Log "wallpaper: $_" }
}
function Set-WallFromSettings { if ($script:Settings.wallpaper) { Set-Wall $script:Settings.wallpaper } else { Set-Wall (Get-DefaultWallpaper) } }
function Select-Wall {
  $dlg = New-Object Microsoft.Win32.OpenFileDialog
  $dlg.Filter = 'Images|*.jpg;*.jpeg;*.png;*.bmp;*.gif;*.webp|All files|*.*'
  $dlg.Title = 'Pick a music mode background'
  if ($dlg.ShowDialog()) { $script:Settings.wallpaper = $dlg.FileName; Save-Settings; Set-Wall $dlg.FileName }
}
function Reset-Wall { $script:Settings.wallpaper = ''; Save-Settings; Set-WallFromSettings }

function Format-Span([TimeSpan]$t) { if ($t.TotalHours -ge 1) { '{0}:{1:mm}:{1:ss}' -f [int][math]::Floor($t.TotalHours), $t } else { '{0}:{1:ss}' -f [int][math]::Floor($t.TotalMinutes), $t } }

# ---------------------------------------------------------------- now playing
$script:LastKey = $null
function Set-Art($bmp) {
  if ($bmp) {
    $brush = New-Object System.Windows.Media.ImageBrush $bmp; $brush.Stretch = 'UniformToFill'
    $UI.ArtBox.Background = $brush; $UI.MiniArt.Background = $brush; $UI.ArtGlyph.Visibility = 'Collapsed'
  } else {
    $g = New-Object System.Windows.Media.LinearGradientBrush ([System.Windows.Media.Color]::FromRgb(0x2A,0x26,0x00)), ([System.Windows.Media.Color]::FromRgb(0x00,0x22,0x2A)), 45
    $UI.ArtBox.Background = $g; $UI.MiniArt.Background = $g; $UI.ArtGlyph.Visibility = 'Visible'
  }
}
$script:CurSession = $null; $script:CurPlaying = $false
function Update-Timeline($s, [bool]$playing) {
  $tl = $s.GetTimelineProperties()
  $end = $tl.EndTime - $tl.StartTime
  if ($end.TotalSeconds -gt 1) {
    $pos = $tl.Position
    if ($playing) { $pos = $pos + ([DateTimeOffset]::Now - $tl.LastUpdatedTime) }
    if ($pos -gt $end) { $pos = $end }
    if ($pos.TotalSeconds -lt 0) { $pos = [TimeSpan]::Zero }
    $UI.TimeText.Text = '{0} / {1}' -f (Format-Span $pos), (Format-Span $end)
    $UI.ProgFill.Width = [math]::Max([double]0.0, [double]$UI.ProgTrack.ActualWidth * ($pos.TotalSeconds / $end.TotalSeconds))
  } else { $UI.TimeText.Text = ''; $UI.ProgFill.Width = 0 }
}
# -Light: only move the progress bar of the session we already know (cheap); a full update finds the
# session again and reads its song info, which talks to Spotify/the browser and costs much more
function Update-Media([switch]$Light) {
  if ($Light) {
    if ($script:ShowingLocal -and $script:LocalOn) { try { Update-LocalMedia -Light } catch { Write-Log "local update: $_" } }
    elseif ($script:CurSession) { try { Update-Timeline $script:CurSession $script:CurPlaying } catch { $script:CurSession = $null } }
    return
  }
  # a song from LOCAL wins while it plays; paused, it wins unless Spotify/YouTube is playing
  if ($script:LocalOn -and $script:LocalPlaying) { try { Update-LocalMedia } catch { Write-Log "local update: $_" }; return }
  $s = $null
  try { $s = Get-MusicSession } catch {}
  if ($script:LocalOn) {
    $other = $false; try { $other = $s -and $s.GetPlaybackInfo().PlaybackStatus -eq 'Playing' } catch {}
    if (-not $other) { try { Update-LocalMedia } catch { Write-Log "local update: $_" }; return }
  }
  $script:ShowingLocal = $false
  $script:CurSession = $s
  if (-not $s) {
    if ($script:LastKey -ne '') {
      $script:LastKey = ''
      $UI.TitleText.Text = 'Nothing playing'; $UI.ArtistText.Text = 'Play something on Spotify or YouTube'
      $UI.BarTitle.Text = 'Nothing playing'; $UI.BarArtist.Text = ''
      $UI.SourceChip.Visibility = 'Collapsed'; Set-Art $null
    }
    $UI.PlayBtn.Content = [string][char]0xE768; $UI.TimeText.Text = ''; $UI.ProgFill.Width = 0
    return
  }
  try {
    $info = $s.GetPlaybackInfo()
    $playing = ($info.PlaybackStatus -eq 'Playing')
    $script:CurPlaying = $playing
    if ($playing) { $UI.PlayBtn.Content = [string][char]0xE769 } else { $UI.PlayBtn.Content = [string][char]0xE768 }

    $props = Wait-Op ($s.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
    if ($props) {
      $isSpotify = $s.SourceAppUserModelId -match 'spotify'
      if ($isSpotify -and $playing) { Add-Recent $props.Title $props.Artist }
      $key ="$($s.SourceAppUserModelId)|$($props.Title)|$($props.Artist)"
      if ($key -ne $script:LastKey) {
        $script:LastKey = $key
        $title = if ($props.Title) { $props.Title } else { 'Unknown' }
        $UI.TitleText.Text = $title; $UI.ArtistText.Text = $props.Artist
        $UI.BarTitle.Text = $title; $UI.BarArtist.Text = $props.Artist
        $UI.SourceChip.Visibility = 'Visible'
        if ($isSpotify) { $UI.SourceText.Text = 'SPOTIFY'; $UI.SourceText.Foreground = 'Black'; $UI.SourceChip.Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(0x00,0xFF,0x9C)) }
        else { $UI.SourceText.Text = 'YOUTUBE'; $UI.SourceText.Foreground = 'White'; $UI.SourceChip.Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(0xFF,0x00,0x3C)) }
        Set-Art (Get-Art $props)
      }
    }

    Update-Timeline $s $playing
  } catch { Write-Log "update: $_" }
}

function Invoke-Media([string]$what) {
  if ($script:ShowingLocal -and $script:LocalOn) { try { Invoke-LocalMedia $what } catch { Write-Log "local control: $_" }; return }
  $s = $null
  try { $s = Get-MusicSession } catch {}
  if ($s) {
    try {
      switch ($what) {
        'toggle' { $op = $s.TryTogglePlayPauseAsync() }
        'next'   { $op = $s.TrySkipNextAsync() }
        'prev'   { $op = $s.TrySkipPreviousAsync() }
      }
      $null = Wait-Op $op ([bool])
    } catch { Write-Log "control: $_" }
  } else {
    switch ($what) { 'toggle' { Send-MediaKey 0xB3 } 'next' { Send-MediaKey 0xB0 } 'prev' { Send-MediaKey 0xB1 } }
  }
  $script:LastKey = $null
  Update-Media
}

# ---------------------------------------------------------------- volume UI
$script:VolDragging = $false
function Update-Volume {
  if (-not $script:HasAudio) { $UI.VolPanel.Visibility = 'Collapsed'; return }
  try {
    $v = [MM.Audio]::Volume; $muted = [MM.Audio]::Mute
    $shown = if ($muted) { 0 } else { $v }
    $w = $UI.VolTrack.Width
    $UI.VolFill.Width = $w * $shown
    $UI.VolKnob.Margin = New-Object System.Windows.Thickness ([math]::Max([double]0.0, [math]::Min([double]($w - 12), [double]($w * $shown - 6)))), 0, 0, 0
    $UI.VolText.Text = if ($muted) { 'Muted' } else { '{0}' -f [int][math]::Round($v * 100) }
    $glyph = if ($muted -or $v -le 0.001) { 0xE74F } elseif ($v -lt 0.34) { 0xE993 } elseif ($v -lt 0.67) { 0xE994 } else { 0xE995 }
    $UI.VolBtn.Content = [string][char]$glyph
  } catch { Write-Log "volume read: $_" }
}
function Set-VolumeLevel([double]$level) {
  if (-not $script:HasAudio) { return }
  try {
    $level = [math]::Max([double]0.0, [math]::Min([double]1.0, $level))
    [MM.Audio]::Volume = [float]$level
    if ([MM.Audio]::Mute -and $level -gt 0) { [MM.Audio]::Mute = $false }
  } catch { Write-Log "volume set: $_" }
  Update-Volume
}
function Set-VolumeFromMouse($e) {
  $x = $e.GetPosition($UI.VolTrack).X
  Set-VolumeLevel ($x / $UI.VolTrack.Width)
}

# ---------------------------------------------------------------- library panel (Spotify list / YouTube history)
$script:LibTab = 'spotify'
function New-Brush([string]$hex) { (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex) }
function Format-Ago([datetime]$t) {
  $d = (Get-Date) - $t
  if ($d.TotalMinutes -lt 1) { return 'JUST NOW' }
  if ($d.TotalMinutes -lt 60) { return '{0}M AGO' -f [int]$d.TotalMinutes }
  if ($d.TotalHours -lt 24) { return '{0}H AGO' -f [int]$d.TotalHours }
  if ($d.TotalDays -lt 30) { return '{0}D AGO' -f [int]$d.TotalDays }
  return $t.ToString('dd.MMM.yyyy').ToUpper()
}
function Add-LibHeader([string]$text) {
  $tb = New-Object System.Windows.Controls.TextBlock
  $tb.Text = "// $text"; $tb.FontFamily = 'Consolas'; $tb.FontSize = 11; $tb.FontWeight = 'Bold'
  $tb.Foreground = New-Brush '#FCEE0A'; $tb.Margin = '2,8,0,6'
  [void]$UI.LibList.Children.Add($tb)
}
function Add-LibNote([string]$text) {
  $tb = New-Object System.Windows.Controls.TextBlock
  $tb.Text = $text; $tb.FontFamily = 'Consolas'; $tb.FontSize = 11; $tb.TextWrapping = 'Wrap'
  $tb.Foreground = New-Brush '#9900F0FF'; $tb.Margin = '10,2,6,8'
  [void]$UI.LibList.Children.Add($tb)
}
function Add-LibItem([string]$title, [string]$sub, [string]$img, [string]$target, [bool]$wide) {
  $b = New-Object System.Windows.Controls.Button
  $b.Style = $Ov.FindResource('RowBtn'); $b.Tag = $target; $b.ToolTip = $title
  $g = New-Object System.Windows.Controls.Grid
  $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = 'Auto'
  $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = '*'
  [void]$g.ColumnDefinitions.Add($c1); [void]$g.ColumnDefinitions.Add($c2)
  $box = New-Object System.Windows.Controls.Border
  $box.Width = if ($wide) { 72 } else { 42 }; $box.Height = if ($wide) { 40 } else { 42 }
  $box.Background = New-Brush '#22FCEE0A'; $box.BorderBrush = New-Brush '#5500F0FF'; $box.BorderThickness = 1
  if ($img) {
    try {
      $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
      $bmp.BeginInit(); $bmp.UriSource = New-Object System.Uri $img; $bmp.DecodePixelWidth = 144; $bmp.EndInit()
      $im = New-Object System.Windows.Controls.Image; $im.Source = $bmp; $im.Stretch = 'UniformToFill'
      $box.Child = $im
    } catch {}
  } else {
    $gl = New-Object System.Windows.Controls.TextBlock
    $gl.Text = [string][char]0xE8D6; $gl.FontFamily = 'Segoe Fluent Icons, Segoe MDL2 Assets'; $gl.FontSize = 15
    $gl.Foreground = New-Brush '#FCEE0A'; $gl.HorizontalAlignment = 'Center'; $gl.VerticalAlignment = 'Center'
    $box.Child = $gl
  }
  [void]$g.Children.Add($box)
  $script:LastItemBox = $box
  $sp = New-Object System.Windows.Controls.StackPanel
  $sp.Margin = '12,0,0,0'; $sp.VerticalAlignment = 'Center'
  [System.Windows.Controls.Grid]::SetColumn($sp, 1)
  $t1 = New-Object System.Windows.Controls.TextBlock
  $t1.Text = $title; $t1.FontSize = 14; $t1.FontWeight = 'SemiBold'; $t1.TextTrimming = 'CharacterEllipsis'
  $t2 = New-Object System.Windows.Controls.TextBlock
  $t2.Text = $sub; $t2.FontFamily = 'Consolas'; $t2.FontSize = 11; $t2.Foreground = New-Brush '#00F0FF'; $t2.Opacity = 0.8
  $t2.TextTrimming = 'CharacterEllipsis'; $t2.Margin = '0,2,0,0'
  [void]$sp.Children.Add($t1); [void]$sp.Children.Add($t2)
  [void]$g.Children.Add($sp)
  $b.Content = $g
  $b.Add_Click({ param($sender, $e) Open-LibTarget ([string]$sender.Tag) })
  [void]$UI.LibList.Children.Add($b)
}
function Set-LibStatus([string]$t) {
  $UI.LibStatus.Text = $t
  $UI.LibStatus.Visibility = if ($t) { 'Visible' } else { 'Collapsed' }
}
function New-PanelButton([string]$text, [string]$bg, [string]$fg, [string]$border, [string]$tag) {
  $b = New-Object System.Windows.Controls.Button
  $b.Style = $Ov.FindResource('PillBtn'); $b.Content = $text; $b.Tag = $tag
  $b.Background = New-Brush $bg; $b.Foreground = New-Brush $fg; $b.Padding = '12,5'
  if ($border) { $b.BorderBrush = New-Brush $border; $b.BorderThickness = 1.5 }
  $b.Add_Click({ param($sender, $e) Open-LibTarget ([string]$sender.Tag) })
  return $b
}
function Add-EnablePlayback {
  if ($UI.LibList.Children.Count -gt 0 -and [string]$UI.LibList.Children[0].Tag -eq 'enable-note') { return }
  $b = New-PanelButton 'ENABLE PLAYBACK' '#FCEE0A' '#000000' $null 'enable-playback'
  $b.HorizontalAlignment = 'Left'; $b.Margin = '6,0,0,10'
  $tb = New-Object System.Windows.Controls.TextBlock
  $tb.Text = 'Playing from Music Mode needs one more Spotify permission. Press ENABLE PLAYBACK, then Agree.'
  $tb.FontFamily = 'Consolas'; $tb.FontSize = 11; $tb.TextWrapping = 'Wrap'; $tb.Foreground = New-Brush '#FCEE0A'
  $tb.Margin = '6,0,6,6'; $tb.Tag = 'enable-note'
  [void]$UI.LibList.Children.Insert(0, $b)
  [void]$UI.LibList.Children.Insert(0, $tb)
}
function Start-SpotifyPlay([string]$context, [string]$track) {
  if (-not (Test-SpotifyPlayback)) { Set-LibStatus ''; Add-EnablePlayback; $null = $UI.LibList.Parent.ScrollToTop(); return }
  try {
    $dev = Get-SpotifyDevice
    if (-not $dev) {
      if (Start-SpotifyMinimized) { Set-LibStatus '> Starting Spotify in the background... click the song again in a few seconds.' }
      else { Set-LibStatus '! Spotify is not open on any device. Open the Spotify app (it can stay minimized), then try again.' }
      return
    }
    $body = @{}
    if ($context -eq 'liked') {
      # Liked Songs has no playable link in the API: send the songs themselves (starting at the one clicked)
      $all = @(Get-PlaylistTracks 'liked' | ForEach-Object { [string]$_.uri })
      if ($all.Count -eq 0) { Set-LibStatus '! No liked songs to play.'; return }
      $body.uris = @($all | Select-Object -First 300)
      if ($track -and ($body.uris -contains $track)) { $body.offset = @{ uri = $track } }
    }
    elseif ($context) { $body.context_uri = $context; if ($track) { $body.offset = @{ uri = $track } } }
    else { $body.uris = @($track) }
    $path = '/me/player/play'
    if (-not $dev.is_active) { $path += '?device_id=' + $dev.id }
    Suspend-LocalPlay
    $null = Invoke-SpotifyApi 'PUT' $path $body
    Set-LibStatus ("> PLAYING ON " + ([string]$dev.name).ToUpper())
    $script:LastKey = $null
  } catch {
    $m = Get-ApiError $_
    Write-Log "spotify play: $m"
    if ($m -match 'PREMIUM') { Set-LibStatus '! Spotify only lets apps start playback for Premium accounts.' }
    else { Set-LibStatus "! Spotify: $m" }
  }
}
function Open-LibTarget([string]$t) {
  if ($t -eq 'enable-playback') { try { Start-SpotifyConnect } catch { Write-Log "connect: $_" }; Set-LibStatus '> Log in and press Agree in your browser, then come back here.'; return }
  if ($t -eq 'back') { $script:LibView = $null; Set-LibStatus ''; Show-Lib 'spotify'; return }
  if ($t -like 'view:*') { $script:LibView = $t.Substring(5); Set-LibStatus ''; Show-Lib 'spotify'; return }
  if ($t -like 'play:*') { $parts = $t.Substring(5).Split('|'); Start-SpotifyPlay $parts[0] $parts[1]; return }
  if ($t -like 'local:*') { Start-LocalPlay $script:LocalShown ([int]$t.Substring(6)); return }
  if ($t -eq 'local-all') { Start-LocalPlay $script:LocalShown 0; return }
  if ($t -eq 'local-shuffle') { $all = @($script:LocalShown); if ($all.Count) { Start-LocalPlay @($all | Get-Random -Count $all.Count) 0 }; return }
  if ($t -like 'spotify:*') {
    $web = if ($t -like 'spotify:search:*') { 'https://open.spotify.com/search/' + $t.Substring(15) } else { $t -replace '^spotify:(\w+):(.+)$', 'https://open.spotify.com/$1/$2' }
    if (Test-SpotifyApp) { Open-Target $t $web } else { Open-Target $web }
  } elseif ($t -match '^https://(www\.|m\.|music\.)?youtube\.com/|^https://youtu\.be/') {
    $m = [regex]::Match($t, '(?:[?&]v=|/shorts/|youtu\.be/)([\w-]{11})')
    if ($m.Success) { Start-YouTubeVideo $m.Groups[1].Value } else { Open-YtUrl $t }
  } elseif ($t) { Open-Target $t }
}
function Set-TabStyle {
  $tabs = @(
    @{ B = $UI.TabSpotify; K = 'spotify'; On = '#00FF9C'; OnFg = '#000000'; OffFg = '#00FF9C' },
    @{ B = $UI.TabYouTube; K = 'youtube'; On = '#FF003C'; OnFg = '#FFFFFF'; OffFg = '#FF3366' },
    @{ B = $UI.TabLocal;   K = 'local';   On = '#FCEE0A'; OnFg = '#000000'; OffFg = '#FCEE0A' })
  foreach ($t in $tabs) {
    if ($script:LibTab -eq $t.K) { $t.B.Background = New-Brush $t.On; $t.B.Foreground = New-Brush $t.OnFg }
    else { $t.B.Background = New-Brush ('#1A' + $t.On.Substring(1)); $t.B.Foreground = New-Brush $t.OffFg }
  }
}

# ---------------------------------------------------------------- my music (audio files on this PC)
# songs in the Music and Downloads folders; titles/artists come from the files' tags (remembered on disk)
$LocalExts = '.mp3', '.m4a', '.flac', '.wav', '.wma', '.aac'
$LocalCachePath = Join-Path $AppDir 'localmusic.json'
$script:LocalTags = @{}
# (the extra parentheses make PowerShell 5.1 hand over the saved songs one by one instead of as one list)
if (Test-Path $LocalCachePath) { try { (Get-Content $LocalCachePath -Raw | ConvertFrom-Json) | ForEach-Object { if ($_.P) { $script:LocalTags[[string]$_.P] = $_ } } } catch {} }
$script:LocalSongs = $null; $script:LocalScanAt = [DateTime]::MinValue; $script:LocalShown = @(); $script:LocalScan = $null
function Get-LocalFolders { @([Environment]::GetFolderPath('MyMusic'), (Join-Path $env:USERPROFILE 'Downloads')) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique }
# finding the files runs on a background thread: a Downloads folder can hold 100,000s of files
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Threading.Tasks;
namespace MM {
  public static class Files {
    public static Task<string[]> FindAsync(string[] roots, string[] exts, int maxDepth) {
      return Task.Run(() => Find(roots, exts, maxDepth));
    }
    public static string[] Find(string[] roots, string[] exts, int maxDepth) {
      var want = new HashSet<string>(exts, StringComparer.OrdinalIgnoreCase);
      var found = new List<string>();
      var queue = new Queue<KeyValuePair<string, int>>();
      foreach (var r in roots) queue.Enqueue(new KeyValuePair<string, int>(r, 0));
      while (queue.Count > 0) {
        var cur = queue.Dequeue();
        try { foreach (var f in Directory.EnumerateFiles(cur.Key)) { if (want.Contains(Path.GetExtension(f))) found.Add(f); } } catch { }
        if (cur.Value >= maxDepth) continue;
        try {
          foreach (var d in Directory.EnumerateDirectories(cur.Key)) {
            var n = Path.GetFileName(d);
            if (n.StartsWith(".") || n.Equals("node_modules", StringComparison.OrdinalIgnoreCase)) continue;
            if ((File.GetAttributes(d) & (FileAttributes.Hidden | FileAttributes.System | FileAttributes.ReparsePoint)) != 0) continue;
            queue.Enqueue(new KeyValuePair<string, int>(d, cur.Value + 1));
          }
        } catch { }
      }
      return found.ToArray();
    }
  }
}
'@
$script:LocalWork = $null; $script:LocalProgress = $null
function Start-LocalScan {
  if ($script:LocalScan -or $script:LocalWork) { return }
  $script:LocalScan = [MM.Files]::FindAsync([string[]]@(Get-LocalFolders), [string[]]$LocalExts, 4)
  $localScanTimer.Interval = [TimeSpan]::FromMilliseconds(200)
  $localScanTimer.Start()
}
# one song's title/artist/length: from the cache, or read from the file's tags (needs this UI thread)
function Add-LocalSong($w, [string]$path) {
  $f = New-Object System.IO.FileInfo $path
  if ($w.Tags.ContainsKey($f.FullName)) { return }
  $c = $script:LocalTags[$f.FullName]
  if (-not $c -or [long]$c.W -ne $f.LastWriteTimeUtc.Ticks) {
    $t = ''; $a = ''; $l = 0
    try {
      if (-not $w.Sh) { $w.Sh = New-Object -ComObject Shell.Application }
      $d = $w.Ns[$f.DirectoryName]; if (-not $d) { $d = $w.Sh.Namespace($f.DirectoryName); $w.Ns[$f.DirectoryName] = $d }
      $it = $d.ParseName($f.Name)
      # 21 = Title, 13 = Contributing artists, 27 = Length (same numbers in every Windows language)
      $t = ([string]$d.GetDetailsOf($it, 21)).Trim(); $a = ([string]$d.GetDetailsOf($it, 13)).Trim()
      $ts = [TimeSpan]::Zero; if ([TimeSpan]::TryParse(([string]$d.GetDetailsOf($it, 27)).Trim(), [ref]$ts)) { $l = [int]$ts.TotalSeconds }
    } catch {}
    if (-not $t) { $t = [IO.Path]::GetFileNameWithoutExtension($f.Name) }
    $c = [pscustomobject]@{ P = $f.FullName; W = $f.LastWriteTimeUtc.Ticks; T = $t; A = $a; L = $l }
    $w.Changed = $true
  }
  $w.Tags[$f.FullName] = $c
  [void]$w.Out.Add([pscustomobject]@{ Path = $f.FullName; Title = [string]$c.T; Artist = [string]$c.A; Length = [int]$c.L })
}
# waits for the background search, then reads tags in small slices so music mode never freezes
$localScanTimer = New-Object System.Windows.Threading.DispatcherTimer
$localScanTimer.Add_Tick({
  try {
    if ($script:LocalScan) {
      if (-not $script:LocalScan.IsCompleted) { return }
      $paths = @(); try { $paths = @($script:LocalScan.Result) } catch { Write-Log "local scan: $_" }
      $script:LocalScan = $null
      $script:LocalWork = @{ Paths = $paths; Pos = 0; Tags = @{}; Out = (New-Object System.Collections.ArrayList); Changed = $false; Sh = $null; Ns = @{} }
      $localScanTimer.Interval = [TimeSpan]::FromMilliseconds(15)
    }
    $w = $script:LocalWork
    if (-not $w) { $localScanTimer.Stop(); return }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($w.Pos -lt $w.Paths.Count -and $sw.ElapsedMilliseconds -lt 60) { Add-LocalSong $w $w.Paths[$w.Pos]; $w.Pos++ }
    if ($w.Pos -lt $w.Paths.Count) {
      if ($script:LocalProgress) { $script:LocalProgress.Text = "> Reading song info... $($w.Pos) of $($w.Paths.Count)" }
      return
    }
    $localScanTimer.Stop(); $script:LocalWork = $null
    if ($w.Changed -or $w.Tags.Count -ne $script:LocalTags.Count) {
      $script:LocalTags = $w.Tags
      try { ConvertTo-Json -InputObject @($w.Tags.Values) -Compress | Set-Content -Encoding utf8 $LocalCachePath } catch {}
    }
    $script:LocalSongs = @($w.Out | Sort-Object Title, Artist)
    $script:LocalScanAt = Get-Date
    if ($script:On -and $script:LibTab -eq 'local') { Show-Lib 'local' }
  } catch { Write-Log "local songs: $_"; $script:LocalScan = $null; $script:LocalWork = $null; $localScanTimer.Stop() }
})
function Show-LocalLib([switch]$Fresh) {
  $stale = ((Get-Date) - $script:LocalScanAt).TotalSeconds -gt 120
  if ($Fresh -or $stale) { Start-LocalScan }
  $script:LocalProgress = $null
  if ($null -eq $script:LocalSongs) {
    Add-LibHeader 'MY_MUSIC'
    Add-LibNote '> Looking for songs in your Music and Downloads folders...'
    $script:LocalProgress = $UI.LibList.Children[$UI.LibList.Children.Count - 1]
    return
  }
  $songs = @($script:LocalSongs)
  $script:LocalShown = $songs
  if ($songs.Count -gt 0) {
    $row = New-Object System.Windows.Controls.StackPanel
    $row.Orientation = 'Horizontal'; $row.Margin = '4,0,0,6'
    $all = New-PanelButton 'PLAY ALL' '#FCEE0A' '#000000' $null 'local-all'; $all.Margin = '0,0,12,0'
    $shuf = New-PanelButton 'SHUFFLE' '#1AFCEE0A' '#FCEE0A' '#FCEE0A' 'local-shuffle'
    [void]$row.Children.Add($all); [void]$row.Children.Add($shuf)
    [void]$UI.LibList.Children.Add($row)
  }
  Add-LibHeader "MY_MUSIC [$($songs.Count)]"
  if ($songs.Count -eq 0) { Add-LibNote 'No songs found. Put MP3, M4A, FLAC, WAV, WMA or AAC files in your Music or Downloads folder, then press refresh.' }
  for ($i = 0; $i -lt $songs.Count; $i++) {
    $s = $songs[$i]
    $artist = if ($s.Artist) { $s.Artist } else { 'UNKNOWN ARTIST' }
    $sub = if ($s.Length -gt 0) { '{0} // {1}:{2:00}' -f $artist, [int][math]::Floor($s.Length / 60), ($s.Length % 60) } else { $artist }
    Add-LibItem $s.Title $sub $null "local:$i" $false
  }
  if ($songs.Count -gt 0) { Add-LibNote ('From: ' + ((Get-LocalFolders | ForEach-Object { Split-Path $_ -Leaf }) -join ' + ') + ' (and folders inside them)') }
}

# the player (plays inside Music Mode, keeps playing while music mode is hidden)
$script:LocalPlayer = $null; $script:LocalQueue = @(); $script:LocalIndex = -1
$script:LocalOn = $false; $script:LocalPlaying = $false; $script:ShowingLocal = $false; $script:LocalFails = 0
function Get-LocalPlayer {
  if (-not $script:LocalPlayer) {
    $p = New-Object System.Windows.Media.MediaPlayer
    $p.Volume = 1.0
    $p.Add_MediaOpened({ $script:LocalFails = 0 })
    $p.Add_MediaEnded({ try { Step-Local 1 } catch { Write-Log "local next: $_" } })
    $p.Add_MediaFailed({
      param($sender, $e)
      Write-Log "local play: $($e.ErrorException.Message)"
      $script:LocalFails++
      if ($script:LocalFails -lt 5) { Step-Local 1 } else { Stop-LocalPlay; Set-LibStatus '! Could not play these files.' }
    })
    $script:LocalPlayer = $p
  }
  return $script:LocalPlayer
}
function Open-LocalTrack {
  $song = $script:LocalQueue[$script:LocalIndex]
  $p = Get-LocalPlayer
  $p.Open((New-Object System.Uri $song.Path)); $p.Play()
  $script:LocalOn = $true; $script:LocalPlaying = $true
  Update-Media
}
function Start-LocalPlay($queue, [int]$index) {
  $queue = @($queue)
  if ($queue.Count -eq 0) { return }
  # pause Spotify / YouTube so they don't play over each other
  try { $s = Get-MusicSession; if ($s -and $s.GetPlaybackInfo().PlaybackStatus -eq 'Playing') { $null = Wait-Op ($s.TryPauseAsync()) ([bool]) } } catch {}
  $script:LocalQueue = $queue
  $script:LocalIndex = [math]::Max(0, [math]::Min($index, $queue.Count - 1))
  Set-LibStatus ''
  Open-LocalTrack
}
function Step-Local([int]$d) {
  if (-not $script:LocalOn) { return }
  $n = $script:LocalIndex + $d
  if ($n -ge $script:LocalQueue.Count) { Stop-LocalPlay; return }
  $script:LocalIndex = [math]::Max(0, $n)
  Open-LocalTrack
}
function Suspend-LocalPlay { if ($script:LocalOn -and $script:LocalPlaying) { $script:LocalPlayer.Pause(); $script:LocalPlaying = $false } }
function Stop-LocalPlay {
  if ($script:LocalPlayer) { $script:LocalPlayer.Close() }
  $script:LocalOn = $false; $script:LocalPlaying = $false; $script:LastKey = $null
  Update-Media
}
function Invoke-LocalMedia([string]$what) {
  $p = $script:LocalPlayer
  switch ($what) {
    'toggle' { if ($script:LocalPlaying) { $p.Pause(); $script:LocalPlaying = $false } else { $p.Play(); $script:LocalPlaying = $true } }
    'next'   { Step-Local 1; return }
    'prev'   { if ($p.Position.TotalSeconds -gt 3) { $p.Position = [TimeSpan]::Zero } else { Step-Local -1; return } }
  }
  Update-Media
}
function Get-LocalArt([string]$path) {
  try {
    $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
    $null = [Windows.Storage.FileProperties.StorageItemThumbnail, Windows.Storage, ContentType = WindowsRuntime]
    $f = Wait-Op ([Windows.Storage.StorageFile]::GetFileFromPathAsync($path)) ([Windows.Storage.StorageFile])
    if (-not $f) { return $null }
    $th = Wait-Op ($f.GetThumbnailAsync([Windows.Storage.FileProperties.ThumbnailMode]::MusicView, 300)) ([Windows.Storage.FileProperties.StorageItemThumbnail])
    # 'Icon' means the file has no cover of its own (just the generic music icon)
    if (-not $th -or [string]$th.Type -ne 'Image') { return $null }
    return (ConvertTo-Bitmap $th)
  } catch { Write-Log "local art: $_"; return $null }
}
function Update-LocalMedia([switch]$Light) {
  $script:ShowingLocal = $true; $script:CurSession = $null
  $song = $script:LocalQueue[$script:LocalIndex]
  $p = $script:LocalPlayer
  if ($script:LocalPlaying) { $UI.PlayBtn.Content = [string][char]0xE769 } else { $UI.PlayBtn.Content = [string][char]0xE768 }
  $key = "local|$($song.Path)"
  if (-not $Light -and $key -ne $script:LastKey) {
    $script:LastKey = $key
    $UI.TitleText.Text = $song.Title; $UI.ArtistText.Text = $song.Artist
    $UI.BarTitle.Text = $song.Title; $UI.BarArtist.Text = $song.Artist
    $UI.SourceChip.Visibility = 'Visible'; $UI.SourceText.Text = 'LOCAL'; $UI.SourceText.Foreground = 'Black'
    $UI.SourceChip.Background = New-Brush '#FCEE0A'
    Set-Art (Get-LocalArt $song.Path)
  }
  $end = if ($p.NaturalDuration.HasTimeSpan) { $p.NaturalDuration.TimeSpan } else { [TimeSpan]::FromSeconds($song.Length) }
  if ($end.TotalSeconds -gt 1) {
    $pos = $p.Position; if ($pos -gt $end) { $pos = $end }
    $UI.TimeText.Text = '{0} / {1}' -f (Format-Span $pos), (Format-Span $end)
    $UI.ProgFill.Width = [math]::Max([double]0.0, [double]$UI.ProgTrack.ActualWidth * ($pos.TotalSeconds / $end.TotalSeconds))
  } else { $UI.TimeText.Text = ''; $UI.ProgFill.Width = 0 }
}
function Show-LocalRecent {
  Add-LibHeader 'RECENTLY_PLAYED'
  if ($script:Recent.Count -eq 0) { Add-LibNote 'Songs you play on Spotify will show up here.'; return }
  foreach ($r in $script:Recent) {
    $when = ''; try { $when = Format-Ago ([datetime]$r.at) } catch {}
    $sub = if ($r.artist) { "$($r.artist) // $when" } else { $when }
    Add-LibItem $r.title $sub $null ('spotify:search:' + [uri]::EscapeDataString("$($r.title) $($r.artist)")) $false
  }
}
$script:LibView = $null
$script:PlInfo = @{}
function Show-PlaylistView([switch]$Fresh) {
  $uri = $script:LibView
  $info = $script:PlInfo[$uri]
  $name = if ($info) { $info.Name } else { 'PLAYLIST' }

  $row = New-Object System.Windows.Controls.StackPanel
  $row.Orientation = 'Horizontal'; $row.Margin = '4,0,0,10'
  $back = New-PanelButton '< BACK' '#1A00F0FF' '#00F0FF' '#00F0FF' 'back'; $back.Margin = '0,0,12,0'
  $play = New-PanelButton 'PLAY ALL' '#FCEE0A' '#000000' $null ("play:$uri|")
  [void]$row.Children.Add($back); [void]$row.Children.Add($play)
  [void]$UI.LibList.Children.Add($row)

  $head = New-Object System.Windows.Controls.Grid
  $head.Margin = '6,0,0,6'
  $cA = New-Object System.Windows.Controls.ColumnDefinition; $cA.Width = 'Auto'
  $cB = New-Object System.Windows.Controls.ColumnDefinition; $cB.Width = '*'
  [void]$head.ColumnDefinitions.Add($cA); [void]$head.ColumnDefinitions.Add($cB)
  $cover = New-Object System.Windows.Controls.Border
  $cover.Width = 64; $cover.Height = 64; $cover.BorderBrush = New-Brush '#FCEE0A'; $cover.BorderThickness = 1; $cover.Background = New-Brush '#22FCEE0A'
  if ($info -and $info.Img) {
    try {
      $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
      $bmp.BeginInit(); $bmp.UriSource = New-Object System.Uri $info.Img; $bmp.DecodePixelWidth = 128; $bmp.EndInit()
      $im = New-Object System.Windows.Controls.Image; $im.Source = $bmp; $im.Stretch = 'UniformToFill'; $cover.Child = $im
    } catch {}
  }
  [void]$head.Children.Add($cover)
  $hs = New-Object System.Windows.Controls.StackPanel
  $hs.Margin = '12,0,0,0'; $hs.VerticalAlignment = 'Center'
  [System.Windows.Controls.Grid]::SetColumn($hs, 1)
  $ht = New-Object System.Windows.Controls.TextBlock
  $ht.Text = $name; $ht.FontSize = 19; $ht.FontWeight = 'Bold'; $ht.Foreground = New-Brush '#FCEE0A'; $ht.TextTrimming = 'CharacterEllipsis'
  $hsub = New-Object System.Windows.Controls.TextBlock
  $hsub.FontFamily = 'Consolas'; $hsub.FontSize = 11; $hsub.Foreground = New-Brush '#00F0FF'; $hsub.TextTrimming = 'CharacterEllipsis'
  $hsub.Text = if ($info) { ("{0} TRACKS // {1}" -f $info.Total, $info.Owner).ToUpper() } else { '' }
  [void]$hs.Children.Add($ht); [void]$hs.Children.Add($hsub)
  [void]$head.Children.Add($hs)
  [void]$UI.LibList.Children.Add($head)

  if ($uri -eq 'liked' -and -not (Test-SpotifyLiked)) {
    Add-LibHeader 'PERMISSION_NEEDED'
    Add-LibNote 'Showing your Liked Songs needs one more Spotify permission. Press ENABLE LIKED SONGS, log in, then press Agree.'
    $en = New-PanelButton 'ENABLE LIKED SONGS' '#FCEE0A' '#000000' $null 'enable-playback'
    $en.HorizontalAlignment = 'Left'; $en.Margin = '6,4,0,0'
    [void]$UI.LibList.Children.Add($en)
    $null = $UI.LibList.Parent.ScrollToTop()
    return
  }
  try {
    $tracks = @(Get-PlaylistTracks $uri -Fresh:$Fresh)
    if ($uri -eq 'liked' -and $info) { $hsub.Text = ("{0} TRACKS // YOU" -f $info.Total) }
    $total = 0; if ($info) { [void][int]::TryParse([string]$info.Total, [ref]$total) }
    if ($total -gt $tracks.Count -and $script:PlTracks[$uri].Embed) {
      Add-LibHeader "TRACKS [SHOWING $($tracks.Count) OF $total]"
      Add-LibNote "Spotify shows the first $($tracks.Count) songs here. PLAY ALL plays all $total."
    } else { Add-LibHeader "TRACKS [$($tracks.Count)]" }
    if ($tracks.Count -eq 0) { Add-LibNote 'No songs in this playlist.' }
    $n = 0
    foreach ($t in $tracks) {
      $n++
      $tid = ([string]$t.uri).Split(':')[-1]
      $img = if ($t.album.images) { (@($t.album.images) | Select-Object -Last 1).url } elseif ($script:ArtCache.ContainsKey($tid)) { $script:ArtCache[$tid] } else { $null }
      $artists = (@($t.artists) | ForEach-Object { $_.name }) -join ', '
      $len = [TimeSpan]::FromMilliseconds([double]$t.duration_ms)
      Add-LibItem ("{0:00}  {1}" -f $n, $t.name) ("{0} // {1}:{2:00}" -f $artists, [int][math]::Floor($len.TotalMinutes), $len.Seconds) $img ("play:$uri|$($t.uri)") $false
      if (-not $img -and $tid) { [void]$script:ArtQueue.Add(@{ Id = $tid; Box = $script:LastItemBox }) }
    }
  } catch {
    $m = Get-ApiError $_
    $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch {}
    Write-Log "playlist tracks ($code): $m"
    Add-LibHeader 'TRACK_LIST_LOCKED'
    if ($code -eq 403) { Add-LibNote "Spotify only shows the song list for playlists you made. This one is by $(if ($info) { $info.Owner } else { 'someone else' }), so press PLAY ALL to play it here." }
    else { Add-LibNote "Spotify would not send this playlist's songs ($m). Press PLAY ALL to play it." }
  }
  if ($script:ArtQueue.Count -gt 0) { $artTimer.Start() }
  $null = $UI.LibList.Parent.ScrollToTop()
}

# song covers: fetched a few at a time in the background, remembered on disk
Add-Type -AssemblyName System.Net.Http
$ArtCachePath = Join-Path $AppDir 'artcache.json'
$script:ArtCache = @{}
if (Test-Path $ArtCachePath) { try { $o = Get-Content $ArtCachePath -Raw | ConvertFrom-Json; foreach ($pr in $o.PSObject.Properties) { $script:ArtCache[$pr.Name] = [string]$pr.Value } } catch {} }
$script:ArtQueue = New-Object System.Collections.ArrayList
$script:ArtJobs = New-Object System.Collections.ArrayList
$script:ArtPauseUntil = [DateTime]::MinValue
$script:ArtDirty = $false
$script:Http = New-Object System.Net.Http.HttpClient
$script:Http.Timeout = [TimeSpan]::FromSeconds(15)
function Set-BoxImage($box, [string]$url) {
  try {
    $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
    $bmp.BeginInit(); $bmp.UriSource = New-Object System.Uri $url; $bmp.DecodePixelWidth = 96; $bmp.EndInit()
    $im = New-Object System.Windows.Controls.Image; $im.Source = $bmp; $im.Stretch = 'UniformToFill'
    $box.Child = $im
  } catch {}
}
function Save-ArtCache {
  if (-not $script:ArtDirty) { return }
  try { [pscustomobject]$script:ArtCache | ConvertTo-Json -Compress | Set-Content -Encoding utf8 $ArtCachePath; $script:ArtDirty = $false } catch {}
}
$artTimer = New-Object System.Windows.Threading.DispatcherTimer
$artTimer.Interval = [TimeSpan]::FromMilliseconds(120)
$artTimer.Add_Tick({
  # finished requests
  for ($i = $script:ArtJobs.Count - 1; $i -ge 0; $i--) {
    $job = $script:ArtJobs[$i]
    if (-not $job.Task.IsCompleted) { continue }
    $script:ArtJobs.RemoveAt($i)
    try {
      $resp = $job.Task.Result
      $code = [int]$resp.StatusCode
      if ($code -eq 429) {
        $wait = 3; try { if ($resp.Headers.RetryAfter.Delta) { $wait = [int]$resp.Headers.RetryAfter.Delta.TotalSeconds + 1 } } catch {}
        $script:ArtPauseUntil = (Get-Date).AddSeconds($wait)
        [void]$script:ArtQueue.Insert(0, $job.Item)
      } elseif ($resp.IsSuccessStatusCode) {
        $t = $resp.Content.ReadAsStringAsync().Result | ConvertFrom-Json
        $url = (@($t.album.images) | Select-Object -Last 1).url
        if ($url) { $script:ArtCache[$job.Item.Id] = $url; $script:ArtDirty = $true; Set-BoxImage $job.Item.Box $url }
      }
    } catch {}
  }
  # start new ones (4 at a time)
  if ((Get-Date) -ge $script:ArtPauseUntil) {
    $token = $null
    while ($script:ArtJobs.Count -lt 4 -and $script:ArtQueue.Count -gt 0) {
      $item = $script:ArtQueue[0]; $script:ArtQueue.RemoveAt(0)
      if ($script:ArtCache.ContainsKey($item.Id)) { Set-BoxImage $item.Box $script:ArtCache[$item.Id]; continue }
      if (-not $token) { try { $token = Get-SpotifyToken } catch {}; if (-not $token) { $script:ArtQueue.Clear(); break } }
      $req = New-Object System.Net.Http.HttpRequestMessage ([System.Net.Http.HttpMethod]::Get), ("https://api.spotify.com/v1/tracks/" + $item.Id)
      $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue 'Bearer', $token
      [void]$script:ArtJobs.Add(@{ Task = $script:Http.SendAsync($req); Item = $item })
    }
  }
  if ($script:ArtJobs.Count -eq 0 -and $script:ArtQueue.Count -eq 0) { $artTimer.Stop(); Save-ArtCache }
})

function Show-Lib([string]$tab, [switch]$Fresh) {
  if ($tab) { $script:LibTab = $tab }
  Set-TabStyle
  $UI.LibList.Children.Clear()
  $script:ArtQueue.Clear()
  $script:RecentChanged = $false
  if ($script:LibTab -eq 'spotify') {
    if (-not (Test-SpotifyLinked)) {
      $UI.SetupPanel.Visibility = 'Visible'
      if (-not $UI.ClientIdBox.Text) { $UI.ClientIdBox.Text = $script:Settings.spotifyClientId }
      Show-LocalRecent
      return
    }
    $UI.SetupPanel.Visibility = 'Collapsed'
    if ($script:LibView) { Show-PlaylistView -Fresh:$Fresh; return }
    try {
      if ($Fresh -or -not $script:SpCache -or ((Get-Date) - $script:SpCacheAt).TotalSeconds -gt 90) {
        $script:SpCache = @{ Playlists = (Invoke-Spotify '/me/playlists?limit=50'); Recent = (Invoke-Spotify '/me/player/recently-played?limit=30') }
        $script:SpCacheAt = Get-Date
      }
      $pl = @($script:SpCache.Playlists.items | Where-Object { $_ })
      Add-LibHeader "MY_PLAYLISTS [$($pl.Count + 1)]"
      # Liked Songs first, like in Spotify
      $likedTotal = '?'
      if ($script:PlInfo['liked'] -and $script:PlInfo['liked'].Total -ne '?') { $likedTotal = $script:PlInfo['liked'].Total }
      elseif (Test-SpotifyLiked) { try { $likedTotal = (Invoke-Spotify '/me/tracks?limit=1').total } catch { Write-Log "liked count: $_" } }
      $script:PlInfo['liked'] = @{ Name = 'Liked Songs'; Img = $LikedImg; Total = $likedTotal; Owner = 'YOU' }
      Add-LibItem 'Liked Songs' ("{0} TRACKS // YOU" -f $likedTotal) $LikedImg 'view:liked' $false
      if ($pl.Count -eq 0) { Add-LibNote 'No playlists on this account yet.' }
      foreach ($p in $pl) {
        $img = if ($p.images) { (@($p.images) | Select-Object -Last 1).url } else { $null }
        $total = if ($p.tracks.total -ne $null) { $p.tracks.total } elseif ($p.items.total -ne $null) { $p.items.total } else { '?' }
        $script:PlInfo[$p.uri] = @{ Name = $p.name; Img = $(if ($p.images) { (@($p.images) | Select-Object -First 1).url } else { $img }); Total = $total; Owner = $p.owner.display_name }
        if (-not $script:FirstPlaylist) { $script:FirstPlaylist = $p.uri }
        Add-LibItem $p.name ("{0} TRACKS // {1}" -f $total, $p.owner.display_name).ToUpper() $img ('view:' + $p.uri) $false
      }
      $tracks = @($script:SpCache.Recent.items | Where-Object { $_ })
      Add-LibHeader 'RECENTLY_PLAYED'
      $seenT = @{}
      foreach ($it in $tracks) {
        $t = $it.track
        if (-not $t -or $seenT.ContainsKey($t.id)) { continue }
        $seenT[$t.id] = 1
        $img = if ($t.album.images) { (@($t.album.images) | Select-Object -Last 1).url } else { $null }
        $artists = (@($t.artists) | ForEach-Object { $_.name }) -join ', '
        $when = ''; try { $when = Format-Ago ([datetime]$it.played_at) } catch {}
        Add-LibItem $t.name "$artists // $when" $img ('play:|' + $t.uri) $false
      }
      if ($seenT.Count -eq 0) { Add-LibNote 'Nothing played recently.' }
    } catch {
      Write-Log "spotify api: $_"
      Add-LibHeader 'SPOTIFY_LINK_ERROR'
      Add-LibNote "Could not load your Spotify library: $($_.Exception.Message). Right-click the music button > Disconnect Spotify to link again."
      Show-LocalRecent
    }
  } elseif ($script:LibTab -eq 'local') {
    $UI.SetupPanel.Visibility = 'Collapsed'
    Show-LocalLib -Fresh:$Fresh
  } else {
    $UI.SetupPanel.Visibility = 'Collapsed'
    $h = @(Get-YouTubeHistory -Fresh:$Fresh)
    Add-LibHeader "WATCH_HISTORY [$($h.Count)]"
    if ($h.Count -eq 0) { Add-LibNote 'No YouTube videos found in your Edge, Chrome, Brave, Opera or Firefox history.' }
    foreach ($v in $h) {
      Add-LibItem $v.Title ("{0} // {1}" -f (Format-Ago $v.When), $v.Browser) "https://i.ytimg.com/vi/$($v.Id)/mqdefault.jpg" $v.Url $true
    }
  }
  $null = $UI.LibList.Parent.ScrollToTop()
}

# Spotify login: browser sign-in, answered on 127.0.0.1:8888 (PKCE, no secret stored)
$script:AuthListener = $null
function Set-SetupStatus([string]$t) { $UI.SetupStatus.Text = $t }
function Stop-SpotifyAuth { $authTimer.Stop(); if ($script:AuthListener) { try { $script:AuthListener.Stop() } catch {}; $script:AuthListener = $null } }
function Start-SpotifyConnect {
  $cid = $UI.ClientIdBox.Text.Trim()
  if (-not $cid) { $cid = $script:Settings.spotifyClientId }
  if ($cid -notmatch '^[0-9a-fA-F]{32}$') { Set-SetupStatus '! Paste the 32-character Client ID from your Spotify app.'; return }
  # a login already waiting: reuse it, so its security code stays valid
  if ($script:AuthListener -and $script:AuthUrl -and (Get-Date) -lt $script:AuthDeadline -and $cid -eq $script:Settings.spotifyClientId) {
    if (-not $script:NoBrowser) { Open-Target $script:AuthUrl }
    Set-SetupStatus '> Waiting for you to log in to Spotify in your browser...'
    return
  }
  $script:Settings.spotifyClientId = $cid; Save-Settings
  Stop-SpotifyAuth
  $script:PkceVerifier = ConvertTo-B64Url (New-RandomBytes 48)
  $challenge = ConvertTo-B64Url ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($script:PkceVerifier)))
  $script:PkceState = ConvertTo-B64Url (New-RandomBytes 16)
  try {
    $script:AuthListener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 8888
    $script:AuthListener.Start()
  } catch { $script:AuthListener = $null; Set-SetupStatus '! Port 8888 is in use by another program. Close it and try again.'; return }
  $scope = [uri]::EscapeDataString('playlist-read-private playlist-read-collaborative user-read-recently-played user-read-playback-state user-modify-playback-state user-library-read')
  $url = 'https://accounts.spotify.com/authorize?client_id={0}&response_type=code&redirect_uri={1}&code_challenge_method=S256&code_challenge={2}&scope={3}&state={4}' -f `
    $cid, [uri]::EscapeDataString($RedirectUri), $challenge, $scope, $script:PkceState
  Write-Log 'spotify connect: waiting for browser login on 127.0.0.1:8888'
  $script:AuthUrl = $url
  Set-Content -Encoding ascii (Join-Path $AppDir 'auth_url.txt') $url
  if (-not $script:NoBrowser) { Open-Target $url }
  $script:AuthDeadline = (Get-Date).AddMinutes(4)
  $authTimer.Start()
  Set-SetupStatus '> Waiting for you to log in to Spotify in your browser...'
}
function Send-AuthPage($client, [string]$title, [string]$msg) {
  $html = "<!DOCTYPE html><html><head><meta charset='utf-8'><title>Music Mode</title></head><body style='background:#050508;color:#FCEE0A;font-family:Consolas,monospace;padding:48px'><h2>// $title</h2><p style='color:#00F0FF'>$msg</p></body></html>"
  $bytes = [Text.Encoding]::UTF8.GetBytes($html)
  $head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Type: text/html; charset=utf-8`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n")
  $s = $client.GetStream(); $s.Write($head, 0, $head.Length); $s.Write($bytes, 0, $bytes.Length); $s.Flush()
  try { $client.Client.Shutdown([System.Net.Sockets.SocketShutdown]::Send) } catch {}
}
$authTimer = New-Object System.Windows.Threading.DispatcherTimer
$authTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$authTimer.Add_Tick({
  if (-not $script:AuthListener) { $authTimer.Stop(); return }
  if ((Get-Date) -gt $script:AuthDeadline) { Stop-SpotifyAuth; Set-SetupStatus '! Login timed out. Press CONNECT to try again.'; return }
  if (-not $script:AuthListener.Pending()) { return }
  $client = $script:AuthListener.AcceptTcpClient()
  try {
    $client.ReceiveTimeout = 2000
    $reader = New-Object System.IO.StreamReader ($client.GetStream())
    $line = $reader.ReadLine()
    # read the rest of the request headers so closing the socket doesn't reset the browser's connection
    while ($true) { $h = $reader.ReadLine(); if ($null -eq $h -or $h -eq '') { break } }
    $target = ($line -split ' ')[1]
    if (-not $target -or $target -notlike '/callback*') { Write-Log "auth: ignored request '$(($target -split '\?')[0])'"; Send-AuthPage $client 'MUSIC MODE' 'Nothing here.'; return }
    $q = @{}
    if ($target.Contains('?')) {
      foreach ($pair in $target.Split('?', 2)[1].Split('&')) { $kv = $pair.Split('=', 2); if ($kv.Count -eq 2) { $q[$kv[0]] = [uri]::UnescapeDataString($kv[1]) } }
    }
    Write-Log ("auth: callback received (error={0}, code={1}, stateMatch={2})" -f $q['error'], [bool]$q['code'], ($q['state'] -eq $script:PkceState))
    if ($q.error -or $q.state -ne $script:PkceState -or -not $q.code) {
      Send-AuthPage $client 'LINK FAILED' 'Spotify did not link. Go back to Music Mode and press CONNECT to try again.'
      Stop-SpotifyAuth; Set-SetupStatus "! Spotify said: $(if ($q.error) { $q.error } else { 'bad response' }). Try CONNECT again."
      return
    }
    Send-AuthPage $client 'SPOTIFY LINKED' 'You can close this tab and go back to Music Mode.'
    Stop-SpotifyAuth
    Remove-Item (Join-Path $AppDir 'auth_url.txt') -ErrorAction SilentlyContinue
    $body = @{ grant_type = 'authorization_code'; code = $q.code; redirect_uri = $RedirectUri; client_id = $script:Settings.spotifyClientId; code_verifier = $script:PkceVerifier }
    try {
      $r = Invoke-RestMethod -Method Post -Uri 'https://accounts.spotify.com/api/token' -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 15
      Save-SpotifyToken $r
      Write-Log 'auth: spotify linked'
      Set-SetupStatus ''
      Show-Lib 'spotify' -Fresh
    } catch { Write-Log "spotify token: $_"; Set-SetupStatus "! Could not finish linking: $($_.Exception.Message)" }
  } catch { Write-Log "auth: $_" }
  finally { try { $client.Close() } catch {} }
})

# ---------------------------------------------------------------- show / hide
$script:On = $false
function Set-ButtonState {
  $a = New-Object System.Windows.Media.Animation.DoubleAnimation
  $a.Duration = [TimeSpan]::FromMilliseconds(200)
  if ($script:On) { $a.To = 0.85; $BtnIcon.Foreground = '#FF00F0FF'; $Btn.ToolTip = 'Leave music mode' }
  else { $a.To = 0; $BtnIcon.Foreground = '#FFFCEE0A'; $Btn.ToolTip = 'Music mode' }
  $BtnGlow.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $a)
}
# the layout needs about 1500 x 980 (in Windows' scaled pixels); smaller screens, or big display scaling
# such as 150%, get the whole thing shrunk evenly instead of panels overlapping
$FitW = 1500.0; $FitH = 980.0
$script:FitScale = 1.0
function Set-Fit([double]$w, [double]$h) {
  $s = [math]::Min(1.0, [math]::Min($w / $FitW, $h / $FitH))
  $script:FitScale = $s
  $UI.Content.Width = [math]::Max(0, $w / $s - 128); $UI.Content.Height = [math]::Max(0, $h / $s - 76)
  if ($script:Yt) { $script:YtMusicMode = $null; try { Set-YtMode ([string]$script:YtUrl) } catch {} }
}
function Show-MusicMode {
  $wa = [System.Windows.SystemParameters]::WorkArea
  if ($script:TestSize) { $wa = New-Object System.Windows.Rect $wa.Left, $wa.Top, $script:TestSize[0], $script:TestSize[1] }
  $Ov.Left = $wa.Left; $Ov.Top = $wa.Top; $Ov.Width = $wa.Width; $Ov.Height = $wa.Height
  Set-Fit $wa.Width $wa.Height
  $script:On = $true
  Set-WallFromSettings
  Update-Clock; $script:LastKey = $null; Update-Media; Update-Volume
  $Ov.Show(); $null = $Ov.Activate()
  $null = $Ov.Dispatcher.BeginInvoke([Action]{ try { Show-Lib $script:LibTab } catch { Write-Log "lib: $_" } }, [System.Windows.Threading.DispatcherPriority]::Background)
  $a = New-Object System.Windows.Media.Animation.DoubleAnimation 1, ([TimeSpan]::FromMilliseconds(260))
  $Ov.BeginAnimation([System.Windows.Window]::OpacityProperty, $a)
  $null = $UI.Search.Focus()
  Set-ButtonState
  $glitchTimer.Start()
}
function Hide-MusicMode {
  $script:On = $false
  $a = New-Object System.Windows.Media.Animation.DoubleAnimation 0, ([TimeSpan]::FromMilliseconds(200))
  $a.Add_Completed({ if (-not $script:On) { $Ov.Hide(); $UI.Wall.Source = $null } })
  $Ov.BeginAnimation([System.Windows.Window]::OpacityProperty, $a)
  Set-ButtonState
}

function Update-Clock {
  $now = Get-Date
  $t = $now.ToString('HH:mm')
  $UI.ClockText.Text = $t; $UI.ClockGlitchC.Text = $t; $UI.ClockGlitchM.Text = $t
  $UI.DateText.Text = ('{0} // {1}' -f $now.ToString('ddd'), $now.ToString('dd.MMM.yyyy')).ToUpper()
}

# chromatic split behind the clock; every so often it jumps (glitch)
function Set-Glitch([double]$cx, [double]$cy, [double]$mx, [double]$my) {
  $UI.ClockGlitchC.RenderTransform = New-Object System.Windows.Media.TranslateTransform $cx, $cy
  $UI.ClockGlitchM.RenderTransform = New-Object System.Windows.Media.TranslateTransform $mx, $my
}
Set-Glitch -3 0 3 0
$script:Glitching = 0
$glitchTimer = New-Object System.Windows.Threading.DispatcherTimer
$glitchTimer.Interval = [TimeSpan]::FromMilliseconds(150)
$glitchTimer.Add_Tick({
  if (-not $script:On) { $glitchTimer.Stop(); return }
  if ($script:Glitching -gt 0) {
    $script:Glitching--
    if ($script:Glitching -eq 0) { Set-Glitch -3 0 3 0 }
    else { Set-Glitch (Get-Random -Minimum -14 -Maximum 4) (Get-Random -Minimum -3 -Maximum 4) (Get-Random -Minimum -4 -Maximum 14) (Get-Random -Minimum -3 -Maximum 4) }
  } elseif ((Get-Random -Maximum 27) -eq 0) {
    $script:Glitching = Get-Random -Minimum 2 -Maximum 5
    Set-Glitch -10 2 10 -2
  }
})
# started by Show-MusicMode, stops itself once music mode is hidden

# ---------------------------------------------------------------- start with Windows
$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Music Mode.lnk'
$InstallDir = Join-Path $env:LOCALAPPDATA 'MusicMode'
function Set-Autostart([bool]$on) {
  if ($on) {
    New-Item -ItemType Directory -Force $InstallDir | Out-Null
    if ((Resolve-Path $PSScriptRoot).Path.TrimEnd('\') -ne $InstallDir.TrimEnd('\')) {
      Copy-Item -Force $PSCommandPath (Join-Path $InstallDir 'MusicMode.ps1')
      foreach ($f in 'Music Mode.vbs', 'MusicMode.ico') { Copy-Item -Force (Join-Path $PSScriptRoot $f) (Join-Path $InstallDir $f) -ErrorAction SilentlyContinue }
      if (Test-Path $WvDir) { Copy-Item -Recurse -Force $WvDir $InstallDir -ErrorAction SilentlyContinue }
    }
    $sh = New-Object -ComObject WScript.Shell
    $l = $sh.CreateShortcut($StartupLnk)
    $l.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
    $l.Arguments = '"' + (Join-Path $InstallDir 'Music Mode.vbs') + '" -open'
    $l.WorkingDirectory = $InstallDir
    $ico = Join-Path $InstallDir 'MusicMode.ico'; if (Test-Path $ico) { $l.IconLocation = "$ico,0" }
    $l.Save()
  } else { Remove-Item -Force $StartupLnk -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- wire up
$wa = [System.Windows.SystemParameters]::WorkArea
$Btn.Left = $wa.Right - $Btn.Width - 14
$Btn.Top = $wa.Top + 14

$Btn.Add_MouseEnter({ $BtnDisc.Stroke = '#FFFCEE0A' })
$Btn.Add_MouseLeave({ $BtnDisc.Stroke = '#FF00F0FF' })
$Btn.Add_MouseLeftButtonUp({ if ($script:On) { Hide-MusicMode } else { Show-MusicMode } })

$menu = New-Object System.Windows.Controls.ContextMenu
$miBg = New-Object System.Windows.Controls.MenuItem; $miBg.Header = 'Change background...'; $miBg.Add_Click({ Select-Wall })
$miReset = New-Object System.Windows.Controls.MenuItem; $miReset.Header = 'Use my desktop wallpaper'; $miReset.Add_Click({ Reset-Wall })
$miAuto = New-Object System.Windows.Controls.MenuItem; $miAuto.Header = 'Start with Windows'; $miAuto.IsCheckable = $true; $miAuto.IsChecked = (Test-Path $StartupLnk)
$miAuto.Add_Click({ try { Set-Autostart $miAuto.IsChecked } catch { Write-Log "autostart: $_"; $miAuto.IsChecked = (Test-Path $StartupLnk) } })
$miQuit = New-Object System.Windows.Controls.MenuItem; $miQuit.Header = 'Quit Music Mode'; $miQuit.Add_Click({ $script:Quitting = $true; [System.Windows.Application]::Current.Shutdown() })
# setting: show the music button over full-screen games (on by default); in the right-click menu and on the music screen
function Update-GameToggle {
  $on = -not $script:Settings.hideInGames
  $miGame.IsChecked = $on
  $UI.GameBtn.Content = if ($on) { 'OVER GAMES: ON' } else { 'OVER GAMES: OFF' }
  $c = if ($on) { '#FCEE0A' } else { '#8A8A99' }
  $UI.GameBtn.Foreground = $c; $UI.GameBtn.BorderBrush = $c
  $UI.GameBtn.Background = if ($on) { '#1AFCEE0A' } else { '#0DFFFFFF' }
}
function Set-GameOverlay([bool]$on) {
  $script:Settings.hideInGames = if ($on) { '' } else { '1' }
  try { Save-Settings } catch { Write-Log "settings: $_" }
  Update-GameToggle; Set-ButtonForGame
}
$miGame = New-Object System.Windows.Controls.MenuItem; $miGame.Header = 'Show button over games'; $miGame.IsCheckable = $true
$miGame.Add_Click({ Set-GameOverlay $miGame.IsChecked })
$miSpotify = New-Object System.Windows.Controls.MenuItem; $miSpotify.Header = 'Disconnect Spotify'
$miSpotify.Add_Click({ Disconnect-Spotify; if ($script:On) { Show-Lib 'spotify' } })
$menu.Add_Opened({ $miSpotify.IsEnabled = (Test-SpotifyLinked) })
foreach ($m in $miBg, $miReset, $miAuto, $miGame, $miSpotify, (New-Object System.Windows.Controls.Separator), $miQuit) { $null = $menu.Items.Add($m) }
$Btn.ContextMenu = $menu

$UI.CloseBtn.Add_Click({ Hide-MusicMode })
$UI.TabSpotify.Add_Click({ try { if ($script:LibTab -eq 'spotify') { $script:LibView = $null }; Set-LibStatus ''; Show-Lib 'spotify' } catch { Write-Log "lib: $_" } })
$UI.TabYouTube.Add_Click({ try { Show-Lib 'youtube' } catch { Write-Log "lib: $_" } })
$UI.TabLocal.Add_Click({ try { Show-Lib 'local' } catch { Write-Log "lib: $_" } })
$UI.LibRefresh.Add_Click({ try { Show-Lib $script:LibTab -Fresh } catch { Write-Log "lib: $_" } })
$UI.DashBtn.Add_Click({ Open-Target 'https://developer.spotify.com/dashboard' })
$UI.ConnectBtn.Add_Click({ try { Start-SpotifyConnect } catch { Write-Log "connect: $_"; Set-SetupStatus "! $($_.Exception.Message)" } })
$UI.ClientIdBox.Add_KeyDown({ param($sender, $e) if ($e.Key -eq 'Return') { Start-SpotifyConnect; $e.Handled = $true } })
$UI.WallBtn.Add_Click({ Select-Wall })
$UI.GameBtn.Add_Click({ Set-GameOverlay ([bool]$script:Settings.hideInGames) })
Update-GameToggle
$UI.SearchSpotify.Add_Click({ Search-Music 'spotify' })
$UI.SearchYouTube.Add_Click({ Search-Music 'youtube' })
$UI.OpenSpotify.Add_Click({ if (Test-SpotifyApp) { Open-Target 'spotify:' 'https://open.spotify.com' } else { Open-Target 'https://open.spotify.com' } })
$UI.OpenYouTube.Add_Click({ Open-YtUrl 'https://www.youtube.com' })
$UI.OpenYtMusic.Add_Click({ Open-YtUrl 'https://music.youtube.com' })
$UI.SearchYtMusic.Add_Click({ Search-Music 'ytmusic' })
$UI.YtClose.Add_Click({ Close-YtPlayer })
$UI.YtBrowser.Add_Click({ $u = $script:YtUrl; if ($u -and $u -ne 'about:blank') { Close-YtPlayer; Open-Target $u } })
$UI.PlayBtn.Add_Click({ Invoke-Media 'toggle' })
$UI.NextBtn.Add_Click({ Invoke-Media 'next' })
$UI.PrevBtn.Add_Click({ Invoke-Media 'prev' })
$UI.VolBtn.Add_Click({ if ($script:HasAudio) { try { [MM.Audio]::Mute = -not [MM.Audio]::Mute } catch { Write-Log "mute: $_" }; Update-Volume } })
$UI.VolTrack.Add_MouseLeftButtonDown({ param($sender, $e) $script:VolDragging = $true; $null = $UI.VolTrack.CaptureMouse(); Set-VolumeFromMouse $e; $e.Handled = $true })
$UI.VolTrack.Add_MouseMove({ param($sender, $e) if ($script:VolDragging) { Set-VolumeFromMouse $e } })
$UI.VolTrack.Add_MouseLeftButtonUp({ param($sender, $e) $script:VolDragging = $false; $UI.VolTrack.ReleaseMouseCapture() })
$UI.VolPanel.Add_MouseWheel({
  param($sender, $e)
  if ($script:HasAudio) { try { $step = if ($e.Delta -gt 0) { 0.02 } else { -0.02 }; Set-VolumeLevel ([MM.Audio]::Volume + $step) } catch {} }
  $e.Handled = $true
})
$UI.Search.Add_TextChanged({ if ($UI.Search.Text) { $UI.Placeholder.Visibility = 'Collapsed' } else { $UI.Placeholder.Visibility = 'Visible' } })
$UI.Search.Add_KeyDown({
  param($sender, $e)
  if ($e.Key -eq 'Return') {
    $mods = [System.Windows.Input.Keyboard]::Modifiers
    if ($mods -band [System.Windows.Input.ModifierKeys]::Control) { Search-Music 'ytmusic' }
    elseif ($mods -band [System.Windows.Input.ModifierKeys]::Shift) { Search-Music 'youtube' } else { Search-Music 'spotify' }
    $e.Handled = $true
  }
})
$Ov.Add_KeyDown({ param($sender, $e) if ($e.Key -eq 'Escape') { Hide-MusicMode } })
$Ov.Add_Closing({ param($sender, $e) if (-not $script:Quitting) { $e.Cancel = $true; Hide-MusicMode } })

$script:Gaming = $false
function Update-GameState {
  $g = $false
  try { $g = [MM.Game]::Running() } catch {}
  if ($g -eq $script:Gaming) { return }
  $script:Gaming = $g
  if ($g -and $script:On) { Hide-MusicMode }   # a game took over the screen: music keeps playing, the screen steps aside
  Set-ButtonForGame
}
$script:DiscEffect = $BtnDisc.Effect
function Set-ButtonForGame {
  $g = $script:Gaming
  if ($g -and $script:Settings.hideInGames) { $Btn.Hide(); return }
  # over a game the button stays, but plain: the blur and shadow effects make Windows redraw it the slow way
  $BtnDisc.Effect = if ($g) { $null } else { $script:DiscEffect }
  $BtnGlow.Visibility = if ($g) { 'Collapsed' } else { 'Visible' }
  if (-not $Btn.IsVisible) { $Btn.Show() }
  if ($g) { $Btn.Topmost = $false; $Btn.Topmost = $true }   # back on top of the game window
}
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(1)
$script:Ticks = 0
$timer.Add_Tick({
  $script:Ticks++
  if ($script:On) {
    Update-Clock
    Update-Media -Light:($script:Ticks % 3 -ne 0)
    if (-not $script:VolDragging -and $script:Ticks % 2 -eq 0) { Update-Volume }
    if ($script:RecentChanged -and $script:LibTab -eq 'spotify' -and -not (Test-SpotifyLinked)) { try { Show-Lib 'spotify' } catch {} }
  } elseif (-not $script:Gaming -and $script:Ticks % 10 -eq 0) { Watch-Spotify }
  if ($script:Ticks % 2 -eq 0) { Update-GameState }
})
$timer.Start()

$app = New-Object System.Windows.Application
$app.ShutdownMode = 'OnExplicitShutdown'
$app.Add_DispatcherUnhandledException({ param($sender, $e) Write-Log "ui: $($e.Exception)"; $e.Handled = $true })
$Btn.Show()
if ($args -contains '-youtube') { $script:LibTab = 'youtube' }
if ($args -contains '-local') { $script:LibTab = 'local' }
# -testsize 1280x690: lay music mode out as if the screen were that size (for checking small screens)
$script:TestSize = $null
$ti = [array]::IndexOf($args, '-testsize')
if ($ti -ge 0 -and $args.Count -gt $ti + 1 -and [string]$args[$ti + 1] -match '^(\d+)x(\d+)$') { $script:TestSize = @([double]$Matches[1], [double]$Matches[2]) }
if ($args -contains '-open') { Show-MusicMode }
$showTimer = New-Object System.Windows.Threading.DispatcherTimer
$showTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$showTimer.Add_Tick({ if ($script:ShowSignal.WaitOne(0)) { if (-not $script:On) { Show-MusicMode } else { $Ov.Activate() } } })
$showTimer.Start()
$script:NoBrowser = $args -contains '-nobrowser'
if ($args -contains '-yttest') {
  $null = $Ov.Dispatcher.BeginInvoke([Action]{ try { $h = @(Get-YouTubeHistory); if ($h.Count) { Start-YouTubeVideo $h[0].Id } } catch { Write-Log "yttest: $_" } }, [System.Windows.Threading.DispatcherPriority]::ContextIdle)
}
if ($args -contains '-firstplaylist') {
  $null = $Ov.Dispatcher.BeginInvoke([Action]{ try { if ($script:FirstPlaylist) { Open-LibTarget ('view:' + $script:FirstPlaylist) } } catch { Write-Log "firstplaylist: $_" } }, [System.Windows.Threading.DispatcherPriority]::ContextIdle)
}
if ($args -contains '-connect') { try { Start-SpotifyConnect } catch { Write-Log "connect: $_" } }
$null = $app.Run()
