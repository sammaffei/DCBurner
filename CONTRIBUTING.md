# Contributing to DC Burner

Thanks for helping! DC Burner is a beta, and the most valuable thing right now is **testing on more burners and games**.

## Burn reports

Open an issue with the **Burn report** form for every burn you try, whether it worked or not. Include:

- your burner's make and model, and your Mac and macOS version
- the game's name and its layout (Audio/Data or Data/Data, shown in the app)
- what the Dreamcast did
- the log file from `~/Library/Logs/DC Burner` (click **Show Saved Logs** in the app)

The log's `Expecting session 2 near LBA …` and `Session 2 will start at …` lines are especially useful: they show how your drive places the boot session.

**Never post or link to disc images, ROMs or BIOS files.** Mention games by name only.

## Code changes

1. Fork the repository and create a branch.
2. Generate the Xcode project with `xcodegen`. Don't commit the generated `DCBurner.xcodeproj`.
3. Keep changes focused, and describe in the pull request what you tested and on which burner.
4. GitHub Actions builds every pull request. Please make sure it passes.

### Where things live

| File | What it does |
|---|---|
| `CDIImage.swift` | Reads DiscJuggler CDI files (v2–v4) |
| `Core/DCBurnCore.m` | Burns tracks with Apple's DiscRecording framework |
| `DiscCheck.swift` | Reads the disc layout between steps (`drutil trackinfo`) |
| `ISORelocator.swift` | Adjusts the file table and boot file when the boot session moves |
| `BootFile.swift` | Dreamcast boot-file scrambling and the binhack reference search |
| `BurnModel.swift` / `ContentView.swift` | The app's logic and window |

### Style

- Swift 5 language mode, macOS 13 deployment target.
- DiscRecording calls stay in the Objective-C layer (`Core/`).
- Anything that changes what gets written to disc should be logged, so burn reports show it.
