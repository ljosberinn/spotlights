v1.3

## General

- 12.2 Compatibility
- spotlights can glow around their frame while an aura is up, set per category under Auras > Appearance > Frame Glow
- hovering a spotlight that has just appeared no longer throws a Lua error about `C_TooltipInfo.GetUnit`
- spotlights now do far less work on every health update and roster change
- spotlights no longer keep the previous player's name after the group changed while the grid was hidden
- spotlights growing from the center no longer sit off-center after a resize until the next roster change
- a name or health text font provided by another addon is now applied as soon as that addon loads it
- dropdowns with many entries, such as bar textures, borders and fonts, now scroll

# Unreviewed

- click casts with a modifier work on 12.2 again if you moved Target or Open Menu to another mouse button
