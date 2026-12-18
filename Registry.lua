---@type string, Spotlights
local _, Private = ...

---@class SpotlightsRegistry
Private.Registry = {}

local DeferralKey = Private.Enum.DeferralKey

---@return SpotlightsSlot[]?
local function Slots()
	return Private.DB and Private.DB.slots
end

--- The configured slots. Read-only by convention: every mutation goes through the four
--- entry points below, which also schedule the apply.
---@return SpotlightsSlot[]
function Private.Registry.GetSlots()
	return Slots() or {}
end

--- GUID only, unlike the internal `FindOccupant`, which also matches on name so an offline-configured
--- slot still counts as taken. This answers the narrower "is this player already in the grid".
---@param guid string?
---@return integer? index
function Private.Registry.SlotOf(guid)
	local slots = Slots()

	if not slots or not guid then
		return nil
	end

	for i = 1, #slots do
		if slots[i].guid == guid then
			return i
		end
	end

	return nil
end

--- A kind rather than a boolean because one set of slots serves both party and raid, and the two are
--- different lists in practice -- so converting between them is a leave as much as disbanding is.
---@return "none"|"party"|"raid"
local function GroupKind()
	if IsInRaid() then
		return "raid"
	end

	if IsInGroup() then
		return "party"
	end

	return "none"
end

--- Checked on both keys because either can be the only one we have: an offline-assigned slot has a name
--- and no GUID, and two headers with the same `nameList` would silently show the same person twice.
---@param guid string?
---@param name string?
---@return integer? index
local function FindOccupant(guid, name)
	local slots = Slots()

	if not slots then
		return nil
	end

	for i = 1, #slots do
		local slot = slots[i]

		if slot.kind == "player" then
			if guid and slot.guid == guid then
				return i
			end

			if name and slot.name == name then
				return i
			end
		end
	end

	return nil
end

--- Resolves the name when the slot carries no GUID, because `SelfHeal` fills those in a deferral later
--- than the callers here run: a slot configured while its player was away would otherwise read as
--- roleless for one more event after they turned up.
---@param slot SpotlightsSlot
---@return string? role
local function SlotRole(slot)
	if slot.kind ~= "player" then
		return nil
	end

	local guid = slot.guid or (slot.name and Private.Roster.GetGuid(slot.name))

	return guid and Private.Roster.GetRole(guid) or nil
end

--- Takes every slot whose player is playing a role the user set to be removed back out of the grid.
---
--- **Backwards**, because a removal shifts the rest up: forwards would skip the slot after each one.
---
--- Only a slot that resolves to a role is a candidate. `GetRole` answers nil for a player not in the
--- group, one who has not picked a role, and one whose identity is secret -- and an absent raider's slot
--- is what the grid exists to hold open, so an absence of information never removes anything.
---
--- Silent, unlike the leave-the-group clear: this runs on every roster event and takes out exactly what
--- the setting names, so a line per healer joining would be chat spam.
---@return boolean removed
local function AutoRemoveRoles()
	local slots = Slots()
	local layout = Private.Layout.GetConfig()
	local roles = layout and layout.autoRemoveRoles

	if not slots or not roles or not (roles.TANK or roles.HEALER or roles.DAMAGER) then
		return false
	end

	local removed = false

	for i = #slots, 1, -1 do
		local role = SlotRole(slots[i])

		if role and roles[role] then
			table.remove(slots, i)

			removed = true
		end
	end

	return removed
end

--- Who the auto-add sweep has already offered, so a member taken back out by hand stays out.
---
--- **Not persisted**: a reload re-offers everyone, which beats a saved variable growing GUIDs that mean
--- nothing a minute later.
---@type table<string, boolean>
local autoAdded = {}

--- Slot order for auto-added members. Healer last, unlike the default raid frames' role sort: the setting is
--- for focusing the tank and damage dealers, and a ticked healer is the least of that. Unlisted ranks 2.
---@type table<string, integer>
local autoAddRank = { TANK = 1, HEALER = 3 }

