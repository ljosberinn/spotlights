---@type string, Spotlights
local _, Private = ...

---@class SpotlightsRoster
Private.Roster = {}

--- guid -> the exact name `GetGroupRosterInfo` would have produced for that member; never a
--- reconstruction. SecureGroupHeaders indexes its tokenTable by that value
--- (SecureGroupHeaders.lua:293, :298-304, :479-486): bare name same-realm, Name-Realm cross-realm.
---@type table<string, string>
local nameByGuid = {}

---@type table<string, string>
local guidByName = {}

--- guid -> English class token, for display only. Allowed to be missing where the name maps are
--- not: the secure header matches on name, and a member whose class did not come back is still
--- assignable.
---@type table<string, string>
local classByGuid = {}

--- guid -> the raid index the member held at the last scan, absent outside a raid. Recorded because
--- `UnitTokenFromGUID` does not answer for raid units -- see `TokenFor`.
---@type table<string, integer>
local raidIndexByGuid = {}

--- guid -> the zone `GetRaidRosterInfo` reports for an online member, raid scans only. The player is kept
--- apart in `ownZone` so both sides of the comparison come off the same roster and lag together after a
--- loading screen.
---@type table<string, string>
local zoneByGuid = {}

---@type string?
local ownZone

local scanned = 0
local skipped = 0

--- Whether the group has changed since the last scan. Roster events come in bursts, so the scan waits for
--- the first reader.
local stale = false

--- `GetTime` at the last scan, which stands still within a frame.
---@type number?
local scannedAt

--- `Private.Roster.List`'s answer for the current scan.
---@type { guid: string, name: string }[]?
local sorted

--- Records one member, or counts them as skipped.
---
--- `issecretvalue` comes before the nil checks, since comparing a secret is itself an error. Name and GUID
--- are secret only when unit identity is restricted, which means rated PvP. Counting skips rather than
--- erroring turns that into a reportable state -- see GetStats.
---@param name string?
---@param guid string?
---@param class string?
---@param secret boolean? identity restricted upstream, where the caller composed the name
---@param raidIndex integer? the index this member was read at, raid scans only
local function Record(name, guid, class, secret, raidIndex)
	if secret or issecretvalue(name) or issecretvalue(guid) then
		skipped = skipped + 1

		return
	end

	if not name or not guid then
		return
	end

	nameByGuid[guid] = name
	guidByName[name] = guid
	raidIndexByGuid[guid] = raidIndex

	-- Guarded separately: a secret class costs a colour, not a slot.
	if not issecretvalue(class) and class then
		classByGuid[guid] = class
	end

	scanned = scanned + 1
end

--- The name and class of one party member, composed the way `GetGroupRosterInfo` composes them for a
--- `PARTY` header (SecureGroupHeaders.lua:298-305) -- `UnitName`, suffixed with `-realm` only when the
--- realm is non-empty. Anything else and the header's nameList match finds nothing.
---
--- `player` is deliberately unreachable: the header walks index 0 only with `showPlayer` set, and it is
--- not.
---@param unit string
---@return string? name, string? class, boolean? secret
local function PartyMember(unit)
	local name, realm = UnitName(unit)

	-- The realm is *part of* the name, so a secret realm makes it unusable rather than merely uncoloured:
	-- storing the bare name would match a same-realm stranger.
	if issecretvalue(realm) then
		return nil, nil, true
	end

	if name and not issecretvalue(name) and realm and realm ~= "" then
		name = name .. "-" .. realm
	end

	-- Second return is the English class token; the first is localised and would key nothing.
	local _, class = UnitClass(unit)

	return name, class
end

--- A roster zone worth comparing, or nil. `GetRaidRosterInfo` is absent from the generated API docs, so
--- its secrecy is unknown and a secret reads as unknown.
---@param zone any
---@return string?
local function KnownZone(zone)
	if issecretvalue(zone) or type(zone) ~= "string" or zone == "" then
		return nil
	end

	return zone
end

