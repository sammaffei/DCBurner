# Changelog

## 1.0.0
- First public release. Burns homebrew and commercial self-boot CDIs (Audio/Data and Data/Data, including Windows CE releases and discs with many CD-audio tracks) with a two-step burn that checks and adjusts for where the drive places the boot session.

## 0.18 (beta)
- Clearer log line when moving a boot file's disc reference: patched in place when possible, and only unscrambled when needed.
- README: second burner tested (hp SN-208DB). It places sessions correctly, but its discs weren't readable by the Dreamcast.

## 0.17 (beta)
- **Eject** button next to the disc status, with a `drutil eject` fallback for stuck drives.

## 0.16
- Supports CDIs that keep the game in session 1 and only a small boot track in session 2, as many Windows CE releases do. Only references inside the boot track are moved.
- The check stops before step 2 if a boot file in session 1 points at the boot track's old position, since that can't be corrected.

## 0.15
- Drop a new CDI anywhere in the window, any time a burn isn't running.

## 0.14
- Burn logs saved automatically to `~/Library/Logs/DC Burner`, with a **Show Saved Logs** link.
- App icon, MIT license, `.gitignore`.

## 0.13
- Each track keeps the gap it has in the image, so back-to-back CD audio stays back-to-back. Before, each track got a 2-second gap.
- Before step 1, the app estimates how far the drive will move the boot session and refuses to start if the game wouldn't fit.

## 0.12
- The track list scrolls and fits the window. The burner settings and **Burn** button always stay visible.

## 0.11
- CDI only. The experimental GDI/CHD conversion was removed.

## 0.8
- Commercial-game CDIs: when the boot session moves, the binhack filesystem reference in the boot file is moved too (unscramble, patch, scramble again).

## 0.4
- When the drive can't place the boot session where the image expects, the disc's file table is shifted to match.

## 0.2
- Two-step burning: write session 1, check where the drive will put session 2, then write session 2.

## 0.1
- First version: burn self-boot CDIs with DiscRecording.
