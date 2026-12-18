---@type string, Spotlights
local _, Private = ...

--- The one sanctioned global in this addon: XML `mixin=` resolves against _G, so this table has to
--- be reachable there.
SpotlightsUnitFrameMixin = {}

--- Registered per unit by the attribute mirror. Keep this set, the two registered by name beside it and
--- the handled set equal.
local UNIT_EVENTS = {
	"UNIT_HEALTH",
	"UNIT_MAXHEALTH",
	"UNIT_CONNECTION",
	"UNIT_NAME_UPDATE",
	"UNIT_ABSORB_AMOUNT_CHANGED",
	"UNIT_MAX_HEALTH_MODIFIERS_CHANGED",
	"UNIT_IN_RANGE_UPDATE",
	"UNIT_PHASE",
	"UNIT_FACTION",
	"UNIT_FLAGS",
}

local DISCONNECTED_COLOR = { r = 0.5, g = 0.5, b = 0.5 }
local BACKGROUND_MULTIPLIER = 0.2

--- The health bar's inset on every side while no solid border is set. Must match the template's healthBar
--- anchors, which hold until UpdateTempMaxHealthLoss first runs and re-anchors the bar in pixels rather
--- than in units.
local HEALTH_BAR_INSET = 1

--- The absorb overlay's opacity.
local ABSORB_ALPHA = 0.6

-- Round to one decimal below 10%, then to whole percentages. The curve keeps the secret health
-- percentage opaque while still giving the FontString a single, safe value to format.
local healthPercentCurve = C_CurveUtil.CreateCurve()
healthPercentCurve:SetType(Enum.LuaCurveType.Step)
healthPercentCurve:AddPoint(0, 0)
for tenth = 1, 100 do
	local threshold = tenth / 10
	healthPercentCurve:AddPoint((threshold - 0.05) / 100, threshold)
end
for whole = 11, 100 do
	healthPercentCurve:AddPoint((whole - 0.5) / 100, whole)
end

--- The appearance block, or nil before the database has loaded. Read per call rather than cached: every
--- value is a setting the options frame can change at any moment.
---@return SpotlightsAppearanceConfig?
local function Appearance()
	return Private.DB and Private.DB.appearance
end

--- The solid border's thickness, 0 under any other style: only a solid edge moves the bar in to meet it.
---@return number
local function SolidBorderSize()
	local appearance = Appearance()

	if appearance and appearance.borderStyle == Private.Enum.BorderStyleSolid then
		return appearance.borderSize
	end

	return 0
end

--- `minPixels` for every snapped call that has to land on the border's thickness. Without it a 1px border
--- rounds to nothing under the preview pane's reduced scale, and the bar and edges could round apart.
---@param borderSize number
---@return number?
local function BorderMinPixels(borderSize)
	return borderSize > 0 and 1 or nil
end

--- Whether `unit` is close enough to matter, for alpha purposes only.
---
--- **The return may be a secret value.** Pipe it directly into `SetAlphaFromBoolean`; never compare it,
--- cache it as a plain bool, or store it in a table we later iterate. The companion validity return
--- cannot be tested from tainted addon code, so the API's primary result is the only value used here.
---@param unit string
---@return boolean inRange
local function IsInRange(unit)
	local isPlayer = UnitIsUnit(unit, "player")

	if not issecretvalue(isPlayer) and isPlayer then
		return true
	end

	local phaseReason = UnitPhaseReason(unit)

	if not issecretvalue(phaseReason) and phaseReason ~= nil then
		return false
	end

	local inRange = UnitInRange(unit)

	return inRange
end

--- Name layout, factored out so the live frames and the preview style the name the same way.
---@class SpotlightsNameStyle
Private.NameStyle = {}

--- The name spans the frame between opposed horizontal anchors so `wordwrap=false` has a width to
--- truncate against; justification decides how the text sits within that span.
---@param point string
---@return string
local function JustifyForPoint(point)
	if point:contains("LEFT") then
		return "LEFT"
	elseif point:contains("RIGHT") then
		return "RIGHT"
	end

	return "CENTER"
end

--- The frame the name is drawn in, created on first ask, and shared with `Private.Preview`.
---
--- The name used to be a FontString in the button's own `OVERLAY` layer, which is *below* every layer of
--- every child frame, so an aura display covered it and no draw-layer change could rescue it. A layer of
--- our own is a sibling of those child frames, which is what makes `nameStrata` expressible at all.
---
--- **Protection travels up the parent chain, not down.** The layer is a child of a secure unit button and
--- inherits none of its protection, so `SetAllPoints` and `SetFrameLevel` here land under lockdown. On a
--- preview the question does not arise at all -- that frame is unprotected in its own right, see
--- `Private.Preview.CreateFrame`.
---@param frame SpotlightsUnitFrame
---@return Frame
function Private.NameStyle.EnsureLayer(frame)
	local layer = frame.spotlightsNameLayer

	if layer then
		return layer
	end

	layer = CreateFrame("Frame", nil, frame)
	layer:SetRoundLayoutToNearestPixel(true)

	-- Load-bearing despite being the default: a mouse-enabled frame across the whole spotlight would
	-- swallow the clicks the secure button exists to receive.
	layer:EnableMouse(false)

	-- The parent's own level rather than the `+1` a new frame defaults to: an aura display's anchor is a
	-- child frame at that `+1`, so the default would raise the name over every aura the moment this
	-- layer existed. Raising it is what `nameStrata` is for.
	layer:SetFrameLevel(frame:GetFrameLevel())
	layer:SetAllPoints(frame)

	-- `ApplyLayout` anchors the name against `fontString:GetParent()`, so a layer covering the same
	-- rectangle preserves every stored offset without that arithmetic learning the layer exists.
	frame.name:SetParent(layer)

	frame.spotlightsNameLayer = layer

	return layer
