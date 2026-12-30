-- DetailsHDBStore :: combat facts as SQL rows (no UI graph, no whole-fight blob)
-- Used by DetailsHDB.lua. Combat-only copy skips frames and minha_barra.

local Details = _G.Details
local addonName, Details222 = ...

local Store = {}
Details.DetailsHDBStore = Store

local SKIP_KEY = {
	owner = true,
	minha_barra = true,
	minha_tabela = true,
	displayName = true,
}

local function isFrame(v)
	return type(v) == "table" and type(v.GetObjectType) == "function"
end

local function isSpellContainer(v)
	return type(v) == "table" and type(v._ActorTable) == "table" and v._NameIndexTable == nil and not isFrame(v)
end

-- Combat-only deep copy. Frames and UI back-refs never enter the archive.
function Store.CopyCombat(value, seen)
	local t = type(value)
	if t == "function" or t == "userdata" or t == "thread" then
		return nil
	end
	if t ~= "table" then
		return value
	end
	if isFrame(value) then
		return nil
	end
	seen = seen or {}
	if seen[value] then
		return nil
	end
	seen[value] = true
	local out = {}
	for k, v in pairs(value) do
		local tk = type(k)
		if (tk == "string" or tk == "number") and not SKIP_KEY[k] then
			if k == "pets" and type(v) == "table" then
				local pets = {}
				for pk, pv in pairs(v) do
					if type(pv) ~= "table" or (not pv.nome and not pv.total) then
						local cv = Store.CopyCombat(pv, seen)
						if cv ~= nil then
							pets[pk] = cv
						end
					end
				end
				out[k] = pets
			else
				local cv = Store.CopyCombat(v, seen)
				if cv ~= nil then
					out[k] = cv
				end
			end
		end
	end
	return out
end

function Store.Extract(combatObject)
	if type(combatObject) ~= "table" then
		return nil
	end
	local headerSrc = {}
	for k, v in pairs(combatObject) do
		if k ~= 1 and k ~= 2 and k ~= 3 and k ~= 4 and k ~= 5 and k ~= "last_events_tables" then
			headerSrc[k] = v
		end
	end
	local extracted = {
		header = Store.CopyCombat(headerSrc),
		actors = {},
		spells = {},
		deaths = {},
	}
	for containerId = 1, 5 do
		local container = combatObject[containerId]
		if type(container) == "table" and type(container._ActorTable) == "table" then
			for idx, actor in ipairs(container._ActorTable) do
				if type(actor) == "table" and not isFrame(actor) then
					local actorSrc = {}
					for k, v in pairs(actor) do
						if not isSpellContainer(v) then
							actorSrc[k] = v
						end
					end
					extracted.actors[#extracted.actors + 1] = {
						container = containerId,
						idx = idx,
						nome = actor.nome,
						serial = actor.serial,
						body = Store.CopyCombat(actorSrc),
					}
					for bag, bagTable in pairs(actor) do
						if type(bag) == "string" and isSpellContainer(bagTable) then
							for spellId, spellTable in pairs(bagTable._ActorTable) do
								extracted.spells[#extracted.spells + 1] = {
									container = containerId,
									actor_idx = idx,
									bag = bag,
									spellid = tostring(spellId),
									tipo = bagTable.tipo,
									body = Store.CopyCombat(spellTable),
								}
							end
						end
					end
				end
			end
		end
	end
	if type(combatObject.last_events_tables) == "table" then
		for i, death in ipairs(combatObject.last_events_tables) do
			extracted.deaths[#extracted.deaths + 1] = {
				idx = i,
				body = Store.CopyCombat(death),
			}
		end
	end
	return extracted
end