--- Appends every party member playing a selected role who is not in the grid, once each.
---
--- **On arrival, not on every pass**, which is the whole difference from `AutoRemoveRoles`: a removal sweep
--- that keeps removing leaves the Remove button meaningful, while an addition sweep that keeps adding makes
--- it a button that undoes itself. So `autoAdded` records who has been offered, and someone taken back out
--- by hand is not offered again.
---
--- Party only. A raid's worth of any role is fifteen to twenty people, which is not a grid anyone wants
--- built for them, and presets exist for raids. The player is never added because the party scan walks
--- `GetNumSubgroupMembers`, which excludes index 0.
---
--- A member with no role assigned is never added, on `AutoRemoveRoles`' grounds: absent information is not
--- evidence. In a party formed by invite this setting therefore does nothing until someone runs a role
--- check, which fires `PLAYER_ROLES_ASSIGNED` and is taken below.
---
--- Appends directly rather than going through `AssignByGuid`, which applies once per member: filling a
--- party would otherwise schedule four deferral passes and four geometry requests instead of the one
--- `Apply` runs around this.
---@return boolean added
local function AutoAddPartyRoles()
	local slots = Slots()
	local layout = Private.Layout.GetConfig()
	local roles = layout and layout.autoAddPartyRoles

	-- Decided once here rather than inside the loop below, which only needs to know the member's own role.
	local on = roles ~= nil and (roles.TANK or roles.HEALER or roles.DAMAGER)

	if not slots or not layout or not roles or not on or GroupKind() ~= "party" then
		return false
	end

	local roster = Private.Roster.List()

	---@type table<string, boolean>
	local present = {}

	for i = 1, #roster do
		present[roster[i].guid] = true
	end

	-- Pruned against the current group, so someone who leaves and rejoins is offered again. `pairs` is legal
	-- because every GUID in here came from the roster, which drops the secret ones.
	for guid in pairs(autoAdded) do
		if not present[guid] then
			autoAdded[guid] = nil
		end
	end

	local removedRoles = layout.autoRemoveRoles
	local blankOffline = layout.offlineBlankDelay ~= Private.Enum.OfflineBlankNever
	local added = false

	for i = 1, #roster do
		local member = roster[i]
		local role = Private.Roster.GetRole(member.guid)

		if not autoAdded[member.guid] and role and roles[role] then
			-- Skipped outright when the role is also set to be auto-removed, or when the blank sweep is armed
			-- and they are already offline, rather than added and swept back out: either pairing would churn
			-- the slot list on every roster event.
			if
				not (removedRoles and removedRoles[role])
				and not (blankOffline and Private.Offline.SecondsOffline(member.guid))
				and not FindOccupant(member.guid, member.name)
			then
				-- Flagged on the slot as well as in `autoAdded`, which cannot say who to take back out on leave: it
				-- also holds guids `BlankOffline` marked, is pruned per departing member, and is lost on reload.
				slots[#slots + 1] = { kind = "player", guid = member.guid, name = member.name, autoAdded = true }
				autoAdded[member.guid] = true

				added = true
			end
		end
	end

	-- Across every flagged slot rather than this batch, so a tank joining after the damage dealers still lands
	-- first. The flagged slots trade places among their own indices; nothing unflagged moves.
	if added and (roles.TANK or roles.HEALER) then
		---@type integer[]
		local indices = {}

		---@type { slot: SpotlightsSlot, rank: integer, index: integer }[]
		local entries = {}

		for i = 1, #slots do
			local slot = slots[i]

			if slot.autoAdded and slot.kind == "player" then
				indices[#indices + 1] = i
				entries[#entries + 1] = { slot = slot, rank = autoAddRank[SlotRole(slot)] or 2, index = i }
			end
		end

		-- The index breaks ties because `table.sort` is unstable, and it is what keeps damage dealers in order.
		table.sort(entries, function(a, b)
			if a.rank ~= b.rank then
				return a.rank < b.rank
			end

			return a.index < b.index
		end)

		for i = 1, #indices do
			slots[indices[i]] = entries[i].slot
		end
	end

	return added
end

--- Who the favourites sweep has already offered, on `autoAdded`'s grounds and not persisted for its reasons.
---
--- **A second set rather than a shared one.** `EnforceAutoAddPartyRoles` wipes `autoAdded` when the
--- selection is emptied, which must not re-offer every favourite the user has taken back out.
---@type table<string, boolean>
local favoritesHandled = {}

--- Appends every starred player in the group who is not in the grid, once each.
---
--- **Party and raid alike.** The count argument that keeps `AutoAddPartyRoles` out of raids does not
--- apply to a named person, and solo the roster is empty.
---
--- Two filters gate the add, and they are not symmetrical. `autoRemoveRoles` is a veto for
--- `AutoAddPartyRoles`' reason -- adding and sweeping back out would churn the slot list on every roster
--- event. `unrosteredRoles` gates too, so a favourite the Unrostered pane does not offer is not quietly
--- added behind it; this is the one path that reads that filter as more than a display filter.
---
--- **A nil role blocks neither**, matching `Roster.Offers`: role is a veto here rather than the selection
--- criterion it is for `AutoAddPartyRoles`, so absent information excludes nobody.
---
--- Being offline is a third veto while the blank sweep is armed, on the churn grounds again, and it takes
--- effect before the handled mark -- which is why `BlankOffline` marks the guids it blanks.
---
--- Appends directly rather than through `AssignByGuid`, which applies once per member.
---@return boolean added
local function Favorites()
	local slots = Slots()
	local favorites = Private.DB and Private.DB.favorites
	local layout = Private.Layout.GetConfig()

	if not slots or not favorites or not layout or table.isempty(favorites) then
		return false
	end

	local roster = Private.Roster.List()

	---@type table<string, boolean>
	local present = {}

	for i = 1, #roster do
		present[roster[i].guid] = true
	end

	-- Pruned against the current group, so someone who leaves and rejoins is offered again.
	for guid in pairs(favoritesHandled) do
		if not present[guid] then
			favoritesHandled[guid] = nil
		end
	end

	local removedRoles = layout.autoRemoveRoles
	local blankOffline = layout.offlineBlankDelay ~= Private.Enum.OfflineBlankNever
	local added = false

	for i = 1, #roster do
		local member = roster[i]
		local guid = member.guid

		if favorites[guid] and not favoritesHandled[guid] then
			local role = Private.Roster.GetRole(guid)

			if
				Private.Roster.Offers(layout.unrosteredRoles, role)
				and not (role and removedRoles and removedRoles[role])
				and not (blankOffline and Private.Offline.SecondsOffline(guid))
			then
				-- Refreshed while we have the roster's own spelling, so a rename or a realm transfer since the
				-- star does not leave the slash command listing a name nobody answers to.
				favorites[guid] = member.name

				-- Marked whether or not we are the one who put them there, unlike `AutoAddPartyRoles`: a
				-- favourite already in the grid has had what the star asks for, so taking them out by hand
				-- has to stick, and a preset applied over them must not be re-polluted.
				favoritesHandled[guid] = true

				if not FindOccupant(guid, member.name) then
					slots[#slots + 1] = { kind = "player", guid = guid, name = member.name }

					added = true
				end
			end
		end
	end

	return added
end

--- Turns every slot whose player has been offline past the configured delay into a spacer.
---
--- **Blanked in place, not removed.** The cell holds its position and nothing after it moves: a grid that
--- reflows itself because someone's router died is worse than the dead cell it fixes. Which is why this
--- walks forwards, unlike `AutoRemoveRoles` -- nothing shifts.
---
--- The GUID falls back to a name lookup for `SlotRole`'s reason: a slot configured while its player was
--- away would otherwise read as never-offline for one more event after they turn up.
---
--- Announced on `ClearOnLeave`'s grounds, and coalesced into one line -- every name expires on the same
--- tick, so a raid-wide disconnect would otherwise be a line each.
---@return boolean blanked
local function BlankOffline()
	local slots = Slots()
	local layout = Private.Layout.GetConfig()
	local delay = layout and layout.offlineBlankDelay

	if not slots or not delay or delay == Private.Enum.OfflineBlankNever then
		return false
	end

	---@type string[]?
	local names

	for i = 1, #slots do
		local slot = slots[i]

		if slot.kind == "player" then
			local guid = slot.guid or (slot.name and Private.Roster.GetGuid(slot.name))

			if guid then
				local elapsed = Private.Offline.SecondsOffline(guid)

				if elapsed and elapsed >= delay then
					names = names or {}
					names[#names + 1] = slot.name or guid

					-- Keeps the flag, or an auto-added member who went offline leaves a stray spacer after the party.
					slots[i] = { kind = "blank", autoAdded = slot.autoAdded }

					-- Marked as already offered, or a reconnect appends them at the *end* of the grid: their
					-- slot is a spacer now, so `FindOccupant` no longer sees them and the offline veto has
					-- gone inert. Neither set can be assumed to hold them -- `AutoAddPartyRoles` marks only
					-- what it placed itself, `Favorites` vetoes on offline before it reaches its own mark,
					-- and neither survives a reload.
					autoAdded[guid] = true
					favoritesHandled[guid] = true
				end
			end
		end
	end

	if not names then
		return false
	end

	Private.Utils.Printf(Private.L.Registry.BlankedOffline, table.concat(names, ", "))

	return true
end

--- Runs the three role sweeps in one call, gated so none of them touches `slots` while inert. Removal
--- first, so it cannot interleave with either addition; favourites before the party sweep, so a named
--- person takes the lower slot.
---
--- Three separate locals rather than `or` between the calls: `or` short-circuits, and would skip whichever
--- sweep follows one that already reported a change.
---@return boolean changed
local function RunSweeps()
	if not Private.LoadCondition.IsActive() then
		return false
	end

	local removed = AutoRemoveRoles()
	local starred = Favorites()
	local added = AutoAddPartyRoles()

	return removed or starred or added
end

--- The grid geometry was last requested for. Tables by identity, which is what a profile import changes.
---@type SpotlightsLayoutConfig?, integer?
local laidOutConfig, laidOutCount

--- Schedules the model onto the headers. Both keys, always: `Build` creates or grows the pool, `Refresh`
--- applies the model to it, and `DeferralOrder` guarantees that sequence within one pass.
---
--- **No `InCombatLockdown` guard on the mutation itself.** The deferral queue carries keys and no
--- arguments, so a guard here could only drop the mutation rather than delay it. Mutating the model is a
--- plain table write and always legal; the guard belongs in `Build` and `Refresh`, where the restricted
--- calls are.
---
--- The cost of deferring is that the model and the frames can disagree for the length of a pull, which
--- is why the slash commands say so and `/spotlights list` reads the model.
local function Apply()
	RunSweeps()

	Private.Events.Request(DeferralKey.Build)
	Private.Events.Request(DeferralKey.Registry)

	local slots = Slots()
	local layout = Private.Layout.GetConfig()
	local count = slots and #slots

	-- Geometry follows registry in DeferralOrder, so a slot added here is anchored in the same pass
	-- it is created rather than on the next unrelated event.
	--
	-- Only for a grid of another size: who stands in which cell moves no cell, and this runs on every roster
	-- event. The previews are the exception, since each is drawn from its slot.
	if layout ~= laidOutConfig or count ~= laidOutCount then
		laidOutConfig, laidOutCount = layout, count

		Private.Layout.Request()
	else
		Private.Preview.Restyle()
		Private.AuraPreview.Restyle()
	end
end

local containerHooked = false

--- Grows the header pool to the configured slot count. Frame creation only: anchoring and sizing belong
--- to `Private.Layout`, and `nameList` is `Refresh`'s job.
---
--- Split from `Refresh` so the two defer independently: `DeferralOrder` runs build before registry, so
--- combat starting between them cannot leave a `nameList` written to a header that does not exist yet.
local function Build()
	if Private.Events.DeferIfInCombat(DeferralKey.Build) then
		return
	end

	local slots = Slots()

	if not slots then
		return
	end

	local container = Private.Container.Get()

	if not containerHooked then
		containerHooked = true

		-- A header created while the container is hidden has no child at all: `OnShow` runs
		-- `SecureGroupHeader_Update`, and a header inside a hidden container never fires it. The state
		-- driver shows the container *after* the roster event that triggered it, so roster events alone
		-- always run too early.
		--
		-- Safe in a way hooking a header would not be: the container is ours, plain and unprotected.
		container:HookScript("OnShow", Apply)
	end

	-- Seeded from the layout rather than left at the native default: `Build` runs before geometry, so
	-- without this every header is created at 72x36 and resized a step later.
	local layout = Private.Layout.GetConfig()
	local config = layout and Private.FrameConfig.Get(layout.frameWidth, layout.frameHeight)
		or Private.FrameConfig.Get()

	for i = 1, #slots do
		-- Re-checked inside the loop so a mid-pass combat start re-queues the whole pass rather than
		-- leaving it half applied.
		if Private.Events.DeferIfInCombat(DeferralKey.Build) then
			return
		end

		Private.SlotHeader.EnsureChild(
			Private.SlotHeader.Acquire(i, config.frameWidth, config.frameHeight)
		)
	end
end

--- Keeps a slot's stored name and GUID pointing at the same player. Both directions, because either half
--- can be missing: an offline-assigned slot has only a name, and a name can go stale through a rename or
--- realm transfer.
---
--- **Only a roster-sourced name is ever written back**, which `Private.Roster.GetName`'s second return
--- enforces: a cache-sourced name is reassembled from a bare name and a realm, which is exactly what
--- `SecureGroupHeaders` will not match.
---@param slot SpotlightsSlot
local function SelfHeal(slot)
	if slot.kind ~= "player" then
		return
	end

	if not slot.guid then
		if slot.name then
			slot.guid = Private.Roster.GetGuid(slot.name)
		end

		return
	end

	local name, fromRoster = Private.Roster.GetName(slot.guid)

	if fromRoster and name ~= slot.name then
		slot.name = name
	end
end

--- Which slot each grid cell is currently showing, rebuilt by `ResolveCells` on every apply. With gaps
--- on this is the identity map; with gaps off it is the inverse of compaction.
---@type integer[]
local slotByCell = {}

--- The slot a grid cell is showing. **Anything that reads a cell index off the screen and hands it to
--- the model must come through here**: with `allowGaps` off, cells hold present players in slot order,
--- so cell 2 can be showing slot 5.
---
--- Falls back to the identity when no apply has run yet, since with no mapping there is no compaction
--- to undo.
---@param cell integer
---@return integer slot
function Private.Registry.SlotOfCell(cell)
	return slotByCell[cell] or cell
end

--- Resolved by name, the key the header matches on, so this and the header agree on who the slot is.
---@param name string
---@param layout SpotlightsLayoutConfig
---@return boolean
local function IsElsewhere(name, layout)
	local guid = layout.hideElsewhere and Private.Roster.GetGuid(name)

	return guid and Private.Roster.IsElsewhere(guid) or false
end

--- What each grid cell should hold. This is where `allowGaps` lives, and the reason it is here
--- rather than in Private.Layout: both modes use identical geometry. Headers are pinned to their
--- cells out of combat and never move again; only which name lands in which cell differs.
---
--- **Gaps on — geometry is identity.** Slot i is cell i forever. A departed player leaves an empty
--- cell and a spacer holds its position, so nothing ever moves out from under a click.
---
--- **Gaps off — compaction by content.** Cells are filled by present players in slot order, and
--- spacers collapse with the holes. Presence means roster presence, so a player who has left is
--- skipped.
---
--- **`hideElsewhere`** makes a raid member outside our instance absent in both modes: an empty cell with
--- gaps on, skipped with gaps off. Decided here and never written to `slots`, so they come back the moment
--- they zone in.
---
--- Compaction cannot disturb the in-combat rejoin catch: Refresh is out-of-combat only, so no cell
--- is ever rewritten during a pull. A player who leaves mid-combat keeps their cell and the header
--- keeps scanning for them in both modes; compaction happens only after the fight. The exception is a
--- member hidden as elsewhere before the pull: their header is hidden too, so they show only after it.
---@param slots SpotlightsSlot[]
---@param layout SpotlightsLayoutConfig
---@return (string|false)[] byCell
local function ResolveCells(slots, layout)
	---@type (string|false)[]
	local byCell = {}

	table.wipe(slotByCell)

	if layout.allowGaps then
		for i = 1, #slots do
			local slot = slots[i]
			local shown = slot.kind == "player" and slot.name and not IsElsewhere(slot.name, layout)

			byCell[i] = shown and slot.name or false
			slotByCell[i] = i
		end

		return byCell
	end

	local cell = 1

	for i = 1, #slots do
		local slot = slots[i]

		if
			slot.kind == "player"
			and slot.name
			and Private.Roster.GetGuid(slot.name)
			and not IsElsewhere(slot.name, layout)
		then
			byCell[cell] = slot.name
			slotByCell[cell] = i
			cell = cell + 1
		end
	end

	for i = cell, #slots do
		byCell[i] = false
	end

	return byCell
end

--- What each header was last told to show, so the cells a roster event leaves alone cost nothing. Nothing
--- else writes a header's `nameList` or leaves it in another shown state.
---@type table<integer, string|false>
local appliedByCell = {}

--- Writes one resolved cell onto its header.
---@param index integer
---@param name string|false
local function ApplySlot(index, name)
	local header = Private.SlotHeader.Get(index)

	if not header or appliedByCell[index] == name then
		return
	end

	local occupied = name ~= false

	-- Attributes before visibility: every attribute write on a visible header runs a full synchronous
	-- roster scan, so writing while hidden and showing once is one scan instead of several.
	Private.SlotHeader.ApplyNameList(header, name or nil)

	-- **An occupied slot stays visible even while its player is absent.** A hidden header early-outs
	-- before its roster scan, and that scan is the entire mechanism catching a player who rejoins
	-- mid-combat.
	--
	-- `Show`/`Hide` are legal because `Refresh` is out-of-combat only. The resulting `OnShow` runs
	-- `SecureGroupHeader_Update` inside our tainted call, which measurably does not poison the header's
	-- later untainted updates.
	header:SetShown(occupied)

	-- A header hidden until a moment ago had no child, and `OnShow` has just created one after `Build`'s
	-- own `EnsureChild` ran -- so without this the first frame a slot becomes occupied renders unstyled
	-- with no attribute mirror. Idempotent.
	if occupied then
		Private.SlotHeader.EnsureChild(header)
	end

	appliedByCell[index] = name
end

--- Applies the model to the headers. The only writer of `nameList` anywhere in the addon.
local function Refresh()
	if Private.Events.DeferIfInCombat(DeferralKey.Registry) then
		return
	end

	local slots = Slots()

	if not slots then
		return
	end

	Private.Roster.Rebuild()

	local layout = Private.Layout.GetConfig()

	if not layout then
		return
	end

	-- Self-heal before resolving, not during: compaction reads whether each slot's player is currently in
	-- the roster, and a stale name would be collapsed away on the very pass that would have fixed it.
	for i = 1, #slots do
		SelfHeal(slots[i])
	end

	local byCell = ResolveCells(slots, layout)

	for i = 1, #slots do
		if Private.Events.DeferIfInCombat(DeferralKey.Registry) then
			return
		end

		ApplySlot(i, byCell[i] or false)
	end

	-- Headers past the configured count. Frames cannot be destroyed, so removing a slot leaves its header
	-- behind; sentinel and hide it, which then costs nothing because a hidden header early-outs in
	-- `SecureGroupHeader_OnEvent`.
	for i = #slots + 1, Private.SlotHeader.Count() do
		if Private.Events.DeferIfInCombat(DeferralKey.Registry) then
			return
		end

		ApplySlot(i, false)
	end
end

---@param guid string?
---@param name string
---@param index integer?
---@return boolean ok, string? reason, integer? assignedTo
local function Assign(guid, name, index)
	local slots = Slots()

	if not slots then
		return false, Private.L.Registry.NotLoaded
	end

	local occupant = FindOccupant(guid, name)

	if occupant then
		return false, string.format(Private.L.Registry.Duplicate, name, occupant)
	end

	local layout = Private.Layout.GetConfig()
	local roles = layout and layout.autoRemoveRoles
	local role = guid and Private.Roster.GetRole(guid)

	-- Refused rather than left to `Apply`'s sweep, which would take the slot straight back out: the
	-- outcome is the same, but this way `/spotlights add` gets to say why.
	if role and roles and roles[role] then
		return false, string.format(Private.L.Registry.RoleAutoRemoved, name)
	end

	---@type SpotlightsSlot
	local slot = { kind = "player", guid = guid, name = name }

	-- An explicit index **inserts**, pushing the rest of the grid down: replace would silently discard
	-- whoever was already there, and a drop is a gesture people miss by an inch.
	local target = index and slots[index] and index or #slots + 1

	if target > #slots then
		slots[target] = slot
	else
		table.insert(slots, target, slot)
	end

	Apply()

	return true, nil, target
end

--- Assigns by name, resolving the GUID if the player is in the group. A name with no GUID behind it is a
--- legitimate state, not a failure: the name is what the header matches on, and `SelfHeal` fills the
--- GUID in the first time they appear.
---@param name string exactly as the roster scan spells it
---@param index integer?
---@return boolean ok, string? reason, integer? assignedTo
function Private.Registry.AssignByName(name, index)
	return Assign(Private.Roster.GetGuid(name), name, index)
end

--- Assigns by GUID, which is what a drop and the options roster list both have. `index` inserts rather
--- than replacing; see `Assign`.
---
--- Refuses when only the client name cache knows the name, rather than storing a reassembled
--- `Name-Realm` the header would fail to match. Every front-end sources its GUID from the current group,
--- so this rejection should be unreachable -- hence loud rather than silent.
---@param guid string
---@param index integer?
---@return boolean ok, string? reason, integer? assignedTo
function Private.Registry.AssignByGuid(guid, index)
	local name, fromRoster = Private.Roster.GetName(guid)

	if not name or not fromRoster then
		return false, Private.L.Registry.NotInRoster
	end

	return Assign(guid, name, index)
end

--- Removes a slot entirely, shifting the ones after it up. Blanking is `SetBlank`; this takes a cell out
--- of the grid.
---@param index integer
---@return boolean ok, string? reason
function Private.Registry.Unassign(index)
	local slots = Slots()

	if not slots or not slots[index] then
		return false, string.format(Private.L.Registry.NoSuchSlot, index)
	end

	table.remove(slots, index)
	Apply()

	return true
end

--- Turns a slot into a user-placed spacer, or appends one when index is nil. The cell stays
--- in the grid and holds its position; only its occupant goes.
---@param index integer?
---@return boolean ok, string? reason
function Private.Registry.SetBlank(index)
	local slots = Slots()

	if not slots then
		return false, Private.L.Registry.NotLoaded
	end

	if index and not slots[index] then
		return false, string.format(Private.L.Registry.NoSuchSlot, index)
	end

	---@type SpotlightsSlot
	local slot = { kind = "blank" }

	slots[index or #slots + 1] = slot
	Apply()

	return true
end

--- Empties the grid, spacers included: a grid with its players gone but its holes kept is not cleared.
---
--- Answers false on an already-empty grid rather than applying, so a caller can tell "nothing to do"
--- from "done" without counting slots itself.
---@return boolean cleared
function Private.Registry.Clear()
	local slots = Slots()

	if not slots or #slots == 0 then
		return false
	end

	table.wipe(slots)
	Apply()

	return true
end

--- Replaces the whole slot list, for the one caller that arrives with a list rather than an edit:
--- applying a roster preset.
---
--- **Copied rather than stored by reference**: the list belongs to the preset library, and assigning it
--- directly would make every later edit of the grid an edit of the preset.
---
--- GUIDs are resolved from the names rather than carried over, because a preset names the same people in
--- every raid while its GUIDs are the ones it happened to see.
---@param slots SpotlightsSlot[]
---@return boolean ok, string? reason
function Private.Registry.SetSlots(slots)
	local current = Slots()

	if not current then
		return false, Private.L.Registry.NotLoaded
	end

	table.wipe(current)

	for i = 1, #slots do
		local slot = slots[i]

		-- Anything that is not a player is a spacer: `retired` is a header's state rather than a slot's,
		-- so it cannot legitimately be stored here.
		if slot.kind == "player" and slot.name then
			current[i] = { kind = "player", name = slot.name, guid = Private.Roster.GetGuid(slot.name) }
		else
			current[i] = { kind = "blank" }
		end
	end

	Apply()

	return true
end

--- Reorders a slot. Insert-after-remove, so the slots between the two ends shift by one rather than
--- swapping -- dragging slot 5 to position 2 pushes 2, 3 and 4 down.
---@param from integer
---@param to integer
---@return boolean ok, string? reason
function Private.Registry.Move(from, to)
	local slots = Slots()

	if not slots or not slots[from] then
		return false, string.format(Private.L.Registry.NoSuchSlot, from)
	end

	if not slots[to] then
		return false, string.format(Private.L.Registry.NoSuchSlot, to)
	end

	if from == to then
		return true
	end

	table.insert(slots, to, table.remove(slots, from))
	Apply()

	return true
end

--- Forces every occupied header to re-scan the roster, by bouncing its `nameList` through the sentinel
--- and back.
---
--- Exposed as `/spotlights rescan` and **deliberately wired to no event**: it is the recovery path for
--- one unproven case, a spotlighted player who leaves and rejoins in combat. Wire it to
--- `PLAYER_REGEN_ENABLED` only once that is known to happen -- an unconditional bounce costs two full
--- roster scans per slot and defeats the diff guard the cost model rests on.
---@return integer rescanned
function Private.Registry.Rescan()
	if Private.Events.DeferIfInCombat(DeferralKey.Registry) then
		return 0
	end

	local slots = Slots()

	if not slots then
		return 0
	end

	local layout = Private.Layout.GetConfig()

	if not layout then
		return 0
	end

	-- Resolved rather than read straight off the slots: with gaps off, header i holds the i-th present
	-- player, so bouncing `slots[i].name` would re-point half the grid at the wrong people.
	local byCell = ResolveCells(slots, layout)
	local count = 0

	for i = 1, #slots do
		local name = byCell[i]
		local header = Private.SlotHeader.Get(i)

		if header and name then
			Private.SlotHeader.ApplyNameList(header, nil)
			Private.SlotHeader.ApplyNameList(header, name)

			count = count + 1
		end
	end

	return count
end

Private.Events.RegisterHandler(DeferralKey.Build, Build)
Private.Events.RegisterHandler(DeferralKey.Registry, Refresh)

--- **`BlankOffline` is not in `Apply`'s funnel**, unlike the other three sweeps: its combat guard has to be
--- able to hold it back, since blanking during a pull destroys a slot a reconnect before the end of the
--- fight would have made unnecessary. Deferred, `PLAYER_REGEN_ENABLED` re-reads the stamp instead.
---
--- `Apply` only when something changed, which is what stops the pass re-arming itself: it requests `Build`
--- and `Registry`, and an unconditional call from the queue this handler is itself drained from would
--- schedule work every frame.
---
--- The panel is refreshed on that same condition, because nothing else will: the Roster tab's own repaint
--- is a throttle bound to two roster events, and a threshold elapsing is neither -- so the Spotlighted list
--- would go on naming a player whose slot is already a spacer.
---
--- **The call is gated, not `BlankOffline` itself.** `Offline.lua` keeps stamping from `UNIT_CONNECTION`
--- while inert, so the first check after re-enabling can find players already past the threshold and blank
--- them all in one pass. That looks like a bug but is intended -- it is the same catch-up the login scan
--- performs.
Private.Events.RegisterHandler(DeferralKey.Offline, function()
	if Private.Events.DeferIfInCombat(DeferralKey.Offline) then
		return
	end

	if Private.LoadCondition.IsActive() and BlankOffline() then
		Apply()
		Private.Options.Refresh()
	end
end)

--- **A remembered edge rather than a live test of `GroupKind`**, which is what makes the setting safe: a
--- bare "not in a group, so clear" would fire on the `PLAYER_ENTERING_WORLD` below and wipe the user's
--- entire configuration on every login, reload and reconnect.
---
--- Starting at `none` is correct: a session that begins outside a group has not left one.
---@type "none"|"party"|"raid"
local lastGroupKind = "none"

--- Wipes every configured slot when the kind of group the player is in changes, if the setting says to.
--- Leaving, and converting in either direction, all count; arriving from nothing does not.
---
--- Not combat-guarded and does not need to be: wiping a table is plain Lua, and the frames catch up
--- through the deferral queue.
---
--- Announced, because a settings-driven deletion the user did not watch happen is indistinguishable from
--- data loss.
---
--- Leaving a party also takes out every slot the party role sweep placed, whatever the setting says. That
--- one is silent, like `AutoRemoveRoles`: it undoes an addition the user did not make either.
---@return boolean changed
local function ClearOnLeave()
	local kind = GroupKind()
	local previous = lastGroupKind
	local left = previous ~= "none" and kind ~= previous

	lastGroupKind = kind

	if not left then
		return false
	end

	-- Whatever the clear setting says: the group the two add sweeps filled for is over, so re-enter one and
	-- they fill again.
	table.wipe(autoAdded)
	table.wipe(favoritesHandled)

	local layout = Private.Layout.GetConfig()
	local slots = Slots()
	local removed = false

	-- Ungated by `LoadCondition` too: stranding them while inert would only defer this to some later party.
	if previous == "party" and slots then
		for i = #slots, 1, -1 do
			if slots[i].autoAdded then
				table.remove(slots, i)

				removed = true
			end
		end
	end

	if not layout or not layout.clearOnLeave or not slots or #slots == 0 then
		return removed
	end

	-- Only the wipe is gated, not `lastGroupKind` or the two table.wipes above: leaving those running is what
	-- keeps the edge accurate, so re-enabling mid-session does not read a stale kind as a change happening now
	-- and fire a phantom clear.
	if not Private.LoadCondition.IsActive() then
		return removed
	end

	table.wipe(slots)
	Private.Utils.Print(Private.L.Registry.ClearedOnLeave)

	return true
end

--- Runs the role removal for a caller that just changed the setting, so ticking Healer acts on the
--- grid already on screen rather than at the next roster event.
---@return boolean removed
function Private.Registry.EnforceAutoRemoveRoles()
	if not AutoRemoveRoles() then
		return false
	end

	Apply()

	return true
end

--- Runs the auto-add sweep for a caller that just changed the setting, so ticking it fills the grid on
--- screen rather than at the next roster event.
---
--- Emptying the selection forgets who has been offered, so re-ticking a role fills from scratch rather than
--- remembering a party the user has since stopped caring about.
---@return boolean added
function Private.Registry.EnforceAutoAddPartyRoles()
	local layout = Private.Layout.GetConfig()
	local roles = layout and layout.autoAddPartyRoles

	if not roles or not (roles.TANK or roles.HEALER or roles.DAMAGER) then
		table.wipe(autoAdded)

		return false
	end

	if not AutoAddPartyRoles() then
		return false
	end

	Apply()

	return true
end

--- Runs the offline sweep for a caller that just changed the setting, so picking a shorter delay acts on
--- the grid already on screen rather than at the next tick.
---
--- **Requests rather than sweeping inline**, unlike its three siblings: the combat guard lives in the
--- handler, and a synchronous call here would blank during a pull.
---
--- Unlike its siblings, this can silently do nothing while inert: it only requests the sweep, and the
--- handler it reaches is gated, where the other three sweep synchronously and bypass the gate entirely.
function Private.Registry.EnforceBlankOffline()
	Private.Offline.Reevaluate()
	Private.Events.Request(DeferralKey.Offline)
end

--- Runs the favourites sweep for a caller that just changed what it reads, so a star fills the grid on
--- screen rather than at the next roster event.
---
--- `guid` is the favourite that changed, if one did: its handled entry goes, so starring, unstarring and
--- starring again offers them each time. Unlike `EnforceAutoAddPartyRoles` this never wipes the whole
--- set -- there is no switch here to turn off, only one player at a time.
---@param guid string?
---@return boolean added
function Private.Registry.EnforceFavorites(guid)
	if guid then
		favoritesHandled[guid] = nil
	end

	if not Favorites() then
		return false
	end

	Apply()

	return true
end

Private.Events.RegisterEvent("GROUP_ROSTER_UPDATE", function()
	ClearOnLeave()
	Apply()
end)

-- A role change moves nobody in or out of the group, so nothing else in this file hears it: without it,
-- a damage dealer switching to healing keeps their slot until the next membership change, and a party
-- whose role check lands after its members do is never filled.
Private.Events.RegisterEvent("PLAYER_ROLES_ASSIGNED", function()
	if RunSweeps() then
		Apply()
	end
end)

-- Deliberately **not** wired to the clear. This fires on login, on every loading screen and on
-- every reload, none of which is anyone leaving anything.
Private.Events.RegisterEvent("PLAYER_ENTERING_WORLD", Apply)

-- The roster is scanned by `Roster.lua`'s own login listener, which registers first.
Private.Events.RegisterEvent("PLAYER_LOGIN", Apply)

--- Reports a mutation, and says so when the frames will lag the model: the model is always current, only
--- the headers wait for combat to end.
---@param ok boolean
---@param reasonOrMessage string?
local function Report(ok, reasonOrMessage)
	if reasonOrMessage then
		Private.Utils.Print(reasonOrMessage)
	end

	if ok and InCombatLockdown() then
		Private.Utils.Print(Private.L.Registry.Deferred)
	end
end

Private.SlashCommands.Register("add", "Add", function(args)
	local L = Private.L.Registry
	local input = string.match(args, "^%s*(.-)%s*$")

	if input == "" then
		Private.Utils.Print(L.AddUsage)

		return
	end

	local name = Private.Roster.Resolve(input)

	if not name then
		local _, skipped = Private.Roster.GetStats()

		Private.Utils.Printf(skipped > 0 and L.IdentitySecret or L.Unknown, input, skipped)

		return
	end

	local ok, reason, assignedTo = Private.Registry.AssignByName(name)

	Report(ok, reason or string.format(L.Assigned, assignedTo or 0, name))
end)

Private.SlashCommands.Register("list", "List", function()
	local L = Private.L.Registry
	local slots = Private.Registry.GetSlots()

	if #slots == 0 then
		Private.Utils.Print(L.Empty)

		return
	end

	local scanned, skipped = Private.Roster.GetStats()

	Private.Utils.Printf(L.ListHeader, #slots, scanned, skipped)

	for i = 1, #slots do
		local slot = slots[i]

		if slot.kind ~= "player" then
			Private.Utils.Printf(L.ListBlank, i)
		else
			-- The token proves the *header* matched, and it comes from our own UnitTokenFromGUID
			-- rather than the child's tainted `unit` attribute.
			local token = slot.guid and Private.Roster.GetToken(slot.guid)

			Private.Utils.Printf(
				L.ListPlayer,
				i,
				tostring(slot.name),
				token or (slot.guid and L.Absent or L.Unresolved)
			)
		end
	end
end)

Private.SlashCommands.Register("rescan", "Rescan", function()
	Private.Utils.Printf(Private.L.Registry.Rescanned, Private.Registry.Rescan())
end)
