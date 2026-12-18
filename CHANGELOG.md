v1.2.2

## General

- 12.1.7 Compatibility
- aura categories are now icon tabs on the right edge of the settings window, and each is switched on and off in a new Enabled section at the top of its Appearance sub-tab
- every checkbox in the settings window now uses the same box as the game's own settings
- spotlights keep showing their units' real auras while Edit Mode is open
- spotlights, their aura displays and the grid previews now stay on whole pixels when the frame scale or the UI scale changes

# Unreviewed

- spotlights can glow around their frame while an aura is up, set per category under Auras > Appearance > Frame Glow, with a warning when more than one glow is on
- hovering a spotlight that has just appeared no longer throws a Lua error about `C_TooltipInfo.GetUnit`
- a spotlight the grid shows on its own is now styled right away rather than on the next roster change
- 12.2 compatibility
- spotlights now do far less work on every health update and roster change
- spotlights no longer keep the previous player's name after the group changed while the grid was hidden
- spotlights growing from the center no longer sit off-center after a resize until the next roster change
- a name or health text font provided by another addon is now applied as soon as that addon loads it
- dropdowns with many entries, such as bar textures, borders and fonts, now scroll instead of running off the screen
