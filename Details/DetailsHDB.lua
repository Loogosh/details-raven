-- DetailsHDB :: closed combat segments in HearthDB (CustomData\RavenHistory.db)
-- RAM: Details logic + current combat + one last closed segment.
-- Archive: combat facts as SQL rows (actors/spells/deaths); old payload blobs still load.
-- No HearthDBGate / LibRavenDB → no-op (stock Details SV path).

local Details = _G.Details
local addonName, Details222 = ...

local DB_FILE = "RavenHistory.db"
local INDEX_LIMIT = 40
local HYDRATE_SLOT = 2
local SCHEMA_VERSION = "2"

local M = {
	ready = false,
	index = {}, -- metadata rows for cooltip (no payload)
}

Details.DetailsHDB = M

local dbLib
local handle
local serializer
local libDeflate
local hydratedDbId -- db id currently in HYDRATE_SLOT

local function sqlQuote(v)
	if v == nil then
		return "NULL"
	end
	return "'" .. tostring(v):gsub("'", "''") .. "'"
end

local function resolveLib()
	if not LibStub then
		return nil
	end
	local ok, lib = pcall(LibStub, "LibRavenDB-1.0")
	if ok and lib then
		return lib
	end
	return nil
end

local function resolveCodecs()
	if not serializer and LibStub then
		local ok, ser = pcall(LibStub, "AceSerializer-3.0")
		if ok and ser then
			serializer = ser
		end
	end
	if not libDeflate and LibStub then
		local ok, def = pcall(LibStub, "LibDeflate")
		if ok and def then
			libDeflate = def
		end
	end
	return serializer and libDeflate
end

local function realmName()
	return GetRealmName() or "?"
end

local function charName()
	return UnitName("player") or "?"
end

-- Break cycles: AceSerializer stack-overflows on combat actor↔owner graphs.
-- Skip keys that point at a table already being visited.
local function sanitize(value, seen)
	local t = type(value)
	if t == "function" or t == "userdata" or t == "thread" then
		return nil
	end
	if t ~= "table" then
		return value
	end
	seen = seen or {}
	if seen[value] then
		return nil
	end
	seen[value] = true
	local out = {}
	for k, v in pairs(value) do
		local tk = type(k)
		if tk == "string" or tk == "number" then
			-- Drop back-refs that explode the graph / are rebuilt on restore.
			if k ~= "owner" and k ~= "ownerName" and k ~= "pets" and k ~= "grupo" then
				local sv = sanitize(v, seen)
				if sv ~= nil then
					out[k] = sv
				end
			end
		end
	end
	return out
end

local function encodePayload(combatObject)
	if not combatObject or not resolveCodecs() then
		return nil
	end
	-- Do not use Details.CopyTable — combat graphs are cyclic → stack overflow.
	local plain = sanitize(combatObject)
	if not plain then
		return nil
	end
	local ok, ser = pcall(function()
		return serializer:Serialize(plain)
	end)
	if not ok or type(ser) ~= "string" then
		return nil
	end
	local compressed = libDeflate:CompressDeflate(ser)
	if not compressed then
		return nil
	end
	return libDeflate:EncodeForPrint(compressed)
end

local function decodePayload(enc)
	if type(enc) ~= "string" or enc == "" or not resolveCodecs() then
		return nil
	end
	local decoded = libDeflate:DecodeForPrint(enc)
	if not decoded then
		return nil
	end
	local ser = libDeflate:DecompressDeflate(decoded)
	if not ser then
		return nil
	end
	local ok, data = serializer:Deserialize(ser)
	if ok and type(data) == "table" then
		return data
	end
	return nil
end

local function combatMeta(combatObject)
	if not combatObject then
		return nil
	end
	local combatId = combatObject.combat_id or combatObject.combatId or combatObject.combat_counter or 0
	local label = combatObject.enemy
	if combatObject.is_boss and combatObject.is_boss.name then
		label = combatObject.is_boss.name
	elseif combatObject.GetCombatName then
		local ok, name = pcall(function()
			return combatObject:GetCombatName(true)
		end)
		if ok and name then
			label = name
		end
	end
	local duration = 0
	if combatObject.GetCombatTime then
		local ok, t = pcall(function()
			return combatObject:GetCombatTime()
		end)
		if ok and t then
			duration = tonumber(t) or 0
		end
	elseif combatObject.end_time and combatObject.start_time then
		duration = (combatObject.end_time - combatObject.start_time) or 0
	end
	local endedAt = tonumber(combatObject.end_time) or time()
	return {
		combat_id = tonumber(combatId) or 0,
		label = tostring(label or "combat"),
		duration = duration,
		ended_at = floor(endedAt),
		is_boss = (combatObject.is_boss and 1) or 0,
		is_trash = (combatObject.is_trash and 1) or 0,
	}
