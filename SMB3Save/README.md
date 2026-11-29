# SMB3SAVE

A small text-mode utility for the Commander X16 that manages the save slots of
**SMB3+**. These save slot are present on [my fork](https://github.com/wereallgeek/smb3) of [Mooinglemur's port](https://github.com/mooinglemur/smb3).
Save files live in the cartridge's 24CL128 EEPROM (I2C, address $50)
This tool permits to back them up, restore them,
erase them and edit them.

It is a standalone program. It does not need SMB3+ to be running.

## What it does

- Shows the 6 slots (3 for 1 player, 3 for 2 players) with a summary of the selected one
- **Download** a slot to a `.M3S` file on the SD card
- **Upload** a `.M3S` file from the current folder into a slot
- **Erase** a slot
- **Edit** a slot (world, lives, coins, score, cards, items, and a few flags)
- **Advanced view** with the raw header and checksum

## Build



Needs [cc65](https://cc65.github.io/) (`ca65` and `ld65`).

    make

This produces `SMB3SAVE.PRG`. `make clean` removes the build files.

## Use

Copy `SMB3SAVE.PRG` to the SD card, then on the X16:

    LOAD "SMB3SAVE.PRG"
    RUN

| Key | Action |
|---|---|
| Up / Down, or 1-6 | Choose a slot |
| D | Download the slot to a file (default name `SLOT<n>`) |
| U | Upload a file into the slot |
| X | Erase the slot |
| E | Edit the slot |
| R | Reload the slot from the EEPROM |
| A | Advanced view |
| Q or ESC | Quit |

In the editor, `S` saves to the current slot and `F` saves to a file.
Press ESC to cancel.

## Warning

Always back up a slot (D) before editing or overwriting it. The game may behave oddly.

Values outside the game's normal range are allowed but flagged with a red `!`; 