end

--- `SetFrameStrata` has no inverse, so `INHERIT` is expressed by naming the strata the layer *would*
--- have inherited -- one raised once and then set back to inherit has to come back down. Read off the
--- frame rather than the position block, so the answer is also right for a preview.
---
--- Writes the name layer rather than the frame, so it lands under lockdown on either path -- see
--- `EnsureLayer`.
---@param frame SpotlightsUnitFrame
---@param appearance SpotlightsAppearanceConfig
function Private.NameStyle.ApplyStrata(frame, appearance)
	local layer = frame.spotlightsNameLayer

	if not layer then
		return
	end

	local strata = appearance.nameStrata

	layer:SetFrameStrata(Private.Enum.FrameStrata[strata] and strata or frame:GetFrameStrata())
end

--- Held for combat rather than run inline: `INHERIT` resolves against the strata the Position pass writes,
--- and that pass defers, so a layer set mid-fight would take the strata the grid is leaving. A slash
--- command and an import both reach it there.
local function ApplyNameStrata()
	if Private.Events.DeferIfInCombat(Private.Enum.DeferralKey.NameStrata) then
		return
	end

	local appearance = Appearance()

	if not appearance then
		return
	end

	Private.SlotHeader.ForEachChild(function(child)
		Private.NameStyle.ApplyStrata(child, appearance)
	end)
end

Private.Events.RegisterHandler(Private.Enum.DeferralKey.NameStrata, ApplyNameStrata)

--- Requests that pass. For the setting itself, and for anything that changes what `INHERIT` resolves to.
function Private.NameStyle.Request()
	Private.Events.Request(Private.Enum.DeferralKey.NameStrata)
end

--- Applies the font, size, placement, justification and *visibility* of the name, but not its colour.
---
--- Both edges are anchored: a single anchor leaves the FontString unconstrained and lets names bleed
--- outside the frame.
---
--- `nameEnabled` is applied here so the live frames, the grid previews and the options pane all answer
--- it from one place. `nameHoverOnly` is the live mixin's alone -- a preview that hid its name to be
--- accurate would be a preview of nothing.
---
--- The shadow is re-asserted after `SetFont`, which clears it.
---@param fontString FontString
---@param appearance SpotlightsAppearanceConfig
function Private.NameStyle.ApplyLayout(fontString, appearance)
	fontString:SetShown(appearance.nameEnabled)
	fontString:SetFont(Private.Media.Font(appearance.nameFont), appearance.nameFontSize, "")
	fontString:SetShadowColor(0, 0, 0, 1)
	fontString:SetShadowOffset(1, -1)
	fontString:SetWordWrap(false)

	local point = appearance.namePoint
	local parent = fontString:GetParent()
	local horizontal = point:contains("LEFT") and "LEFT" or point:contains("RIGHT") and "RIGHT" or "CENTER"
	local vertical = point:contains("TOP") and "TOP" or point:contains("BOTTOM") and "BOTTOM" or "CENTER"
	local firstPoint = vertical == "CENTER" and "LEFT" or vertical .. "LEFT"
	local secondPoint = vertical == "CENTER" and "RIGHT" or vertical .. "RIGHT"
	local firstX = horizontal == "RIGHT" and 0 or appearance.nameX
	local secondX = horizontal == "LEFT" and 0 or appearance.nameX
	local firstY = vertical == "BOTTOM" and 0 or appearance.nameY
	local secondY = vertical == "TOP" and 0 or appearance.nameY

	fontString:ClearAllPoints()
	fontString:SetPoint(firstPoint, parent, firstPoint, firstX, firstY)
	fontString:SetPoint(secondPoint, parent, secondPoint, secondX, secondY)
	fontString:SetJustifyH(JustifyForPoint(point))
end

--- Blizzard's own opt-out for the temporary maximum-health-loss bar, cached because
--- `UpdateTempMaxHealthLoss` runs on two events and every `UpdateAll`, for an answer that changes only
--- when a user opens the interface options.
---
--- `CVarCallbackRegistry:GetCVarValueBool` is not a cache read here: it consults `cvarValueCache` only
--- for CVars marked `SetCVarCachable`, and **this one is not**. A tainted execution could not use that
--- cache anyway -- `GetCVarValue` populates it only under `issecure()` (`CvarUtil.lua:150-155`).
local TEMP_MAX_HEALTH_LOSS_CVAR = "showTempMaxHealthLoss"
local showTempMaxHealthLoss = CVarCallbackRegistry:GetCVarValueBool(TEMP_MAX_HEALTH_LOSS_CVAR)

