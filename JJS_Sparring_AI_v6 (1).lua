--[[
	JJS Sparring AI v6  -  private-server sparring partner (executor script, phone friendly)

	NEW IN v6
	  * ABILITY KNOWLEDGE: every move gets a range class (close / mid / long, from the game's own data,
	    its name, then what it really hits at), its variants (R / Special, other remotes) and its best
	    combo.  Abilities are combo starters AND finishers (M1s > ability, ability > M1s, ability > ability).
	  * COMBOS: M1 x3 > jump > M1 (uppercut) > M1 on the way down (downslam), community combos for
	    Honored One / Vessel / Restless Gambler, and CHIPS: type or record your own combos in the Chips tab.
	  * FASTER: M1 speed adapts (faster while every swing lands), combos fire back-to-back, the AI
	    chases with a front dash if the enemy runs, and keeps combos short if they evade.
	  * BLOCK MANAGER: sees front dashes coming and M1 strings, holds the guard exactly as long as the
	    enemy keeps attacking, lets go, then counter-attacks at once.
	  * EVASIVE CANCEL: stunned + evasive bar full -> side / back dash out of it.
	  * MIMIC WITHOUT MISTAKES: recording only learns moves that connected (or defences that worked).
	    Anything that fails 7 times is dropped and not saved again.  Autosaves every 30 s.
	USE: Fight tab -> AI Fighter ON.  Test tab -> Detect slots / Find evasive bar / What the AI knows.
	HOTKEYS (PC only): RightCtrl = AI on/off   RightShift = hide/show panel
]]

local Players = game:GetService("Players")
local UIS = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")
local VIM
pcall(function() VIM = game:GetService("VirtualInputManager") end)
local LP = Players.LocalPlayer
local genv = (getgenv and getgenv()) or _G

if genv.JJS_AI_UNLOAD then pcall(genv.JJS_AI_UNLOAD) end

----------------------------------------------------------------------
-- config / constants
----------------------------------------------------------------------
local IS_MOBILE = UIS.TouchEnabled and not UIS.KeyboardEnabled
local TICK = 0.08          -- recorder + bot decision rate (must match)
local COMBO_GAP = 0.65     -- max seconds between presses to count as a combo
local FIGHT_RANGE = 60     -- studs: enemy this close = "in a fight" (recorder)
local CROWD_RANGE = 15     -- studs: enemies this close count as a crowd
local DIR = "JJS_AI"
local SERVICES = { "ReplicatedStorage", "Knit", "Knit", "Services" }

local cfg = {
	aggr = 6, reaction = 120, humanize = 12, explore = 10, learnRate = 45, learn = true,
	target = "",            -- comma list of name filters, blank = anything
	fightPlayers = true, fightNpcs = true,
	targetMode = 1,         -- 1 nearest, 2 lowest hp, 3 threat
	acquire = 200,          -- studs: ignore targets farther than this
	charName = "",          -- manual "my character" (blank = auto detect)
	playAs = "",            -- which character's data the AI uses (blank = auto)
	camLock = false, autosave = true, profile = "main",
	source = "remote",      -- what the recorder listens to: remote events | keys + mouse
	replay = "remote",      -- how learned remote moves are played: remote | touch
	ignore = "camera,update,debug,teleport", -- never record remotes whose name contains one of these
	m1Service = "GojoService", -- service that owns your M1 / punch remote
	variantRemote = "RightActivated,Special", -- extra remotes inside a move's RE folder = its variants
	train = false, combos = true, smartDef = true, predict = true,
	evade = true, chase = true, evadeName = "", slotMap = "",
	slot4 = "Twofold Kick",    -- name of the move in your 4th ability slot (as in Character.Moveset)
}
local MODES = { "Nearest", "Lowest HP", "Threat" }

----------------------------------------------------------------------
-- brain (everything that gets saved)
----------------------------------------------------------------------
local function newMind()
	return {
		fights = 0, wins = 0, losses = 0, samples = 0, lastUsed = 0,
		range = { sum = 0, n = 0 },
		actions = {}, -- [act] = {n, holdSum, holdN, gaps = {}, distSum, distN}
		policy = {},  -- [stateKey] = { none = n, [act] = n }
		moves = {},   -- [stateKey] = { toward/away/left/right/hold = n }
		combos = {},  -- ["m1>m1>Two"] = count
		trans = {},   -- [prev][next] = {n, gap}
		mult = {},    -- learned multipliers [stateKey][act]
		anims = {},   -- own action animation ids (character fingerprint)
		animNames = {},
		rem = {},     -- [act] = { p = remote path, n = argc, a = arg templates, rel = release remote, tap = {x, y}, role = ... }
		fu = {},      -- [prevAct][nextAct] = {n, hit}  follow-up success learned in fights
		cdl = {},     -- [act] = learned cooldown (seconds)
	reach = {},   -- [act]["b3"] = {n, h}  hit rate by distance band
	dmg = {},     -- [act] = {n, s}  damage dealt when it lands
	cmb = {},     -- [comboKey] = {steps, n, r, p0}  combo library + results
	def = {},     -- [enemyAnim][option] = {n, ok}  what worked against each enemy move
	ban = {},     -- things that failed 7 times: never re-added
	info = {},    -- [act] = {cls = close/mid/long, range}  what the game / name says about a move
	airs = {},    -- [act] = {n, h}  hit rate while I'm in the air
	m1gap = 0.28, m1res = {},  -- learned M1 speed
	}
end

local function newFoe()
	return { encounters = 0, lastSeen = 0, opp = {}, seq = {}, chainGap = 0, escapes = 0 } -- opp[animId] = {name, seen, hit, len, dur, hitT, rch}; seq[prev][next] = n
end

local function newBrain()
	return { version = 6, minds = {}, foes = {}, chips = {} }
end

local function normMind(d)
	local m = newMind()
	for k, v in pairs(m) do
		if type(d[k]) == type(v) then m[k] = d[k] end
	end
	return m
end

local function normFoe(d)
	local f = newFoe()
	for k, v in pairs(f) do
		if type(d[k]) == type(v) then f[k] = d[k] end
	end
	return f
end

local function normalizeBrain(d)
	local b = newBrain()
	if type(d.chips) == "table" then b.chips = d.chips end
	if type(d.minds) == "table" then
		for n, md in pairs(d.minds) do
			if type(md) == "table" then b.minds[n] = normMind(md) end
		end
		if type(d.foes) == "table" then
			for n, fd in pairs(d.foes) do
				if type(fd) == "table" then b.foes[n] = normFoe(fd) end
			end
		end
	elseif type(d.policy) == "table" then -- v1 profile -> one "Unknown" character
		b.minds.Unknown = normMind(d)
		if type(d.opp) == "table" then b.foes.Unknown = normFoe({ opp = d.opp }) end
	end
	return b
end

local Brain = newBrain()

local function getMind(name, create)
	local m = Brain.minds[name]
	if not m and create then
		m = newMind()
		Brain.minds[name] = m
	end
	return m
end

local function getFoe(name)
	local f = Brain.foes[name]
	if not f then
		f = newFoe()
		Brain.foes[name] = f
	end
	return f
end