end

local function tableExists(name)
	local n = dbLib:Value(
		handle,
		"SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=" .. sqlQuote(name) .. ";"
	)
	return tonumber(n) == 1
end

local function ensureSchema()
	-- One statement at a time (batch DDL is flaky on some HearthDB builds).
	dbLib:Execute(handle, [[CREATE TABLE IF NOT EXISTS details_segment (
  id INTEGER PRIMARY KEY,
  realm TEXT NOT NULL,
  char TEXT NOT NULL,
  combat_id INTEGER NOT NULL,
  ended_at INTEGER NOT NULL,
  duration REAL,
  label TEXT,
  is_boss INTEGER DEFAULT 0,
  is_trash INTEGER DEFAULT 0,
  payload TEXT NOT NULL
);]])
	dbLib:Execute(handle, [[CREATE UNIQUE INDEX IF NOT EXISTS details_seg_uid ON details_segment(realm, char, combat_id);]])
	dbLib:Execute(handle, [[CREATE INDEX IF NOT EXISTS details_seg_ended ON details_segment(realm, char, ended_at DESC);]])
	dbLib:Execute(handle, [[CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);]])
	local store = Details.DetailsHDBStore
	if store and store.EnsureSchema then
		if not store.EnsureSchema(dbLib, handle, sqlQuote, tableExists) then
			return false
		end
	end
	return tableExists("details_segment") and tableExists("meta")
end

local function setMeta(key, value)
	dbLib:Execute(
		handle,
		"INSERT OR REPLACE INTO meta (key, value) VALUES (" .. sqlQuote(key) .. ", " .. sqlQuote(value) .. ");"
	)
end

local function getMeta(key)
	return dbLib:Value(handle, "SELECT value FROM meta WHERE key=" .. sqlQuote(key) .. ";")
end

local function restoreCombatObject(combat)
	local store = Details.DetailsHDBStore
	if store and store.RefreshCombat then
		return store.RefreshCombat(combat)
	end
	if not combat or not Details.refresh or not Details.refresh.r_combate then
		return combat
	end
	combat.__call = Details.call_combate
	pcall(function()
		Details.refresh:r_combate(combat)
	end)
	for i = 1, 5 do
		if type(combat[i]) == "table" then
			combat[i].need_refresh = true
			if Details.refresh.r_container_combatentes and combat[i]._NameIndexTable then
				pcall(Details.refresh.r_container_combatentes, Details.refresh, combat[i])
			end
		end
	end
	return combat
end

local function getSegments()
	if not Details.tabela_historico or not Details.tabela_historico.tabelas then
		return nil
	end
	return Details.tabela_historico.tabelas
end

local function destroyCombatSafe(combat)
	if combat and not combat.__destroyed and Details.DestroyCombat then
		pcall(Details.DestroyCombat, Details, combat)
	end
end

local function clearHydrateSlot()
	local segs = getSegments()
	if not segs then
		hydratedDbId = nil
		return
	end
	if segs[HYDRATE_SLOT] then
		local old = table.remove(segs, HYDRATE_SLOT)
		destroyCombatSafe(old)
	end
	hydratedDbId = nil
end

function M:Available()
	dbLib = dbLib or resolveLib()
	return dbLib and dbLib:Available() or false
end

function M:IsReady()
	return M.ready and handle ~= nil
end

function M:ApplyRamPolicy()
	if not M:IsReady() then
		return
	end
	-- One closed fight in RAM; archive list comes from SQL.
	Details.segments_amount = 1
	Details.segments_amount_to_save = 1
	Details.trash_auto_remove = true
	Details.overall_clear_logout = true
	if Details.data_cleanup_logout ~= nil then
		Details.data_cleanup_logout = true
	end
end

function M:UpsertCombat(combatObject)
	if not M:IsReady() or not combatObject then
		return false
	end
	local meta = combatMeta(combatObject)
	if not meta or meta.combat_id == 0 then
		-- still store with synthetic id
		meta = meta or {}
		meta.combat_id = meta.combat_id ~= 0 and meta.combat_id or (time() * 1000 + (meta.ended_at % 1000))
	end
	if not resolveCodecs() then
		return false
	end
	local store = Details.DetailsHDBStore
	if not store or not store.Save then
		return false
	end
	return store.Save(dbLib, handle, sqlQuote, serializer, realmName(), charName(), combatObject, meta)
end