--- The scale both bars share, since an absorb is drawn against maximum health. The setters take secrets, so
--- the value goes straight in.
---
--- A bar clamps its value to the range it has at the time, so whoever raises the range owes it the value
--- again.
function SpotlightsUnitFrameMixin:UpdateMaxHealth()
	local unit = self.displayedUnit

	if not unit then
		return
	end

	local maxHealth = UnitHealthMax(unit)

	self.healthBar:SetMinMaxValues(0, maxHealth)

	if self.spotlightsAbsorbBar then
		self.spotlightsAbsorbBar:SetMinMaxValues(0, maxHealth)
	end
end

--- The hot path: `UNIT_HEALTH` is by far the most frequent event a spotlight hears, so anything that cannot
--- change with the value itself belongs elsewhere.
---
--- Death is the exception, observable only through health: `UnitIsDead` flips with the value and no separate
--- event announces it. Colour and fade follow it on the flip alone.
function SpotlightsUnitFrameMixin:UpdateHealth()
	local unit = self.displayedUnit

	if not unit then
		return
	end

	self.healthBar:SetValue(UnitHealth(unit))

	local dead = UnitIsDead(unit)

	if dead ~= self.spotlightsDead then
		self.spotlightsDead = dead

		self:UpdateHealthColor()
		self:UpdateRangeAlpha()
	end

	self:UpdateHealthText()
end

--- Health colour, in priority order: a disconnected or dead unit is grey regardless of the setting,
--- otherwise the static colour when class colour is off, otherwise the class colour.
---
--- `UnitClass`'s second return carries no secret annotation -- only the localised first one does -- so
--- indexing `RAID_CLASS_COLORS` with it is legal. `UnitIsConnected` and `UnitIsDead` are documented as
--- never secret, so both branches are safe.
---
--- The background follows the bar in every case except static, where it is its own setting.
function SpotlightsUnitFrameMixin:UpdateHealthColor()
	local unit = self.displayedUnit

	if not unit then
		return
	end

	local appearance = Appearance()
	local r, g, b, a
	local bgR, bgG, bgB, bgA

	if not UnitIsConnected(unit) or UnitIsDead(unit) then
		r, g, b, a = DISCONNECTED_COLOR.r, DISCONNECTED_COLOR.g, DISCONNECTED_COLOR.b, 1
		bgR, bgG, bgB, bgA = r * BACKGROUND_MULTIPLIER, g * BACKGROUND_MULTIPLIER, b * BACKGROUND_MULTIPLIER, 1
	elseif appearance and not appearance.healthUseClassColor then
		r, g, b, a = appearance.healthColorR, appearance.healthColorG, appearance.healthColorB, appearance.healthColorA
		bgR, bgG, bgB, bgA = appearance.healthBgColorR, appearance.healthBgColorG, appearance.healthBgColorB,
			appearance.healthBgColorA
	else
		local _, classFilename = UnitClass(unit)
		local color = classFilename and RAID_CLASS_COLORS[classFilename]

		if not color then
			-- The class arrives with the rest of the unit's data, so the next health event asks again.
			self.spotlightsDead = nil

			return
		end

		r, g, b, a = color.r, color.g, color.b, 1
		bgR, bgG, bgB, bgA = r * BACKGROUND_MULTIPLIER, g * BACKGROUND_MULTIPLIER, b * BACKGROUND_MULTIPLIER, 1
	end

	self.healthBar:SetStatusBarColor(r, g, b, a)

	-- `raidframe-hp-bg-white` is a white texture meant to be tinted, and this is the only thing that
	-- tints it. Without this the frame reads as an empty white box.
	self.background:SetVertexColor(bgR, bgG, bgB, bgA)
end

--- The text a spotlight draws for a unit: its NorthernSkyRaidTools nickname while the setting is on and
--- that addon is loaded, else the character name.
---
--- `NSAPI` is read per call rather than captured, since the addon can be gone by the next session, and it
--- answers for the whole gate: with no nickname on file, with NSRT's own nickname toggle off, or with its
--- per-addon opt-in for us unticked, `GetName` returns the character name. It is secret-safe too, bailing
--- out to its argument rather than reading one.
---@param unit string
---@return string
local function DisplayName(unit)
	local appearance = Appearance()

	if appearance and appearance.nicknamesEnabled and NSAPI then
		return NSAPI:GetName(unit, "Spotlights")
	end

	-- `UnitName` rather than `GetUnitName`: the realm suffix costs width the frame does not have, and every
	-- spotlight is a group member whose bare name is unambiguous in practice. Parenthesised because it
	-- also returns the realm, and this answers with one name however it was reached.
	return (UnitName(unit))
end

--- The name may arrive secret, which is harmless here -- `SetText` accepts it and nothing reads it back.
--- **Never route a name through this into `Private.Roster`**, which needs real strings to key on.
function SpotlightsUnitFrameMixin:UpdateName()
	local unit = self.displayedUnit

	if not unit then
		return
	end

	self.name:SetText(DisplayName(unit))