--- Rescans the group. Plain table work, so legal in combat.
---
--- The two branches mirror `GetGroupHeaderType` (SecureGroupHeaders.lua:261-287): a raid wins over a party
--- for the same group, and the party walk stops at `GetNumSubgroupMembers`, which excludes the player.
--- Solo scans nothing, because no header renders solo.
---
--- Answers from the scan this frame has already had, since a roster event's first reader and the registry's
--- own pass land in the same one.
function Private.Roster.Rebuild()
	local now = GetTime()

	if scannedAt == now and not stale then
		return
	end

	scannedAt = now

	table.wipe(nameByGuid)
	table.wipe(guidByName)
	table.wipe(classByGuid)
	table.wipe(raidIndexByGuid)
	table.wipe(zoneByGuid)

	ownZone = nil
	scanned = 0
	skipped = 0
	stale = false
	sorted = nil

	if IsInRaid() then
		local playerGuid = UnitGUID("player")

		for i = 1, GetNumGroupMembers() do
			-- Sixth return is `fileName`; the fifth is the localised class name and would key nothing.
			local name, _, _, _, _, class, zone, online = GetRaidRosterInfo(i)
			local guid = UnitGUID("raid" .. i)

			Record(name, guid, class, nil, i)

			-- Our row found by GUID rather than `UnitIsUnit`, which goes secret under unit comparison
			-- restriction. An offline member's zone is left out: offline blanking owns them.
			if guid and not issecretvalue(guid) then
				if guid == playerGuid then
					ownZone = KnownZone(zone)
				elseif not issecretvalue(online) and online then
					zoneByGuid[guid] = KnownZone(zone)
				end
			end
		end

		return
	end

	if not IsInGroup() then
		return
	end

	for i = 1, GetNumSubgroupMembers() do
		local unit = "party" .. i

		-- Mirrors the secure side's own existence check (SecureGroupHeaders.lua:300);
		-- GetNumSubgroupMembers is not a promise every index resolves.
		if UnitExists(unit) then
			local name, class, secret = PartyMember(unit)

			Record(name, UnitGUID(unit), class, secret)
		end
	end
end

--- What every reader of the maps above opens with.
local function Freshen()
	if stale then
		Private.Roster.Rebuild()
	end
end

--- The name for a GUID, and whether it came from the group roster.
---
--- **Only a roster-sourced name may be written back into a slot**: GetPlayerInfoByGUID returns name and
--- realm separately, so rebuilding `Name-Realm` from them is a synthesis the header will not match.
---@param guid string
---@return string? name, boolean fromRoster
function Private.Roster.GetName(guid)
	Freshen()

	local name = nameByGuid[guid]

	if name then
		return name, true
	end

	-- The client name cache answers for players not in the group, which is what a slot assigned to someone
	-- offline needs to describe itself. It carries no secret annotation.
	local _, _, _, _, _, cachedName, realm = GetPlayerInfoByGUID(guid)

	if not cachedName then
		return nil, false
	end

	if realm and realm ~= "" then
		return cachedName .. "-" .. realm, false
	end

	return cachedName, false
end

---@param name string
---@return string? guid
function Private.Roster.GetGuid(name)
	Freshen()

	return guidByName[name]
end

--- Whether a raid member is known to be outside the instance we are in. Fails open: anything unknown reads
--- as here.
---
--- Outside an instance nobody is elsewhere, since forming up in a city scatters the raid across zones.
---
--- **Our own row is checked against `GetRealZoneText`** because it can lag a loading screen while members
--- already inside report the new zone -- trusting it then would hide everyone here and show everyone not.
---@param guid string
---@return boolean
function Private.Roster.IsElsewhere(guid)
	Freshen()

	local zone = zoneByGuid[guid]

	if not zone or not ownZone or zone == ownZone or not IsInRaid() or not IsInInstance() then
		return false
	end

	return ownZone == GetRealZoneText()
end

--- The English class token for a GUID, or nil. Roster first, then the client's name cache, so a slot
--- assigned to an absent player still carries their colour. Unlike `GetName`, the two sources need not be
--- distinguished: a class token is only read to pick a colour, never written back.
---@param guid string
---@return string? class
function Private.Roster.GetClass(guid)
	Freshen()

	local class = classByGuid[guid]

	if class then
		return class
	end

	-- Second return is `englishClass`; the first is localised.
	local _, englishClass = GetPlayerInfoByGUID(guid)

	return englishClass
end

--- The unit token for a GUID, by way of the raid index the scan recorded.
---
--- **`UnitTokenFromGUID` does not answer for raid units.** Measured across a twenty-man raid: every member
--- but the player came back nil, while `UnitGroupRolesAssigned("raid" .. i)` answered for the same index.
--- It does answer for `player` and `partyN`, which is why the party branch records no index and falls
--- through to it.
---
--- The index is re-checked against the GUID rather than trusted, so one left over from a roster change we
--- have not scanned yet resolves to nothing instead of to whoever now holds it. Guarded first, since a
--- rated battleground is a raid and comparing a secret is itself an error.
---@param guid string
---@return string? token
local function TokenFor(guid)
	Freshen()

	local index = raidIndexByGuid[guid]

	if index then
		local token = "raid" .. index
		local occupant = UnitGUID(token)

		if not issecretvalue(occupant) and occupant == guid then
			return token
		end
	end

	local token = UnitTokenFromGUID(guid)

	-- Secret under unit identity restriction, and a tainted caller cannot pass a secret token on to
	-- `UnitGroupRolesAssigned` or `UnitIsConnected`.
	if issecretvalue(token) then
		return nil
	end

	return token
