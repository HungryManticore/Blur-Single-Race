# Blur-Single-Race
A mod that adds Single Race mode to Blur. You can choose any car you want, and race on any track you want with up to 19 AI drivers, just as you would in Split Screen.

Amax Emu already has a similar functionality, enabling players to run solo LAN races. The difference is that this mod allows full grid of AI drivers to participate in a race, and retains the pause functionality.

# Installation
- Download Amax Emu from [this website](https://amax-emu.com/how_to_play). section 5 - "Add Amax Emu files". Install it in your game's main directory. You do not have to create an Amax account if you do not wish to play online - Amax only serves as a mod loader here.
- Download single_race.lua from this repo. Drop it to amax\plugins\single_race.
- Edit `amax\plugins\plugins.lua` and add this line:	`require("single_race.single_race"),` (exactly as written, with the coma at the end). Save the file.
- Run Blur, go to Single Player mode - the "Unlockables" menu should now read "Single Race".

# Known issues
- I haven't worked out how to change the menu icon, so for now, it remains a padlock.
- The Single Race lobby is borrowed for Split Screen, so it will display four player slots total.