end

--- Nicknames arrive over comms, and both the toggle they hang on and NSRT's own are elsewhere entirely, so
--- nothing this addon watches says a drawn name has gone stale. The payload is ignored: every frame
--- re-derives its own name, as the other fan-outs here do.
local function RefreshNames()
	Private.SlotHeader.ForEachChild(function(child)
		child:UpdateName()
	end)
end

--- At login rather than at load: `## OptionalDeps` orders NSRT ahead of us where it is installed, but the
--- feature has to survive it not being.
Private.Events.RegisterEvent("PLAYER_LOGIN", function()
	if not NSAPI or not NSAPI.RegisterCallback then
		return
	end

	NSAPI.RegisterCallback("Spotlights", "NSRT_NICKNAME_UPDATED", RefreshNames)

	-- Fired by NSRT's options pane when its per-addon opt-in for us is ticked, which changes every answer
	-- `GetName` gives without touching a nickname.
	NSAPI.RegisterCallback("Spotlights", "SPOTLIGHTS_NICKNAME_TOGGLE", RefreshNames)
end)

local function HealthTextLayout(fontString, appearance)
	fontString:SetFont(Private.Media.Font(appearance.healthTextFont), appearance.healthTextFontSize, "OUTLINE")
	fontString:ClearAllPoints()
	fontString:SetPoint(
		appearance.healthTextPoint,
		fontString:GetParent(),
		appearance.healthTextPoint,
		appearance.healthTextX,
		appearance.healthTextY
	)
	fontString:SetJustifyH(JustifyForPoint(appearance.healthTextPoint))
end

--- A text's class colour while its setting asks for one and the unit has one to give, else the static
--- colour.
---@param unit string?
---@param useClassColor boolean
---@param r number
---@param g number
---@param b number
---@param a number
---@return number r, number g, number b, number a
local function TextColor(unit, useClassColor, r, g, b, a)
	if useClassColor and unit then
		local _, classFilename = UnitClass(unit)
		local color = classFilename and RAID_CLASS_COLORS[classFilename]

		if color then
			return color.r, color.g, color.b, 1
		end
	end

	return r, g, b, a
end

function SpotlightsUnitFrameMixin:UpdateHealthTextColor()
	local appearance = Appearance()

	if not appearance then
		return
	end

	self.healthText:SetVertexColor(TextColor(self.displayedUnit, appearance.healthTextUseClassColor,
		appearance.healthTextColorR, appearance.healthTextColorG, appearance.healthTextColorB,
		appearance.healthTextColorA))
end

--- Everything about the health text except the text, which follows every health event while this follows
--- only a settings write.
function SpotlightsUnitFrameMixin:UpdateHealthTextStyle()
	local appearance = Appearance()

	if not appearance then
		return
	end

	HealthTextLayout(self.healthText, appearance)

	self.healthText:SetShown(appearance.healthTextEnabled)
	self:UpdateHealthTextColor()
end

function SpotlightsUnitFrameMixin:UpdateHealthText()
	local unit = self.displayedUnit
	local appearance = Appearance()

	if not unit or not appearance or not appearance.healthTextEnabled then
		return
	end

	if appearance.healthTextFormat == "percent" then
		self.healthText:SetFormattedText("%g%%", UnitHealthPercent(unit, true, healthPercentCurve))
	elseif appearance.healthTextFormat == "absValueAbbreviated" then
		self.healthText:SetText(AbbreviateNumbers(UnitHealth(unit)))
	else
		self.healthText:SetFormattedText("%d", UnitHealth(unit))
	end
end

--- The name's font, size, placement and colour -- everything about it except the text, which follows
--- `UNIT_NAME_UPDATE` while the styling follows only a settings write.
---
--- Layout is shared with the preview through `Private.NameStyle`; only the colour is decided here.
function SpotlightsUnitFrameMixin:UpdateNameStyle()
	local appearance = Appearance()

	if not appearance then
		return
	end

	Private.NameStyle.ApplyLayout(self.name, appearance)

	-- After `ApplyLayout`, which decides visibility from `nameEnabled` alone. Hover-only is the term it
	-- cannot know about.
	self:UpdateNameVisibility()
	self:UpdateNameColor()
end

--- A child with no unit keeps the static colour rather than guessing a class one. The name is not greyed
--- on disconnect: the health bar already says that, and grey on grey reads worse.
function SpotlightsUnitFrameMixin:UpdateNameColor()
	local appearance = Appearance()

	if not appearance then
		return
	end

	-- `SetVertexColor` rather than `SetTextColor`, matching Blizzard's own name updater: it colours a
	-- FontString whose Text aspect may be secret, and the vertex colour is not that aspect.
	self.name:SetVertexColor(TextColor(self.displayedUnit, appearance.nameUseClassColor, appearance.nameColorR,
		appearance.nameColorG, appearance.nameColorB, appearance.nameColorA))
end