----------------------------------------------------------------------
-- small utils
----------------------------------------------------------------------
local conns = {}
local function conn(c) conns[#conns + 1] = c return c end

local logLines = {}
local function log(msg)
	logLines[#logLines + 1] = os.date("%H:%M:%S") .. "  " .. tostring(msg)
	if #logLines > 60 then table.remove(logLines, 1) end
end

local function clamp(x, a, b) return math.max(a, math.min(b, x)) end

local function tsum(t)
	local s = 0
	for _, v in pairs(t) do s = s + v end
	return s
end

local function countKeys(t)
	local c = 0
	for _ in pairs(t) do c = c + 1 end
	return c
end

local function bump(t, k1, k2, n)
	local r = t[k1]
	if not r then r = {} t[k1] = r end
	r[k2] = (r[k2] or 0) + (n or 1)
end

local function jitter(x)
	local h = cfg.humanize / 100
	return x * (1 + (math.random() * 2 - 1) * h)
end

local function sortedKeys(t, score)
	local arr = {}
	for k, v in pairs(t) do arr[#arr + 1] = { k, score(v) } end
	table.sort(arr, function(a, b) return a[2] > b[2] end)
	return arr
end

local function getAct(m, act)
	local s = m.actions[act]
	if not s then
		s = { n = 0, holdSum = 0, holdN = 0, gaps = {}, distSum = 0, distN = 0 }
		m.actions[act] = s
	end
	return s
end

-- what kind of move is this?  m1 | block | dash | ult | ability | other
local function roleOf(m, act)
	if act == "JUMP" then return "jump" end
	local d = m.rem[act]
	if not d then
		if act == "m1" then return "m1" end
		return "other"
	end
	if d.role then return d.role end
	local p = d.p or {}
	local n = #p
	local remote, svc = p[n] or "", p[n - 2] or ""
	local a1 = d.a and d.a[1]
	local role = "ability"
	if svc == "BlockService" then
		role = "block"
	elseif svc == "MovementService" then
		role = "dash"
	elseif remote == "Ultimate" then
		role = "ult"
	elseif remote == "Activated" and a1 and a1.t == "v" and type(a1.v) == "boolean" then
		role = (a1.v == true) and "m1a" or "m1"
	end
	d.role = role
	return role
end

local ROLE_HOLD = { block = 0.7 }
local ROLE_CD = { m1 = 0.3, block = 0.9, dash = 0.8, ult = 8, ability = 2 }

local function cdOf(m, act)
	local c = m.cdl[act]
	if c then return c end
	local s = m.actions[act]
	if not s or #s.gaps < 3 then return ROLE_CD[roleOf(m, act)] or 0.3 end
	local g = {}
	for i, v in ipairs(s.gaps) do g[i] = v end
	table.sort(g)
	return math.min(g[math.max(1, math.ceil(#g * 0.2))], 15)
end

local function holdOf(m, act)
	local s = m.actions[act]
	if s and s.holdN > 0 then return clamp(s.holdSum / s.holdN, 0.04, 2.5) end
	return ROLE_HOLD[roleOf(m, act)] or 0.06
end

-- forget everything learned about one action (used when a remote turns out to be noise)
local function purgeAct(m, act)
	m.actions[act], m.rem[act], m.trans[act] = nil, nil, nil
	m.cdl[act], m.fu[act] = nil, nil
	for _, t in pairs(m.trans) do t[act] = nil end
	for _, t in pairs(m.fu) do t[act] = nil end
	for _, t in pairs(m.policy) do t[act] = nil end
	for _, t in pairs(m.mult) do t[act] = nil end
	local needle = ">" .. act .. ">"
	for k in pairs(m.combos) do
		if (">" .. k .. ">"):find(needle, 1, true) then m.combos[k] = nil end
	end
end

----------------------------------------------------------------------
-- world reading: animations, targets (players + NPCs), characters
----------------------------------------------------------------------
local ACTION_PRI = {
	[Enum.AnimationPriority.Action] = true,
	[Enum.AnimationPriority.Action2] = true,
	[Enum.AnimationPriority.Action3] = true,
	[Enum.AnimationPriority.Action4] = true,
}

-- returns (animId, animName, length, holding) of a currently playing attack-like animation
local function scanAnim(hum)
	local animator = hum:FindFirstChildOfClass("Animator")
	if not animator then return nil end
	local id, nm, len, hold
	for _, tr in ipairs(animator:GetPlayingAnimationTracks()) do
		if ACTION_PRI[tr.Priority] then
			if not tr.Looped and tr.WeightCurrent > 0.1 and tr.Length < 8 then
				if not id then
					local aid = tr.Animation and tr.Animation.AnimationId or ""
					local digits = aid:match("(%d+)%s*$")
					id, nm, len = (digits and digits:sub(-7) or tr.Name), tr.Name, tr.Length
				end
			elseif tr.Looped and tr.WeightCurrent > 0.4 then
				hold = true
			end
		end
	end
	return id, nm, len, hold
end

-- every action-priority animation that is playing right now (used to see if a move "reacted")
local function playingIds(hum)
	local ids = {}
	local animator = hum and hum:FindFirstChildOfClass("Animator")
	if animator then
		for _, tr in ipairs(animator:GetPlayingAnimationTracks()) do
			if ACTION_PRI[tr.Priority] and tr.WeightCurrent > 0.05 then
				local id = tr.Animation and tr.Animation.AnimationId or tr.Name
				ids[id] = true
			end
		end
	end
	return ids
end

-- NPC / dummy tracking (every Humanoid that isn't a player character)
local npcHums = {}
task.spawn(function()
	local n = 0
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("Humanoid") then npcHums[d] = true end
		n = n + 1
		if n % 3000 == 0 then task.wait() end
	end
end)
conn(workspace.DescendantAdded:Connect(function(d)
	if d:IsA("Humanoid") then npcHums[d] = true end
end))

local function parseNames(s)
	local t = {}
	for tok in tostring(s):gmatch("[^,]+") do
		tok = tok:match("^%s*(.-)%s*$"):lower()
		if tok ~= "" then t[#t + 1] = tok end
	end
	return t
end

local function matchTokens(tokens, a, b)
	local la, lb = a:lower(), b and b:lower() or ""
	for _, tok in ipairs(tokens) do
		if la:find(tok, 1, true) or lb:find(tok, 1, true) then return true end
	end
	return false
end

local function listTargets(maxD)
	local me = LP.Character
	local mr = me and me:FindFirstChild("HumanoidRootPart")
	if not mr then return {} end
	local tokens = parseNames(cfg.target)
	local out = {}
	local function consider(model, hum, player)
		if model == me or hum.Health <= 0 then return end
		local r = model:FindFirstChild("HumanoidRootPart")
		if not r then return end
		local name = player and player.Name or model.Name
		if #tokens > 0 and not matchTokens(tokens, name, player and player.DisplayName) then return end
		local d = (r.Position - mr.Position).Magnitude
		if d <= maxD then
			out[#out + 1] = { ch = model, hum = hum, root = r, dist = d, player = player, name = name }
		end
	end
	if cfg.fightPlayers then
		for _, p in ipairs(Players:GetPlayers()) do
			if p ~= LP and p.Character then
				local h = p.Character:FindFirstChildOfClass("Humanoid")
				if h then consider(p.Character, h, p) end
			end
		end
	end
	if cfg.fightNpcs then
		for h in pairs(npcHums) do
			if not h:IsDescendantOf(workspace) then
				npcHums[h] = nil
			else
				local model = h.Parent
				if model and model:IsA("Model") and not Players:GetPlayerFromCharacter(model) then
					consider(model, h, nil)
				end
			end
		end
	end
	table.sort(out, function(a, b) return a.dist < b.dist end)
	return out
end

local tcache = { t = -1, list = {} }
local function getTargets()
	local now = os.clock()
	if now - tcache.t >= 0.1 then
		tcache.list = listTargets(math.max(cfg.acquire, FIGHT_RANGE))
		tcache.t = now
	end
	return tcache.list
end

local function countNear(list, d)
	local c = 0
	for _, e in ipairs(list) do
		if e.dist <= d then c = c + 1 end
	end
	return c
end

-- character identification --------------------------------------------------
local idc = setmetatable({}, { __mode = "k" }) -- [model] = {anims, name, src, t}
local CHAR_KEYS = { "character", "char", "moveset", "class", "hero", "style", "fighter", "selected" }

local function observe(model, id)
	local r = idc[model]
	if not r then r = { anims = {}, t = -99 } idc[model] = r end
	r.anims[id] = true
end

local function scanFor(inst)
	if not inst then return nil end
	for k, v in pairs(inst:GetAttributes()) do
		if type(v) == "string" and v ~= "" then
			local lk = k:lower()
			for _, p in ipairs(CHAR_KEYS) do
				if lk:find(p, 1, true) then return v end
			end
		end
	end
	for _, c in ipairs(inst:GetChildren()) do
		if c:IsA("StringValue") and c.Value ~= "" then
			local lk = c.Name:lower()
			for _, p in ipairs(CHAR_KEYS) do
				if lk:find(p, 1, true) then return c.Value end
			end
		end
	end
	return nil
end

local function detectByName(player, model)
	local n = scanFor(player) or scanFor(model)
	if n then return n end
	if player then
		for _, nm in ipairs({ "leaderstats", "Data", "Stats", "PlayerData", "Settings" }) do
			local f = player:FindFirstChild(nm)
			if f then
				n = scanFor(f)
				if n then return n end
			end
		end
	end
	return nil
end

-- JJS keeps every skill of the character in Character.Moveset -> that list identifies the character
local function movesetName(model)
	local ms = model:FindFirstChild("Moveset")
	if not ms then return nil end
	local names = {}
	for _, c in ipairs(ms:GetChildren()) do names[#names + 1] = c.Name end
	if #names == 0 then return nil end
	table.sort(names)
	local s = table.concat(names, "+")
	if #s > 40 then s = s:sub(1, 40) .. "~" .. #names end
	return s
end

-- match observed animation ids against known characters' movesets
local function fingerprint(animSet)
	local best, bestScore = nil, 0
	for name, m in pairs(Brain.minds) do
		local s = 0
		for id in pairs(animSet) do
			if m.anims[id] then
				local owners = 0
				for _, mm in pairs(Brain.minds) do
					if mm.anims[id] then owners = owners + 1 end
				end
				s = s + 1 / owners
			end
		end
		if s > bestScore then best, bestScore = name, s end
	end
	if best and bestScore >= 1.5 then return best end
	return nil
end

local function identify(model, player)
	if not model then return "Unknown" end
	local r = idc[model]
	if not r then r = { anims = {}, t = -99 } idc[model] = r end
	local now = os.clock()
	if r.name and (r.src == "attr" or r.src == "moveset") then return r.name end
	if r.name and now - r.t < 3 then return r.name end
	r.t = now
	local n = detectByName(player, model)
	if n then r.name, r.src = n, "attr" return n end
	local ms = movesetName(model)
	if ms then r.name, r.src = ms, "moveset" return ms end
	if not player then
		r.name, r.src = model.Name, "npc"
		return r.name
	end
	local fp = fingerprint(r.anims)
	if fp then r.name, r.src = fp, "anim" return fp end
	r.name = r.name or "Unknown"
	r.src = r.src or "none"
	return r.name
end

local function entityChar(e) return identify(e.ch, e.player) end

local myChar = { name = "Unknown", src = "none" }
local function refreshMyChar()
	if cfg.charName ~= "" then
		myChar.name, myChar.src = cfg.charName, "manual"
		return
	end
	local ch = LP.Character
	if not ch then return end
	myChar.name = identify(ch, LP)
	local r = idc[ch]
	myChar.src = r and r.src or "none"
end

local foeSeen = setmetatable({}, { __mode = "k" })
local function noteFoe(e)
	if foeSeen[e.ch] then return end
	foeSeen[e.ch] = true
	local f = getFoe(entityChar(e))
	f.encounters = f.encounters + 1
	f.lastSeen = os.time()
end

----------------------------------------------------------------------
-- fight state
----------------------------------------------------------------------
local attrCache = setmetatable({}, { __mode = "k" }) -- [enemy model] = {t, block}
local function readState(meChar, enChar)
	local mh = meChar:FindFirstChildOfClass("Humanoid")
	local eh = enChar:FindFirstChildOfClass("Humanoid")
	local mr = meChar:FindFirstChild("HumanoidRootPart")
	local er = enChar:FindFirstChild("HumanoidRootPart")
	if not (mh and eh and mr and er) then return nil end
	local d = er.Position - mr.Position
	local flat = Vector3.new(d.X, 0, d.Z)
	local ev, mv = er.AssemblyLinearVelocity, mr.AssemblyLinearVelocity
	-- where will we both be when a move started now actually connects (~0.18 s)?
	local pd = Vector3.new(d.X + (ev.X - mv.X) * 0.18, 0, d.Z + (ev.Z - mv.Z) * 0.18).Magnitude
	local etow = 0 -- how fast the enemy is coming at me
	if flat.Magnitude > 0.1 then
		local u = flat.Unit
		etow = -(ev.X * u.X + ev.Z * u.Z)
	end
	local st = {
		mh = mh, eh = eh, mr = mr, er = er, flat = flat, dist = flat.Magnitude, pdist = pd, dy = d.Y,
		myHp = mh.Health / math.max(mh.MaxHealth, 1),
		enHp = eh.Health / math.max(eh.MaxHealth, 1),
		es = "idle", crowd = 0, espd = Vector3.new(ev.X, 0, ev.Z).Magnitude, etow = etow,
	}
	if math.abs(ev.Y) > 18 then st.es = "air" end
	local id, nm, len, hold = scanAnim(eh)
	if id then
		st.es, st.anim, st.animName, st.alen = "atk", id, nm, len
		observe(enChar, id)
	end
	st.eBlk = hold or false
	local now = os.clock()
	local ac = attrCache[enChar]
	if not ac or now - ac.t > 0.25 then
		ac = { t = now, block = false }
		attrCache[enChar] = ac
		for k, v in pairs(enChar:GetAttributes()) do
			if v == true and k:lower():find("block", 1, true) then ac.block = true break end
		end
	end
	if ac.block then st.eBlk = true end
	return st
end

-- returns coarse (with crowd tag), fine (adds enemy animation), base (no crowd tag)
local function makeKeys(st, es, anim)
	local d = st.dist
	local db = (d <= 7 and "c") or (d <= 16 and "m") or (d <= 35 and "f") or "x"
	local diff = st.myHp - st.enHp
	local hb = (diff > 0.2 and "lead") or (diff < -0.2 and "trail") or "even"
	local base = db .. "|" .. es .. "|" .. hb
	local coarse = (st.crowd >= 2) and (base .. "|g") or base
	local fine = (es == "atk" and anim) and (coarse .. "|" .. anim) or nil
	return coarse, fine, base
end

-- reads what each enemy does (attack animations, dashes): how dangerous each move is, when it
-- connects, how far it reaches, how long it lasts, whether it comes in strings - and what the
-- enemy tends to do next
local ET = setmetatable({}, { __mode = "k" })
local function ewma(old, x, a)
	if not old then return x end
	return old + (x - old) * (a or 0.35)
end
local function trackOpponent(st, now)
	local ent = st.entity
	if not ent then return nil end
	local E = ET[ent.ch]
	if not E then
		E = { key = "I", t = 0, endT = 0, dashT = -9, ended = false, hitDone = false, chain = 0 }
		ET[ent.ch] = E
	end
	local foe = getFoe(entityChar(ent))
	local cur = st.anim
	local function event(key)
		local row = foe.seq[E.key]
		if not row then row = {} foe.seq[E.key] = row end
		row[key] = (row[key] or 0) + 1
		E.key = key
	end
	if cur and cur ~= E.anim then -- a new enemy attack starts
		if E.ended then -- attacks that follow each other fast are an M1 string
			local gap = now - E.endT
			if gap < 0.9 then
				E.chain = (E.chain or 0) + 1
				foe.chainGap = (foe.chainGap and foe.chainGap > 0) and (foe.chainGap + (gap - foe.chainGap) * 0.3) or gap
			else
				E.chain = 0
			end
		end
		event("A" .. cur)
		E.anim, E.t, E.hitDone, E.hp0 = cur, now, false, st.myHp
		local o = foe.opp[cur]
		if not o then
			o = { name = st.animName or "?", seen = 0, hit = 0 }
			foe.opp[cur] = o
		end
		o.seen = o.seen + 1
		if st.alen then o.len = ewma(o.len, st.alen) end
		E.o = o
	elseif not cur and E.anim then -- it ended
		if E.o then E.o.dur = ewma(E.o.dur, now - E.t) end
		E.anim, E.endT, E.ended = nil, now, true
	end
	if not cur and (st.espd or 0) > 40 and now - E.dashT > 0.8 then -- a dash
		E.dashT = now
		event("D")
		if (st.etow or 0) > 32 and st.dist < 26 then -- ... straight at me: block it, then punish
			E.dashIn = { t = now, eta = clamp((st.dist - 4) / math.max(st.etow, 1), 0.05, 0.9) }
		end
	end
	if E.anim and not E.hitDone and E.o and st.myHp < E.hp0 - 0.012 then -- it connected
		E.hitDone = true
		E.o.hit = E.o.hit + 1
		E.o.hitT = ewma(E.o.hitT, now - E.t)
		E.o.rch = ewma(E.o.rch, st.dist)
	end
	return E, foe
end

----------------------------------------------------------------------
-- REMOTE LAYER: turn the game's remote calls into saved "moves" and fire them again later
----------------------------------------------------------------------
local selfFire = false -- true while THIS script fires remotes (so the recorder hook ignores them)
local blocked = setmetatable({}, { __mode = "k" }) -- [def] = os.clock() until which a broken move is skipped

local function pathOf(inst) -- names from the top-level service down to inst
	local t, cur = {}, inst
	while cur and cur ~= game do
		table.insert(t, 1, cur.Name)
		cur = cur.Parent
	end
	return t
end

local function relNames(inst, base) -- names from base (excluded) down to inst
	local t, cur = {}, inst
	while cur and cur ~= base do
		table.insert(t, 1, cur.Name)
		cur = cur.Parent
	end
	return t
end

local function walkNames(base, names)
	local cur = base
	for _, n in ipairs(names) do
		if not cur then return nil end
		cur = cur:FindFirstChild(n)
	end
	return cur
end

local function resolvePath(names)
	local first = names[1]
	if not first then return nil end
	local root
	pcall(function() root = game:GetService(first) end)
	if not root then root = game:FindFirstChild(first) end
	return walkNames(root, { table.unpack(names, 2) })
end

local function charOf(inst) -- the character model (has a Humanoid) that inst belongs to
	local cur = inst
	while cur and cur ~= workspace and cur ~= game do
		if cur:IsA("Model") and cur:FindFirstChildOfClass("Humanoid") then return cur end
		cur = cur.Parent
	end
	return nil
end

local function timeKind(n) -- numbers that are really "the time right now"
	if n < 1e6 then return nil end
	local ok, st = pcall(function() return workspace:GetServerTimeNow() end)
	if ok and st and math.abs(n - st) < 5 then return "server" end
	if math.abs(n - tick()) < 5 then return "tick" end
	return nil
end

-- one remote argument -> plain saveable data
local function encodeArg(v, depth)
	depth = depth or 0
	local tv = typeof(v)
	if v == nil then return { t = "nil" } end
	if tv == "boolean" or tv == "string" then return { t = "v", v = v } end
	if tv == "number" then
		if v ~= v or v == math.huge or v == -math.huge then return { t = "nil" } end
		local k = timeKind(v)
		if k then return { t = "now", k = k } end
		return { t = "v", v = v }
	end
	if tv == "Instance" then
		local me = LP.Character
		if me and (v == me or v:IsDescendantOf(me)) then return { t = "mine", p = relNames(v, me) } end
		local ch = charOf(v)
		if ch then return { t = "foe", p = relNames(v, ch) } end
		return { t = "path", p = pathOf(v) }
	end
	if tv == "Vector3" then return { t = "aim" } end
	if tv == "CFrame" then return { t = "aimcf" } end
	if tv == "EnumItem" then return { t = "enum", e = tostring(v) } end
	if tv == "table" and depth < 2 then
		local out = {}
		for k, x in pairs(v) do
			local tk = type(k)
			if (tk ~= "string" and tk ~= "number") or #out >= 24 then return { t = "bad" } end
			out[#out + 1] = { k = k, a = encodeArg(x, depth + 1) }
		end
		return { t = "tbl", v = out }
	end
	return { t = "bad" }
end

-- saved data -> real argument. ctx.foe = the character we are fighting, ctx.aim = its position
local function decodeArg(a, ctx)
	local t = a.t
	if t == "v" then return a.v end
	if t == "mine" then return walkNames(LP.Character, a.p or {}) end
	if t == "foe" then return walkNames(ctx.foe, a.p or {}) end
	if t == "path" then return resolvePath(a.p or {}) end
	if t == "now" then
		if a.k == "server" then return workspace:GetServerTimeNow() end
		return tick()
	end
	if t == "aim" then return ctx.aim end
	if t == "aimcf" then
		if ctx.aim then return CFrame.new(ctx.aim) end
		return nil
	end
	if t == "enum" then
		local en, item = tostring(a.e):match("^Enum%.(%w+)%.(%w+)$")
		if en and item then
			local ok, v = pcall(function() return Enum[en][item] end)
			if ok then return v end
		end
		return nil
	end
	if t == "tbl" then
		local out = {}
		for _, kv in ipairs(a.v or {}) do out[kv.k] = decodeArg(kv.a, ctx) end
		return out
	end
	return nil
end

local function buildArgs(def, foe)
	local ctx = { foe = foe }
	if foe then
		local root = foe:FindFirstChild("HumanoidRootPart")
		if root then ctx.aim = root.Position end
	end
	local list = def.a or {}
	local n = def.n or #list
	local out = { n = n }
	for i = 1, n do
		local a = list[i]
		if a then out[i] = decodeArg(a, ctx) end
	end
	return out
end

-- readable name for a remote: ...Services.BlockService.RE.Activated -> "Block.Activated"
local function shortName(path)
	local n = #path
	local remote = path[n] or "?"
	local svc = path[n - 1] or ""
	if (svc == "RE" or svc == "RF" or svc == "Remotes" or svc == "Events") and path[n - 2] and path[n - 2] ~= "ReplicatedStorage" then
		svc = path[n - 2]
	end
	svc = tostring(svc)
	svc = (svc:gsub("Service$", ""))
	svc = (svc:gsub("Controller$", ""))
	return svc .. "." .. remote
end

-- boolean / short text / tiny number arguments tell variants apart: Dash("Back") vs Dash("Front")
local function sigOf(args, n)
	local parts = {}
	for i = 1, n do
		local a = args[i]
		if a and a.t == "v" then
			local v = a.v
			local tv = type(v)
			if tv == "boolean" then
				parts[#parts + 1] = tostring(v)
			elseif tv == "string" and #v <= 14 then
				parts[#parts + 1] = v
			elseif tv == "number" and v % 1 == 0 and v >= 0 and v <= 9 then
				parts[#parts + 1] = tostring(v)
			end
		end
	end
	if #parts == 0 then return "" end
	return "(" .. table.concat(parts, ",") .. ")"
end

local function makeKey(path, args, n)
	return shortName(path) .. sigOf(args, n)
end

local rinst = setmetatable({}, { __mode = "k" }) -- [def] = remote instance (never saved)

-- fire a saved remote move. foe = character model of the current target (or nil)
local function fireDef(def, foe)
	if not def or not def.p then return false, "no remote saved" end
	if def.bad then return false, "has arguments I can't copy" end
	local r = rinst[def]
	if not (r and r.Parent) then
		r = resolvePath(def.p)
		rinst[def] = r
	end
	if not r then
		blocked[def] = os.clock() + 4
		return false, "remote not found: " .. tostring(def.p[#def.p])
	end
	local args = buildArgs(def, foe)
	for i, a in ipairs(def.a or {}) do
		if args[i] == nil then
			if a.t == "mine" then
				blocked[def] = os.clock() + 4
				return false, "move not equipped: " .. tostring(a.p and a.p[#a.p])
			elseif a.t == "foe" then
				return false, "no target"
			end
		end
	end
	selfFire = true
	local ok, err = pcall(function() r:FireServer(table.unpack(args, 1, args.n)) end)
	selfFire = false
	return ok, err
end

-- touch replay (experimental): tap the screen spot learned while you pressed the button
local function tapXY(def)
	local tp = def and def.tap
	local cam = workspace.CurrentCamera
	if not (tp and cam) then return nil end
	local vs = cam.ViewportSize
	return tp.x * vs.X, tp.y * vs.Y
end

local function touchDown(def, id)
	if not VIM then return false, "no VirtualInputManager" end
	local x, y = tapXY(def)
	if not x then return false, "no screen spot learned" end
	return pcall(function() VIM:SendTouchEvent(id, 0, x, y) end)
end

local function touchUp(def, id)
	if not VIM then return end
	local x, y = tapXY(def)
	if not x then return end
	pcall(function() VIM:SendTouchEvent(id, 2, x, y) end)
end

----------------------------------------------------------------------
-- KNOWLEDGE: chip combos (typed or recorded), hotbar slots, community combos
----------------------------------------------------------------------
local KB = { chipRec = { on = false, steps = {}, gaps = {}, last = 0 } }
;(function()
-- move kits from the community combo guide (slot 1-4 on PC)
local KITS = {
	{ "Lapse Blue", "Reversal Red", "Rapid Punches", "Twofold Kick" },        -- Honored One
	{ "Cursed Strike", "Crushing Bow", "Divergent Fist", "Manji Kick" },      -- Vessel
	{ "Reserve Balls", "Shutter Doors", "Rough Energy", "Fever Breaker" },    -- Restless Gambler
}

-- combos from the JJS community (Pro Game Guides, PC bindings); used only if the character has all the moves
KB.community = {
	{ name = "Honored One 1", text = "m1 x4, rapid punches, twofold kicks, m1 x3, front dash, reversal red" },
	{ name = "Honored One 2", text = "reversal red, m1 x5, jump, twofold kicks, rapid punches, m1 x4, lapse blue" },
	{ name = "Honored One 3", text = "m1 x5, jump, rapid punches, twofold kicks, front dash, lapse blue, reversal red" },
	{ name = "Vessel 1", text = "cursed strike, m1 x4, crushing bow, m1 x4, cursed strike, m1 x3" },
	{ name = "Vessel 2", text = "cursed strike, m1 x4, front dash, m1 x4, divergent fist, manji kick, m1 x4, crushing bow" },
	{ name = "Vessel 3", text = "m1 x3, manji kick, m1 x4, cursed strike, jump, crushing bow" },
	{ name = "Gambler 1", text = "m1 x4, shutter doors, m1 x3, reserve balls, rough energy, front dash, m1 x5" },
	{ name = "Gambler 2", text = "reserve balls, m1 x4, rough energy, jump, fever breaker, m1 x4, shutter doors" },
	{ name = "Gambler 3", text = "m1 x4, shutter doors, reserve balls, front dash, rough energy" },
}

-- "Twofold Kicks" / "Twofold Kick" / "twofold kick" all become the same key
function KB.normName(s)
	s = tostring(s):lower():gsub("[^%a]", "")
	s = s:gsub("cursed", "curse"):gsub("blow", "bow"):gsub("s$", "")
	return s
end

-- "m1 3 times, ability 3, special R, ability 1, front dash, m1 x3, side dash, ability 2"  ->  step tokens
function KB.parseChip(text)
	local steps = {}
	local src = tostring(text):lower():gsub("[>;\n+]", ",")
	for item in src:gmatch("[^,]+") do
		local low = item:gsub("^%s+", ""):gsub("%s+$", "")
		if low ~= "" then
			local n = tonumber(low:match("x%s*(%d+)") or low:match("(%d+)%s*x") or low:match("(%d+)%s*times?")
				or low:match("m1%s*(%d+)") or low:match("(%d+)%s*m1"))
			if low:find("m1", 1, true) then
				for _ = 1, clamp(n or 1, 1, 9) do steps[#steps + 1] = "$M1" end
			elseif low:find("jump", 1, true) or low:find("space", 1, true) then
				steps[#steps + 1] = "JUMP"
			elseif low:find("land", 1, true) or low:find("descend", 1, true) or low:find("falling", 1, true) then
				steps[#steps + 1] = "DESC"
			elseif low:find("dash", 1, true) then
				local t = "$DASHF"
				if low:find("back", 1, true) then t = "$DASHB"
				elseif low:find("left", 1, true) then t = "$DASHL"
				elseif low:find("right", 1, true) then t = "$DASHR"
				elseif low:find("side", 1, true) then t = "$SIDE" end
				steps[#steps + 1] = t
			elseif low:find("block", 1, true) then
				steps[#steps + 1] = "$BLOCK"
			elseif low:find("wait", 1, true) then
				steps[#steps + 1] = "WAIT:" .. (tonumber(low:match("(%d*%.?%d+)")) or 0.3)
			elseif low:find("special", 1, true) or low == "r" then
				steps[#steps + 1] = "$R"
			else
				local slot = low:match("^(%d)$") or low:match("ability%s*(%d)") or low:match("skill%s*(%d)")
					or low:match("move%s*(%d)") or low:match("slot%s*(%d)") or low:match("^a(%d)$") or low:match("^(%d)%s*%(")
				local tok
				if slot then
					tok = "$SLOT:" .. slot
				else
					local nm = KB.normName((low:gsub("%b()", "")))
					if nm ~= "" then tok = "$N:" .. nm end
				end
				if tok then
					local r = tonumber(low:match("x%s*(%d+)") or low:match("(%d+)%s*x") or low:match("(%d+)%s*times?"))
					for _ = 1, clamp(r or 1, 1, 4) do steps[#steps + 1] = tok end
				end
			end
		end
	end
	-- "special R" + the next move = the R / special variant of that move
	local out, i = {}, 1
	while i <= #steps do
		local t, nx = steps[i], steps[i + 1]
		if t == "$R" and nx and (nx:sub(1, 6) == "$SLOT:" or nx:sub(1, 3) == "$N:") then
			out[#out + 1] = (nx:sub(1, 6) == "$SLOT:") and ("$SLOTR:" .. nx:sub(7)) or ("$NR:" .. nx:sub(4))
			i = i + 2
		else
			out[#out + 1] = t
			i = i + 1
		end
	end
	return out
end

-- chips are also kept in their own file so they survive a brain wipe
function KB.saveChips()
	if not (writefile and makefolder and isfolder) then return false end
	pcall(function() if not isfolder(DIR) then makefolder(DIR) end end)
	return (pcall(function() writefile(DIR .. "/chips.json", HttpService:JSONEncode(Brain.chips)) end))
end

function KB.loadChips()
	if not (readfile and isfile and isfile(DIR .. "/chips.json")) then return end
	local ok, data = pcall(function() return HttpService:JSONDecode(readfile(DIR .. "/chips.json")) end)
	if not (ok and type(data) == "table") then return end
	for _, c in ipairs(data) do
		if type(c) == "table" and c.name and type(c.steps) == "table" then
			local have = false
			for _, d in ipairs(Brain.chips) do
				if d.name == c.name then have = true break end
			end
			if not have then Brain.chips[#Brain.chips + 1] = c end
		end
	end
end

-- copies the saved chips into a character's combo list (enabled ones only)
function KB.chipsSync(m)
	local want = {}
	for _, c in ipairs(Brain.chips) do
		if c.on ~= false and type(c.steps) == "table" and #c.steps > 0 then
			local key = "chip:" .. c.name
			want[key] = true
			local e = m.cmb[key]
			if not e then
				m.cmb[key] = { steps = c.steps, gaps = c.gaps, n = 0, r = 0, p0 = 0.85, chip = true }
			else
				e.steps, e.gaps = c.steps, c.gaps
			end
		end
	end
	for key, e in pairs(m.cmb) do
		if e.chip and not want[key] then m.cmb[key] = nil end
	end
end

-- which move is in hotbar slot 1..9?  manual setting > hotbar labels > known kit > Moveset order
function KB.detectSlots()
	local ch = LP.Character
	local ms = ch and ch:FindFirstChild("Moveset")
	local names, byNorm = {}, {}
	if ms then
		for _, c in ipairs(ms:GetChildren()) do
			names[#names + 1] = c.Name
			byNorm[KB.normName(c.Name)] = c.Name
		end
	end
	local slots = {}
	for n, nm in cfg.slotMap:gmatch("(%d)%s*=%s*([^,]+)") do
		slots[tonumber(n)] = (nm:gsub("%s+$", ""))
	end
	if next(slots) then return slots, "manual" end
	local pg = LP:FindFirstChild("PlayerGui")
	if pg and #names > 0 then
		for _, d in ipairs(pg:GetDescendants()) do
			if (d:IsA("TextLabel") or d:IsA("TextButton")) and d.Text ~= "" then
				local nm = byNorm[KB.normName(d.Text)]
				if nm then
					local par = d.Parent
					local digit
					for _, s in ipairs(par and par:GetDescendants() or {}) do
						if (s:IsA("TextLabel") or s:IsA("TextButton")) and s.Text:match("^%s*%d%s*$") then
							digit = tonumber(s.Text:match("%d"))
							break
						end
					end
					digit = digit or tonumber(tostring(par and par.Name):match("^%D*(%d)%D*$"))
					if digit and not slots[digit] then slots[digit] = nm end
				end
			end
		end
		if next(slots) then return slots, "hotbar" end
	end
	for _, kit in ipairs(KITS) do
		local hit = 0
		for _, k in ipairs(kit) do
			if byNorm[KB.normName(k)] then hit = hit + 1 end
		end
		if hit >= 3 then
			for i, k in ipairs(kit) do slots[i] = byNorm[KB.normName(k)] end
			return slots, "known kit"
		end
	end
	for i, nm in ipairs(names) do
		if i <= 9 then slots[i] = nm end
	end
	return slots, "Moveset order"
end
end)() -- KB

----------------------------------------------------------------------
-- RECORDER
----------------------------------------------------------------------
local SKIP = {
	W = 1, A = 1, S = 1, D = 1, Tab = 1, Escape = 1, Slash = 1, Return = 1, Backquote = 1,
	RightControl = 1, RightShift = 1, Unknown = 1, Up = 1, Down = 1, Left = 1, Right = 1,
}

local function inputToAction(i)
	local t = i.UserInputType
	if t == Enum.UserInputType.MouseButton1 then return "m1" end
	if t == Enum.UserInputType.MouseButton2 then return "m2" end
	if t == Enum.UserInputType.Keyboard then
		local n = i.KeyCode.Name
		if not SKIP[n] then return n end
	end
	return nil
end

local rec = {
	on = false, acc = 0, events = 0, downAt = {}, lastPress = {}, prevAct = nil, prevT = 0,
	chain = {}, pendingActs = {}, fighting = false, counted = false, lastSeen = 0,
	lastEnHp = 1, saveAcc = 0, dirty = false,
	downAct = {},     -- [press remote path] = {act, t}  (pairs Activated with Deactivated)
	lastTouch = nil,  -- {x, y, t} of the newest finger-down (to learn where the buttons are)
	jumps = {},       -- jump times heard while recording
	pend = {}, chainHit = false, mistakes = 0, keys = nil, noneT = 0, lastPe = nil,
}
local rq = {} -- remote calls heard by the hook, waiting to be processed

local function recMind() return getMind(myChar.name, true) end

local function commitChain()
	if #rec.chain >= 2 then
		local m = recMind()
		local k = table.concat(rec.chain, ">")
		if rec.chainHit then -- only strings that actually connected are learned
			m.combos[k] = (m.combos[k] or 0) + 1
			if #rec.chain >= 3 and not m.cmb[k] and not m.ban[k] and countKeys(m.cmb) < 90 then
				local steps = {}
				for i, a in ipairs(rec.chain) do steps[i] = a end
				m.cmb[k] = { steps = steps, n = 0, r = 0, p0 = 0.8, rec = true }
			end
		else
			rec.mistakes = rec.mistakes + 1 -- a string that never connected is a mistake: not kept
		end
	end
	rec.chain, rec.chainHit = {}, false
end

local function recordPress(act, now)
	local m = recMind()
	local s = getAct(m, act)
	s.n = s.n + 1
	local lastT = rec.lastPress[act]
	if lastT then
		local g = now - lastT
		if g > 0.25 and g < 40 then
			s.gaps[#s.gaps + 1] = g
			if #s.gaps > 24 then table.remove(s.gaps, 1) end
		end
	end
	rec.lastPress[act] = now

	local en = getTargets()[1]
	local near = en and en.dist <= FIGHT_RANGE
	if near then
		s.distSum = s.distSum + en.dist
		s.distN = s.distN + 1
	end
	-- remember the situation: 0.7 s later we find out whether this press worked
	local ch = LP.Character
	local mh = ch and ch:FindFirstChildOfClass("Humanoid")
	local E = near and ET[en.ch] or nil
	local pe = {
		act = act, t = now, d = near and en.dist or nil, role = roleOf(m, act),
		en = near and en.hum.Health / math.max(en.hum.MaxHealth, 1) or 1,
		my = mh and mh.Health / math.max(mh.MaxHealth, 1) or 1,
		anim = E and E.anim or nil, keys = rec.keys, prev = rec.lastPe,
	}
	rec.pend[#rec.pend + 1] = pe
	rec.lastPe = pe

	if rec.prevAct and (now - rec.prevT) <= COMBO_GAP then
		rec.chain[#rec.chain + 1] = act
		if #rec.chain >= 8 then commitChain() end
	else
		commitChain()
		rec.chain = { act }
	end
	rec.prevAct, rec.prevT = act, now
	rec.pendingActs[#rec.pendingActs + 1] = act
	rec.events = rec.events + 1
	rec.dirty = true
	local cr = KB.chipRec -- chip recording: every press with the time since the last one
	if cr.on then
		cr.steps[#cr.steps + 1] = act
		cr.gaps[#cr.gaps + 1] = (cr.last > 0) and (now - cr.last) or 0
		cr.last = now
	end
end

-- a move pressed while another HOLD input (R / Special / block) is down is a variant form: "Special+Move"
local function pressRec(act, now)
	local m = recMind()
	local modAct, modT
	for _, dd in pairs(rec.downAct) do
		local d = m.rem[dd.act]
		if dd.act ~= act and d and d.rel and now - dd.t < 6 then modAct, modT = dd.act, dd.t break end
	end
	if not modAct then
		for k, t0 in pairs(rec.downAt) do
			if k ~= act and now - t0 < 6 then modAct, modT = k, t0 break end
		end
	end
	local isMove = roleOf(m, act) == "ability" or (not m.rem[act] and act ~= "m1" and act ~= "m2" and act ~= "JUMP")
	if modAct and isMove then
		local key = modAct .. "+" .. act
		if not m.rem[key] and not m.ban[key] then
			m.rem[key] = { mod = modAct, base = act, gap = clamp(now - modT, 0.05, 0.6), mh = math.max(0.5, holdOf(m, modAct)), role = "ability" }
			getAct(m, key)
			log("Learned variant form: " .. key)
		end
		if m.rem[key] then act = key end
	end
	recordPress(act, now)
end

local function rbin(d)
	for i, e in ipairs({ 3, 5, 7, 10, 14, 20, 30 }) do
		if d <= e then return i end
	end
	return 8
end

local function bumpPolicy(m, p)
	local k = p.keys
	if not k then return end
	bump(m.policy, k[1], p.act)
	if k[3] ~= k[1] then bump(m.policy, k[3], p.act) end
	if k[2] then bump(m.policy, k[2], p.act) end
end

-- 0.7 s after each of MY presses: did it connect / did the defence work?  Only successes are kept as
-- habits; misses still teach the distance table.  (= copy my moves, not my mistakes)
local function evalPend(m, st, now)
	local i = 1
	while i <= #rec.pend do
		local p = rec.pend[i]
		if now - p.t < 0.7 then
			i = i + 1
		else
			table.remove(rec.pend, i)
			local role = p.role
			local gain, loss = p.en - st.enHp, p.my - st.myHp
			local landed = gain > 0.003
			local good = false
			if role == "m1" or role == "m1a" or role == "ability" or role == "ult" then
				if p.d and (landed or not st.eBlk) then
					local s = m.reach[p.act]
					if not s then s = {} m.reach[p.act] = s end
					local k = "b" .. rbin(p.d)
					local c = s[k]
					if not c then c = { n = 0, h = 0 } s[k] = c end
					c.n = c.n + 1
					if landed then c.h = c.h + 1 end
				end
				if landed then
					local d = m.dmg[p.act]
					if not d then d = { n = 0, s = 0 } m.dmg[p.act] = d end
					d.n = d.n + 1
					d.s = d.s + gain
					bumpPolicy(m, p)
					good = true
				else
					rec.mistakes = rec.mistakes + 1
				end
			elseif role == "block" or role == "dash" or role == "jump" then
				good = loss < 0.012
				if p.anim then -- a reaction to an enemy attack: which defence worked against which move
					local opt = (role == "block" and "block") or (role == "jump" and "jump")
						or (p.act:find("(Back)", 1, true) and "dashBack") or (p.act:find("(Left)", 1, true) and "dashLeft")
						or (p.act:find("(Right)", 1, true) and "dashRight") or nil
					if opt then
						local t = m.def[p.anim]
						if not t then t = {} m.def[p.anim] = t end
						local c = t[opt]
						if not c then c = { n = 0, ok = 0, bad = 0 } t[opt] = c end
						c.n = c.n + 1
						if good then c.ok = c.ok + 1 end
					end
				end
				if good then bumpPolicy(m, p) end
			else
				good = true
				bumpPolicy(m, p)
			end
			p.landed = good
			-- the way I chain moves (and my timing) is only learned when both presses worked
			if good and p.prev and p.prev.landed and p.t - p.prev.t <= COMBO_GAP then
				local tr = m.trans[p.prev.act]
				if not tr then tr = {} m.trans[p.prev.act] = tr end
				local e = tr[p.act]
				if not e then e = { n = 0, gap = 0 } tr[p.act] = e end
				e.n = e.n + 1
				e.gap = e.gap + (p.t - p.prev.t)
			end
		end
	end
end

local function recorderTick(now)
	if now - rec.prevT > COMBO_GAP and #rec.chain > 0 then commitChain() end
	local acts = rec.pendingActs
	local jl = rec.jumps
	rec.jumps = {}
	rec.pendingActs = {}

	local me = LP.Character
	local mh = me and me:FindFirstChildOfClass("Humanoid")
	if not mh then return end
	local m = recMind()
	m.lastUsed = os.time()

	if mh.Health <= 0 then
		if rec.fighting and not rec.counted then m.losses = m.losses + 1 rec.counted = true end
		return
	end

	-- own moveset fingerprint (helps identify the character later)
	local aid, anm = scanAnim(mh)
	if aid then
		m.anims[aid] = (m.anims[aid] or 0) + 1
		m.animNames[aid] = anm
		observe(me, aid)
	end

	local list = getTargets()
	local en = list[1]
	if not en or en.dist > FIGHT_RANGE then
		if rec.fighting and not rec.counted and rec.lastEnHp < 0.2 then
			m.wins = m.wins + 1
			rec.counted = true
		end
		if rec.fighting and now - rec.lastSeen > 5 then rec.fighting = false end
		return
	end

	local st = readState(me, en.ch)
	if not st then return end
	st.entity = en
	st.crowd = countNear(list, CROWD_RANGE)
	if st.enHp < rec.lastEnHp - 0.003 and #rec.chain > 0 then rec.chainHit = true end
	rec.lastSeen, rec.lastEnHp = now, st.enHp
	if not rec.fighting then
		rec.fighting, rec.counted = true, false
		m.fights = m.fights + 1
		log("Fight detected - recording as " .. myChar.name)
	end
	noteFoe(en)
	trackOpponent(st, now)
	for _, t in ipairs(jl) do recordPress("JUMP", t) end

	local coarse, fine, base = makeKeys(st, st.es, st.anim)
	rec.keys = { coarse, fine, base }
	evalPend(m, st, now)
	rec.noneT = rec.noneT + 1
	if #acts == 0 and rec.noneT % 3 == 0 then -- doing nothing is part of the style too (1 tick in 3)
		bump(m.policy, coarse, "none")
		if base ~= coarse then bump(m.policy, base, "none") end
		if fine then bump(m.policy, fine, "none") end
	end

	-- movement habit relative to the enemy
	local vel = st.mr.AssemblyLinearVelocity
	local v = Vector3.new(vel.X, 0, vel.Z)
	local intent = "hold"
	if v.Magnitude > 3 and st.flat.Magnitude > 0.1 then
		local f = st.flat.Unit
		local r = f:Cross(Vector3.yAxis)
		local along, side = v:Dot(f), v:Dot(r)
		if math.abs(along) >= math.abs(side) then
			intent = along > 0 and "toward" or "away"
		else
			intent = side > 0 and "right" or "left"
		end
	end
	bump(m.moves, coarse, intent)
	if base ~= coarse then bump(m.moves, base, intent) end

	m.samples = m.samples + 1
	if st.dist <= 35 then
		m.range.sum = m.range.sum + st.dist
		m.range.n = m.range.n + 1
	end
	rec.dirty = true
end

----------------------------------------------------------------------
-- RECORDER (remote events): hook FireServer, then turn each call into a move
----------------------------------------------------------------------
local HOOK = genv.JJS_AI_HOOK
local hookState = "not installed"
local hookProbe, hookHit = nil, false
if HOOK and HOOK.ok then
	hookState = "ok"
elseif hookmetamethod and getnamecallmethod then
	local ok, err = pcall(function()
		local H = { ok = true }
		local wrap = newcclosure or function(f) return f end
		local old
		old = hookmetamethod(game, "__namecall", wrap(function(self, ...)
			local fn = H.fn
			if fn and getnamecallmethod() == "FireServer" then
				pcall(fn, self, ...)
				if setnamecallmethod then setnamecallmethod("FireServer") end
			end
			return old(self, ...)
		end))
		HOOK = H
		genv.JJS_AI_HOOK = H
	end)
	hookState = ok and "ok" or ("failed: " .. tostring(err))
else
	hookState = "missing (executor has no hookmetamethod)"
end

if HOOK and HOOK.ok then
	-- runs inside the hook: keep it tiny, no method calls on instances, just queue the call
	HOOK.fn = function(self, ...)
		if hookProbe and self == hookProbe then hookHit = true return end
		if selfFire or not rec.on or cfg.source ~= "remote" then return end
		if typeof(self) ~= "Instance" then return end
		local cn = self.ClassName
		if cn ~= "RemoteEvent" and cn ~= "UnreliableRemoteEvent" then return end
		if checkcaller and checkcaller() then return end
		if #rq < 300 then rq[#rq + 1] = { r = self, t = os.clock(), a = table.pack(...) } end
	end
end

local rcache = setmetatable({}, { __mode = "k" }) -- [remote] = {path, short, pkey, ok}
local rate, mute = {}, {}
local ignTokens = { src = nil, list = {} }

local function isIgnored(short)
	if ignTokens.src ~= cfg.ignore then
		ignTokens.src, ignTokens.list = cfg.ignore, parseNames(cfg.ignore)
	end
	local l = short:lower()
	for _, tok in ipairs(ignTokens.list) do
		if l:find(tok, 1, true) then return true end
	end
	return false
end

local function remoteInfo(remote)
	local ri = rcache[remote]
	if ri and ri.ign == cfg.ignore then return ri end
	if not ri then
		ri = {}
		if remote:IsDescendantOf(game) then
			ri.path = pathOf(remote)
			ri.short = shortName(ri.path)
			ri.pkey = table.concat(ri.path, "/")
		end
		rcache[remote] = ri
	end
	ri.ign = cfg.ignore
	ri.ok = ri.path ~= nil and not isIgnored(ri.short)
	return ri
end

local function ingestRemote(item)
	local remote, now, a = item.r, item.t, item.a
	local ri = remoteInfo(remote)
	if not ri.ok or mute[ri.pkey] then return end
	local m = recMind()

	-- remotes that fire many times a second (camera, position updates ...) are noise, not buttons
	local r = rate[ri.pkey]
	if not r or now - r.t0 > 1 then
		r = { t0 = now, n = 0 }
		rate[ri.pkey] = r
	end
	r.n = r.n + 1
	if r.n >= 8 then
		mute[ri.pkey] = true
		for act, def in pairs(m.rem) do
			if def.p and table.concat(def.p, "/") == ri.pkey then purgeAct(m, act) end
		end
		log("Muted noisy remote: " .. ri.short)
		return
	end

	local n = a.n
	-- "...Deactivated" = the finger was lifted: remember the release call and the hold time
	local base = remote.Name:match("^(.-)Deactivated$")
	if base then
		local ppath = {}
		for i, v in ipairs(ri.path) do ppath[i] = v end
		ppath[#ppath] = base .. "Activated"
		local pkey = table.concat(ppath, "/")
		local d = rec.downAct[pkey]
		if d and m.rem[d.act] then
			local relArgs = {}
			for i = 1, n do relArgs[i] = encodeArg(a[i]) end
			m.rem[d.act].rel = { p = ri.path, n = n, a = relArgs }
			local h = now - d.t
			if h > 0 and h < 8 then
				local s = getAct(m, d.act)
				s.holdSum, s.holdN = s.holdSum + h, s.holdN + 1
			end
			rec.downAct[pkey] = nil
		end
		return
	end

	local defArgs, bad = {}, false
	for i = 1, n do
		defArgs[i] = encodeArg(a[i])
		if defArgs[i].t == "bad" then bad = true end
	end
	local act = makeKey(ri.path, defArgs, n)
	local baseAct, k = act, 1
	while m.rem[act] and m.rem[act].p and table.concat(m.rem[act].p, "/") ~= ri.pkey do
		k = k + 1
		act = baseAct .. "#" .. k
	end
	local def = m.rem[act]
	if not def then
		def = {}
		m.rem[act] = def
		log("Learned move: " .. act)
	end
	def.p, def.n, def.a = ri.path, n, defArgs
	def.bad = bad or nil
	def.role = nil
	roleOf(m, act)

	-- where was the finger? (used by Replay: Touch)
	local lt, cam = rec.lastTouch, workspace.CurrentCamera
	if lt and cam and now - lt.t < 0.4 then
		local vs = cam.ViewportSize
		if vs.X > 0 and vs.Y > 0 then def.tap = { x = lt.x / vs.X, y = lt.y / vs.Y } end
	end

	rec.downAct[ri.pkey] = { act = act, t = now }
	pressRec(act, now)
end

----------------------------------------------------------------------
-- KNOWN MOVES: built from your Cobalt logs + everything in Character.Moveset
----------------------------------------------------------------------
local function RE(service, remote)
	return { "ReplicatedStorage", "Knit", "Knit", "Services", service, "RE", remote }
end
local A_FOE = { t = "foe", p = {} }                 -- the character we are fighting
local A_NIL = { t = "nil" }
local function A_V(v) return { t = "v", v = v } end
local function A_MOVE(name) return { t = "mine", p = { "Moveset", name } } end -- my Moveset item

-- { remote, arguments, release remote, role }
local KNOWN = {
	{ RE("BlockService", "Activated"), { A_FOE }, RE("BlockService", "Deactivated"), "block" },
	{ RE("MovementService", "Dash"), { A_V("Back") }, nil, "dash" },
	{ RE("MovementService", "Dash"), { A_V("Front") }, nil, "dash" },
	{ RE("MovementService", "Dash"), { A_V("Left") }, nil, "dash" },  -- side dashes: argument is a guess,
	{ RE("MovementService", "Dash"), { A_V("Right") }, nil, "dash" }, -- Test tab -> Test side dash tells you
	{ RE("GojoService", "Ultimate"), {}, nil, "ult" },
	{ RE("GojoService", "RightActivated"), { A_FOE }, nil, "ability" },
	{ RE("GojoService", "Chase"), { A_V(false), A_V("Front"), A_NIL }, nil, "ability" },
}

local warnedM1 = {}

local function reSvc(name) -- the RE folder of a service, or nil
	local svcs = resolvePath(SERVICES)
	local s = svcs and svcs:FindFirstChild(name)
	return s and s:FindFirstChild("RE")
end

local function addDef(m, path, args, rel, role)
	local n = #args
	local act = makeKey(path, args, n)
	if not m.rem[act] then
		m.rem[act] = { p = path, n = n, a = args, rel = rel and { p = rel, n = 0, a = {} } or nil, role = role }
		local s = getAct(m, act)
		s.n = math.max(s.n, 2)
		return act, true
	end
	if role and not m.rem[act].role then m.rem[act].role = role end
	return act, false
end

-- close / long range guess from a move's name (only a starting point: the REACH table replaces it)
local function classByName(name)
	local n = name:lower()
	for _, k in ipairs({ "kick", "punch", "strike", "fist", "palm", "grab", "claw", "stab", "chop", "elbow", "knee", "uppercut", "bow", "slam", "barrage", "rush" }) do
		if n:find(k, 1, true) then return "close" end
	end
	for _, k in ipairs({ "blue", "red", "purple", "beam", "blast", "ball", "wave", "shot", "cannon", "fire", "bolt", "ray", "orb", "arrow", "throw", "spear", "missile", "laser", "bullet" }) do
		if n:find(k, 1, true) then return "long" end
	end
	return nil
end

-- range / cooldown numbers the game keeps on the move itself (attributes or number values)
local function readMoveInfo(item)
	local info = {}
	local function scan(key, v)
		local l = tostring(key):lower()
		if type(v) == "number" then
			if l:find("range", 1, true) or l:find("dist", 1, true) or l:find("reach", 1, true) then info.range = v
			elseif l:find("cooldown", 1, true) or l == "cd" then info.cd = v end
		end
	end
	for k, v in pairs(item:GetAttributes()) do scan(k, v) end
	for _, c in ipairs(item:GetChildren()) do
		if c:IsA("NumberValue") or c:IsA("IntValue") then scan(c.Name, c.Value) end
	end
	return info
end

-- makes sure M1, air M1, Block, dashes and every Moveset ability (+ variants) exist in this profile
local function ensureCore(m)
	local added = 0
	for _, k in ipairs(KNOWN) do
		if resolvePath(k[1]) then
			local _, isNew = addDef(m, k[1], k[2], k[3], k[4])
			if isNew then added = added + 1 end
		end
	end

	local m1 = cfg.m1Service
	if m1 ~= "" then
		local re = reSvc(m1)
		if re and re:FindFirstChild("Activated") then
			local _, isNew = addDef(m, RE(m1, "Activated"), { A_V(false), A_FOE }, nil, "m1")
			if isNew then added = added + 1 end
			local _, airNew = addDef(m, RE(m1, "Activated"), { A_V(true), A_FOE }, nil, "m1a")
			if airNew then added = added + 1 end
		elseif not warnedM1[m1] then
			warnedM1[m1] = true
			log("M1 service '" .. m1 .. "' not found - set the right name in the Test tab")
		end
	end

	local ch = LP.Character
	local ms = ch and ch:FindFirstChild("Moveset")
	if ms then
		for _, item in ipairs(ms:GetChildren()) do
			local sname = (item.Name:gsub("[^%w]", "")) .. "Service"
			local re = reSvc(sname)
			if re and re:FindFirstChild("Activated") then
				local act, isNew = addDef(m, RE(sname, "Activated"), { A_MOVE(item.Name), A_NIL }, nil, "ability")
				if isNew then added = added + 1 end
				if not m.info[act] then -- is it a close-range move?  what does the game say about it?
					local mi = readMoveInfo(item)
					local cls = classByName(item.Name)
					if mi.range then cls = (mi.range <= 7 and "close") or (mi.range <= 14 and "mid") or "long" end
					m.info[act] = { cls = cls, range = mi.range }
					if mi.cd and mi.cd >= 0.3 and mi.cd <= 60 and not m.cdl[act] then m.cdl[act] = mi.cd * 1.03 end
				end
				for v in cfg.variantRemote:gmatch("[^,%s]+") do -- variants: other remotes inside the move's RE folder
					if v ~= "Activated" and v ~= "Deactivated" and re:FindFirstChild(v) then
						local vargs = (v == "RightActivated") and { A_FOE } or { A_MOVE(item.Name), A_NIL }
						local _, vNew = addDef(m, RE(sname, v), vargs, nil, "ability")
						if vNew then added = added + 1 end
					end
				end
			end
		end
	end
	if added > 0 then log(string.format("Moves ready: +%d (M1, block, dashes, Moveset abilities)", added)) end
	return added
end

local function findRole(m, role, pref)
	local best
	for act in pairs(m.rem) do
		if roleOf(m, act) == role then
			if pref and act:find(pref, 1, true) then return act end
			best = best or act
		end
	end
	return best
end

local function slotAct(m)
	local nm = (cfg.slot4:gsub("[^%w]", ""))
	if nm == "" then return nil end
	local act = nm .. ".Activated"
	if m.rem[act] then return act end
	return nil
end

----------------------------------------------------------------------
-- BOT v6: ability knowledge, faster combos, block manager, evasive cancel, enemy reading, strategy
----------------------------------------------------------------------
local bot = {
	on = false, pending = {}, held = {}, info = {}, lastFire = {}, intent = "-", intentAt = 0,
	nextAct = nil, nextAt = 0, depth = 0, nextDecideAt = 0, fired = 0, lastAct = "-", lastActT = 0,
	prevKeys = nil, prevMyHp = 1, status = "off", st = nil, view = nil, lastKeys = nil, lastErr = "",
	target = nil, retargetAt = 0, mind = nil, mindName = "-", mindNote = nil, mindAt = -99,
	touchN = 0, failMsg = "", testing = false, lastP = nil, hits = 0, resp = {}, okCount = 0,
	blockUntil = 0, coreAt = -99, script = nil, def = nil, defDone = nil, hurt = {},
	strafe = 1, strafeAt = 0, mode = "neutral", stratAt = 0, range = 4, rangeAt = 0,
	lastHitT = -99, hitSeen = -99, jumpAt = 0, antic = nil, punishUntil = 0, pred = "-", E = nil,
	slots = {}, slotsAt = -99, slotsHow = "-", blk = nil, incoming = nil, shortUntil = -9,
	forceAtk = false, evT = -9, evAt = -9, evasive = nil, evSrc = "-", stunSince = nil, stunWhy = "-",
	evOpt = nil, escSeen = nil, comboName = "-",
}
local releaseAll, pressAction, resolveBotMind, botStep, doJump, resolveTok, ensureCombos, hitProb
local runScriptOnce, abilityLines, findEvasive, isStunned
;(function()
local normName = KB.normName
local EDGES = { 3, 5, 7, 10, 14, 20, 30 }
-- chance that a move connects per distance band: <=3, <=5, <=7, <=10, <=14, <=20, <=30, farther
local PRIOR = {
	m1 = { 0.85, 0.85, 0.45, 0.08, 0.02, 0, 0, 0 },
	ability = { 0.5, 0.6, 0.6, 0.5, 0.4, 0.3, 0.15, 0.05 },
}
PRIOR.ult, PRIOR.m1a = PRIOR.ability, PRIOR.m1
-- known range class of a move (from the move's own data / name): close, mid or long range
local CLASS = {
	close = { 0.8, 0.8, 0.5, 0.1, 0.02, 0, 0, 0 },
	mid = { 0.3, 0.5, 0.7, 0.7, 0.5, 0.2, 0.05, 0 },
	long = { 0.1, 0.25, 0.4, 0.55, 0.6, 0.6, 0.4, 0.1 },
}
local AS = setmetatable({}, { __mode = "k" }) -- [def] = {ok, fail}: did this remote ever do anything?

local function binOf(d)
	for i = 1, #EDGES do
		if d <= EDGES[i] then return i end
	end
	return #EDGES + 1
end

-- learned (and prior) chance that `act` connects when thrown at distance d
function hitProb(m, act, d)
	local b = binOf(d)
	local dd = m.rem[act]
	local info = m.info[(dd and dd.base) or act]
	local pr = (info and info.cls and CLASS[info.cls]) or PRIOR[roleOf(m, act)]
	local p0 = pr and pr[b] or 0.3
	local s = m.reach[act]
	local c = s and s["b" .. b]
	if not c then return p0 end
	return (c.h + 2 * p0) / (c.n + 2)
end

-- distance where this move connects most often (and that chance)
local function bestRange(m, act)
	local best, bp = 4, -1
	for b = 1, #EDGES + 1 do
		local lo, hi = EDGES[b - 1] or 0, EDGES[b] or 36
		local c = (lo + hi) / 2
		local p = hitProb(m, act, c)
		if p >= bp - 0.03 then
			if p > bp then bp = p end
			best = c
		end
	end
	return best, bp
end

local function keyDown(name) pcall(function() if VIM then VIM:SendKeyEvent(true, Enum.KeyCode[name], false, game) end end) end
local function keyUp(name) pcall(function() if VIM then VIM:SendKeyEvent(false, Enum.KeyCode[name], false, game) end end) end
local function mouse(btn, down)
	pcall(function()
		if not VIM then return end
		local p = UIS:GetMouseLocation()
		VIM:SendMouseButtonEvent(p.X, p.Y, btn, down, game, 0)
	end)
end

local function release(act)
	local info = bot.info[act]
	bot.info[act] = nil
	local kind = info and info.kind or "key"
	if kind == "remote" then
		if info.def.rel then fireDef(info.def.rel, info.foe) end
	elseif kind == "touch" then
		touchUp(info.def, info.id)
	elseif act == "m1" then
		mouse(0, false)
	elseif act == "m2" then
		mouse(1, false)
	else
		keyUp(act)
	end
end

function releaseAll()
	local list = {}
	for act in pairs(bot.held) do list[#list + 1] = act end
	for _, act in ipairs(list) do release(act) end
	bot.held, bot.info, bot.blk, bot.blockUntil = {}, {}, nil, 0
end

local function noteFail(act, why)
	local msg = act .. ": " .. tostring(why)
	if msg ~= bot.failMsg then
		bot.failMsg = msg
		log("could not play " .. msg)
	end
end

function doJump()
	local ch = LP.Character
	local mh = ch and ch:FindFirstChildOfClass("Humanoid")
	if not mh or os.clock() - bot.jumpAt < 0.5 then return false end
	bot.jumpAt = os.clock()
	pcall(function() mh.Jump = true end)
	pcall(function() mh:ChangeState(Enum.HumanoidStateType.Jumping) end)
	return true
end

-- press an action: JUMP, a variant form (modifier + move), a learned remote move, or a plain key / mouse button
function pressAction(m, act, hold)
	if act == "JUMP" then return doJump(), "can't jump right now" end
	local def = m.rem[act]
	if def and def.mod then
		local ok1, why1 = pressAction(m, def.mod, def.mh or 0.5)
		task.delay(def.gap or 0.12, function() pressAction(m, def.base, holdOf(m, def.base)) end)
		return ok1, why1
	end
	local token = {}
	bot.held[act] = token
	local okAll, why = true, nil
	if def then
		local foe = bot.target and bot.target.ch or nil
		local done = false
		if cfg.replay == "touch" and def.tap then
			bot.touchN = bot.touchN + 1
			local id = 40 + bot.touchN % 6
			if touchDown(def, id) then
				bot.info[act] = { kind = "touch", def = def, id = id }
				done = true
			end
		end
		if not done then
			bot.info[act] = { kind = "remote", def = def, foe = foe }
			okAll, why = fireDef(def, foe)
			if not okAll then noteFail(act, why) end
		end
	else
		bot.info[act] = { kind = "key" }
		if act == "m1" then mouse(0, true) elseif act == "m2" then mouse(1, true) else keyDown(act) end
	end
	if okAll and roleOf(m, act) == "block" then bot.blockUntil = os.clock() + hold end
	task.delay(clamp(hold, 0.03, 4.5), function()
		if bot.held[act] == token then
			release(act)
			bot.held[act] = nil
		end
	end)
	return okAll, why
end

local function ready(m, act, now)
	if act == "JUMP" then return now - bot.jumpAt > 0.9 end
	if bot.held[act] then return false end
	local d = m.rem[act]
	if d then
		if (blocked[d] or 0) > now then return false end
		local s = AS[d]
		if s and s.fail >= 4 and s.ok == 0 then return false end
		if d.mod and not (ready(m, d.base, now) and ready(m, d.mod, now)) then return false end
	end
	return now - (bot.lastFire[act] or -99) >= cdOf(m, act) * 0.95
end

local function scaleMult(m, key, act, factor)
	if not key then return end
	local t = m.mult[key]
	if not t then t = {} m.mult[key] = t end
	t[act] = clamp((t[act] or 1) * factor, 0.2, 5)
end

local function scaleKeys(m, c, f, b, act, factor)
	scaleMult(m, c, act, factor)
	scaleMult(m, f, act, factor)
	if b ~= c then scaleMult(m, b, act, factor) end
end

local function fuScore(m, a, b)
	local t = m.fu[a]
	local e = t and t[b]
	if not e then return 0.5 end
	return (e.hit + 1) / (e.n + 2)
end

-- feedback only counts when hits are being detected at all (an invulnerable dummy teaches nothing)
local function feedbackWorks() return bot.hitSeen > os.clock() - 60 end

-- 0.7 s after a move: did it connect?  -> reach table, damage, follow-ups, M1 speed, state weights
local function learn(p, st)
	local m = p.m
	local gain, loss = p.en - st.enHp, p.my - st.myHp
	local landed = p.hit or gain > 0.003
	p.landed = landed
	if not cfg.learn then return end
	local role = p.role
	if role == "m1" or role == "m1a" or role == "ability" or role == "ult" then
		if landed or not p.eBlk then -- a hit into a block says nothing about reach
			local s = m.reach[p.act]
			if not s then s = {} m.reach[p.act] = s end
			local k = "b" .. binOf(p.dist)
			local c = s[k]
			if not c then c = { n = 0, h = 0 } s[k] = c end
			c.n = c.n + 1
			if landed then c.h = c.h + 1 end
			if p.air then -- ground / air version of a move (M1 true vs false)
				local a = m.airs[p.act]
				if not a then a = { n = 0, h = 0 } m.airs[p.act] = a end
				a.n = a.n + 1
				if landed then a.h = a.h + 1 end
			end
		end
		if landed then
			local d = m.dmg[p.act]
			if not d then d = { n = 0, s = 0 } m.dmg[p.act] = d end
			d.n = d.n + 1
			d.s = d.s + math.max(gain, 0)
		end
	end
	if role == "m1" and not p.eBlk and p.dist <= 5 then -- M1 speed: go faster while every swing lands, slower if they whiff
		local r = m.m1res
		r[#r + 1] = landed and 1 or 0
		if #r > 4 then table.remove(r, 1) end
		if #r >= 3 then
			local sum = 0
			for _, v in ipairs(r) do sum = sum + v end
			if sum == #r then m.m1gap = math.max(0.2, m.m1gap - 0.012)
			elseif sum <= #r - 2 then m.m1gap = math.min(0.4, m.m1gap + 0.02) end
		end
	end
	if p.prev and p.prev.landed then -- A landed, then B was thrown: did B land too?
		local t = m.fu[p.prev.act]
		if not t then t = {} m.fu[p.prev.act] = t end
		local e = t[p.act]
		if not e then e = { n = 0, hit = 0, bad = 0 } t[p.act] = e end
		e.n = e.n + 1
		if landed then
			e.hit, e.bad = e.hit + 1, 0
		elseif feedbackWorks() then
			e.bad = (e.bad or 0) + 1
			if e.bad >= 7 then t[p.act] = nil end -- same mistake 7 times: forget this follow-up
		end
	end
	local r = clamp((gain - loss) * 12, -1, 1)
	if p.atk and loss <= 0.01 then
		r = math.max(r, (role == "block" or role == "dash") and 0.3 or 0.12)
	end
	scaleKeys(m, p.c, p.f, p.b, p.act, 1 + (cfg.learnRate / 100) * r)
end

local function learnCombo(p, st)
	local m = p.m
	local c = m.cmb[p.key]
	if not c then return end
	local dmg, loss = p.en - st.enHp, p.my - st.myHp
	local r = clamp(0.1 + dmg * 12 - 0.5 * math.max(loss, 0) * 12, 0, 1)
	c.n = c.n + 1
	c.r = c.r + r
	if r >= 0.35 then
		c.bad = 0
	elseif feedbackWorks() then
		c.bad = (c.bad or 0) + 1
		if c.bad >= 7 and c.n >= 7 then -- the same mistake 7 times: not kept
			if c.chip then
				for _, ch in ipairs(Brain.chips) do
					if "chip:" .. ch.name == p.key then ch.on = false end
				end
				KB.saveChips()
				log("Chip '" .. p.key:sub(6) .. "' switched off (7 failures) - turn it back on in the Chips tab")
			else
				log("Dropped combo " .. p.key .. " (7 failures)")
			end
			m.cmb[p.key] = nil
			m.ban[p.key] = true
		end
	end
end

local function evaluatePending(st, now)
	local i = 1
	while i <= #bot.pending do
		local p = bot.pending[i]
		if now - p.t >= 0.7 then
			if p.kind == "cmb" then
				if cfg.learn then learnCombo(p, st) end
			else
				learn(p, st)
			end
			table.remove(bot.pending, i)
		else
			i = i + 1
		end
	end
end

-- cooldown learning: did a move actually do something?  (new action animation, speed burst, or damage)
local function resolveResp(r)
	local m, act = r.m, r.act
	local good = r.seen or (r.p and r.p.hit)
	local d = m.rem[act]
	local s
	if d then
		s = AS[d]
		if not s then s = { ok = 0, fail = 0 } AS[d] = s end
	end
	if good then
		local c = m.cdl[act]
		if c then m.cdl[act] = math.max(0.3, c * 0.85) end
		bot.okCount = bot.okCount + 1
		if s then s.ok = s.ok + 1 end
	else
		m.cdl[act] = clamp((m.cdl[act] or cdOf(m, act)) * 1.6 + 0.3, 0.3, 12)
		if s then
			s.fail = s.fail + 1
			if d and d.mod and s.fail >= 7 and s.ok == 0 then -- a variant form that never works: not kept
				m.rem[act], m.actions[act] = nil, nil
				m.ban[act] = true
				log("Dropped variant form " .. act .. " (7 failures)")
			end
		end
	end
end

local function pollResp(me, now)
	local list = bot.resp
	if #list == 0 then return end
	local cur = playingIds(me:FindFirstChildOfClass("Humanoid"))
	local rt = me:FindFirstChild("HumanoidRootPart")
	local v = rt and rt.AssemblyLinearVelocity
	local sp = v and Vector3.new(v.X, 0, v.Z).Magnitude or 0
	local i = 1
	while i <= #list do
		local r = list[i]
		if not r.seen then
			if r.role == "dash" then
				if sp > (r.sp0 or 0) + 22 then r.seen = true end
			else
				for id in pairs(cur) do
					if not r.base[id] then r.seen = true break end
				end
			end
		end
		if r.seen or now - r.t >= 0.5 then
			table.remove(list, i)
			resolveResp(r)
		else
			i = i + 1
		end
	end
end

function resolveBotMind()
	local want = cfg.playAs ~= "" and cfg.playAs or myChar.name
	local m = Brain.minds[want]
	if m then return m, want, nil end
	local best, bn, bs = nil, nil, 0
	for n, mm in pairs(Brain.minds) do
		local s = mm.samples + countKeys(mm.rem) * 5
		if s > bs then best, bn, bs = mm, n, s end
	end
	if best then return best, bn, "no data for " .. want .. ", using " .. bn end
	return getMind(want, true), want, nil
end

-- what will this enemy most likely do next?  (key, chance, chance that it is an attack)
local function predictNext(foe, E)
	local row = foe.seq and foe.seq[E.key or "I"]
	if not row then return nil, 0, 0 end
	local tot, best, bk, pAtk = 0, 0, nil, 0
	for k, n in pairs(row) do
		tot = tot + n
		if n > best then best, bk = n, k end
		if k:sub(1, 1) == "A" then pAtk = pAtk + n end
	end
	if tot < 2 then return nil, 0, 0 end
	return bk, best / tot, pAtk / tot
end

----------------------------------------------------------------------
-- tokens: "$M1", "$SLOT:3", "$N:reversalred", "JUMP", "AIR" ... -> the act to press
----------------------------------------------------------------------
local function findDash(m, dir)
	for act in pairs(m.rem) do
		if roleOf(m, act) == "dash" and act:find("(" .. dir .. ")", 1, true) then return act end
	end
	return nil
end

local function groupOf(act) return act:match("^([^.+]+)%.") end

local function isSpecial(t)
	return t == "JUMP" or t == "AIR" or t == "DESC" or t:sub(1, 5) == "WAIT:"
end

local function slotAct(m, n)
	local nm = n and bot.slots[n]
	if not nm then return nil end
	local act = (nm:gsub("[^%w]", "")) .. ".Activated"
	if m.rem[act] then return act end
	return nil
end

local function nameAct(m, norm)
	for act, d in pairs(m.rem) do
		if not d.mod and act:sub(-10) == ".Activated" then
			local g = groupOf(act)
			if g and normName(g) == norm then return act end
		end
	end
	return nil
end

-- the "special" / R / close-range variant of a move: another remote of the same move, or "R+move"
local function variantOf(m, act)
	local best, bp
	local pd = bot.view and (bot.view.pdist or bot.view.dist) or 5
	for a2, d2 in pairs(m.rem) do
		if a2 ~= act and roleOf(m, a2) == "ability" and a2:sub(-12) ~= ".Deactivated"
			and (d2.base == act or (not d2.mod and groupOf(a2) ~= nil and groupOf(a2) == groupOf(act))) then
			local p = hitProb(m, a2, pd)
			if not bp or p > bp then best, bp = a2, p end
		end
	end
	return best
end

function resolveTok(m, tok)
	if isSpecial(tok) then return tok end
	if tok == "$M1" then return findRole(m, "m1", "(false)") end
	if tok == "$M1A" then -- air M1: the (true) version if the game has one, whichever lands more in the air
		local base, air = findRole(m, "m1", "(false)"), findRole(m, "m1a")
		if not air then return base end
		local function rate(a)
			local s = m.airs[a]
			return s and (s.h + 1) / (s.n + 2) or 0.5, s and s.n or 0
		end
		local rb, nb = rate(base)
		local ra, na = rate(air)
		if na < 4 or nb < 4 then return (math.random() < 0.5) and air or base end
		return (ra >= rb) and air or base
	end
	if tok == "$BLOCK" then return findRole(m, "block") end
	if tok == "$DASHF" then return findDash(m, "Front") end
	if tok == "$DASHB" then return findDash(m, "Back") end
	if tok == "$DASHL" then return findDash(m, "Left") end
	if tok == "$DASHR" then return findDash(m, "Right") end
	if tok == "$SIDE" then
		local l, r = findDash(m, "Left"), findDash(m, "Right")
		if l and r then return (math.random() < 0.5) and l or r end
		return l or r
	end
	if tok:sub(1, 6) == "$SLOT:" then return slotAct(m, tonumber(tok:sub(7))) end
	if tok:sub(1, 7) == "$SLOTR:" then
		local a = slotAct(m, tonumber(tok:sub(8)))
		return a and (variantOf(m, a) or a) or nil
	end
	if tok:sub(1, 3) == "$N:" then return nameAct(m, tok:sub(4)) end
	if tok:sub(1, 4) == "$NR:" then
		local a = nameAct(m, tok:sub(5))
		return a and (variantOf(m, a) or a) or nil
	end
	if tok == "$R" then return nil end
	if m.rem[tok] or m.actions[tok] then return tok end
	return nil
end

local function canResolve(m, steps)
	for _, t in ipairs(steps) do
		if not resolveTok(m, t) then return false end
	end
	return #steps > 0
end

----------------------------------------------------------------------
-- combo library: strings, jump finishers, ability combos, community combos, your chips
----------------------------------------------------------------------
function ensureCombos(m)
	if os.clock() - bot.slotsAt > 15 then
		bot.slotsAt = os.clock()
		bot.slots, bot.slotsHow = KB.detectSlots()
	end
	KB.chipsSync(m)
	local function put(key, steps, p0)
		if not m.cmb[key] and not m.ban[key] then m.cmb[key] = { steps = steps, n = 0, r = 0, p0 = p0 or 0.5 } end
	end
	if findRole(m, "m1") then
		put("M1x3", { "$M1", "$M1", "$M1" }, 0.6)
		put("M1x4", { "$M1", "$M1", "$M1", "$M1" }, 0.55)
		-- 3 M1s, jump (the next M1 becomes an uppercut), M1 again while coming down (downslam)
		put("M1x3>Jump>M1>Land>M1", { "$M1", "$M1", "$M1", "JUMP", "AIR", "$M1A", "DESC", "$M1A" }, 0.8)
		put("M1x3>Jump>M1", { "$M1", "$M1", "$M1", "JUMP", "AIR", "$M1A" }, 0.7)
		put("M1x3>Side>M1x2", { "$M1", "$M1", "$M1", "$SIDE", "$M1", "$M1" }, 0.45)
		put("Dash>M1x3", { "$DASHF", "$M1", "$M1", "$M1" }, 0.5)
		local abil = {}
		for act, d in pairs(m.rem) do
			if roleOf(m, act) == "ability" and not d.mod then abil[#abil + 1] = act end
		end
		table.sort(abil)
		for i, a in ipairs(abil) do
			if i <= 8 then
				put("M1x2>" .. a, { "$M1", "$M1", a }, 0.5)
				put(a .. ">M1x3", { a, "$M1", "$M1", "$M1" }, 0.55)
				put("M1x3>" .. a, { "$M1", "$M1", "$M1", a }, 0.5)
				put(a .. ">Dash>M1x3", { a, "$DASHF", "$M1", "$M1", "$M1" }, 0.45)
			end
		end
		for i = 1, math.min(#abil, 4) do -- ability into ability (other moves are combo starters / finishers too)
			for j = 1, math.min(#abil, 4) do
				if i ~= j then put(abil[i] .. ">" .. abil[j] .. ">M1x2", { abil[i], abil[j], "$M1", "$M1" }, 0.4) end
			end
		end
		for act, d in pairs(m.rem) do -- variant forms: use them after M1s
			if d.mod then put("M1x3>" .. act, { "$M1", "$M1", "$M1", act }, 0.5) end
		end
	end
	for _, c in ipairs(KB.community) do
		local key = "com:" .. c.name
		if not m.cmb[key] and not m.ban[key] then
			local steps = KB.parseChip(c.text)
			if canResolve(m, steps) then m.cmb[key] = { steps = steps, n = 0, r = 0, p0 = 0.8, com = true } end
		end
	end
end

-- seconds to wait between two steps: the player's own timing if recorded, else fast defaults
local function gapFor(m, a, b)
	local tr = m.trans[a]
	local e = tr and tr[b]
	if e and e.n >= 3 then return clamp(e.gap / e.n, 0.14, 0.9) end
	local g = m.m1gap or 0.28
	if a == "JUMP" then return 0.1 end
	if isSpecial(a) then return 0.1 end
	local ra, rb = roleOf(m, a), isSpecial(b) and "special" or roleOf(m, b)
	if ra == "m1" or ra == "m1a" then return (rb == "ability") and g * 0.9 or g end
	if ra == "dash" then return 0.18 end
	if rb == "dash" then return 0.2 end
	return g * 1.05
end

local function faceTarget(view)
	local ch = LP.Character
	local mr = ch and ch:FindFirstChild("HumanoidRootPart")
	local fl = view and view.flat
	if mr and fl and fl.Magnitude > 0.5 then
		mr.CFrame = CFrame.new(mr.Position, mr.Position + Vector3.new(fl.X, 0, fl.Z))
	end
end

local function scheduleNext(m, act, now)
	bot.nextAct = nil
	if bot.depth >= 6 then bot.depth = 0 return end
	local tr, s = m.trans[act], m.actions[act]
	if not tr or not s or s.n == 0 then bot.depth = 0 return end
	local raw = 0
	for _, e in pairs(tr) do raw = raw + e.n end
	if math.random() > math.min(0.92, raw / s.n) then bot.depth = 0 return end
	local list, tot = {}, 0
	for a, e in pairs(tr) do
		local w = e.n * (0.4 + 1.6 * fuScore(m, act, a))
		list[#list + 1] = { a, w, e.gap / e.n }
		tot = tot + w
	end
	local r = math.random() * tot
	local pick, gap
	for _, e in ipairs(list) do
		r = r - e[2]
		if r <= 0 then pick, gap = e[1], clamp(e[3], 0.14, 0.9) break end
	end
	if not pick then bot.depth = 0 return end
	bot.nextAct = pick
	bot.nextAt = now + gap
	bot.depth = bot.depth + 1
end

local function fire(m, act, st, coarse, fine, base, now)
	if not ready(m, act, now) then
		bot.nextAct, bot.depth = nil, 0
		return false
	end
	local role = roleOf(m, act)
	if role == "m1" or role == "m1a" or role == "ability" or role == "ult" then faceTarget(st) end
	local ok = pressAction(m, act, holdOf(m, act))
	if not ok then
		bot.nextAct, bot.depth = nil, 0
		return false
	end
	local d = m.rem[act]
	bot.lastFire[act] = now
	if d and d.base then bot.lastFire[d.base] = now end
	bot.lastAct, bot.lastActT = act, now
	bot.fired = bot.fired + 1
	local ch = LP.Character
	local mh = ch and ch:FindFirstChildOfClass("Humanoid")
	local p = {
		m = m, act = act, c = coarse, f = fine, b = base, t = now, my = st.myHp, en = st.enHp,
		atk = (st.es == "atk"), hit = false, role = role, dist = st.pdist or st.dist, eBlk = st.eBlk,
		air = (mh and mh.FloorMaterial == Enum.Material.Air) or false,
	}
	local prev = bot.lastP
	if prev and prev.act ~= act and now - prev.t <= 0.9 then p.prev = prev end
	bot.lastP = p
	bot.pending[#bot.pending + 1] = p
	if role == "ability" or role == "ult" or role == "dash" then
		local rt = ch and ch:FindFirstChild("HumanoidRootPart")
		local v = rt and rt.AssemblyLinearVelocity
		bot.resp[#bot.resp + 1] = {
			act = act, m = m, t = now, base = playingIds(mh), seen = false, p = p, role = role,
			sp0 = v and Vector3.new(v.X, 0, v.Z).Magnitude or 0,
		}
	end
	if not bot.script then scheduleNext(m, act, now) end
	return true
end

----------------------------------------------------------------------
-- combo engine (fast): steps fire back-to-back, conditions AIR / DESC wait for the jump
----------------------------------------------------------------------
local function endScript(S, now)
	bot.script = nil
	bot.pending[#bot.pending + 1] = { kind = "cmb", m = S.m, key = S.key, t = now, my = S.my0, en = S.en0 }
end

local function startScript(m, key, view, now, i0)
	local c = m.cmb[key]
	if not c or #c.steps == 0 then return false end
	bot.script = { key = key, c = c, m = m, i = i0 or 1, at = now, t0 = now, hits = 0, en0 = view.enHp, my0 = view.myHp }
	bot.comboName = key
	bot.nextAct = nil
	return true
end

-- runs one step of the active combo; returns true while the combo owns this tick
local function stepScript(m, view, now)
	local S = bot.script
	if not S then return false end
	if now < S.at then return true end
	local tok = S.c.steps[S.i]
	if not tok then endScript(S, now) return false end
	local pd = view.pdist or view.dist
	local ch = LP.Character
	local mh = ch and ch:FindFirstChildOfClass("Humanoid")
	local rt = ch and ch:FindFirstChild("HumanoidRootPart")
	-- the enemy ran / dashed away: chase with a front dash instead of giving up
	if cfg.chase and pd > 7.5 and pd < 18 and not S.chased then
		local fd = findDash(m, "Front")
		if fd and ready(m, fd, now) then
			S.chased = true
			local c, f, b = makeKeys(view, view.es, view.anim)
			fire(m, fd, view, c, f, b, now)
			S.at = now + 0.2
			return true
		end
	end
	if pd > 10 or (S.i > 2 and bot.hitSeen > now - 30 and S.hits == 0 and now - S.t0 > 0.75) then
		endScript(S, now)
		return false
	end
	if tok == "AIR" or tok == "DESC" then -- wait until I'm in the air / coming down
		S.w = S.w or now
		local air = mh and mh.FloorMaterial == Enum.Material.Air
		local falling = rt and rt.AssemblyLinearVelocity.Y < -3
		local done = (tok == "AIR" and air) or (tok == "DESC" and (falling or (now - S.w > 0.15 and not air)))
		if done or now - S.w > ((tok == "AIR") and 0.4 or 0.9) then
			S.w, S.i, S.at = nil, S.i + 1, now
		end
		return true
	end
	if tok:sub(1, 5) == "WAIT:" then
		S.i, S.at = S.i + 1, now + (tonumber(tok:sub(6)) or 0.3)
		return true
	end
	local act = resolveTok(m, tok)
	if not act then endScript(S, now) return false end
	local ok
	if act == "JUMP" then
		ok = doJump()
	else
		local role = roleOf(m, act)
		if (role == "m1" or role == "m1a" or role == "ability") and S.i > 1 and not cfg.train and hitProb(m, act, pd) < 0.08 then
			endScript(S, now)
			return false
		end
		local c, f, b = makeKeys(view, view.es, view.anim)
		ok = fire(m, act, view, c, f, b, now)
	end
	if not ok then endScript(S, now) return false end
	S.i = S.i + 1
	local nxt = S.c.steps[S.i]
	if nxt then
		local na = resolveTok(m, nxt) or nxt
		local gap = gapFor(m, act, na)
		if S.c.gaps and S.c.gaps[S.i] and not isSpecial(nxt) then gap = clamp(S.c.gaps[S.i], 0.14, 0.9) end -- recorded chip timing
		S.at = now + gap * (0.95 + math.random() * 0.1)
	else
		S.at = now + 0.05
	end
	return true
end

-- an ability landed: carry on with the best known combo that starts with it
local function continueFrom(m, act, view, now)
	if bot.script then return false end
	local N = 0
	for _, c in pairs(m.cmb) do N = N + c.n end
	local cands, total = {}, 0
	for key, c in pairs(m.cmb) do
		if #c.steps >= 2 and resolveTok(m, c.steps[1]) == act and not (now < bot.shortUntil and #c.steps > 5) then
			local score = (c.r + 2 * (c.p0 or 0.5)) / (c.n + 2) + 0.3 * math.sqrt(math.log(N + 2) / (c.n + 1))
			cands[#cands + 1] = { key, score }
			total = total + score
		end
	end
	if total <= 0 then return false end
	local x = math.random() * total
	local pick = cands[#cands][1]
	for _, c in ipairs(cands) do
		x = x - c[2]
		if x <= 0 then pick = c[1] break end
	end
	if startScript(m, pick, view, now, 2) then
		bot.script.at = now + gapFor(m, act, resolveTok(m, m.cmb[pick].steps[2]) or "") * 0.9
		return true
	end
	return false
end

-- my last move just LANDED: line up the follow-up right away
local function pickFollowUp(m, act, view, now)
	if bot.nextAct or bot.depth >= 6 or bot.script then return end
	local role0 = roleOf(m, act)
	if (role0 == "ability" or role0 == "ult") and continueFrom(m, act, view, now) then return end
	local g = m.m1gap or 0.28
	local cands, total = {}, 0
	local function add(a, w, gap)
		if w <= 0 then return end
		if not ready(m, a, now + gap) then return end
		cands[#cands + 1] = { a, w, gap }
		total = total + w
	end
	local ex = cfg.explore / 10
	for a, e in pairs(m.trans[act] or {}) do
		add(a, e.n * (0.4 + 1.6 * fuScore(m, act, a)) * 1.5, clamp(e.gap / e.n, 0.14, 0.9))
	end
	for a, e in pairs(m.fu[act] or {}) do
		if not (m.trans[act] and m.trans[act][a]) then add(a, 2 * (e.hit + 1) / (e.n + 2), g) end
	end
	for a in pairs(m.actions) do
		local r = roleOf(m, a)
		if r == "m1" then
			add(a, (role0 == "m1") and 1.8 or 1.4, g)
		elseif r == "ability" and a ~= act then
			add(a, 0.9 + ex, g)
		end
	end
	if total <= 0 then return end
	local x = math.random() * total
	local pick = cands[#cands]
	for _, c in ipairs(cands) do
		x = x - c[2]
		if x <= 0 then pick = c break end
	end
	bot.nextAct = pick[1]
	bot.nextAt = now + pick[3]
	bot.depth = bot.depth + 1
end

----------------------------------------------------------------------
-- evasive bar + stun: dash out of a stun when the evasive bar is full
----------------------------------------------------------------------
local evCache = { inst = nil, at = -99, val = nil, src = "-", vt = -9 }

function findEvasive()
	local now = os.clock()
	if now - evCache.vt < 0.12 then return evCache.val, evCache.src end
	evCache.vt = now
	local key = (cfg.evadeName ~= "" and cfg.evadeName:lower()) or nil
	local function match(n)
		n = n:lower()
		if key then return n:find(key, 1, true) ~= nil end
		return n:find("evasive", 1, true) ~= nil or n:find("evade", 1, true) ~= nil
	end
	local ch = LP.Character
	local val, src = nil, "not found"
	for _, o in ipairs({ ch, ch and ch:FindFirstChildOfClass("Humanoid"), LP }) do
		if o and not val then
			local at = o:GetAttributes()
			for k, v in pairs(at) do
				if match(k) and not k:lower():find("max", 1, true) then
					if type(v) == "boolean" then
						val, src = v and 1 or 0, "attr " .. k
					elseif type(v) == "number" then
						local mx = at[k .. "Max"] or at["Max" .. k]
						val = (type(mx) == "number" and mx > 0) and clamp(v / mx, 0, 1) or ((v <= 1) and v or clamp(v / 100, 0, 1))
						src = "attr " .. k
					end
					if val then break end
				end
			end
		end
	end
	if not val then
		local pg = LP:FindFirstChild("PlayerGui")
		if evCache.inst and not evCache.inst:IsDescendantOf(game) then evCache.inst = nil end
		if not evCache.inst and pg and now - evCache.at > 5 then
			evCache.at = now
			for _, d in ipairs(pg:GetDescendants()) do
				if d:IsA("GuiObject") and match(d.Name) then evCache.inst = d break end
			end
		end
		local g = evCache.inst
		if g then
			local fill
			for _, d in ipairs(g:GetDescendants()) do
				if d:IsA("GuiObject") and d.AbsoluteSize.X > 0 then
					local n = d.Name:lower()
					if n:find("fill", 1, true) or n:find("bar", 1, true) or n:find("progress", 1, true)
						or n:find("inner", 1, true) or n:find("meter", 1, true) then
						fill = d
						break
					end
				end
			end
			if fill and g.AbsoluteSize.X > 0 then
				val, src = clamp(fill.AbsoluteSize.X / g.AbsoluteSize.X, 0, 1), "gui " .. g.Name .. "/" .. fill.Name
			elseif g:IsA("TextLabel") and tonumber(g.Text:match("(%d+)")) then
				val, src = clamp(tonumber(g.Text:match("(%d+)")) / 100, 0, 1), "gui text " .. g.Name
			elseif g.Parent and g.Parent:IsA("GuiObject") and g.Parent.AbsoluteSize.X > 0 then
				val, src = clamp(g.AbsoluteSize.X / g.Parent.AbsoluteSize.X, 0, 1), "gui " .. g.Name
			end
		end
	end
	evCache.val, evCache.src = val, src
	return val, src
end

function isStunned()
	local ch = LP.Character
	local mh = ch and ch:FindFirstChildOfClass("Humanoid")
	if not mh then return false, "-" end
	local s = mh:GetState()
	if s == Enum.HumanoidStateType.PlatformStand or s == Enum.HumanoidStateType.Ragdoll
		or s == Enum.HumanoidStateType.FallingDown or s == Enum.HumanoidStateType.Physics then
		return true, "state " .. s.Name
	end
	for _, o in ipairs({ ch, mh }) do
		for k, v in pairs(o:GetAttributes()) do
			if v == true then
				local l = k:lower()
				if l:find("stun", 1, true) or l:find("ragdoll", 1, true) or l:find("knock", 1, true) or l:find("stagger", 1, true) then
					return true, "attr " .. k
				end
			end
		end
	end
	return false, "-"
end

local function evStat(m, opt, ok)
	local t = m.def["_evade"]
	if not t then t = {} m.def["_evade"] = t end
	local c = t[opt]
	if not c then c = { n = 0, ok = 0, bad = 0 } t[opt] = c end
	c.n = c.n + 1
	if ok then
		c.ok, c.bad = c.ok + 1, 0
	else
		c.bad = (c.bad or 0) + 1
		if c.bad >= 7 and c.ok / c.n < 0.35 then -- the same mistake 7 times: not kept
			t[opt] = nil
			m.ban["def:_evade:" .. opt] = true
			log("Evasive dash '" .. opt .. "' dropped (7 failures)")
		end
	end
end

local function tryEvade(m, view, now)
	if not cfg.evade then return false end
	local stunned, why = isStunned()
	if not stunned then
		if bot.stunSince then
			if bot.evOpt and cfg.learn then evStat(m, bot.evOpt, now - bot.evT < 0.9) end
			bot.stunSince, bot.evOpt = nil, nil
		end
		return false
	end
	if not bot.stunSince then bot.stunSince, bot.stunWhy, bot.evOpt = now, why, nil end
	if bot.evOpt then
		if now - bot.evT > 0.9 then
			if cfg.learn then evStat(m, bot.evOpt, false) end
			bot.evOpt, bot.evAt = nil, now + 0.4
		end
		return true
	end
	local frac, src = findEvasive()
	bot.evasive, bot.evSrc = frac, src
	if (frac == nil or frac >= 0.95) and now - bot.evAt > 0.7 and now - bot.stunSince >= 0.04 then
		local opts = {}
		for _, dir in ipairs({ "Left", "Right", "Back" }) do
			local a = findDash(m, dir)
			local name = "dash" .. dir
			if a and ready(m, a, now) and not m.ban["def:_evade:" .. name] then opts[#opts + 1] = { name, a } end
		end
		local t = m.def["_evade"]
		local best, bs
		for _, o in ipairs(opts) do
			local c = t and t[o[1]]
			local n, ok = c and c.n or 0, c and c.ok or 0
			local s = (ok + 1.2) / (n + 2) + 0.3 / (n + 1) + math.random() * 0.05
			if not bs or s > bs then best, bs = o, s end
		end
		if best then
			local c, f, b = makeKeys(view, view.es, view.anim)
			if fire(m, best[2], view, c, f, b, now) then bot.evOpt, bot.evT, bot.evAt = best[1], now, now end
		end
	end
	return true
end

----------------------------------------------------------------------
-- defence: block manager (holds the guard exactly as long as needed, then I attack) + planner
----------------------------------------------------------------------
local function startBlock(m, act, view, now)
	if bot.blk then return true end
	if bot.script then endScript(bot.script, now) end
	faceTarget(view)
	local ok = pressAction(m, act, 4)
	if ok then
		bot.blk = { act = act, t0 = now, want = now }
		bot.lastFire[act] = now
	end
	return ok
end

local function stopBlock(now, punish)
	local B = bot.blk
	if not B then return end
	if bot.held[B.act] then
		release(B.act)
		bot.held[B.act] = nil
	end
	bot.blockUntil, bot.blk = 0, nil
	if punish then -- their string / attack is over: counter-attack right now
		bot.punishUntil = now + 0.9
		bot.forceAtk = true
	end
end

-- returns true while the guard owns this tick
local function blockMgr(m, view, E, foe, now)
	local ba = findRole(m, "block")
	if not ba then return false end
	local B = bot.blk
	local d = view.pdist or view.dist
	local o = E.o
	local want = false
	if E.anim and o then
		local reach = (o.seen >= 2 and o.rch) and (o.rch + 3) or 12
		local reacted = now >= E.t + cfg.reaction / 1000 * 0.8
		if d <= reach and bot.def and bot.def.opt == "block" and reacted then want = true end
		if B and d <= reach + 2 then want = true end -- already up: stay up while it keeps swinging
	end
	-- enemy M1 string: hold until the gap after a hit is longer than the string's own rhythm
	local grace = clamp(((foe and foe.chainGap or 0) * 1.5) + 0.1, 0.3, 0.75)
	if B and not E.anim and E.ended and now - E.endT < grace and ((E.chain or 0) >= 1 or (foe and (foe.chainGap or 0) > 0)) and d <= 10 then want = true end
	-- front dash coming at me: guard up before it arrives
	local inc = bot.incoming
	if inc and d <= 24 and now >= inc.t + inc.eta - 0.35 and now <= inc.t + inc.eta + 0.6 then want = true end
	if want then
		if not B then
			if ready(m, ba, now) then startBlock(m, ba, view, now) end
		else
			B.want = now
		end
	end
	B = bot.blk
	if B then
		if (now - B.want > 0.12 and now - B.t0 > 0.25) or now - B.t0 > 3.5 then
			stopBlock(now, true)
			return false
		end
		return true
	end
	return false
end

local DEF_PRIOR = { block = 0.7, dashBack = 0.5, dashLeft = 0.55, dashRight = 0.55, jump = 0.3, trade = 0.3 }

local function defOptions(m, now)
	local out = {}
	local ba = findRole(m, "block")
	if ba and ready(m, ba, now) then out[#out + 1] = { "block", ba } end
	for act in pairs(m.rem) do
		if roleOf(m, act) == "dash" and ready(m, act, now) then
			if act:find("(Back)", 1, true) then out[#out + 1] = { "dashBack", act }
			elseif act:find("(Left)", 1, true) then out[#out + 1] = { "dashLeft", act }
			elseif act:find("(Right)", 1, true) then out[#out + 1] = { "dashRight", act } end
		end
	end
	if ready(m, "JUMP", now) then out[#out + 1] = { "jump", "JUMP" } end
	local m1 = findRole(m, "m1", "(false)")
	if m1 and ready(m, m1, now) then out[#out + 1] = { "trade", m1 } end
	return out
end

-- UCB over the options, per enemy animation: only a couple of encounters are needed
local function pickDefense(m, anim, opts)
	local t = m.def[anim]
	local N = 0
	for _, o in ipairs(opts) do
		local c = t and t[o[1]]
		N = N + (c and c.n or 0)
	end
	local best, bs
	for _, o in ipairs(opts) do
		if not m.ban["def:" .. anim .. ":" .. o[1]] then
			local c = t and t[o[1]]
			local n, ok = c and c.n or 0, c and c.ok or 0
			local mean = (ok + 2 * (DEF_PRIOR[o[1]] or 0.4)) / (n + 2)
			local s = mean + 0.5 * math.sqrt(math.log(N + 2) / (n + 1)) + math.random() * 0.05
			if not bs or s > bs then best, bs = o, s end
		end
	end
	return best
end

-- plans a defence per enemy attack; returns true while a dash / jump / trade owns this tick
local function defend(m, view, E, foe, now)
	local o = E.o
	if E.anim and o and bot.defDone ~= E.t then
		bot.defDone = E.t
		local reach = (o.seen >= 2 and o.rch) and (o.rch + 3) or 12
		if (view.pdist or view.dist) <= reach then
			local pick = pickDefense(m, E.anim, defOptions(m, now))
			if pick then
				local tHit = o.hitT or 0.25
				local lead = (pick[1] == "block") and 0.14 or 0.17
				bot.def = {
					anim = E.anim, t0 = E.t, opt = pick[1], act = pick[2], done = false,
					at = E.t + math.max(cfg.reaction / 1000, tHit - lead), hp0 = view.myHp, en0 = view.enHp,
					dur = clamp(o.dur or 0.7, 0.3, 2),
				}
				if pick[1] ~= "trade" and bot.script then endScript(bot.script, now) end
			end
		end
	end
	local D = bot.def
	if not D then return false end
	if not D.done and D.opt == "block" and bot.blk then D.done, D.firedAt = true, now end
	if not D.done and now >= D.at then
		D.done, D.firedAt = true, now
		if D.opt == "block" then
			startBlock(m, D.act, view, now)
		elseif D.opt == "jump" then
			doJump()
		else -- dash / trade
			local c, f, b = makeKeys(view, "atk", view.anim)
			faceTarget(view)
			fire(m, D.act, view, c, f, b, now)
		end
	end
	if now - D.t0 > D.dur + 0.45 then -- verdict: did I get hit?
		if cfg.learn then
			local ok = view.myHp >= D.hp0 - 0.012
			if D.opt == "trade" and not ok then ok = (D.en0 - view.enHp) > (D.hp0 - view.myHp) + 0.005 end
			local t = m.def[D.anim]
			if not t then t = {} m.def[D.anim] = t end
			local c = t[D.opt]
			if not c then c = { n = 0, ok = 0, bad = 0 } t[D.opt] = c end
			c.n = c.n + 1
			if ok then
				c.ok, c.bad = c.ok + 1, 0
				bot.punishUntil = now + 0.7
			else
				c.bad = (c.bad or 0) + 1
				if c.bad >= 7 and c.ok / c.n < 0.35 and feedbackWorks() then -- same mistake 7 times: not kept
					t[D.opt] = nil
					m.ban["def:" .. D.anim .. ":" .. D.opt] = true
					log("Defence '" .. D.opt .. "' vs enemy move " .. D.anim .. " dropped (7 failures)")
				end
			end
		end
		bot.def = nil
		return false
	end
	return D.opt ~= "trade" and D.opt ~= "block" and (not D.done or now - D.firedAt < 0.3)
end

----------------------------------------------------------------------
-- choosing what to do: move values (distance aware), combos, strategy, movement
----------------------------------------------------------------------
local function priorWeights(m, view, es, now)
	local d, pd = view.dist, view.pdist or view.dist
	local agg = (cfg.aggr - 5) / 5
	local atkMul = (bot.mode == "pressure" and 1.35) or (bot.mode == "defend" and 0.6) or 1
	if now < bot.punishUntil then atkMul = atkMul * 1.6 end
	atkMul = atkMul * (1 + 0.5 * agg)
	local danger = 0.3
	if es == "atk" and view.anim and view.entity then
		local foe = Brain.foes[entityChar(view.entity)]
		local o = foe and foe.opp[view.anim]
		if o and o.seen > 0 then danger = math.min(1, o.hit / o.seen) end
	end
	local W, sum = {}, 0
	local function put(a, w)
		if w > 0 then
			W[a] = w
			sum = sum + w
		end
	end
	local maxD = 0
	for act in pairs(m.actions) do
		local x = m.dmg[act]
		if x and x.n > 0 then maxD = math.max(maxD, x.s / x.n) end
	end
	for act in pairs(m.actions) do
		if ready(m, act, now) then
			local role = roleOf(m, act)
			local w = 0
			if role == "m1" or role == "ability" or role == "ult" then
				local hp = hitProb(m, act, pd)
				if cfg.train then hp = math.max(hp, 0.45) end
				if hp >= 0.12 then
					local x = m.dmg[act]
					local dv = (maxD > 0 and x and x.n > 0) and (0.5 + 0.8 * (x.s / x.n) / maxD) or 0.8
					local base = (role == "m1" and 3.0) or (role == "ability" and 1.7) or 0.35
					if role == "ult" then
						if view.enHp <= 0.25 then base = 0.1 elseif now - bot.lastHitT < 1 then base = 1.0 end
					end
					w = base * hp * dv * atkMul
					if role == "m1" and view.eBlk then w = w * 0.35 end -- don't pound on a guard
				end
			elseif role == "block" then
				w = (d <= 7) and 0.15 or 0
				if bot.antic and d <= 12 then w = w + 3 * bot.antic.p * bot.antic.danger end
				if not cfg.smartDef and es == "atk" and d <= 16 then w = 2.5 + 5 * danger end
			elseif role == "dash" then
				if act:find("(Front)", 1, true) then
					w = (d > 15) and 2.2 or ((d > 10) and 0.5 or 0)
					if view.eBlk then w = 0 end -- a blocked front dash is a free punish for them
				elseif not cfg.smartDef then
					w = (es == "atk" and d <= 7) and (1.0 + 2 * danger) or 0.1
				end
			elseif role ~= "jump" and role ~= "m1a" then
				w = 0.4
			end
			put(act, w)
		end
	end
	put("none", 0.9)
	return W, sum
end

local function buildWeights(m, view, coarse, fine, base, now, es)
	local cands = {}
	if fine then cands[#cands + 1] = { fine, 2 } end
	cands[#cands + 1] = { coarse, 2 }
	if base ~= coarse then cands[#cands + 1] = { base, 2 } end
	local tbl
	for _, c in ipairs(cands) do
		local t = m.policy[c[1]]
		if t and tsum(t) >= c[2] then tbl = t break end
	end
	local pd = view.pdist or view.dist
	local prior, psum = priorWeights(m, view, es, now)
	local agg = (cfg.aggr - 5) / 5
	local mf, mc = fine and m.mult[fine], m.mult[coarse]

	-- recorded habits (only the moves that landed): confidence grows with every sample
	local alpha, lsum, lw = 0, 0, {}
	if tbl then
		local tot = tsum(tbl)
		alpha = tot / (tot + 3)
		for a, n in pairs(tbl) do
			if a == "none" then
				lw[a] = n * 0.3
				lsum = lsum + n * 0.3
			elseif ready(m, a, now) then
				lw[a] = n
				lsum = lsum + n
			end
		end
	end

	local list, total = {}, 0
	local function push(a, w)
		if w <= 0 then return end
		local role = roleOf(m, a)
		if role == "m1a" then return end
		if (role == "m1" or role == "ability" or role == "ult") and not cfg.train and hitProb(m, a, pd) < 0.12 then return end
		w = w * ((mf and mf[a]) or 1) * ((mc and mc[a]) or 1)
		if a == "none" then w = w * (1 - 0.6 * agg) end
		list[#list + 1] = { a, w }
		total = total + w
	end
	for a, w in pairs(prior) do
		local lp = (lsum > 0 and lw[a]) and (lw[a] / lsum) or 0
		push(a, alpha * lp + (1 - alpha) * (w / psum))
	end
	if lsum > 0 then
		for a, n in pairs(lw) do
			if prior[a] == nil then push(a, alpha * n / lsum) end
		end
	end

	-- combos (library, community, chips): UCB score x chance the first move connects x situation
	if cfg.combos and not bot.script then
		local N = 0
		for _, c in pairs(m.cmb) do N = N + c.n end
		local mul = (now < bot.punishUntil and 1.8 or 1) * (now - bot.lastHitT < 0.9 and 1.5 or 1)
			* (bot.mode == "defend" and 0.5 or 1) * (es == "atk" and 0.4 or 1) * (1 + 0.5 * agg)
		local cl = {}
		for key, c in pairs(m.cmb) do
			local steps = c.steps
			if not (now < bot.shortUntil and #steps > 5) then
				local first = resolveTok(m, steps[1])
				if first and not isSpecial(first) and ready(m, first, now) then
					local hp, okRange = 1, true
					local fr = roleOf(m, first)
					if fr == "dash" then
						okRange = pd > 7 and pd < 18 and not view.eBlk
					elseif fr == "block" then
						okRange = false
					else
						hp = hitProb(m, first, pd)
						okRange = hp >= 0.25 or cfg.train
					end
					if okRange then
						local allReady = true
						for i = 2, #steps do
							local a = resolveTok(m, steps[i])
							if not a then allReady = false break end
							if not isSpecial(a) and roleOf(m, a) == "ability" and not ready(m, a, now + 0.5) then
								allReady = false
								break
							end
						end
						if allReady then
							local score = (c.r + 2 * (c.p0 or 0.5)) / (c.n + 2) + 0.35 * math.sqrt(math.log(N + 2) / (c.n + 1))
							cl[#cl + 1] = { "cmb:" .. key, 0.8 * score * hp * mul * (c.chip and 1.4 or 1) }
						end
					end
				end
			end
		end
		local k = math.sqrt(math.max(#cl, 1))
		for _, e in ipairs(cl) do
			list[#list + 1] = { e[1], e[2] / k }
			total = total + e[2] / k
		end
	end
	return list, total
end

local function sample(list, total)
	if total <= 0 then return nil end
	local r = math.random() * total
	for _, e in ipairs(list) do
		r = r - e[2]
		if r <= 0 then return e[1] end
	end
	return list[#list] and list[#list][1] or nil
end

local function randomReady(m, now)
	local pool = {}
	for a, s in pairs(m.actions) do
		local r = roleOf(m, a)
		if (r == "m1" or r == "ability") and s.n >= 2 and ready(m, a, now) then pool[#pool + 1] = a end
	end
	if #pool == 0 then return nil end
	return pool[math.random(1, #pool)]
end

-- pressure / neutral / defend + the distance I want to stand at
local function updateStrategy(m, st, E, now)
	if now < bot.stratAt then return end
	bot.stratAt = now + 0.3
	local n = 0
	for i = #bot.hurt, 1, -1 do
		if now - bot.hurt[i] < 3 then n = n + 1 else table.remove(bot.hurt, i) end
	end
	local mode = "neutral"
	if st.myHp < 0.3 or n >= 3 then
		mode = "defend"
	elseif st.enHp < 0.35 or now - bot.lastHitT < 0.9 or now < bot.punishUntil then
		mode = "pressure"
	end
	bot.mode = mode
	if cfg.train then -- calibration drill: visit every distance so the REACH table fills quickly
		if now > bot.rangeAt then
			local opts = { 2, 4, 6, 9, 12, 16, 22 }
			bot.range = opts[math.random(1, #opts)]
			bot.rangeAt = now + 2.5
		end
		return
	end
	local R = 5
	if mode == "defend" then
		local o = E and E.o
		R = math.max(9, ((o and o.rch) or 6) + 3)
	else -- stand where my best ready move connects most often
		local bv, bR = -1, 5
		for act in pairs(m.actions) do
			local role = roleOf(m, act)
			if (role == "m1" or (role == "ability" and mode ~= "pressure")) and ready(m, act, now + 0.35) then
				local r, p = bestRange(m, act)
				local v = p * (role == "m1" and 1.25 or 1)
				if v > bv then bv, bR = v, r end
			end
		end
		R = bR
	end
	bot.range = R
end

local function applyMove(m, st, now)
	if os.clock() < bot.blockUntil or bot.blk or bot.stunSince then -- stand still while guarding / stunned
		st.mh:Move(Vector3.zero, false)
		return
	end
	if st.flat.Magnitude < 0.1 then return end
	if now > bot.strafeAt then
		bot.strafe = (math.random() < 0.5) and 1 or -1
		bot.strafeAt = now + 0.9 + math.random() * 1.3
	end
	local f = st.flat.Unit
	local r = f:Cross(Vector3.yAxis)
	local R, d = bot.range, st.dist
	local tol = (R < 6) and 0.9 or 1.8
	local dir
	if d > R + tol then
		dir = f + r * bot.strafe * 0.2
	elseif d < R - tol then
		dir = f * -0.8 + r * bot.strafe * 0.5
	else
		dir = r * bot.strafe * ((bot.mode == "pressure") and 0.25 or 0.8) + f * ((d > R) and 0.15 or -0.1)
	end
	if now > bot.intentAt then -- sometimes follow my recorded movement habits instead
		bot.intentAt = now + jitter(0.35)
		bot.intent = "-"
		local k = bot.lastKeys
		local tbl = k and (m.moves[k[1]] or m.moves[k[3]])
		if tbl and tsum(tbl) >= 8 and bot.mode ~= "defend" and math.random() < 0.3 then
			local x = math.random() * tsum(tbl)
			for key, v in pairs(tbl) do
				x = x - v
				if x <= 0 then bot.intent = key break end
			end
		end
	end
	local it = bot.intent
	if it == "toward" then dir = f
	elseif it == "away" then dir = -f
	elseif it == "left" then dir = -r
	elseif it == "right" then dir = r
	elseif it == "hold" then dir = Vector3.zero end
	if dir.Magnitude > 1 then dir = dir.Unit end
	st.mh:Move(dir, false)
end

local function chooseTarget(list, now)
	local cur, curValid = bot.target, false
	if cur then
		for _, e in ipairs(list) do
			if e.ch == cur.ch then cur, curValid = e, true break end
		end
	end
	if curValid and now < bot.retargetAt and cur.dist <= cfg.acquire then
		bot.target = cur
		return cur
	end
	bot.retargetAt = now + 0.6
	local best, bs, n = nil, nil, 0
	for _, e in ipairs(list) do
		if e.dist > cfg.acquire then break end
		n = n + 1
		local s
		if cfg.targetMode == 2 then
			s = (e.hum.Health / math.max(e.hum.MaxHealth, 1)) * 40 + e.dist * 0.5
		elseif cfg.targetMode == 3 then
			s = e.dist - (((n <= 5) and scanAnim(e.hum)) and 10 or 0)
		else
			s = e.dist
		end
		e.score = s
		if not bs or s < bs then best, bs = e, s end
	end
	if best and curValid and best ~= cur and cur.score and not (best.score < cur.score - 4) then
		best = cur
	end
	bot.target = best
	return best
end

local function copyView(st, s2, e)
	local v = {}
	for k, val in pairs(st) do v[k] = val end
	v.es, v.anim, v.animName, v.dist, v.pdist, v.alen, v.entity = s2.es, s2.anim, s2.animName, s2.dist, s2.pdist, s2.alen, e
	v.flat, v.eBlk, v.etow, v.espd = s2.flat, s2.eBlk, s2.etow, s2.espd
	return v
end

-- view = primary target state, or the state of a nearby enemy that is attacking us
local function decide(m, view, now)
	local E, foe = trackOpponent(view, now)
	bot.E = E
	local coarse, fine, base = makeKeys(view, view.es, view.anim)
	bot.lastKeys = { coarse, fine, base }
	evaluatePending(view, now)

	if view.myHp < bot.prevMyHp - 0.012 then bot.hurt[#bot.hurt + 1] = now end
	if bot.prevKeys and cfg.learn and view.myHp < bot.prevMyHp - 0.02 and (now - bot.lastActT) > 0.7 then
		local pk = bot.prevKeys
		scaleKeys(m, pk[1], pk[2], pk[3], "none", 1 - (cfg.learnRate / 100) * 0.5)
	end
	bot.prevMyHp = view.myHp

	-- instant hit confirmation: my last move landed -> reinforce it and chase a follow-up / combo NOW
	local lp = bot.lastP
	if lp and not lp.hit and now - lp.t < 0.8 and view.enHp < lp.en - 0.003 then
		lp.hit = true
		bot.hits = bot.hits + 1
		bot.hitSeen, bot.lastHitT = now, now
		if bot.script then bot.script.hits = bot.script.hits + 1 end
		if cfg.learn then scaleKeys(lp.m, lp.c, lp.f, lp.b, lp.act, 1 + (cfg.learnRate / 100) * 0.7) end
		pickFollowUp(m, lp.act, view, now)
	end

	-- enemy front dash toward me / enemy escaped my combo with a dash
	bot.incoming = nil
	if E then
		if E.dashIn and now - E.dashIn.t < 1 then bot.incoming = E.dashIn end
		if E.dashT > bot.lastHitT and E.dashT - bot.lastHitT < 0.8 and bot.escSeen ~= E.dashT then
			bot.escSeen = E.dashT
			bot.shortUntil = now + 2.5 -- they can escape: keep combos short
			if foe then foe.escapes = (foe.escapes or 0) + 1 end
		end
	end

	-- read the enemy: what do they usually do next?  (pre-block) / did they just whiff?  (punish)
	bot.antic, bot.pred = nil, "-"
	if E and foe then
		local nk, np, pAtk = predictNext(foe, E)
		if nk then
			bot.pred = string.format("%s %d%%", nk, math.floor(np * 100))
			if cfg.predict and not E.anim and E.ended and pAtk >= 0.55 and now - E.endT < 1.4 and nk:sub(1, 1) == "A" then
				local o = foe.opp[nk:sub(2)]
				if o and o.seen >= 2 and o.hit / o.seen >= 0.3 then bot.antic = { p = pAtk, danger = o.hit / o.seen } end
			end
		end
		if not E.anim and E.ended and not E.hitDone and now - E.endT < 0.6 and view.dist < 9 then
			bot.punishUntil = math.max(bot.punishUntil, now + 0.25)
		end
	end

	updateStrategy(m, view, E, now)
	if tryEvade(m, view, now) then return end
	if cfg.smartDef and E then
		local own = defend(m, view, E, foe, now)
		if blockMgr(m, view, E, foe, now) then return end
		if own then return end
	end
	if bot.script and stepScript(m, view, now) then return end

	if bot.nextAct then -- a queued follow-up
		if now >= bot.nextAt then
			local a = bot.nextAct
			bot.nextAct = nil
			fire(m, a, view, coarse, fine, base, now)
		end
		return
	end

	if now < bot.nextDecideAt and not (bot.forceAtk or now < bot.punishUntil) then return end
	bot.nextDecideAt = now + TICK * ((now < bot.punishUntil) and 0.5 or 1)
	bot.forceAtk = false

	local act
	if cfg.explore > 0 and view.dist <= 16 and math.random() < (cfg.explore / 100) * 0.3 then
		act = randomReady(m, now)
	end
	if not act then
		local list, total = buildWeights(m, view, coarse, fine, base, now, view.es)
		act = sample(list, total)
	end
	bot.prevKeys = { coarse, fine, base }
	if act and act ~= "none" then
		bot.depth = 0
		if act:sub(1, 4) == "cmb:" then
			if startScript(m, act:sub(5), view, now) then stepScript(m, view, now) end
		else
			fire(m, act, view, coarse, fine, base, now)
		end
	end
end

function botStep(dt, now)
	local me = LP.Character
	local mh = me and me:FindFirstChildOfClass("Humanoid")
	local mr = me and me:FindFirstChild("HumanoidRootPart")
	if not (mh and mr) or mh.Health <= 0 then
		bot.status, bot.st, bot.view, bot.nextAct, bot.script, bot.blk = "waiting for respawn", nil, nil, nil, nil, nil
		return
	end
	mh.AutoRotate = false

	if now - bot.mindAt > 0.5 then
		bot.mindAt = now
		local m, name, note = resolveBotMind()
		if name ~= bot.mindName then
			bot.pending, bot.nextAct, bot.resp, bot.lastP, bot.script = {}, nil, {}, nil, nil
			if note then log("Character: " .. note) end
		end
		bot.mind, bot.mindName, bot.mindNote = m, name, note
		if now - bot.coreAt > 8 then
			bot.coreAt = now
			ensureCore(m)
			ensureCombos(m)
		end
	end
	local m = bot.mind
	if not m then
		bot.status = "loading profile"
		mh:Move(Vector3.zero, false)
		return
	end

	local list = getTargets()
	local primary = chooseTarget(list, now)
	if not primary then
		bot.status, bot.st, bot.view, bot.target, bot.script = "no target", nil, nil, nil, nil
		if bot.blk then stopBlock(now, false) end
		mh:Move(Vector3.zero, false)
		return
	end
	local st = readState(me, primary.ch)
	if not st then bot.status = "target loading" return end
	st.entity = primary
	st.crowd = countNear(list, CROWD_RANGE)
	noteFoe(primary)

	-- react to another enemy that is attacking us even if it isn't the primary target
	local view = st
	if st.es ~= "atk" then
		local checked = 0
		for _, e in ipairs(list) do
			if e ~= primary and e.dist <= 14 then
				checked = checked + 1
				local s2 = readState(me, e.ch)
				if s2 and s2.es == "atk" then
					view = copyView(st, s2, e)
					break
				end
				if checked >= 4 then break end
			end
		end
	end

	bot.st, bot.view, bot.status = st, view, "fighting"
	pollResp(me, now)

	local face = (bot.blk and view) or st -- while guarding, face whoever is attacking
	if face.flat.Magnitude > 0.5 then
		local look = CFrame.new(mr.Position, mr.Position + Vector3.new(face.flat.X, 0, face.flat.Z))
		mr.CFrame = mr.CFrame:Lerp(look, 0.45)
	end
	if cfg.camLock then
		local cam = workspace.CurrentCamera
		if cam then cam.CFrame = CFrame.new(cam.CFrame.Position, st.er.Position) end
	end

	decide(m, view, now)
	applyMove(m, st, now)
end

-- runs one combo from the library once (AI off) - used by the Test tab and chip testing
function runScriptOnce(m, key, tgt)
	local me = LP.Character
	local view = me and readState(me, tgt.ch)
	if not view then return false, "no state" end
	view.entity, view.crowd = tgt, 0
	bot.view, bot.st = view, view
	if not startScript(m, key, view, os.clock()) then return false, "unknown combo" end
	local hp0 = tgt.hum.Health
	local t0 = os.clock()
	while bot.script and os.clock() - t0 < 12 do
		local v = readState(me, tgt.ch)
		if v then
			v.entity, v.crowd = tgt, 0
			bot.view, bot.st = v, v
			stepScript(m, v, os.clock())
		end
		task.wait(0.03)
	end
	bot.script, bot.pending, bot.resp = nil, {}, {}
	task.wait(0.6)
	return true, hp0 - tgt.hum.Health
end

-- what the AI knows about each ability: range class, variants, best combo
function abilityLines(m)
	local out, acts = {}, {}
	for act, d in pairs(m.rem) do
		if roleOf(m, act) == "ability" and not d.mod and act:sub(-12) ~= ".Deactivated" then acts[#acts + 1] = act end
	end
	table.sort(acts)
	for _, act in ipairs(acts) do
		local R, p = bestRange(m, act)
		local cls = (R <= 6 and "close") or (R <= 12 and "mid") or "long"
		local grp = groupOf(act)
		local vars = {}
		for a2, d2 in pairs(m.rem) do
			if a2 ~= act and (d2.base == act or (not d2.mod and grp and groupOf(a2) == grp and roleOf(m, a2) == "ability")) then
				vars[#vars + 1] = a2:match("%.(.+)$") or a2
			end
		end
		local bestK, bs = nil, -1
		for key, c in pairs(m.cmb) do
			for _, tok in ipairs(c.steps) do
				if tok == act or (grp and tok:sub(1, 3) == "$N:" and tok:sub(4) == normName(grp)) then
					local sc = (c.r + 2 * (c.p0 or 0.5)) / (c.n + 2)
					if sc > bs then bestK, bs = key, sc end
					break
				end
			end
		end
		out[#out + 1] = string.format("%s: %s (%.0f studs, %d%%)%s%s", act, cls, R, math.floor(p * 100),
			(#vars > 0) and (" | variants: " .. table.concat(vars, ",")) or "", bestK and (" | combo: " .. bestK) or "")
	end
	return out
end
end)() -- bot

----------------------------------------------------------------------
-- tools: test every core move, auto-fix arguments, hook self-test
----------------------------------------------------------------------
local function addKnown()
	local m, name = resolveBotMind()
	local n = ensureCore(m)
	ensureCombos(m)
	log(string.format("Scanned moves for '%s' (+%d new)", name, n))
end

-- fires one move and watches whether my character reacts (a new action animation starts)
local function probe(m, act)
	local ch = LP.Character
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	if not hum then return false, "no character" end
	local base = playingIds(hum)
	local ok, why = pressAction(m, act, holdOf(m, act))
	if not ok then return false, tostring(why) end
	local t0 = os.clock()
	while os.clock() - t0 < 0.7 do
		local hs = hum:GetState()
		if act == "JUMP" and (hs == Enum.HumanoidStateType.Jumping or hs == Enum.HumanoidStateType.Freefall) then return true, "jumped" end
		local rt = ch:FindFirstChild("HumanoidRootPart")
		if rt and roleOf(m, act) == "dash" and Vector3.new(rt.AssemblyLinearVelocity.X, 0, rt.AssemblyLinearVelocity.Z).Magnitude > 30 then
			return true, "dashed"
		end
		task.wait(0.05)
		for id in pairs(playingIds(hum)) do
			if not base[id] then return true, "animation started" end
		end
	end
	return false, "sent, but nothing reacted (cooldown, too far, or wrong arguments)"
end

local function coreAct(m, which)
	if which == "m1" then return findRole(m, "m1", "(false)") end
	if which == "block" then return findRole(m, "block") end
	if which == "slot4" then return slotAct(m) end
	if which == "jump" then return "JUMP" end
	if which == "side" then
		for act in pairs(m.rem) do
			if roleOf(m, act) == "dash" and (act:find("(Left)", 1, true) or act:find("(Right)", 1, true)) then return act end
		end
	end
	return nil
end

local function runTest(which)
	if bot.testing then log("A test is already running") return end
	if bot.on then log("Turn the AI off first") return end
	bot.testing = true
	task.spawn(function()
		local ok, err = pcall(function()
			local m = resolveBotMind()
			ensureCore(m)
			local tgt = getTargets()[1]
			bot.target = tgt
			if not tgt then log("Test: no target in range - stand near a dummy") return end
			log(string.format("Test target: %s at %.0f studs", tgt.name, tgt.dist))
			local list = {}
			if which == "all" then
				for act in pairs(m.rem) do list[#list + 1] = act end
				table.sort(list)
			else
				list[1] = coreAct(m, which)
			end
			if not list[1] then
				log("Test: no '" .. which .. "' move found - check the service / move name in the Test tab")
				return
			end
			for _, act in ipairs(list) do
				local good, why = probe(m, act)
				log(string.format("Test %s: %s", act, good and ("WORKS - " .. why) or ("NO REACTION - " .. why)))
				task.wait(1.2)
			end
		end)
		if not ok then log("Test error: " .. tostring(err)) end
		bot.testing = false
	end)
end

local function describeArgs(n, a)
	local p = {}
	for i = 1, n do
		local x = a[i]
		if x then p[#p + 1] = (x.t == "v") and tostring(x.v) or x.t end
	end
	return "(" .. table.concat(p, ", ") .. ")"
end

-- other ways to write the same call: nil <-> target, flipped booleans, one argument less
local function variantsOf(def)
	local a = def.a or {}
	local n = def.n or #a
	local out = {}
	local function mk(f, dropLast)
		local nn = dropLast and (n - 1) or n
		if nn < 0 then return end
		local v, changed = {}, false
		for i = 1, nn do
			local x = a[i]
			local y = x
			if f then y = f(x) end
			if y ~= x then changed = true end
			v[i] = y
		end
		if changed or dropLast then out[#out + 1] = { n = nn, a = v } end
	end
	mk(function(x) if x and x.t == "nil" then return A_FOE end return x end)
	mk(function(x) if x and x.t == "foe" then return A_NIL end return x end)
	mk(function(x) if x and x.t == "v" and type(x.v) == "boolean" then return A_V(not x.v) end return x end)
	mk(nil, true)
	return out
end

local function calibrate()
	if bot.testing then log("A test is already running") return end
	if bot.on then log("Turn the AI off first") return end
	bot.testing = true
	task.spawn(function()
		local ok, err = pcall(function()
			local m = resolveBotMind()
			ensureCore(m)
			local tgt = getTargets()[1]
			bot.target = tgt
			if not tgt then log("Auto-fix: no target in range - stand near a dummy") return end
			for _, which in ipairs({ "m1", "slot4", "block" }) do
				local act = coreAct(m, which)
				local def = act and m.rem[act]
				if not def then
					log("Auto-fix: no '" .. which .. "' move found")
				else
					local good = probe(m, act)
					if good then
						log("Auto-fix: " .. act .. " already works")
					else
						local orig = { n = def.n, a = def.a }
						local fixed = false
						for _, v in ipairs(variantsOf(orig)) do
							task.wait(1.3)
							def.n, def.a = v.n, v.a
							if probe(m, act) then
								fixed = true
								log("Auto-fix: " .. act .. " now works with " .. describeArgs(v.n, v.a) .. " (press Save profile)")
								break
							end
						end
						if not fixed then
							def.n, def.a = orig.n, orig.a
							log("Auto-fix: nothing reacted for " .. act .. " - send me the Log tab")
						end
					end
				end
				task.wait(1.3)
			end
			log("Auto-fix finished")
		end)
		if not ok then log("Auto-fix error: " .. tostring(err)) end
		bot.testing = false
	end)
end

local function hookSelfTest()
	if not (HOOK and HOOK.ok) then log("Hook not installed: " .. hookState) return end
	hookHit = false
	hookProbe = Instance.new("RemoteEvent")
	pcall(function() hookProbe:FireServer("hook-test") end)
	task.wait(0.15)
	if hookHit then
		log("Hook self-test: OK - your button taps can be recorded")
	else
		log("Hook self-test: FAILED - recording can't hear remotes on this executor. The AI still plays from its built-in moves (Test tab).")
	end
	hookProbe = nil
end

-- runs one combo (library, community or chip) once with the AI off and reports the damage
local function runCombo(key)
	if bot.testing then log("A test is already running") return end
	if bot.on then log("Turn the AI off first") return end
	bot.testing = true
	task.spawn(function()
		local ok, err = pcall(function()
			local m = resolveBotMind()
			ensureCore(m)
			ensureCombos(m)
			local tgt = getTargets()[1]
			bot.target = tgt
			if not m.cmb[key] then log("Combo '" .. key .. "' not available (the moves / an M1 are missing)") return end
			if not tgt then log("Combo test: no target in range - stand near a dummy") return end
			local good, dmg = runScriptOnce(m, key, tgt)
			log(good and string.format("Combo '%s' done: enemy lost %.1f HP", key, dmg) or ("Combo failed: " .. tostring(dmg)))
		end)
		if not ok then log("Combo error: " .. tostring(err)) end
		bot.testing = false
	end)
end

-- lists every remote inside each Moveset move's RE folder (the extras are the move's variants)
local function scanVariants()
	local ch = LP.Character
	local ms = ch and ch:FindFirstChild("Moveset")
	if not ms then log("No Character.Moveset found") return end
	for _, item in ipairs(ms:GetChildren()) do
		local sname = (item.Name:gsub("[^%w]", "")) .. "Service"
		local re = resolvePath({ "ReplicatedStorage", "Knit", "Knit", "Services", sname, "RE" })
		if re then
			local names = {}
			for _, r in ipairs(re:GetChildren()) do names[#names + 1] = r.Name end
			table.sort(names)
			log(item.Name .. ": " .. table.concat(names, ", "))
		else
			log(item.Name .. ": (no " .. sname .. " found)")
		end
	end
end

local function showSlots()
	local s, how = KB.detectSlots()
	bot.slots, bot.slotsHow, bot.slotsAt = s, how, os.clock()
	local parts = {}
	for i = 1, 9 do
		if s[i] then parts[#parts + 1] = i .. "=" .. s[i] end
	end
	log("Slots (" .. how .. "): " .. (#parts > 0 and table.concat(parts, ", ") or "none found"))
end

local function showEvasive()
	local v, src = findEvasive()
	local stun, why = isStunned()
	log(string.format("Evasive bar: %s (%s) | stunned: %s (%s)", v and (math.floor(v * 100) .. "%") or "not found", src, tostring(stun), why))
end

local function showAbilities()
	local m = resolveBotMind()
	ensureCore(m)
	ensureCombos(m)
	local L = abilityLines(m)
	if #L == 0 then log("No abilities found yet") end
	for _, l in ipairs(L) do log(l) end
end

----------------------------------------------------------------------
-- save / load
----------------------------------------------------------------------
local function profilePath(name)
	local clean = tostring(name):gsub("[^%w_%-]", "_")
	return DIR .. "/" .. clean .. ".json"
end

-- keeps a .bak of the previous save, and the chips in their own file
local function saveBrain(name, loud)
	if not (writefile and makefolder and isfolder) then log("Your executor has no writefile - can't save") return false end
	pcall(function() if not isfolder(DIR) then makefolder(DIR) end end)
	local p = profilePath(name)
	local ok, err = pcall(function()
		local json = HttpService:JSONEncode(Brain)
		if isfile and readfile and isfile(p) then
			local old = readfile(p)
			if #old > 10 then pcall(writefile, p .. ".bak", old) end
		end
		writefile(p, json)
	end)
	KB.saveChips()
	if ok then rec.dirty = false end
	if loud or not ok then log(ok and ("Saved " .. p) or ("Save failed: " .. tostring(err))) end
	return ok
end

local function loadBrain(name)
	if not (readfile and isfile) then log("Your executor has no readfile - can't load") return false end
	local p = profilePath(name)
	if not isfile(p) then log("No profile at " .. p) return false end
	local ok, data = pcall(function() return HttpService:JSONDecode(readfile(p)) end)
	if not ok or type(data) ~= "table" then log("Load failed (bad file)") return false end
	Brain = normalizeBrain(data)
	KB.loadChips()
	bot.mindAt, bot.coreAt = -99, -99
	log(string.format("Loaded %s  (%d characters, %d foes, %d chips)", p, countKeys(Brain.minds), countKeys(Brain.foes), #Brain.chips))
	return true
end

----------------------------------------------------------------------
-- reports
----------------------------------------------------------------------
local function topThreat(foe)
	local best, bh = nil, 0
	for _, o in pairs(foe.opp) do
		if o.hit > bh then best, bh = o, o.hit end
	end
	return best
end

local function brainReport()
	local L = {}
	local function add(s) L[#L + 1] = s end

	add("CHARACTERS YOU PLAYED")
	local rows = sortedKeys(Brain.minds, function(m) return m.samples end)
	if #rows == 0 then add(" none yet - turn the AI on or record a fight") end
	for _, e in ipairs(rows) do
		local m = Brain.minds[e[1]]
		local tag = ""
		if bot.on and bot.mindName == e[1] then
			tag = "  <- AI using"
		elseif (not bot.on) and myChar.name == e[1] then
			tag = "  <- you now"
		end
		add(string.format(" %s: %dF %dW/%dL | %d skills (%d remote) | %d combos%s",
			e[1], m.fights, m.wins, m.losses, countKeys(m.actions), countKeys(m.rem), countKeys(m.combos), tag))
	end
	add(string.format("Detected now: %s (%s)", myChar.name, myChar.src))
	add(string.format("Record source: %s | remote hook: %s", cfg.source, hookState))
	add("")

	add("FOES IT KNOWS")
	local foes = sortedKeys(Brain.foes, function(f) return f.encounters end)
	if #foes == 0 then add(" none yet") end
	for i, e in ipairs(foes) do
		if i > 8 then break end
		local f = Brain.foes[e[1]]
		local t = topThreat(f)
		local extra = t and string.format(" | worst: %s (%d/%d)", tostring(t.name), t.hit, t.seen) or ""
		add(string.format(" %s: met %dx, %d moves seen%s", e[1], f.encounters, countKeys(f.opp), extra))
	end
	add("")

	local m, mname
	if bot.on and bot.mind then
		m, mname = bot.mind, bot.mindName
	else
		m, mname = Brain.minds[myChar.name], myChar.name
	end
	if not m then
		add("(no data for " .. tostring(mname) .. " yet)")
		return table.concat(L, "\n")
	end

	add("== " .. mname .. " ==")
	if m.range.n > 0 then add(string.format("Preferred range: %.1f studs", m.range.sum / m.range.n)) end
	add("SKILLS (presses | avg dist | hold | cooldown)")
	for i, e in ipairs(sortedKeys(m.actions, function(s) return s.n end)) do
		if i > 8 then break end
		local s = m.actions[e[1]]
		local dist = s.distN > 0 and string.format("%.1f", s.distSum / s.distN) or "-"
		add(string.format(" %s x%d | %s | %.2fs | %.1fs", e[1], s.n, dist, holdOf(m, e[1]), cdOf(m, e[1])))
	end
	add("TOP COMBOS")
	local any = false
	for i, e in ipairs(sortedKeys(m.combos, function(c) return c end)) do
		if i > 6 then break end
		any = true
		add(string.format(" %s (x%d)", e[1], e[2]))
	end
	if not any then add(" none yet") end

	add("FOLLOW-UPS IT LEARNED (landed / tried)")
	local fus = {}
	for a, t in pairs(m.fu) do
		for b, e in pairs(t) do
			if e.n >= 2 then fus[#fus + 1] = { a .. " > " .. b, (e.hit + 1) / (e.n + 2), e } end
		end
	end
	table.sort(fus, function(x, y) return x[2] > y[2] end)
	for i = 1, math.min(5, #fus) do
		add(string.format(" %s  %d/%d", fus[i][1], fus[i][3].hit, fus[i][3].n))
	end
	if #fus == 0 then add(" none yet - fight a dummy for a minute") end

	add("ABILITIES (range class, variants, best combo)")
	local al = abilityLines(m)
	for i = 1, math.min(6, #al) do add(" " .. al[i]) end
	if #al == 0 then add(" none found yet") end

	add("REACH (hit rate by distance in studs)")
	local rl = 0
	for act, bins in pairs(m.reach) do
		if rl >= 5 then break end
		local parts = {}
		for b = 1, 8 do
			local c = bins["b" .. b]
			if c and c.n >= 2 then
				parts[#parts + 1] = string.format("%s:%d%%", b <= 7 and ("<=" .. ({ 3, 5, 7, 10, 14, 20, 30 })[b]) or ">30", math.floor(c.h / c.n * 100))
			end
		end
		if #parts > 0 then
			rl = rl + 1
			add(" " .. act .. " " .. table.concat(parts, " "))
		end
	end
	if rl == 0 then add(" none yet - turn Train mode on near a dummy") end

	add("DEFENCE (what worked vs each enemy move)")
	local dl = 0
	for anim, t in pairs(m.def) do
		if dl >= 4 then break end
		local parts = {}
		for opt, c in pairs(t) do parts[#parts + 1] = string.format("%s %d/%d", opt, c.ok, c.n) end
		dl = dl + 1
		add(" " .. anim .. ": " .. table.concat(parts, ", "))
	end
	if dl == 0 then add(" none yet") end

	add("COMBOS (avg score, tries)")
	local cs = {}
	for key, c in pairs(m.cmb) do
		if c.n > 0 then cs[#cs + 1] = { key, c.r / c.n, c.n } end
	end
	table.sort(cs, function(a, b) return a[2] > b[2] end)
	for i = 1, math.min(4, #cs) do add(string.format(" %s  %.2f (x%d)", cs[i][1], cs[i][2], cs[i][3])) end
	if #cs == 0 then add(" none tried yet") end

	add("ADAPTATION (learned shifts)")
	local shifts = {}
	for key, mm in pairs(m.mult) do
		for a, v in pairs(mm) do
			if v > 1.25 or v < 0.8 then shifts[#shifts + 1] = { key .. " " .. a, v } end
		end
	end
	table.sort(shifts, function(a, b) return math.abs(math.log(a[2])) > math.abs(math.log(b[2])) end)
	for i = 1, math.min(6, #shifts) do add(string.format(" [%s] x%.2f", shifts[i][1], shifts[i][2])) end
	if #shifts == 0 then add(" nothing learned yet") end
	return table.concat(L, "\n")
end

----------------------------------------------------------------------
-- GUI
----------------------------------------------------------------------
local function buildGui()
local C = {
	bg = Color3.fromRGB(20, 20, 26), panel = Color3.fromRGB(32, 32, 42),
	accent = Color3.fromRGB(122, 92, 255), on = Color3.fromRGB(52, 160, 96),
	off = Color3.fromRGB(64, 64, 78), text = Color3.fromRGB(235, 235, 245),
	dim = Color3.fromRGB(160, 160, 180), bad = Color3.fromRGB(190, 64, 64),
}

local function new(class, props, parent)
	local o = Instance.new(class)
	for k, v in pairs(props or {}) do o[k] = v end
	if parent then o.Parent = parent end
	return o
end
local function corner(o, r) new("UICorner", { CornerRadius = UDim.new(0, r or 6) }, o) end

local gui = Instance.new("ScreenGui")
gui.Name = "JJSSparringAI_" .. tostring(math.random(1000, 9999))
gui.ResetOnSpawn = false
gui.DisplayOrder = 999
do
	local targets = {}
	if gethui then targets[#targets + 1] = function() return gethui() end end
	targets[#targets + 1] = function() return game:GetService("CoreGui") end
	targets[#targets + 1] = function() return LP:WaitForChild("PlayerGui") end
	for _, get in ipairs(targets) do
		local ok = pcall(function() gui.Parent = get() end)
		if ok and gui.Parent then break end
	end
end

local DEFAULT_SIZE = UDim2.fromOffset(270, 320)
local win = new("Frame", {
	Size = DEFAULT_SIZE, Position = UDim2.fromOffset(10, 60),
	BackgroundColor3 = C.bg, BorderSizePixel = 0, Active = true,
}, gui)
corner(win, 8)

local title = new("TextLabel", {
	Size = UDim2.new(1, 0, 0, 26), BackgroundColor3 = C.panel, BorderSizePixel = 0,
	Text = "  JJS Sparring AI v6", TextColor3 = C.text, Font = Enum.Font.GothamBold,
	TextSize = 12, TextXAlignment = Enum.TextXAlignment.Left,
}, win)
corner(title, 8)

local body = new("Frame", {
	Size = UDim2.new(1, 0, 1, -26), Position = UDim2.fromOffset(0, 26), BackgroundTransparency = 1,
}, win)

local function titleBtn(text, xOff, color, cb)
	local b = new("TextButton", {
		Size = UDim2.fromOffset(20, 18), Position = UDim2.new(1, xOff, 0.5, -9), BackgroundColor3 = color,
		Text = text, TextColor3 = C.text, Font = Enum.Font.GothamBold, TextSize = 12, BorderSizePixel = 0,
	}, title)
	corner(b, 4)
	b.MouseButton1Click:Connect(cb)
	return b
end

-- resize grip
local grip = new("TextButton", {
	Size = UDim2.fromOffset(16, 16), Position = UDim2.new(1, -16, 1, -16), BackgroundColor3 = C.accent,
	Text = "", BorderSizePixel = 0, ZIndex = 10, AutoButtonColor = false,
}, win)
corner(grip, 4)

local dragging, dragStart, startPos
local resizing, rStart, rSize
title.InputBegan:Connect(function(i)
	if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
		dragging, dragStart, startPos = true, i.Position, win.Position
	end
end)
grip.InputBegan:Connect(function(i)
	if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
		resizing, rStart, rSize = true, i.Position, win.AbsoluteSize
	end
end)
conn(UIS.InputChanged:Connect(function(i)
	local mv = (i.UserInputType == Enum.UserInputType.MouseMovement or i.UserInputType == Enum.UserInputType.Touch)
	if not mv then return end
	if dragging then
		local d = i.Position - dragStart
		win.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
	elseif resizing then
		local d = i.Position - rStart
		win.Size = UDim2.fromOffset(clamp(rSize.X + d.X, 220, 560), clamp(rSize.Y + d.Y, 180, 640))
	end
end))
conn(UIS.InputEnded:Connect(function(i)
	if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
		dragging, resizing = false, false
	end
end))

-- tabs
local tabBar = new("Frame", { Size = UDim2.new(1, -10, 0, 22), Position = UDim2.fromOffset(5, 3), BackgroundTransparency = 1 }, body)
new("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 3), SortOrder = Enum.SortOrder.LayoutOrder }, tabBar)
local pageHost = new("Frame", { Size = UDim2.new(1, -10, 1, -30), Position = UDim2.fromOffset(5, 28), BackgroundTransparency = 1 }, body)

local tabs, pages = {}, {}
local function showTab(name)
	for n, p in pairs(pages) do p.Visible = (n == name) end
	for n, b in pairs(tabs) do b.BackgroundColor3 = (n == name) and C.accent or C.panel end
end

local function mkPage(name, order)
	local b = new("TextButton", {
		Size = UDim2.new(1 / 7, -3, 1, 0), BackgroundColor3 = C.panel, Text = name, TextColor3 = C.text,
		Font = Enum.Font.GothamBold, TextSize = 9, BorderSizePixel = 0, LayoutOrder = order,
	}, tabBar)
	corner(b, 5)
	local p = new("ScrollingFrame", {
		Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, BorderSizePixel = 0, ScrollBarThickness = 6,
		ScrollBarImageColor3 = C.accent, CanvasSize = UDim2.new(0, 0, 0, 0),
		AutomaticCanvasSize = Enum.AutomaticSize.Y, ScrollingDirection = Enum.ScrollingDirection.Y,
		ScrollingEnabled = true, Visible = false,
	}, pageHost)
	new("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, p)
	new("UIPadding", { PaddingBottom = UDim.new(0, 22) }, p)
	tabs[name], pages[name] = b, p
	b.MouseButton1Click:Connect(function() showTab(name) end)
	return p
end

local function add(page, class, props)
	local n = (page:GetAttribute("n") or 0) + 1
	page:SetAttribute("n", n)
	props.LayoutOrder = n
	return new(class, props, page)
end

local function wLabel(page, text)
	return add(page, "TextLabel", {
		Size = UDim2.new(1, -10, 0, 16), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
		Text = text, TextColor3 = C.dim, Font = Enum.Font.Code, TextSize = 11, TextWrapped = true,
		TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top,
	})
end

local function wButton(page, text, cb, color)
	local b = add(page, "TextButton", {
		Size = UDim2.new(1, -10, 0, 26), BackgroundColor3 = color or C.accent, Text = text, TextColor3 = C.text,
		Font = Enum.Font.GothamBold, TextSize = 11, BorderSizePixel = 0,
	})
	corner(b, 5)
	b.MouseButton1Click:Connect(cb)
	return b
end

local function wToggle(page, text, init, cb)
	local state = init and true or false
	local b = add(page, "TextButton", {
		Size = UDim2.new(1, -10, 0, 26), BackgroundColor3 = C.off, Text = "", TextColor3 = C.text,
		Font = Enum.Font.GothamBold, TextSize = 11, BorderSizePixel = 0,
	})
	corner(b, 5)
	local api = {}
	local function paint()
		b.Text = text .. ":  " .. (state and "ON" or "OFF")
		b.BackgroundColor3 = state and C.on or C.off
	end
	function api.set(v, silent)
		state = v and true or false
		paint()
		if not silent then cb(state) end
	end
	function api.get() return state end
	b.MouseButton1Click:Connect(function() api.set(not state) end)
	paint()
	return api
end

local function wStepper(page, text, minV, maxV, step, init, fmt, cb)
	local v = init
	local f = add(page, "Frame", { Size = UDim2.new(1, -10, 0, 26), BackgroundColor3 = C.panel, BorderSizePixel = 0 })
	corner(f, 5)
	new("TextLabel", {
		Size = UDim2.new(1, -104, 1, 0), Position = UDim2.fromOffset(6, 0), BackgroundTransparency = 1,
		Text = text, TextColor3 = C.text, Font = Enum.Font.Gotham, TextSize = 11, TextXAlignment = Enum.TextXAlignment.Left,
	}, f)
	local function sbtn(t, x)
		local b = new("TextButton", {
			Size = UDim2.fromOffset(24, 20), Position = UDim2.new(1, x, 0.5, -10), BackgroundColor3 = C.off,
			Text = t, TextColor3 = C.text, Font = Enum.Font.GothamBold, TextSize = 13, BorderSizePixel = 0,
		}, f)
		corner(b, 4)
		return b
	end
	local minus, plus = sbtn("-", -94), sbtn("+", -28)
	local val = new("TextLabel", {
		Size = UDim2.fromOffset(38, 20), Position = UDim2.new(1, -68, 0.5, -10), BackgroundTransparency = 1,
		Text = fmt(v), TextColor3 = C.text, Font = Enum.Font.GothamBold, TextSize = 11,
	}, f)
	local function set(nv)
		v = clamp(math.floor(nv * 100 + 0.5) / 100, minV, maxV)
		val.Text = fmt(v)
		cb(v)
	end
	minus.MouseButton1Click:Connect(function() set(v - step) end)
	plus.MouseButton1Click:Connect(function() set(v + step) end)
end

local function wTextbox(page, placeholder, init, cb)
	local t = add(page, "TextBox", {
		Size = UDim2.new(1, -10, 0, 24), BackgroundColor3 = C.panel, Text = init or "", PlaceholderText = placeholder,
		TextColor3 = C.text, PlaceholderColor3 = C.dim, Font = Enum.Font.Gotham, TextSize = 11,
		ClearTextOnFocus = false, BorderSizePixel = 0,
	})
	corner(t, 5)
	t.FocusLost:Connect(function() cb(t.Text) end)
	return t
end

local function pct(v) return tostring(math.floor(v)) .. "%" end
local function num(v) return tostring(math.floor(v)) end

-- forward-declared widgets so the logic can sync them
local botToggle, recToggle

local function setBot(on)
	if on == bot.on then return end
	if on and rec.on then
		rec.on = false
		rq = {}
		if recToggle then recToggle.set(false, true) end
		log("Recording stopped (AI started)")
	end
	bot.on = on
	if on then
		bot.nextAct, bot.depth, bot.pending, bot.atkSince, bot.target, bot.mindAt = nil, 0, {}, nil, nil, -99
		bot.lastP, bot.resp, bot.coreAt, bot.blockUntil = nil, {}, -99, 0
		bot.script, bot.def, bot.hurt, bot.antic = nil, nil, {}, nil
		bot.held, bot.info = {}, {}
		log("AI Fighter ON (replay: " .. cfg.replay .. ")")
	else
		releaseAll()
		bot.nextAct, bot.status = nil, "off"
		local mh = LP.Character and LP.Character:FindFirstChildOfClass("Humanoid")
		if mh then mh.AutoRotate = true mh:Move(Vector3.zero, false) end
		if cfg.learn and cfg.autosave then saveBrain(cfg.profile) end
		log("AI Fighter OFF")
	end
	if botToggle then botToggle.set(on, true) end
end

local function setRec(on)
	if on and bot.on then
		log("Turn the AI off before recording")
		if recToggle then recToggle.set(false, true) end
		return
	end
	rec.on = on
	rq = {}
	if on then
		rec.prevAct, rec.chain, rec.pendingActs, rec.downAt = nil, {}, {}, {}
		rec.downAct, rec.lastTouch = {}, nil
		log("Recording ON as " .. myChar.name .. " (" .. (cfg.source == "remote" and "remote events" or "keys + mouse") .. ")")
		if cfg.source == "remote" and hookState ~= "ok" then
			log("Remote hook problem: " .. hookState)
		end
	else
		commitChain()
		log("Recording OFF")
	end
end

local function setCharName(t)
	t = t:match("^%s*(.-)%s*$")
	if t ~= "" and myChar.name == "Unknown" and Brain.minds.Unknown and not Brain.minds[t] then
		Brain.minds[t] = Brain.minds.Unknown
		Brain.minds.Unknown = nil
		log("Renamed 'Unknown' data to " .. t)
	end
	cfg.charName = t
	refreshMyChar()
	log("My character: " .. (t == "" and "auto-detect" or t))
end

-- pages
local pFight = mkPage("Fight", 1)
local pTgt = mkPage("Target", 2)
local pRec = mkPage("Record", 3)
local pTest = mkPage("Test", 4)
local pChip = mkPage("Chips", 5)
local pBrain = mkPage("Brain", 6)
local pLog = mkPage("Log", 7)

-- Fight
local statusLbl = wLabel(pFight, "...")
botToggle = wToggle(pFight, "AI Fighter (RightCtrl)", false, setBot)
local function replayText() return "Replay: " .. (cfg.replay == "touch" and "Touch taps (experimental)" or "Remote events") end
local repBtn
repBtn = wButton(pFight, replayText(), function()
	cfg.replay = (cfg.replay == "remote") and "touch" or "remote"
	repBtn.Text = replayText()
end, C.off)
wStepper(pFight, "Aggression", 0, 10, 1, cfg.aggr, num, function(v) cfg.aggr = v end)
wStepper(pFight, "Reaction (ms)", 80, 500, 20, cfg.reaction, num, function(v) cfg.reaction = v end)
wStepper(pFight, "Humanize jitter", 0, 60, 5, cfg.humanize, pct, function(v) cfg.humanize = v end)
wStepper(pFight, "Exploration", 0, 20, 1, cfg.explore, pct, function(v) cfg.explore = v end)
wStepper(pFight, "Learning rate", 5, 60, 5, cfg.learnRate, pct, function(v) cfg.learnRate = v end)
wToggle(pFight, "Learn while fighting", cfg.learn, function(v) cfg.learn = v end)
wToggle(pFight, "Camera locks on target", cfg.camLock, function(v) cfg.camLock = v end)
wToggle(pFight, "Train mode (learn reach on a dummy)", cfg.train, function(v) cfg.train = v end)
wToggle(pFight, "Smart defence (block / dodge)", cfg.smartDef, function(v) cfg.smartDef = v end)
wToggle(pFight, "Predict enemy (pre-block)", cfg.predict, function(v) cfg.predict = v end)
wToggle(pFight, "Combos (M1x3 > jump > M1 ...)", cfg.combos, function(v) cfg.combos = v end)
wToggle(pFight, "Evasive cancel (dash out of stun)", cfg.evade, function(v) cfg.evade = v end)
wToggle(pFight, "Chase a fleeing enemy (front dash)", cfg.chase, function(v) cfg.chase = v end)

-- Target
wToggle(pTgt, "Fight players", cfg.fightPlayers, function(v) cfg.fightPlayers = v end)
wToggle(pTgt, "Fight NPCs / dummies", cfg.fightNpcs, function(v) cfg.fightNpcs = v end)
wLabel(pTgt, "Name filter (comma list, blank = all):")
wTextbox(pTgt, "e.g. dummy, bob", "", function(t)
	cfg.target = t
	log("Name filter: " .. (t == "" and "none" or t))
end)
local modeBtn
modeBtn = wButton(pTgt, "Target mode: " .. MODES[cfg.targetMode], function()
	cfg.targetMode = cfg.targetMode % #MODES + 1
	modeBtn.Text = "Target mode: " .. MODES[cfg.targetMode]
end, C.off)
wStepper(pTgt, "Acquire range", 30, 500, 10, cfg.acquire, num, function(v) cfg.acquire = v end)
local charLbl = wLabel(pTgt, "...")
wTextbox(pTgt, "my character (blank = auto)", "", setCharName)
local playBtn
playBtn = wButton(pTgt, "Play as: Auto", function()
	local names = { "" }
	for _, e in ipairs(sortedKeys(Brain.minds, function(m) return m.samples end)) do names[#names + 1] = e[1] end
	local idx = 1
	for i, n in ipairs(names) do
		if n == cfg.playAs then idx = i end
	end
	cfg.playAs = names[idx % #names + 1]
	playBtn.Text = "Play as: " .. (cfg.playAs == "" and "Auto" or cfg.playAs)
end, C.off)
local tgtLbl = wLabel(pTgt, "...")

-- Record
recToggle = wToggle(pRec, "Recording", false, setRec)
local recLbl = wLabel(pRec, "...")
local function srcText() return "Record source: " .. (cfg.source == "remote" and "Remote events (phone + PC)" or "Keys + mouse (PC only)") end
local srcBtn
srcBtn = wButton(pRec, srcText(), function()
	if rec.on then log("Stop recording first") return end
	cfg.source = (cfg.source == "remote") and "keys" or "remote"
	srcBtn.Text = srcText()
end, C.off)
wLabel(pRec, "Remote hook: " .. hookState)
wLabel(pRec, "Never record remotes whose name contains (comma list):")
wTextbox(pRec, "camera,update,debug", cfg.ignore, function(t)
	cfg.ignore = t
	log("Ignore list: " .. (t == "" and "none" or t))
end)
wButton(pRec, "Scan / add known moves", addKnown)
wButton(pRec, "Test-fire all my moves", function() runTest("all") end)
wLabel(pRec, "Profile name:")
wTextbox(pRec, "profile name", cfg.profile, function(t) if t ~= "" then cfg.profile = t end end)
wButton(pRec, "Save profile", function() saveBrain(cfg.profile, true) end, C.on)
wButton(pRec, "Load profile (replaces current)", function() loadBrain(cfg.profile) end)
wButton(pRec, "Copy profile JSON", function()
	if setclipboard then
		pcall(function() setclipboard(HttpService:JSONEncode(Brain)) end)
		log("Profile JSON copied")
	else
		log("setclipboard not supported")
	end
end)
wToggle(pRec, "Autosave while recording", cfg.autosave, function(v) cfg.autosave = v end)
wButton(pRec, "Wipe brain (new empty profile)", function() local keep = Brain.chips Brain = newBrain() Brain.chips = keep bot.mindAt = -99 log("Brain wiped (chips kept)") end, C.bad)

-- Test
local testLbl = wLabel(pTest, "...")
wLabel(pTest, "Stand near a dummy, AI OFF, then test:")
wButton(pTest, "Test M1 / punch", function() runTest("m1") end)
wButton(pTest, "Test Block (hold)", function() runTest("block") end)
wButton(pTest, "Test 4th slot", function() runTest("slot4") end)
wButton(pTest, "Auto-fix core moves", calibrate, C.on)
wButton(pTest, "Test ALL my moves", function() runTest("all") end)
wButton(pTest, "Re-scan my moves", addKnown, C.off)
wButton(pTest, "Hook self-test (recording)", function() task.spawn(hookSelfTest) end, C.off)
wButton(pTest, "Test side dash", function() runTest("side") end)
wButton(pTest, "Test jump", function() runTest("jump") end)
wButton(pTest, "Test combo: M1x3 > jump > M1 > land > M1", function() runCombo("M1x3>Jump>M1>Land>M1") end)
wButton(pTest, "Scan variants (see Log)", scanVariants, C.off)
wButton(pTest, "Detect hotbar slots (Log)", showSlots, C.off)
wButton(pTest, "Find evasive bar / stun (Log)", showEvasive, C.off)
wButton(pTest, "What the AI knows about my moves", showAbilities, C.off)
wLabel(pTest, "Hotbar slots, only if auto-detect is wrong (e.g. 1=Lapse Blue, 2=Reversal Red):")
wTextbox(pTest, "1=Lapse Blue, 2=Reversal Red", cfg.slotMap, function(t)
	cfg.slotMap = t
	bot.slotsAt, bot.coreAt = -99, -99
	log("Slot map: " .. (t == "" and "auto" or t))
end)
wLabel(pTest, "Evasive bar name (blank = auto: anything called evasive / evade):")
wTextbox(pTest, "evasive", cfg.evadeName, function(t)
	cfg.evadeName = t:match("^%s*(.-)%s*$")
	log("Evasive name: " .. (cfg.evadeName == "" and "auto" or cfg.evadeName))
end)
wLabel(pTest, "Variant remotes inside a move's RE folder (comma list, e.g. Special):")
wTextbox(pTest, "RightActivated,Special", cfg.variantRemote, function(t)
	cfg.variantRemote = t
	bot.coreAt = -99
	log("Variant remotes: " .. (t == "" and "none" or t))
end)
wLabel(pTest, "M1 service name (Cobalt path: ...Services.<this>.RE.Activated):")
wTextbox(pTest, "GojoService", cfg.m1Service, function(t)
	t = t:match("^%s*(.-)%s*$")
	cfg.m1Service = t
	warnedM1 = {}
	bot.coreAt = -99
	log("M1 service: " .. (t == "" and "none" or t))
end)
wLabel(pTest, "4th slot move name (as shown in Character.Moveset):")
wTextbox(pTest, "Twofold Kick", cfg.slot4, function(t)
	cfg.slot4 = t:match("^%s*(.-)%s*$")
	log("4th slot move: " .. cfg.slot4)
end)

-- Chips: combos you type or record; the AI tries them, keeps the ones that work, and they stay saved
local chipLbl = wLabel(pChip, "...")
wLabel(pChip, "Example:  m1 3 times, ability 3, special R, ability 1, front dash, m1 3 times, side dash, ability 2")
local chipName = wTextbox(pChip, "chip name (e.g. rush 1)", "", function() end)
local chipText = wTextbox(pChip, "write the combo, comma separated", "", function() end)
chipText.MultiLine, chipText.TextWrapped, chipText.TextYAlignment = true, true, Enum.TextYAlignment.Top
chipText.Size = UDim2.new(1, -10, 0, 70)
local function chipNameText() return chipName.Text:match("^%s*(.-)%s*$") end
local function findChip(name)
	for i, c in ipairs(Brain.chips) do
		if c.name == name then return c, i end
	end
	return nil
end
local function chipsChanged()
	KB.saveChips()
	saveBrain(cfg.profile)
	bot.coreAt = -99
end
wButton(pChip, "Save chip", function()
	local name = chipNameText()
	if name == "" then log("Give the chip a name first") return end
	local steps = KB.parseChip(chipText.Text)
	if #steps == 0 then log("I couldn't read any steps - write moves like: m1 3 times, ability 2, front dash") return end
	local c = findChip(name)
	if c then
		c.text, c.steps, c.gaps, c.on = chipText.Text, steps, nil, true
	else
		Brain.chips[#Brain.chips + 1] = { name = name, text = chipText.Text, steps = steps, on = true }
	end
	chipsChanged()
	log("Chip '" .. name .. "' saved: " .. table.concat(steps, " "))
end, C.on)
local chipRecBtn
chipRecBtn = wButton(pChip, "Record chip (tap to start / stop)", function()
	local cr = KB.chipRec
	if not cr.on then
		if bot.on then log("Turn the AI off first") return end
		cr.on, cr.steps, cr.gaps, cr.last = true, {}, {}, 0
		setRec(true)
		recToggle.set(true, true)
		chipRecBtn.Text = "STOP recording chip"
		log("Recording a chip - do the combo with your buttons")
	else
		cr.on = false
		setRec(false)
		recToggle.set(false, true)
		chipRecBtn.Text = "Record chip (tap to start / stop)"
		if #cr.steps == 0 then log("Nothing recorded - check the hook (Test tab -> Hook self-test)") return end
		local name = chipNameText()
		if name == "" then name = "rec " .. (#Brain.chips + 1) end
		local text = table.concat(cr.steps, " > ")
		local c = findChip(name)
		if c then
			c.text, c.steps, c.gaps, c.on = text, cr.steps, cr.gaps, true
		else
			Brain.chips[#Brain.chips + 1] = { name = name, text = text, steps = cr.steps, gaps = cr.gaps, on = true }
		end
		cr.steps, cr.gaps = {}, {}
		chipsChanged()
		log("Chip '" .. name .. "' recorded and saved")
	end
end)
wButton(pChip, "Test chip on a dummy (AI off)", function()
	local name = chipNameText()
	if not findChip(name) then log("No chip named '" .. name .. "'") return end
	runCombo("chip:" .. name)
end)
wButton(pChip, "Show chip in the box", function()
	local c = findChip(chipNameText())
	if c then chipText.Text = c.text else log("No chip with that name") end
end, C.off)
wButton(pChip, "Turn chip on / off", function()
	local c = findChip(chipNameText())
	if not c then log("No chip with that name") return end
	c.on = (c.on == false)
	chipsChanged()
	log("Chip '" .. c.name .. "' is now " .. (c.on and "ON" or "OFF"))
end, C.off)
wButton(pChip, "Delete chip", function()
	local name = chipNameText()
	local c, i = findChip(name)
	if not c then log("No chip with that name") return end
	table.remove(Brain.chips, i)
	for _, mm in pairs(Brain.minds) do mm.cmb["chip:" .. name] = nil end
	chipsChanged()
	log("Chip '" .. name .. "' deleted")
end, C.bad)

-- Brain
local brainLbl = wLabel(pBrain, "...")
wButton(pBrain, "Reset learned adaptation only", function()
	for _, m in pairs(Brain.minds) do m.mult, m.fu, m.cdl = {}, {}, {} end
	log("Adaptation reset")
end, C.bad)

-- Log
local logLbl = wLabel(pLog, "...")
wButton(pLog, "Clear log", function() logLines = {} end)

local function unload()
	pcall(function() setBot(false) end)
	pcall(function() RunService:UnbindFromRenderStep("JJS_AI_BOT") end)
	if cfg.learn and cfg.autosave then pcall(saveBrain, cfg.profile) end
	if HOOK then HOOK.fn = nil end
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	pcall(function() gui:Destroy() end)
	genv.JJS_AI_UNLOAD = nil
end
genv.JJS_AI_UNLOAD = unload

local collapsed, expandedSize = false, DEFAULT_SIZE
titleBtn("x", -24, C.bad, unload)
titleBtn("-", -48, C.off, function()
	collapsed = not collapsed
	body.Visible = not collapsed
	grip.Visible = not collapsed
	if collapsed then
		expandedSize = win.Size
		win.Size = UDim2.fromOffset(win.AbsoluteSize.X, 26)
	else
		win.Size = expandedSize
	end
end)
showTab("Fight")

----------------------------------------------------------------------
-- wiring
----------------------------------------------------------------------
conn(UIS.InputBegan:Connect(function(input, gp)
	if UIS:GetFocusedTextBox() then return end
	local kc = input.KeyCode
	if kc == Enum.KeyCode.RightControl then setBot(not bot.on) return end
	if kc == Enum.KeyCode.RightShift then win.Visible = not win.Visible return end
	if not rec.on or bot.on then return end
	local t = input.UserInputType
	if t == Enum.UserInputType.Touch then
		-- phone: remember where the finger went down, the next remote call is that button
		if cfg.source == "remote" then
			rec.lastTouch = { x = input.Position.X, y = input.Position.Y, t = os.clock() }
		end
		return
	end
	if cfg.source ~= "keys" then return end
	if gp and (t == Enum.UserInputType.MouseButton1 or t == Enum.UserInputType.MouseButton2) then return end
	local act = inputToAction(input)
	if not act then return end
	local now = os.clock()
	rec.downAt[act] = now
	pressRec(act, now)
end))

conn(UIS.InputEnded:Connect(function(input)
	if not rec.on or bot.on or cfg.source ~= "keys" then return end
	local act = inputToAction(input)
	local t0 = act and rec.downAt[act]
	if t0 then
		local h = os.clock() - t0
		if h > 0 and h < 5 then
			local s = getAct(recMind(), act)
			s.holdSum, s.holdN = s.holdSum + h, s.holdN + 1
		end
		rec.downAt[act] = nil
	end
end))

conn(LP.CharacterAdded:Connect(function()
	releaseAll()
	bot.nextAct, bot.pending, bot.resp, bot.lastP, bot.script, bot.def = nil, {}, {}, nil, nil, nil
	bot.coreAt = -99
end))

-- jumps are recorded as the pseudo move "JUMP" (so combos with a jump can be learned)
local function hookJumps(ch)
	local h = ch and ch:WaitForChild("Humanoid", 5)
	if h then
		conn(h.StateChanged:Connect(function(_, s)
			if s == Enum.HumanoidStateType.Jumping and rec.on then rec.jumps[#rec.jumps + 1] = os.clock() end
		end))
	end
end
conn(LP.CharacterAdded:Connect(function(ch) task.spawn(hookJumps, ch) end))
if LP.Character then task.spawn(hookJumps, LP.Character) end

-- bot runs after the default control module so our Move() wins
pcall(function() RunService:UnbindFromRenderStep("JJS_AI_BOT") end)
RunService:BindToRenderStep("JJS_AI_BOT", Enum.RenderPriority.Camera.Value + 1, function(dt)
	if not bot.on then return end
	local ok, err = pcall(botStep, dt, os.clock())
	if not ok and tostring(err) ~= bot.lastErr then
		bot.lastErr = tostring(err)
		log("bot error: " .. bot.lastErr)
	end
end)

local acc = { fp = 0, ident = 0, ui = 0 }
local lastRecErr = ""
conn(RunService.Heartbeat:Connect(function(dt)
	local now = os.clock()

	-- keep my own moveset fingerprint + character guess fresh
	acc.fp = acc.fp + dt
	if acc.fp >= 0.2 then
		acc.fp = 0
		pcall(function()
			local ch = LP.Character
			local mh = ch and ch:FindFirstChildOfClass("Humanoid")
			if mh then
				local id = scanAnim(mh)
				if id then observe(ch, id) end
			end
		end)
	end
	acc.ident = acc.ident + dt
	if acc.ident >= 1 then
		acc.ident = 0
		pcall(refreshMyChar)
	end

	if rec.on and not bot.on then
		-- remote calls heard by the hook since the last frame
		if #rq > 0 then
			local q = rq
			rq = {}
			for _, item in ipairs(q) do
				local ok, err = pcall(ingestRemote, item)
				if not ok and tostring(err) ~= lastRecErr then
					lastRecErr = tostring(err)
					log("remote error: " .. lastRecErr)
				end
			end
		end
		rec.acc = rec.acc + dt
		if rec.acc >= TICK then
			rec.acc = rec.acc - TICK
			local ok, err = pcall(recorderTick, now)
			if not ok and tostring(err) ~= lastRecErr then
				lastRecErr = tostring(err)
				log("recorder error: " .. lastRecErr)
			end
		end
		rec.saveAcc = rec.saveAcc + dt
		if cfg.autosave and rec.dirty and rec.saveAcc >= 45 then
			rec.saveAcc = 0
			saveBrain(cfg.profile)
		end
	end

	if bot.on and cfg.learn and cfg.autosave then -- the AI keeps what it learns
		rec.saveAcc = rec.saveAcc + dt
		if rec.saveAcc >= 30 then
			rec.saveAcc = 0
			saveBrain(cfg.profile)
		end
	end

	acc.ui = acc.ui + dt
	if acc.ui >= 0.4 then
		acc.ui = 0
		local st, view = bot.st, bot.view
		local lines = {}
		lines[#lines + 1] = string.format("AI: %s (%s) | replay: %s", bot.on and "ON" or "OFF", bot.status, cfg.replay)
		lines[#lines + 1] = string.format("Me: %s | AI uses: %s", myChar.name, bot.on and bot.mindName or "-")
		if bot.mindNote and bot.on then lines[#lines + 1] = "! " .. bot.mindNote end
		if bot.on and st then
			lines[#lines + 1] = string.format("Target: %s | near: %d", st.entity and st.entity.name or "?", st.crowd)
			lines[#lines + 1] = string.format("Dist %.1f | You %d%% | Foe %d%%", st.dist, math.floor(st.myHp * 100), math.floor(st.enHp * 100))
			local v = view or st
			lines[#lines + 1] = string.format("Threat: %s%s | Move: %s", v.es, v.animName and (" '" .. v.animName .. "'") or "", bot.intent)
			lines[#lines + 1] = string.format("Last: %s (%.1fs ago) | fired %d | hits %d", bot.lastAct, now - bot.lastActT, bot.fired, bot.hits)
			lines[#lines + 1] = string.format("Mode: %s | range %.1f | %s", bot.mode, bot.range,
				bot.script and ("combo " .. bot.script.key) or (bot.def and ("defend: " .. bot.def.opt) or "-"))
			lines[#lines + 1] = string.format("Reads: next %s%s", bot.pred, bot.antic and " (pre-block)" or "")
			local evv = findEvasive()
			lines[#lines + 1] = string.format("Evasive: %s | stun: %s | slots: %s", evv and (math.floor(evv * 100) .. "%") or "?", bot.stunSince and bot.stunWhy or "no", bot.slotsHow)
		end
		statusLbl.Text = table.concat(lines, "\n")

		if pages.Target.Visible then
			charLbl.Text = string.format("Detected: %s (%s)", myChar.name, myChar.src)
			local list = getTargets()
			local rows = {}
			for i = 1, math.min(6, #list) do
				local e = list[i]
				rows[#rows + 1] = string.format("%s%s %.0fst %d%%", e.player and "" or "[npc] ", e.name, e.dist,
					math.floor(e.hum.Health / math.max(e.hum.MaxHealth, 1) * 100))
			end
			tgtLbl.Text = "Nearby targets: " .. #list .. (#rows > 0 and ("\n" .. table.concat(rows, "\n")) or "")
		end

		if pages.Record.Visible then
			local m = Brain.minds[myChar.name]
			recLbl.Text = string.format("%s\nCharacter: %s\nInputs this session: %d\nSamples (this char): %d | remote moves: %d\n%s",
				rec.on and "REC  (fight something in range)" or "Not recording",
				myChar.name, rec.events, m and m.samples or 0, m and countKeys(m.rem) or 0,
				rec.fighting and "Enemy in range: yes" or "Enemy in range: no")
		end

		if pages.Test.Visible then
			local m = bot.mind or Brain.minds[myChar.name]
			local T = {}
			T[#T + 1] = "Hook: " .. hookState .. " | record: " .. cfg.source
			if m then
				T[#T + 1] = "Profile: " .. (bot.mind and bot.mindName or myChar.name)
				T[#T + 1] = "M1: " .. (findRole(m, "m1", "(false)") or "MISSING")
				T[#T + 1] = "Block: " .. (findRole(m, "block") or "MISSING")
				T[#T + 1] = "4th slot: " .. (slotAct(m) or "MISSING")
				local ab = 0
				for act in pairs(m.rem) do
					if roleOf(m, act) == "ability" then ab = ab + 1 end
				end
				T[#T + 1] = string.format("Abilities: %d | ability hits ok: %d", ab, bot.okCount)
			else
				T[#T + 1] = "No profile yet - press 'Re-scan my moves'"
			end
			testLbl.Text = table.concat(T, "\n")
		end

		if pages.Chips.Visible then
			local L = { "Saved chips: " .. #Brain.chips .. (KB.chipRec.on and ("   RECORDING: " .. #KB.chipRec.steps .. " moves") or "") }
			for i, c in ipairs(Brain.chips) do
				if i > 8 then break end
				local e
				for _, mm in pairs(Brain.minds) do e = e or mm.cmb["chip:" .. c.name] end
				L[#L + 1] = string.format("%s %s (%d steps)%s", c.on == false and "[off]" or "[on]", c.name, #c.steps,
					(e and e.n > 0) and string.format("  used %dx, score %.2f", e.n, e.r / e.n) or "")
			end
			chipLbl.Text = table.concat(L, "\n")
		end

		if pages.Brain.Visible then brainLbl.Text = brainReport() end
		if pages.Log.Visible then
			local from = math.max(1, #logLines - 24)
			logLbl.Text = table.concat(logLines, "\n", from, #logLines)
		end
	end
end))

pcall(function()
	KB.loadChips()
	if readfile and isfile and isfile(profilePath(cfg.profile)) then loadBrain(cfg.profile) end
end)
log("v6 ready (" .. (IS_MOBILE and "phone" or "PC") .. "). AI Fighter ON near a dummy. Test tab: Detect hotbar slots / Find evasive bar / What the AI knows. Chips tab: your own combos. Hook: " .. hookState)
end -- buildGui
buildGui()