function M:RefreshIndex()
	wipe(M.index)
	if not M:IsReady() then
		return M.index
	end
	local sql = string.format(
		"SELECT id, combat_id, ended_at, duration, label, is_boss, is_trash FROM details_segment WHERE realm=%s AND char=%s ORDER BY ended_at DESC LIMIT %d;",
		sqlQuote(realmName()),
		sqlQuote(charName()),
		INDEX_LIMIT
	)
	local rows = dbLib:Query(handle, sql)
	if type(rows) ~= "table" then
		return M.index
	end
	local segs = getSegments()
	local keepId = segs and segs[1] and (segs[1].combat_id or segs[1].combatId or segs[1].combat_counter)
	for i = 1, #rows do
		local r = rows[i]
		local cid = tonumber(r.combat_id or r[2]) or 0
		-- Skip the fight still held as last-in-RAM (avoid duplicate menu entry).
		if not keepId or cid ~= tonumber(keepId) then
			M.index[#M.index + 1] = {
				id = tonumber(r.id or r[1]),
				combat_id = cid,
				ended_at = tonumber(r.ended_at or r[3]) or 0,
				duration = tonumber(r.duration or r[4]) or 0,
				label = r.label or r[5] or "combat",
				is_boss = tonumber(r.is_boss or r[6]) or 0,
				is_trash = tonumber(r.is_trash or r[7]) or 0,
			}
		end
	end
	return M.index
end

function M:LoadCombatByDbId(dbId)
	if not M:IsReady() or not dbId then
		return nil
	end
	local store = Details.DetailsHDBStore
	if store and store.Load and resolveCodecs() then
		local combat = store.Load(dbLib, handle, serializer, dbId)
		if combat then
			return restoreCombatObject(combat)
		end
	end
	local row = dbLib:Row(
		handle,
		"SELECT payload FROM details_segment WHERE id=" .. tonumber(dbId) .. ";"
	)
	if not row then
		return nil
	end
	local combat = decodePayload(row.payload or row[1])
	if not combat then
		return nil
	end
	return restoreCombatObject(combat)
end