--- Whether the name is drawn right now: the two toggles, and -- while hover-only is on -- whether the
--- cursor is over this spotlight.
---
--- **Nothing here is derived from the unit.** The name *text* may arrive secret, but the two settings
--- and the mouse state are ours, so `SetShown` on the FontString is legal and is what to use; reaching
--- for an alpha trick would make its Alpha aspect secret for nothing.
---
--- Not a protected call: a FontString is a region, not a frame, and hiding one on a secure button is
--- what Blizzard's own name updater does.
function SpotlightsUnitFrameMixin:UpdateNameVisibility()
	local appearance = Appearance()

	if not appearance then
		return
	end

	self.name:SetShown(appearance.nameEnabled
		and (not appearance.nameHoverOnly or self.spotlightsHovered == true))
end

--- The outline shown while this unit is the player's target.
---
--- `SetAlphaFromBoolean` rather than `SetShown`: `UnitIsUnit(unit, "target")` may answer with a secret
--- depending on content type, which `SetShown` rejects outright.
function SpotlightsUnitFrameMixin:UpdateSelectionHighlight()
	local unit = self.displayedUnit

	if not unit then
		return
	end

	self.selectionHighlight:SetAlphaFromBoolean(UnitIsUnit(unit, "target"), 1, 0)
end

--- The absorb overlay.
---
--- `UnitGetTotalAbsorbs` is always secret but never needs arithmetic: on the same 0..maxHealth scale as
--- health, the secret goes straight into `SetValue`. That is why the incoming-heal overlay is out and
--- this is in -- prediction needs derived widths, and a width is a number you must compute.
---
--- A hidden bar is left stale, which `UpdateTexture` makes good when it shows it.
function SpotlightsUnitFrameMixin:UpdateAbsorb()
	local unit = self.displayedUnit
	local absorbBar = self.spotlightsAbsorbBar
	local appearance = Appearance()

	if not unit or not absorbBar or not appearance or not appearance.showAbsorb then
		return
	end

	absorbBar:SetValue(UnitGetTotalAbsorbs(unit))
end

--- Temporary maximum-health loss: the slice of the bar the unit cannot currently heal into.
---
--- Reimplemented from `TempMaxHealthLossMixin` (`Shared/UnitFrame.lua:25-53`), which also drives a
--- divider texture only the player frame declares.
---
--- `GetUnitTotalModifiedMaxHealthPercent` carries no secret annotation, which makes the arithmetic
--- legal. **Never** substitute `UNIT_MAX_HEALTH_MODIFIERS_CHANGED`'s arg2 -- that event is
--- SecretPayloads and `math.saturate` would be comparing a secret.
---
--- Restoring the anchor when the CVar is off matters: the health bar keeps whatever edge the last update
--- gave it, so disabling the feature mid-session would otherwise leave a permanently short bar. That is
--- also why the callback below redraws rather than only updating the cache.
---
--- A frame with no unit is anchored at zero loss rather than skipped, since this is also what moves the
--- bar in to meet the border, and a preview or a released child wears one too.
---
--- The anchors are left alone while the loss stands, as it does for nearly every event that asks.
--- `UpdateBorder` clears the remembered loss, being what owns everything else they are derived from.
function SpotlightsUnitFrameMixin:UpdateTempMaxHealthLoss()
	local unit = self.displayedUnit
	local lost = 0

	if unit and showTempMaxHealthLoss then
		-- Loss only, never gain, which is also why a negative clamps away to nothing.
		lost = math.saturate(GetUnitTotalModifiedMaxHealthPercent(unit))
	end

	if lost == self.spotlightsLost then
		return
	end

	self.spotlightsLost = lost

	local borderSize = SolidBorderSize()

	-- Rounded here rather than by the template's flag, which rounds an offset under half a pixel to nothing
	-- while the border's edges keep one. Resolved against the effective scale at the call, so re-run
	-- whenever that scale changes -- see `Container.ApplyDisplay`.
	local inset = PixelUtil.GetNearestPixelSize(math.max(HEALTH_BAR_INSET, borderSize), self:GetEffectiveScale(),
		BorderMinPixels(borderSize))

	-- Measured off the frame rather than the health bar, whose width is the very thing this is about
	-- to change -- reading it back would compound the inset on every update.
	local fullWidth = self:GetWidth() - (inset * 2)

	-- Both corners, though only the second carries the loss: the inset follows the border and its
	-- `minPixels`, and the template's anchors know neither, so a bar with one corner from each wears a
	-- border thicker on one side.
	self.healthBar:SetPoint("TOPLEFT", self, "TOPLEFT", inset, -inset)
	self.healthBar:SetPoint("BOTTOMRIGHT", self, "BOTTOMRIGHT", -inset - (fullWidth * lost), inset)

	-- The same rectangle, from the same inset. Only this bar's right edge is ever visible, but it is the
	-- edge the loss reveals, and one left on the template's anchors changes the frame's border thickness
	-- the moment a loss lands.
	self.tempMaxHealthLoss:SetPoint("TOPLEFT", self, "TOPLEFT", inset, -inset)
	self.tempMaxHealthLoss:SetPoint("BOTTOMRIGHT", self, "BOTTOMRIGHT", -inset, inset)

	self.tempMaxHealthLoss:SetValue(lost)
	self.tempMaxHealthLoss:SetShown(lost > 0)
