<p align="center">
  <img src="Useful Information/BogeyManor.png" width="260">
  <img src="Useful Information/MysteriousStones.png" width="260">
  <img src="Useful Information/AcrobaticDogFight.png" width="260">
  <img src="Useful Information/TheBigProWrestling.png" width="260">
  <img src="Useful Information/MatMania.png" width="260">
  <img src="Useful Information/SyusseOozumou.png" width="260">
  <img src="Useful Information/ManiaChallenge.png" width="260">
</p>

<h1 align="center">Technos6502 FPGA Core</h1>

<p align="center">
  Arcade hardware implementation for MiSTer FPGA
</p>

---

## Overview

FPGA implementation of **Mat Mania (1985)** and the other 6502-based Technos Japan games of 1983–1986, on seven arcade
boards: Bogey Manor, Mysterious Stones, Acrobatic Dog-Fight, The Big Pro Wrestling! / Tag Team Wrestling, Mat Mania /
Exciting Hour, Syusse Oozumou and Mania Challenge. One core runs them all; the `.mra` you launch selects the game and
its board.

This core targets MiSTer FPGA and aims for accurate gameplay behavior, video timing, and sound reproduction.

---

## Core Information

| Field        | Value |
|--------------|--------|
| Core Name    | Technos6502 |
| Developer    | Technos Japan (and licensees) |
| Players      | 1–2 alternating |

## Games

7 games, plus 8 other versions in `_alternatives`:

| Game | Year | Genre | MAME set | Other versions (`_alternatives`) |
|------|------|-------|----------|----------------------------------|
| Bogey Manor | 1985 | Platform | `bogeyman` | – |
| Mysterious Stones: Dr. John's Adventure | 1984 | Maze | `mystston` | Mysterious Stones: Dr. Kick In Adventure, Mysterious Stones: Dr. Kick In Adventure (Itisa PCB) |
| Acrobatic Dog-Fight | 1984 | Shooter | `dogfgt` | Acrobatic Dog-Fight (USA), But-Ten Ohara's Suit-Cha Luck-A Dog-Fight (Japan) |
| The Big Pro Wrestling! | 1983 | Sports | `bigprowr` | The Big Pro Wrestling! (Set 2), Tag Team Wrestling |
| Mat Mania | 1985 | Sports | `matmania` | Exciting Hour |
| Syusse Oozumou | 1984 | Sports | `ssozumo` | – |
| Mania Challenge | 1986 | Sports | `maniach` | Mania Challenge (Set 2) |

---

## Controls

Default MiSTer gamepad mapping:

| Games | D-Pad / Joystick | A | B | X | Select | Start | Right Shoulder | Left Shoulder |
|-------|------------------|---|---|---|--------|-------|----------------|---------------|
| Bogey Manor, The Big Pro Wrestling!, Tag Team Wrestling, Mat Mania, Exciting Hour, Syusse Oozumou, Mania Challenge | Move (8-way) | Fire | Button 2 | – | Insert Coin | 1 Player Start | 2 Player Start | Pause |
| Mysterious Stones | Move (4-way) | Fire | Button 2 | – | Insert Coin | 1 Player Start | 2 Player Start | Pause |
| Acrobatic Dog-Fight | Move (8-way) | Fire | Button 2 | Button 3 | Insert Coin | 1 Player Start | 2 Player Start | Pause |

---

## Features

- Arcade-accurate CPU timing
- Seven arcade boards in one core
- High score saving support on every game
- Flip Screen option: the whole picture turned 180° in the core (HDMI and analog)
- MAME artwork for Mat Mania and Mania Challenge (`_artwork` folder)
- MiSTer-compatible .mra provided
- Verified ROM definitions with checksums

---

## ROM Requirements

ROM files are **not included**.

To use this arcade core, you must provide legally obtained ROM files.

To simplify setup:

- `.mra` files are provided in the **Releases** section.
- The `.mra` specifies all required ROM files along with checksums.
- The ROM `.zip` filename corresponds to the naming convention used by the MAME project.

For setup instructions and environment configuration, refer to:

MiSTer Arcade ROM guide:  
https://github.com/MiSTer-devel/Main_MiSTer/wiki/Arcade-Roms

---

## Installation

1. Copy the core `.rbf` file to your MiSTer `/_Arcade/cores` folder.
2. Copy the `.mra` files to your MiSTer `/_Arcade` folder, including the `_alternatives` folder (other versions of
   the games) and the `_artwork` folder (versions with MAME artwork).
3. Place the appropriate ROM `.zip` files in your `/games/mame` directory.
4. Launch the core from the MiSTer Arcade menu.

---

## Legal Notice

This project contains **no copyrighted game data**.

Users are responsible for obtaining and using ROM files in accordance with applicable laws.

Do not request ROM files in issues or discussions.

---

## Credits

FPGA core development: RodimusFVC  
Original arcade games © Technos Japan and their licensees (Taito, Taito America, Data East, Data East USA)

---
