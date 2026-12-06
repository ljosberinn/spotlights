v1.2.1

## General

12.1.5 Compatibility

## Bug Fixes

- roster changes no longer occasionally throw a Lua error about `UnitGroupRolesAssigned`

# Unreviewed

- aura categories are now icon tabs on the right edge of the settings window, and each is switched on and off in a new Enabled section at the top of its Appearance sub-tab
- every checkbox in the settings window now uses the same box as the game's own settings
- spotlights keep showing their units' real auras while Edit Mode is open
- spotlights, their aura displays and the grid previews now stay on whole pixels when the frame scale or the UI scale changes
- spotlights can glow around their frame while an aura is up, set per category under Auras > Appearance > Frame Glow, with a warning when more than one glow is on
- hovering a spotlight that has just appeared no longer throws a Lua error about `C_TooltipInfo.GetUnit`
- a spotlight the grid shows on its own is now styled right away rather than on the next roster change
- 12.1.7 and 12.2 compatibility