end

--- The frame's whole-frame fade: dead first, then out of range. Both write `self`'s alpha, so they
--- cannot be independent setters -- the last to run would win. Dead takes precedence.
---
--- `UnitIsDead` is documented as never secret, unlike range, so it can gate which fade runs. Both
--- branches write through `SetAlphaFromBoolean`: range makes this frame's Alpha aspect secret, and the
--- two must not disagree about whether it is secret from one call to the next. **Never read
--- `GetAlpha()` on a spotlight.**
function SpotlightsUnitFrameMixin:UpdateRangeAlpha()
	local unit = self.displayedUnit

	if not unit then
		return
	end

	local appearance = Appearance()

	if not appearance then
		return
	end

	-- A plain boolean, so it can gate which fade applies. `deadAlpha` in both slots so a dead unit
	-- reads the same whether or not it is also in range.
	if UnitIsDead(unit) then
		self:SetAlphaFromBoolean(false, appearance.frameAlpha, appearance.frameAlpha * appearance.deadAlpha)
		return
	end

	self:SetAlphaFromBoolean(IsInRange(unit), appearance.frameAlpha, appearance.frameAlpha * appearance.outOfRangeAlpha)
end

--- Bar art and the absorb overlay's visibility. Not per-unit, so safe on a child with nothing
--- assigned.
---
--- The texture goes on the health fill *and* the background, so a chosen texture reads as one bar
--- rather than a fill floating over Blizzard's art.
---
--- `SetStatusBarTexture` and `SetTexture` both reset the region's vertex colour to white, so this
--- ends in UpdateHealthColor -- otherwise changing texture silently turns every spotlight white
--- until the next health event.
function SpotlightsUnitFrameMixin:UpdateTexture()
	local appearance = Appearance()

	if not appearance then
		return
	end

	local path = Private.Media.StatusBar(appearance.barTexture)

	self.healthBar:SetStatusBarTexture(path)
	self.background:SetTexture(path)

	if self.spotlightsAbsorbBar then
		self.spotlightsAbsorbBar:SetShown(appearance.showAbsorb)
		self:UpdateAbsorb()
	end

	self:UpdateHealthColor()
end

--- The border's edges, and the bar and background moved in to meet them. Not per-unit, like
--- `UpdateTexture`, so safe on a child with nothing assigned and on a preview.
---
--- The background moves in with the bar rather than staying under the edges, where a translucent border
--- would blend with it instead of showing what is behind the frame. With no border it stays full-frame:
--- the strip it shows around the bar is the edge a spotlight has always had.
---
--- Edge thickness and the insets go through the same snap with the same `minPixels`, so they resolve to
--- the same pixel count and no sliver opens between border and bar.
---
--- A LibSharedMedia style is a backdrop over the frame instead, and moves nothing: see the template.
function SpotlightsUnitFrameMixin:UpdateBorder()
	local appearance = Appearance()
	local style = appearance and appearance.borderStyle or Private.Enum.BorderStyleNone

	-- An unregistered key fetches LibSharedMedia's default, which is `None`'s empty path, and `SetBackdrop`
	-- errors on a backdrop with neither a background nor an edge.
	local edgeFile = style ~= Private.Enum.BorderStyleSolid and Private.Media.Border(style) or ""

	if appearance and edgeFile ~= "" then
		local backdrop = self.borderBackdrop

		backdrop:SetBackdrop({ edgeFile = edgeFile, edgeSize = appearance.borderEdgeSize })
		backdrop:SetBackdropBorderColor(appearance.borderColorR, appearance.borderColorG,
			appearance.borderColorB, appearance.borderColorA)

		-- Above the absorb overlay, which sits one over the health bar's level.
		backdrop:SetFrameLevel(self:GetFrameLevel() + 2)
		backdrop:Show()
	else
		self.borderBackdrop:Hide()
	end

	local size = SolidBorderSize()
	local shown = size > 0
	local edge = PixelUtil.GetNearestPixelSize(size, self:GetEffectiveScale(), BorderMinPixels(size))

	self.borderTop:SetShown(shown)
	self.borderBottom:SetShown(shown)
	self.borderLeft:SetShown(shown)
	self.borderRight:SetShown(shown)

	if shown and appearance then
		local r, g, b, a = appearance.borderColorR, appearance.borderColorG, appearance.borderColorB,
			appearance.borderColorA

		self.borderTop:SetHeight(edge)
		self.borderBottom:SetHeight(edge)
		self.borderLeft:SetWidth(edge)
		self.borderRight:SetWidth(edge)

		self.borderTop:SetColorTexture(r, g, b, a)
		self.borderBottom:SetColorTexture(r, g, b, a)
		self.borderLeft:SetColorTexture(r, g, b, a)
		self.borderRight:SetColorTexture(r, g, b, a)
	end

	self.background:ClearAllPoints()
	self.background:SetPoint("TOPLEFT", self, "TOPLEFT", edge, -edge)
	self.background:SetPoint("BOTTOMRIGHT", self, "BOTTOMRIGHT", -edge, edge)

	self.spotlightsLost = nil
	self:UpdateTempMaxHealthLoss()