end

--- The assigned role for a GUID, as `UnitGroupRolesAssigned` spells it, or nil.
---
--- Not cached beside the class, and could not be: the role comes off a *unit*, so it only exists for
--- someone currently in the group. `NONE` is folded into nil, since a caller drawing an icon treats an
--- unpicked role and an absent member alike.
---
--- Secret-guarded even though a secret GUID never reaches the roster maps, because this one may be handed a
--- GUID out of the database. Comparing a secret is itself an error, so the test comes first.
---@param guid string
---@return string? role
function Private.Roster.GetRole(guid)
	local token = TokenFor(guid)
	local role = token and UnitGroupRolesAssigned(token)

	if not role or issecretvalue(role) or role == "NONE" then
		return nil
	end

	return role
end

--- Whether a set of roles offers this one. Read by both the Unrostered list and the favourites sweep, so
--- the pane and the grid cannot disagree about who a narrowed filter leaves out.
---
--- **A member with no role is always offered**, because `GetRole` answers nil for a group that has had no
--- role check and hiding on that would empty the pane for a whole raid. Which is also why the dropdown has
--- no "no role" entry. A missing set offers everything, for a database older than the field.
---@param roles table<string, boolean>?
---@param role string?
---@return boolean
function Private.Roster.Offers(roles, role)
	if not role or not roles then
		return true
	end

	return roles[role] == true
end

--- GUID -> unit token in O(1), so nothing here needs a name-scan loop.
---
--- Ours and clean, unlike a token read off a secure child's `unit` attribute: that one is tainted,
--- and GameTooltip:GetUnit() then returns a secret so third-party tooltip hooks bail.
---@param guid string
---@return string? token
function Private.Roster.GetToken(guid)
	return TokenFor(guid)
end

--- Resolves free-typed input to the exact name the header will match against. Case-insensitive, and matches
--- the bare name of a cross-realm member, so `/spotlights add bob` finds `Bob-Silvermoon`.
---@param input string
---@return string? name, string? guid
function Private.Roster.Resolve(input)
	if input == "" then
		return nil
	end

	Freshen()

	local wanted = string.lower(input)

	-- pairs is legal because Rebuild drops every entry whose name or GUID was secret. A table that may hold
	-- secret keys needs secureexecuterange.
	for name, guid in pairs(guidByName) do
		if string.lower(name) == wanted then
			return name, guid
		end
	end

	-- Second pass so an exact match wins: with both `Bob` and `Bob-Silvermoon` in the group, `add bob` means
	-- the former.
	for name, guid in pairs(guidByName) do
		local bare = string.match(name, "^([^%-]+)")

		if bare and string.lower(bare) == wanted then
			return name, guid
		end
	end

	return nil
end

--- Every scanned group member as `{ guid, name }`, sorted by name -- a hash-order list of thirty reshuffles
--- on every rebuild and becomes unusable to click in. No class: `GetClass` answers for any GUID, and a
--- second path to it would go stale differently.
---
--- Read-only: the same table answers until the next scan.
---@return { guid: string, name: string }[]
function Private.Roster.List()
	Freshen()

	if sorted then
		return sorted
	end

	local list = {}

	for guid, name in pairs(nameByGuid) do
		list[#list + 1] = { guid = guid, name = name }
	end

	table.sort(list, function(a, b)
		return a.name < b.name
	end)

	sorted = list

	return list
end

Private.Events.RegisterEvent("GROUP_ROSTER_UPDATE", function()
	stale = true
end)

-- Login is the one moment a group exists that no roster event has announced to us. Owned here rather than
-- by a consumer, because this file loads before all of them and the bus dispatches in registration order,
-- so every login listener downstream now reads a scanned roster.
Private.Events.RegisterEvent("PLAYER_LOGIN", Private.Roster.Rebuild)

--- How many members the last scan could read, and how many it skipped because their identity
--- was secret. A nonzero skip count is the rated-PvP case.
---@return integer scanned, integer skipped
function Private.Roster.GetStats()
	Freshen()

	return scanned, skipped
end
