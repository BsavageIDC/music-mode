# // MUSIC_MODE

**A cyberpunk music screen for Windows 10/11.** Click one button in the corner of your desktop and your whole screen becomes a neon music hub. It brings Spotify, YouTube, YouTube Music and your own music files together in one place.

`SYS.AUDIO ▮ ONLINE` · `SRC: SPOTIFY + YOUTUBE + LOCAL` · no admin needed · no account needed

![Music Mode: big neon clock, now-playing card, player bar, and the LOCAL music list](docs/screenshot.png)

**[⬇ Download the latest Music Mode](../../releases/latest)**

---

## Features

- **One-click music screen.** A small neon button sits in the top-right corner of your desktop. Click it (or press it again, or hit `Esc`) to switch in and out.
- **Now playing.** A big glitchy clock, the current song, artist and cover art, a progress bar, play/pause/skip, and a system volume slider. It works with whatever is playing: Spotify, YouTube in your browser, or Music Mode itself.
- **Your own music (LOCAL tab).** Plays the MP3, M4A, FLAC, WAV, WMA and AAC files in your Music and Downloads folders right inside Music Mode, with cover art, **Play all** and **Shuffle**.
- **YouTube and YouTube Music, ad-free.** Videos play in a built-in player with ads blocked. Your recent YouTube history (from Edge, Chrome, Brave, Opera or Firefox) shows up as a list, so your last songs are one click away.
- **Spotify.** Search, launch the app, and see the songs you played recently. Optionally link your account to browse **your playlists and Liked Songs** and start them from Music Mode.
- **Search bar.** `Enter` searches Spotify, `Shift+Enter` YouTube, and `Ctrl+Enter` YouTube Music.
- **Make it yours.** Use your desktop wallpaper as the background or pick any picture.
- **Light on your PC.** Version 2.1 cut CPU use roughly in half, and the animations only run while the screen is open.
- **Fits any screen.** On laptops, small screens or high display scaling, the whole layout shrinks evenly to fit.
- **Game friendly.** While a full-screen game is in front, Music Mode pauses its background work and the corner button stays on screen in a lighter style, so your game doesn't stutter. Your music keeps playing. Choose whether the button shows over games with the **OVER GAMES: ON / OFF** switch at the top of the music screen (or right-click the button > **Show button over games**).

## Install

1. Download the newest **Music Mode zip** from the [Releases](../../releases/latest) page.
2. Right-click the zip, choose **Extract All**, then double-click **`Install Music Mode`** in the extracted folder.
   - If Windows shows *"Windows protected your PC"*, click **More info → Run anyway**. The app isn't signed, and Windows shows this for any unsigned download.
3. Music Mode opens. It also starts with Windows; you can turn that off by right-clicking the corner button.

Installing doesn't need admin rights. Everything goes in your own user folder.

**To update**, run the installer from the new version. **To uninstall**, double-click **`Uninstall Music Mode`**.

## Using it

| Do this | To |
|---|---|
| Click the corner button | Open or close Music Mode |
| `Esc` or the **X** | Go back to your desktop (music keeps playing) |
| **SPOTIFY / YOUTUBE / LOCAL** tabs | Switch the library list on the right |
| Refresh (circle arrow) | Reload the list, for example to pick up newly downloaded songs |
| Right-click the corner button | Change background, turn Start with Windows on or off, show the button over games or not, disconnect Spotify, quit |
| Start → type "Music Mode" → right-click → **Pin to taskbar** | Pin it |

### Link Spotify (optional, one time)

Spotify only lets apps read your playlists through a free developer key that you create yourself:

1. In Music Mode's Spotify list, click **DASHBOARD** and log in to *Spotify for Developers*.
2. Create an app with any name, tick **Web API**, and set the Redirect URI to `http://127.0.0.1:8888/callback`.
3. Copy the app's **Client ID**, paste it into Music Mode, click **CONNECT**, and approve.

Starting playback from Music Mode needs **Spotify Premium** (a Spotify rule). Free accounts can still browse and open songs in the Spotify app.

## Requirements

- Windows 10 or 11, with the built-in **Windows PowerShell 5.1**
- **Microsoft Edge WebView2** for the YouTube player. It's built into Windows 11 and up-to-date Windows 10; the installer tells you if it's missing.

## How it works

Music Mode is a single PowerShell script (`app/MusicMode.ps1`) with a WPF interface. You can read every line, and nothing is compiled or hidden.

- **Now playing** and the play/pause/skip buttons use Windows' own media controls, the same ones behind the volume pop-up.
- The **YouTube player** is Microsoft's WebView2. The three DLLs in `app/webview2` are Microsoft's redistributable WebView2 SDK files.
- **YouTube history** is read from a temporary copy of your browser's history database, using the SQLite engine built into Windows. It never leaves your PC.
- **Spotify login** uses PKCE, so no secret is stored. Your login token is encrypted with Windows' DPAPI and saved only on your PC, in `%APPDATA%\MusicMode`.
- Music Mode sends nothing anywhere except the requests it makes to Spotify and YouTube for you.

## Notes

- The YouTube ad blocker goes against YouTube's Terms of Service. Use it at your own risk.
- Your keyboard's media keys control Spotify and YouTube, but not songs played from the LOCAL tab. Use Music Mode's buttons for those.
- If something goes wrong, check `%APPDATA%\MusicMode\error.log`.