end

--- Everything a freshly assigned unit needs. Not what only a settings write changes: fonts, anchors and
--- textures are on the child from `SlotHeader.InitChild` onwards.
function SpotlightsUnitFrameMixin:UpdateAll()
	local unit = self.displayedUnit

	if not unit then
		return
	end

	local guid = UnitGUID(unit)

	-- Never stored secret: `RefreshOccupant` compares it.
	self.spotlightsGuid = not issecretvalue(guid) and guid or nil

	-- Forgotten first, so `UpdateHealth` brings the colour and the fade along.
	self.spotlightsDead = nil

	self:UpdateMaxHealth()
	self:UpdateHealth()
	self:UpdateAbsorb()
	self:UpdateTempMaxHealthLoss()
	self:UpdateName()
	self:UpdateNameColor()
	self:UpdateHealthTextColor()
	self:UpdateSelectionHighlight()
end

--- Catches the person behind a token changing while the token does not. A header scans nothing while the
--- container hides it, so the `raid5` it still holds can be a different player by the time it is shown, and
--- `OnUnitAttributeChanged` sees the same token written again.
---
--- An identity we may not read counts as changed, and a token naming nobody waits for someone to arrive.
---@param force boolean
function SpotlightsUnitFrameMixin:RefreshOccupant(force)
	local unit = self.displayedUnit

	if not unit then
		return
	end

	local guid = UnitGUID(unit)
	local secret = issecretvalue(guid)

	if not secret and not guid then
		self.spotlightsGuid = nil

		return
	end

	if force or secret or guid ~= self.spotlightsGuid then
		self:UpdateAll()

		Private.Auras.Rescan(self)
	end

	Private.Auras.UpdateAssistability(self)
end

--- One entry per whitelisted event, and no default case.
---@type table<string, fun(frame: SpotlightsUnitFrame)>
local EVENT_HANDLERS = {
	UNIT_HEALTH = function(frame)
		frame:UpdateHealth()
	end,

	UNIT_MAXHEALTH = function(frame)
		frame:UpdateMaxHealth()
		frame:UpdateHealth()
		frame:UpdateAbsorb()
		frame:UpdateTempMaxHealthLoss()
	end,

	UNIT_CONNECTION = function(frame)
		frame:UpdateMaxHealth()
		frame:UpdateHealth()
		frame:UpdateAbsorb()
		frame:UpdateHealthColor()
		frame:UpdateRangeAlpha()
	end,

	-- The unit's class can arrive with its name, so everything drawn in a class colour follows too -- as
	-- `CompactUnitFrame_OnEvent` has it.
	UNIT_NAME_UPDATE = function(frame)
		frame:UpdateName()
		frame:UpdateNameColor()
		frame:UpdateHealthColor()
		frame:UpdateHealthTextColor()
	end,

	UNIT_ABSORB_AMOUNT_CHANGED = function(frame)
		frame:UpdateAbsorb()
	end,

	UNIT_MAX_HEALTH_MODIFIERS_CHANGED = function(frame)
		frame:UpdateTempMaxHealthLoss()
	end,

	-- SecretPayloads, used purely as a trigger: the payload is never read, and the answer is
	-- re-derived through IsInRange so the non-secret sources still get their chance.
	UNIT_IN_RANGE_UPDATE = function(frame)
		frame:UpdateRangeAlpha()
	end,

	UNIT_PHASE = function(frame)
		frame:UpdateRangeAlpha()
	end,

	PLAYER_TARGET_CHANGED = function(frame)
		frame:UpdateSelectionHighlight()
	end,

	UNIT_FACTION = function(frame)
		Private.Auras.UpdateAssistability(frame)
	end,

	UNIT_FLAGS = function(frame)
		Private.Auras.UpdateAssistability(frame)
	end,

	PLAYER_FLAGS_CHANGED = function(frame)
		Private.Auras.UpdateAssistability(frame)
	end,
}

---@param event string
function SpotlightsUnitFrameMixin:OnEvent(event)
	if not self.displayedUnit then
		return
	end

	local handler = EVENT_HANDLERS[event]

	if handler then
		handler(self)
	end
end

--- `UnitFrame_OnEnter` behind a unit check, and the template's OnEnter rather than Blizzard's own.
---
--- `UnitFrame_UpdateTooltip` hands `self.unit` to `GameTooltip:SetUnit` unconditionally, and
--- `C_TooltipInfo.GetUnit` declares that argument non-nilable, so hovering a frame whose mirror has not
--- run throws. Two frames reach that state: a `Private.Preview` stand-in, whose unit is nil for good, and
--- a header child the container's state driver showed before `SlotHeader.EnsureChild` could initialise it.
---
--- Hooks on this script still fire -- `SlotHeader.InitChild` wires the name's hover state to one.
function SpotlightsUnitFrameMixin:OnEnter()
	if not self.unit then
		return
	end

	UnitFrame_OnEnter(self)
end

--- Registers the one event that is not unit-filtered. Called once at child setup; the mirror handles
--- the unit-filtered set, which has to be re-registered per unit.
function SpotlightsUnitFrameMixin:RegisterGlobalEvents()
	self:RegisterEvent("PLAYER_TARGET_CHANGED")
