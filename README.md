# DC Burner

[![Build](https://github.com/YOUR-NAME/DCBurner/actions/workflows/build.yml/badge.svg)](https://github.com/YOUR-NAME/DCBurner/actions/workflows/build.yml)

<img src="DCBurner/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="128" align="right" alt="DC Burner icon">

A small native macOS app that burns Sega Dreamcast self-boot **.cdi** images (DiscJuggler format) to CD-R. It uses Apple's built-in DiscRecording framework, so you don't need Wine, a virtual machine or command-line tools.

It handles homebrew and commercial-game CDIs, in both Audio/Data and Data/Data layouts. It also handles drives that can't place the boot session exactly where the image expects: it checks where the drive will put it, then adjusts the disc to match.

> **Version 1.0.0.** Tested on Apple Silicon with two USB burners so far (see *Tested with*). Burners vary a lot in how readable their discs are for the Dreamcast, so please report your results, whether a burn works or not.

> DC Burner only burns `.cdi` files. GDI and CHD (GD-ROM) images have to be converted to a self-boot CDI with another tool first.

## What you need

- A Mac running macOS 13 (Ventura) or later, Apple Silicon or Intel.
- A CD burner that can write CD-R. Most USB DVD burners can.
- Blank CD-Rs. 80-minute discs give the most room.
- A Dreamcast that can boot CD-Rs. Most consoles made before late 2000 can; some later production runs can't.

## Download

Get the latest build from the [Releases](https://github.com/YOUR-NAME/DCBurner/releases) page, unzip it, and move **DC Burner** to your Applications folder.

The app isn't signed with an Apple Developer ID, so macOS blocks it the first time you open it. To allow it:

1. Open DC Burner once. macOS says it can't be verified; click **Done** or **Cancel**.
2. Go to **System Settings ▸ Privacy & Security**, scroll down, and click **Open Anyway** next to the message about DC Burner. Confirm with your password.

You only need to do this once. Alternatively, in Terminal:
```sh
xattr -dr com.apple.quarantine "/Applications/DC Burner.app"
```

## Build from source

Requires Xcode 15 or later.

### Option A: XcodeGen (fastest)
```sh
brew install xcodegen
cd DCBurner
xcodegen
open DCBurner.xcodeproj
```
Then press ⌘R.

### Option B: Make the project by hand
1. In Xcode, choose **File ▸ New ▸ Project ▸ macOS ▸ App**. Name it `DCBurner`, use SwiftUI, and set the minimum macOS to 13.
2. Delete the generated `ContentView.swift`, `DCBurnerApp.swift` and `Assets.xcassets`. Drag in everything from the `DCBurner/` folder, including `Core/`, and tick **Copy items if needed**.
3. If Xcode offers to create a bridging header, decline. In Build Settings, set **Objective-C Bridging Header** to `DCBurner/DCBurner-Bridging-Header.h`.
4. Go to **Target ▸ General ▸ Frameworks, Libraries…** and add **DiscRecording.framework**.
5. Go to **Target ▸ Signing & Capabilities** and remove **App Sandbox**. Optionally, set the entitlements file to `DCBurner.entitlements`.
6. Build and run.

> If your Xcode project defaults to Swift 6 language mode, set **Swift Language Version** to Swift 5. The code is written for Swift 5 concurrency checking.

## Use

1. Plug in your burner and insert a **blank CD-R**. Don't use a CD-RW; most Dreamcasts can't read them.
2. Drag a `.cdi` onto the window. The app shows the game's title, the disc layout and the tracks, and warns you if the image doesn't look like a normal self-boot disc.
3. Pick a speed. Slower burns are often more reliable for the Dreamcast, but very slow speeds can cause errors on modern 48x CD-Rs. 8x–16x is a good starting point.
4. Click **Burn Step 1**. This writes the first session and leaves the disc open.
5. The app then reads where the drive will put the boot session (using `drutil trackinfo`), and prepares any adjustments. When it says it's ready, click **Burn Step 2**. This writes the boot session and closes the disc.

If the check doesn't pass, step 2 stays disabled. The disc is left open, not wasted, and you can finish it later.

Before step 1, the app also estimates how far your drive will move the boot session. It refuses to start if the game wouldn't fit, which matters for games that nearly fill a CD-R.

### Logs
Every burn's log is saved automatically to `~/Library/Logs/DC Burner/`, one file per disc, named with the date and game. Step 1 and step 2 go in the same file. Click **Show Saved Logs** above the log to open the folder. Please attach the log when you report a problem.

**Single pass** writes both sessions in one burn with no check. It only gives a bootable disc if your drive happens to place the boot session exactly where the image expects.

## How it works

A self-boot CDI has two sessions. The first is a short audio track or a dummy data track. The second is a Mode 2 data track holding the game, whose ISO 9660 filesystem was built for a fixed start address, usually LBA 11702 (Audio/Data) or 45000 (Data/Data). The Dreamcast boots from the second session.

- **Reading the CDI:** `CDIImage.swift` parses the DiscJuggler header (v2, v3, v3.5 and v4). It's a reimplementation of the format as documented by the open-source *cdirip* tool.
- **Burning:** `Core/DCBurnCore.m` feeds the sectors to DiscRecording, Track-At-Once. Each track keeps the gap it has in the image; back-to-back CD audio stays back-to-back.
  - audio is written as CD-DA, 2352-byte blocks
  - data is written as Mode 2 Form 1 (CD-ROM XA), 2048-byte blocks. The drive regenerates headers and error correction.
  - session 1 is left open, and session 2 closes the disc
- **Adapting to the drive:** some drives can't start session 2 where the image expects. A drive may write the 302-sector audio track as 450 sectors, for example, moving session 2 from 11702 to 11852. When the check finds a difference, `ISORelocator.swift` adjusts the disc as it burns:
  - **The filesystem:** the volume descriptors, path tables and every directory record are shifted by the difference. The file contents are unchanged. This is the same idea as building a self-boot ISO with `mkisofs -C 0,<msinfo>`.
  - **The boot file of commercial games:** CDIs made from GD-ROMs with *binhack* have the filesystem's position (session start + 166) written into the game's boot file, just before a `CD001` check. The app unscrambles the boot file, moves that one number by the same amount, and scrambles it again. Only a value in exactly that spot is changed. The scrambler (`BootFile.swift`) was checked against a working self-boot disc byte-for-byte.

  Some CDIs, Windows CE releases for example, keep the game itself in session 1 and put only a small boot track with the file table in session 2. Session 1 is burned exactly where the image says, so only references inside the boot track are shifted. If the boot file sits in session 1 and points at the boot track's old position, it can't be corrected, and the check stops before step 2.

  The log shows what was adjusted. Homebrew CDIs report that the boot file had nothing to move.

One limit remains: a game that reads sectors by other hard-coded numbers won't survive the move. That's rare.

## Troubleshooting

| Symptom | Try |
|---|---|
| Step 2 is disabled after the check | Copy the log and look at the last lines. The disc is still open and can be finished later. |
| A burn fails partway with a drive error | Try a different speed and a fresh CD-R. The log records how far the burn got. |
| A disc is stuck after a failed burn | Click **Eject** next to the disc status. If the drive doesn't respond, the app tries `drutil eject`, then tells you to unplug the burner or use the pinhole. |
| A failed disc freezes Finder or `drutil` when inserted | Its table of contents points at sectors that weren't written correctly. Unplug the burner, plug it back in, and eject straight away, or use the pinhole. Don't reinsert that disc. |
| Dreamcast shows the CD player instead of booting | The boot session isn't where the game expects. Check the `Session 2 will start at …` line in the log. |
| Dreamcast shows the SEGA screen, then returns to the menu | Usually a bad CDI. Try another copy of the image. |
| Burner not listed | It must be able to write CD-R. Check System Information ▸ Disc Burning. |
| Boots on an emulator but not on hardware | Your Dreamcast's laser may struggle with CD-Rs. Try another brand of media, and a different speed. |

## Tested with

- HL-DT-ST (LG) GP63EX70 USB slim drive on an Apple Silicon Mac mini. This drive moves session 2 (11702 → 11852 after an audio session), and the app's adjustment handles it.
  - Homebrew Audio/Data CDI: boots.
  - Commercial Data/Data CDI (Gauntlet Legends): boots.
  - Commercial Audio/Data CDI with 54 CD-audio tracks that nearly fills the disc (Cyber Troopers Virtual-On Oratorio Tangram): boots.
  - Commercial Data/Data CDIs (Dead or Alive 2, Sega Bass Fishing): boot. Session 2 shifted by 2 sectors, as predicted.
  - Windows CE Data/Data CDI with the game in session 1 and a small boot track in session 2 (Sega Rally Championship 2): boots.

- hp CDDVDW SN-208DB USB slim drive on the same Mac. It places the sessions exactly like the LG (Data/Data: 45000 → 45002, corrected automatically), but its discs weren't readable by the Dreamcast at all: the console just spins. The same image and CD-R brand boot when burned on the LG. Drive burn quality matters a lot for the Dreamcast.

Please report your burner model and results.

## Contributing

Burn reports are the most useful contribution right now. Open an issue with the **Burn report** form and attach the log, whether the burn worked or not. See [CONTRIBUTING.md](CONTRIBUTING.md) for code changes, and [CHANGELOG.md](CHANGELOG.md) for what changed in each version.

**Please don't post or link to disc images, ROMs or BIOS files** in issues or pull requests.

## Credits

- The CDI format, as documented by the open-source *cdirip* tool.
- The Dreamcast boot-file scrambling algorithm, as published by Marcus Comstedt.
- The *binhack* approach to the boot file's filesystem reference.

## License

MIT. See [LICENSE](LICENSE). DC Burner is not affiliated with or endorsed by SEGA. Use it only with discs and images you're entitled to use.
