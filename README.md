# Taskbar Music Widget

**Your YouTube Music player, right inside the Windows taskbar.** One PowerShell script. No installer, no extra software.

![Demo, rendered with placeholder art](demo.gif)

## Features
- Scrolling title and artist over the cover art
- Animated, draggable seek bar
- Like, previous, play/pause, next and shuffle
- Drag it sideways, or right-click to switch sides
- Gets out of the way for full-screen apps and when YouTube Music is closed

## Quick start
1. Click **Code > Download ZIP** on this page.
2. Right-click the ZIP, choose **Properties**, tick **Unblock** if shown, then extract it.
3. Double-click `Start-MusicWidget.vbs` and play something in YouTube Music.

**Start with Windows:** press `Win+R`, enter `shell:startup`, and put a shortcut to the `.vbs` file there.

## Requirements
- Windows 10 or 11 with Windows PowerShell 5.1
- Horizontal taskbar on the main screen
- YouTube Music as an installed web app (recommended) or the active browser tab

## Is it safe?
The launcher runs PowerShell hidden with `-ExecutionPolicy Bypass`. The whole program is in `MusicWidget.ps1`, so read it before you run it.

## Known limitations
- Early version with little testing.
- Like and shuffle press YouTube Music's own buttons. They assume an English interface and can break when the site changes.
- The wave is decorative and does not react to audio.
- It can overlap icons on a crowded or left-aligned taskbar.

## Found a bug?
Run this in the folder, then open an issue with the output and your Windows version:

    powershell -NoProfile -ExecutionPolicy Bypass -File .\MusicWidget.ps1

Unofficial project, not affiliated with or endorsed by Google or YouTube.