function Store.EnsureSchema(dbLib, handle, sqlQuote, tableExists)
	dbLib:Execute(handle, "ALTER TABLE details_segment ADD COLUMN store TEXT;")
	dbLib:Execute(handle, "ALTER TABLE details_segment ADD COLUMN header TEXT;")
	dbLib:Execute(handle, [[CREATE TABLE IF NOT EXISTS details_actor (
  segment_id INTEGER NOT NULL,
  container INTEGER NOT NULL,
  idx INTEGER NOT NULL,
  nome TEXT,
  serial TEXT,
  body TEXT NOT NULL,
  PRIMARY KEY (segment_id, container, idx)
);]])
	dbLib:Execute(handle, [[CREATE TABLE IF NOT EXISTS details_spell (
  segment_id INTEGER NOT NULL,
  container INTEGER NOT NULL,
  actor_idx INTEGER NOT NULL,
  bag TEXT NOT NULL,
  spellid TEXT NOT NULL,
  tipo INTEGER,
  body TEXT NOT NULL,
  PRIMARY KEY (segment_id, container, actor_idx, bag, spellid)
);]])
	dbLib:Execute(handle, [[CREATE TABLE IF NOT EXISTS details_death (
  segment_id INTEGER NOT NULL,
  idx INTEGER NOT NULL,
  body TEXT NOT NULL,
  PRIMARY KEY (segment_id, idx)
);]])
	dbLib:Execute(handle, [[CREATE INDEX IF NOT EXISTS details_actor_seg ON details_actor(segment_id);]])
	dbLib:Execute(handle, [[CREATE INDEX IF NOT EXISTS details_spell_seg ON details_spell(segment_id);]])
	return tableExists("details_actor") and tableExists("details_spell") and tableExists("details_death")
end

local function encodeBody(serializer, value)
	if value == nil then
		return nil
	end
	local ok, ser = pcall(function()
		return serializer:Serialize(value)
	end)
	if ok and type(ser) == "string" then
		return ser
	end
	return nil
end

local function decodeBody(serializer, enc)
	if type(enc) ~= "string" or enc == "" then
		return nil
	end
	local ok, data = serializer:Deserialize(enc)
	if ok then
		return data
	end
	return nil
end

local function exec(dbLib, handle, sql)
	return dbLib:Execute(handle, sql) and true or false
end

-- One HearthDB Execute per row stalls combat end in a raid (~500-700 DLL round trips).
local INSERT_CHUNK = 48000

local function flushInsert(dbLib, handle, prefix, rows)
	if #rows == 0 then
		return true
	end
	local sql = prefix .. table.concat(rows, ",") .. ";"
	wipe(rows)
	return exec(dbLib, handle, sql)
end