function M:TrimRamToLast()
	local segs = getSegments()
	if not segs then
		return
	end
	-- Drop hydrate slot first (already archived).
	while #segs >= HYDRATE_SLOT do
		local old = table.remove(segs, HYDRATE_SLOT)
		destroyCombatSafe(old)
	end
	hydratedDbId = nil
	-- Archive and drop everything beyond last (index 1).
	while #segs > 1 do
		local oldest = segs[#segs]
		M:UpsertCombat(oldest)
		table.remove(segs, #segs)
		destroyCombatSafe(oldest)
	end
end

function M:OnBeforeAddCombat()
	if not M:IsReady() then
		return
	end
	M:ApplyRamPolicy()
	local segs = getSegments()
	if not segs then
		return
	end
	clearHydrateSlot()
	-- The current last closed fight will be pushed out by stock AddCombat when max=1.
	if segs[1] then
		M:UpsertCombat(segs[1])
	end
end

function M:OnAfterAddCombat()
	if not M:IsReady() then
		return
	end
	M:TrimRamToLast()
	M:RefreshIndex()
end

function M:BeforeSave()
	if not M:IsReady() then
		return
	end
	M:ApplyRamPolicy()
	clearHydrateSlot()
	local segs = getSegments()
	if segs then
		for i = 1, #segs do
			M:UpsertCombat(segs[i])
		end
		M:TrimRamToLast()
	end
	-- PrepareTablesForSave honors overall_clear_logout (set in ApplyRamPolicy).
	M:RefreshIndex()
end

-- Cooltip: (_, fixedInstance, dbId) — not a method (no self).
function M.ShowArchived(_, instance, dbId)
	if not instance or not dbId then
		return
	end
	local combat = M:LoadCombatByDbId(dbId)
	if not combat then
		Details:Msg("DetailsHDB: failed to load archived segment " .. tostring(dbId))
		return
	end
	local segs = getSegments()
	if not segs then
		return
	end
	clearHydrateSlot()
	-- Ensure slot 1 exists so hydrate sits at 2.
	if not segs[1] then
		segs[1] = combat
		hydratedDbId = dbId
		instance:SetSegment(1, true)
		return
	end
	segs[HYDRATE_SLOT] = combat
	hydratedDbId = dbId
	instance:SetSegment(HYDRATE_SLOT, true)
end

function M:InjectArchiveMenu(gameCooltip, instance)
	if not M:IsReady() or not gameCooltip or not instance then
		return
	end
	M:RefreshIndex()
	if #M.index == 0 then
		return
	end
	gameCooltip:AddLine("$div", nil, nil, -5, -13)
	gameCooltip:AddLine("Archive (HDB)", _, 1, "orange")
	gameCooltip:AddIcon([[Interface\AddOns\Details\images\icons]], "main", "left", 16, 12, 0.02734375, 0.11328125, 0.19140625, 0.3125)
	local maxShow = math.min(#M.index, INDEX_LIMIT)
	for i = 1, maxShow do
		local row = M.index[i]
		local mins = floor((row.duration or 0) / 60)
		local secs = floor((row.duration or 0) % 60)
		local suffix = string.format(" (%dm %ds)", mins, secs)
		local color = row.is_boss == 1 and "yellow" or (row.is_trash == 1 and "silver" or "white")
		gameCooltip:AddLine((row.label or "combat") .. suffix, _, 1, color)
		gameCooltip:AddMenu(1, M.ShowArchived, row.id)
		gameCooltip:AddIcon([[Interface\QUESTFRAME\UI-Quest-BulletPoint]], "main", "left", 16, 16)
	end
end

local function migrateFromSV()
	local key = "details_migrated_" .. realmName() .. "_" .. charName()
	if getMeta(key) == "1" then
		return
	end
	local segs = getSegments()
	if not segs or #segs == 0 then
		setMeta(key, "1")
		return
	end
	local n = #segs
	dbLib:Execute(handle, "BEGIN;")
	for i = 1, n do
		M:UpsertCombat(segs[i])
	end
	dbLib:Execute(handle, "COMMIT;")
	-- Keep only last in RAM after migration.
	while #segs > 1 do
		local oldest = segs[#segs]
		table.remove(segs, #segs)
		destroyCombatSafe(oldest)
	end
	setMeta(key, "1")
	setMeta("schema_version", SCHEMA_VERSION)
	Details:Msg("DetailsHDB: migrated " .. tostring(n) .. " segment(s) → RavenHistory.db")
end

local function hookAddCombat()
	if M._hookedAdd then
		return
	end
	local orig = Details222.Combat and Details222.Combat.AddCombat
	if type(orig) ~= "function" then
		return
	end
	M._hookedAdd = true
	Details222.Combat.AddCombat = function(combatToBeAdded)
		M:OnBeforeAddCombat()
		local ok, err = pcall(orig, combatToBeAdded)
		M:OnAfterAddCombat()
		if not ok then
			error(err)
		end
	end
end

local function hookSaveConfig()
	if M._hookedSave then
		return
	end
	local orig = Details.SaveConfig
	if type(orig) ~= "function" then
		return
	end
	M._hookedSave = true
	function Details:SaveConfig(...)
		M:BeforeSave()
		return orig(self, ...)
	end
end

function M:Init()
	if M.ready then
		return true
	end
	if not M:Available() then
		return false
	end
	if not resolveCodecs() then
		return false
	end
	dbLib = dbLib or resolveLib()
	local h, err = dbLib:Handle(DB_FILE)
	if not h then
		Details:Msg("DetailsHDB: open failed: " .. tostring(err))
		return false
	end
	handle = h
	if not ensureSchema() then
		Details:Msg("DetailsHDB: schema failed")
		return false
	end
	M.ready = true
	setMeta("schema_version", SCHEMA_VERSION)
	M:ApplyRamPolicy()
	migrateFromSV()
	M:TrimRamToLast()
	-- Overall keeps copies of actors from every segment — wipe it or RAM stays fat.
	if Details.tabela_historico and Details.tabela_historico.ResetOverallData then
		pcall(function()
			Details.tabela_historico:ResetOverallData()
		end)
	elseif Details.combate and Details.combate.NovaTabela then
		Details.tabela_overall = Details.combate:NovaTabela()
	end
	M:RefreshIndex()
	hookAddCombat()
	hookSaveConfig()
	if collectgarbage then
		collectgarbage("collect")
	end
	Details:Msg("DetailsHDB: ready (" .. DB_FILE .. "), RAM=last fight")
	return true
end

-- Boot after Details finishes startup (profiles + segments restored).
local boot = CreateFrame("Frame")
boot:RegisterEvent("PLAYER_LOGIN")
boot:SetScript("OnEvent", function(self, event)
	if event == "PLAYER_LOGIN" then
		self:UnregisterEvent("PLAYER_LOGIN")
		-- Wait until Details StartMeUp / CombatSegments have run.
		C_Timer.After(5, function()
			if not Details or not Details.tabela_historico then
				C_Timer.After(5, function()
					M:Init()
				end)
				return
			end
			M:Init()
		end)
	end
end)

-- Also listen for DETAILS_STARTED if CreateEventListener is available.
C_Timer.After(1, function()
	if Details and type(Details.CreateEventListener) == "function" then
		local listener = Details:CreateEventListener()
		if listener then
			listener:RegisterEvent("DETAILS_STARTED", function()
				M:Init()
			end)
		end
	end
end)