end

--- Creates the bar `UpdateAbsorb` drives, once per child from `InitChild`. The one region the template
--- cannot declare, because it reads the health bar's orientation and fill direction at construction.
---
--- A StatusBar rather than the sized textures Blizzard's absorb overlay uses: those are positioned by
--- arithmetic on the absorb amount, which a secret value cannot be subjected to. This inherits the
--- health bar's scale and geometry, so `UpdateAbsorb` needs no maths.
function SpotlightsUnitFrameMixin:CreateAbsorbBar()
	if self.spotlightsAbsorbBar then
		return
	end

	local healthBar = self.healthBar
	local absorbBar = CreateFrame("StatusBar", nil, healthBar)
	absorbBar:SetRoundLayoutToNearestPixel(true)

	absorbBar:SetAllPoints(healthBar)
	absorbBar:SetFrameLevel(healthBar:GetFrameLevel() + 1)

	-- Read off the health bar rather than assumed, so the two cannot drift if the health bar's
	-- orientation ever becomes a setting.
	absorbBar:SetOrientation(healthBar:GetOrientation())
	absorbBar:SetReverseFill(healthBar:GetReverseFill())

	-- A texture has to exist before `SetTextureWithAddressModeOptions` can point it at the atlas. Same
	-- call Blizzard makes for its own absorb fill, so it tiles the way the native shield does.
	absorbBar:SetStatusBarTexture("Interface\\Buttons\\WHITE8X8")

	SetTextureWithAddressModeOptions(
		absorbBar:GetStatusBarTexture(),
		"raidframe-shield-fill",
		TextureKitConstants.IgnoreAtlasSize,
		TextureKitConstants.AddressModeWrap,
		TextureKitConstants.AddressModeWrap
	)

	absorbBar:SetStatusBarColor(1, 1, 1, ABSORB_ALPHA)

	self.spotlightsAbsorbBar = absorbBar
end

--- Mirrors the header's secure `unit` assignment into plain Lua fields. Read rather than written,
--- always: writing it back ourselves would taint a value Blizzard set cleanly, and is combat-blocked.
---
--- The early-out is load-bearing -- `configureChildren` writes `SetAttribute("unit", ...)`
--- unconditionally with no compare-before-write, so every displayed child is rewritten on every header
--- update even when nothing changed.
---@param value string? the new unit token, or nil when the child is released
function SpotlightsUnitFrameMixin:OnUnitAttributeChanged(value)
	-- Comparing the two is safe without an `issecretvalue` guard: `SetAttribute` is AllowedWhenUntainted,
	-- so a secret can never become a frame attribute in the first place.
	local changed = value ~= self.unit

	if not changed then
		return
	end

	self.unit = value
	self.displayedUnit = value

	-- Above the nil branch so it is told about a released unit too, and the aura container is not
	-- left watching someone who has left the group.
	Private.Auras.OnUnitChanged(self, value)

	if value == nil then
		for i = 1, #UNIT_EVENTS do
			self:UnregisterEvent(UNIT_EVENTS[i])
		end

		self:UnregisterEvent("PLAYER_FLAGS_CHANGED")

		return
	end

	for i = 1, #UNIT_EVENTS do
		self:RegisterUnitEvent(UNIT_EVENTS[i], value)
	end

	-- The player as well, being the other side of `UnitCanAssist`.
	self:RegisterUnitEvent("PLAYER_FLAGS_CHANGED", value, "player")

	self:UpdateAll()
end

--- Whether the next occupant pass takes every unit as changed. Set by a loading screen, across which units
--- can have moved on without an event reaching us.
local refreshAll = false

--- No combat guard: the roster changes mid-fight too, and nothing here is a protected call.
local function RefreshOccupants()
	local force = refreshAll

	refreshAll = false

	Private.SlotHeader.ForEachChild(function(child)
		child:RefreshOccupant(force)
	end)
end

Private.Events.RegisterHandler(Private.Enum.DeferralKey.Occupants, RefreshOccupants)

-- Requested rather than run inline, for `Init.lua`'s taint reason and because the headers hear the same
-- event and may not have reassigned their units yet.
Private.Events.RegisterEvent("GROUP_ROSTER_UPDATE", function()
	Private.Events.Request(Private.Enum.DeferralKey.Occupants)
end)

Private.Events.RegisterEvent("PLAYER_ENTERING_WORLD", function()
	refreshAll = true

	Private.Events.Request(Private.Enum.DeferralKey.Occupants)
end)

CVarCallbackRegistry:RegisterCallback(TEMP_MAX_HEALTH_LOSS_CVAR, function(_, value)
	-- Blizzard's own conversion (`CvarUtil.lua:160-163`), not `not not value`: CVAR_UPDATE carries
	-- the value as a *string*, so "0" is the disabled case and is truthy in Lua.
	showTempMaxHealthLoss = value ~= nil and value ~= "0"

	Private.SlotHeader.ForEachChild(function(child)
		child:UpdateTempMaxHealthLoss()
	end)
end)