local function pushInsert(dbLib, handle, prefix, rows, acc, value)
	if #rows > 0 and (acc[1] + 1 + #value) >= INSERT_CHUNK then
		if not flushInsert(dbLib, handle, prefix, rows) then
			return false, acc[1]
		end
		acc[1] = #prefix
	end
	rows[#rows + 1] = value
	if #rows == 1 then
		acc[1] = #prefix + #value
	else
		acc[1] = acc[1] + 1 + #value
	end
	return true, acc[1]
end

function Store.Save(dbLib, handle, sqlQuote, serializer, realm, charName, combatObject, meta)
	if not combatObject or not meta or not serializer then
		return false
	end
	local extracted = Store.Extract(combatObject)
	if not extracted or not extracted.header then
		return false
	end
	local headerEnc = encodeBody(serializer, extracted.header)
	if not headerEnc then
		return false
	end

	local existing = dbLib:Value(
		handle,
		"SELECT id FROM details_segment WHERE realm="
			.. sqlQuote(realm)
			.. " AND char="
			.. sqlQuote(charName)
			.. " AND combat_id="
			.. tostring(meta.combat_id)
			.. ";"
	)
	local segmentId = tonumber(existing)

	if not exec(dbLib, handle, "BEGIN;") then
		return false
	end

	local ok = true
	if segmentId then
		ok = exec(
			dbLib,
			handle,
			string.format(
				"UPDATE details_segment SET ended_at=%d, duration=%s, label=%s, is_boss=%d, is_trash=%d, payload=%s, store=%s, header=%s WHERE id=%d;",
				meta.ended_at,
				tostring(meta.duration or 0),
				sqlQuote(meta.label or ""),
				meta.is_boss or 0,
				meta.is_trash or 0,
				sqlQuote(""),
				sqlQuote("rows"),
				sqlQuote(headerEnc),
				segmentId
			)
		)
	else
		ok = exec(
			dbLib,
			handle,
			string.format(
				"INSERT INTO details_segment (realm, char, combat_id, ended_at, duration, label, is_boss, is_trash, payload, store, header) VALUES (%s, %s, %d, %d, %s, %s, %d, %d, %s, %s, %s);",
				sqlQuote(realm),
				sqlQuote(charName),
				meta.combat_id,
				meta.ended_at,
				tostring(meta.duration or 0),
				sqlQuote(meta.label or ""),
				meta.is_boss or 0,
				meta.is_trash or 0,
				sqlQuote(""),
				sqlQuote("rows"),
				sqlQuote(headerEnc)
			)
		)
		if ok then
			segmentId = tonumber(dbLib:Value(handle, "SELECT last_insert_rowid();"))
		end
	end

	if ok and segmentId then
		ok = exec(dbLib, handle, "DELETE FROM details_actor WHERE segment_id=" .. segmentId .. ";")
			and exec(dbLib, handle, "DELETE FROM details_spell WHERE segment_id=" .. segmentId .. ";")
			and exec(dbLib, handle, "DELETE FROM details_death WHERE segment_id=" .. segmentId .. ";")
	else
		ok = false
	end

	if ok then
		local prefix = "INSERT INTO details_actor (segment_id, container, idx, nome, serial, body) VALUES "
		local rows, acc = {}, { #prefix }
		for i = 1, #extracted.actors do
			local row = extracted.actors[i]
			local body = encodeBody(serializer, row.body or {})
			if not body then
				ok = false
				break
			end
			local value = string.format(
				"(%d, %d, %d, %s, %s, %s)",
				segmentId,
				row.container,
				row.idx,
				sqlQuote(row.nome or ""),
				sqlQuote(row.serial or ""),
				sqlQuote(body)
			)
			ok = pushInsert(dbLib, handle, prefix, rows, acc, value)
			if not ok then
				break
			end
		end
		if ok then
			ok = flushInsert(dbLib, handle, prefix, rows)
		end
	end

	if ok then
		local prefix = "INSERT INTO details_spell (segment_id, container, actor_idx, bag, spellid, tipo, body) VALUES "
		local rows, acc = {}, { #prefix }
		for i = 1, #extracted.spells do
			local row = extracted.spells[i]
			local body = encodeBody(serializer, row.body or {})
			if not body then
				ok = false
				break
			end
			local value = string.format(
				"(%d, %d, %d, %s, %s, %s, %s)",
				segmentId,
				row.container,
				row.actor_idx,
				sqlQuote(row.bag),
				sqlQuote(row.spellid),
				row.tipo and tostring(row.tipo) or "NULL",
				sqlQuote(body)
			)
			ok = pushInsert(dbLib, handle, prefix, rows, acc, value)
			if not ok then
				break
			end
		end
		if ok then
			ok = flushInsert(dbLib, handle, prefix, rows)
		end
	end

	if ok then
		local prefix = "INSERT INTO details_death (segment_id, idx, body) VALUES "
		local rows, acc = {}, { #prefix }
		for i = 1, #extracted.deaths do
			local row = extracted.deaths[i]
			local body = encodeBody(serializer, row.body or {})
			if not body then
				ok = false
				break
			end
			local value = string.format(
				"(%d, %d, %s)",
				segmentId,
				row.idx,
				sqlQuote(body)
			)
			ok = pushInsert(dbLib, handle, prefix, rows, acc, value)
			if not ok then
				break
			end
		end
		if ok then
			ok = flushInsert(dbLib, handle, prefix, rows)
		end
	end

	if ok then
		exec(dbLib, handle, "COMMIT;")
		return true
	end
	exec(dbLib, handle, "ROLLBACK;")
	return false
end

local function emptyContainer(containerId)
	return {
		tipo = containerId,
		_ActorTable = {},
		_NameIndexTable = {},
		need_refresh = true,
	}
end

function Store.Load(dbLib, handle, serializer, segmentId)
	segmentId = tonumber(segmentId)
	if not segmentId then
		return nil
	end
	local seg = dbLib:Row(
		handle,
		"SELECT store, header, payload FROM details_segment WHERE id=" .. segmentId .. ";"
	)
	if not seg then
		return nil
	end
	local storeKind = seg.store or seg[1]
	if storeKind ~= "rows" then
		return nil
	end
	local header = decodeBody(serializer, seg.header or seg[2])
	if type(header) ~= "table" then
		return nil
	end
	local combat = header
	for i = 1, 5 do
		combat[i] = emptyContainer(i)
	end

	local actors = dbLib:Query(
		handle,
		"SELECT container, idx, body FROM details_actor WHERE segment_id="
			.. segmentId
			.. " ORDER BY container, idx;"
	) or {}
	for i = 1, #actors do
		local r = actors[i]
		local containerId = tonumber(r.container or r[1]) or 1
		local idx = tonumber(r.idx or r[2]) or i
		local actor = decodeBody(serializer, r.body or r[3])
		if type(actor) == "table" then
			combat[containerId] = combat[containerId] or emptyContainer(containerId)
			combat[containerId]._ActorTable[idx] = actor
		end
	end

	local spells = dbLib:Query(
		handle,
		"SELECT container, actor_idx, bag, spellid, tipo, body FROM details_spell WHERE segment_id="
			.. segmentId
			.. ";"
	) or {}
	for i = 1, #spells do
		local r = spells[i]
		local containerId = tonumber(r.container or r[1]) or 1
		local actorIdx = tonumber(r.actor_idx or r[2]) or 1
		local bag = r.bag or r[3] or "spells"
		local spellId = tonumber(r.spellid or r[4]) or (r.spellid or r[4])
		local tipo = tonumber(r.tipo or r[5]) or containerId
		local spell = decodeBody(serializer, r.body or r[6])
		local actor = combat[containerId] and combat[containerId]._ActorTable[actorIdx]
		if type(actor) == "table" and spell ~= nil then
			if type(actor[bag]) ~= "table" then
				actor[bag] = { tipo = tipo, _ActorTable = {} }
			end
			actor[bag]._ActorTable[spellId] = spell
		end
	end

	combat.last_events_tables = {}
	local deaths = dbLib:Query(
		handle,
		"SELECT idx, body FROM details_death WHERE segment_id=" .. segmentId .. " ORDER BY idx;"
	) or {}
	for i = 1, #deaths do
		local r = deaths[i]
		local idx = tonumber(r.idx or r[1]) or i
		local death = decodeBody(serializer, r.body or r[2])
		if death ~= nil then
			combat.last_events_tables[idx] = death
		end
	end

	-- Fill holes so ipairs over actor tables stays contiguous.
	for c = 1, 5 do
		local list = combat[c] and combat[c]._ActorTable
		if type(list) == "table" then
			local packed = {}
			local maxIdx = 0
			for idx in pairs(list) do
				if type(idx) == "number" and idx > maxIdx then
					maxIdx = idx
				end
			end
			for idx = 1, maxIdx do
				if list[idx] then
					packed[#packed + 1] = list[idx]
				end
			end
			combat[c]._ActorTable = packed
		end
	end

	return combat
end

function Store.RefreshCombat(combat)
	if not combat or not Details.refresh then
		return combat
	end
	combat.__call = Details.call_combate
	pcall(Details.refresh.r_combate, Details.refresh, combat)
	for classType = 1, 5 do
		local container = combat[classType]
		if type(container) == "table" then
			container.need_refresh = true
			container._NameIndexTable = container._NameIndexTable or {}
			pcall(Details.refresh.r_container_combatentes, Details.refresh, container)
			local actorTable = container._ActorTable
			if type(actorTable) == "table" then
				for i = 1, #actorTable do
					local actor = actorTable[i]
					if type(actor) == "table" then
						if classType == 1 or classType == 5 then
							pcall(Details.refresh.r_atributo_damage, Details.refresh, actor)
						elseif classType == 2 then
							pcall(Details.refresh.r_atributo_heal, Details.refresh, actor)
						elseif classType == 3 then
							pcall(Details.refresh.r_atributo_energy, Details.refresh, actor)
						elseif classType == 4 then
							pcall(Details.refresh.r_atributo_misc, Details.refresh, actor)
						end
						if actor.ownerName and combat[classType] then
							local owner = combat(classType, actor.ownerName)
							if owner then
								actor.owner = owner
							end
						end
					end
				end
			end
		end
	end
	return combat
end
