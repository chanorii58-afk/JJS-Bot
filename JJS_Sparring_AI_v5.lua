--[[
	JJS Sparring AI v5  -  private-server sparring partner (executor script, phone friendly)

	v5 = v4.1 + SMART LAYER  (switch it off with "Smart AI" on the Fight tab to get plain v4.1)
	  * RANGE: before every M1 / ability it predicts where the enemy will be and checks the distance.
	    It learns the distance window where each move really hits (per move, per distance band) and
	    won't throw a move that would miss; it walks / dashes into range first.
	  * READS THE ENEMY: remembers each enemy move's hit time, reach and length, and what enemy move
	    usually follows which (so it can see M1 > M1 > M1 > finisher coming).
	  * DEFENCE: for every enemy move it tries block / back dash / side dash / jump / take-it, at early
	    or late timing, and keeps whatever worked (per enemy move). Then it counter-attacks (punish).
	  * COMBO PLANS: M1x4, M1x4 + jump + M1, M1x3 > ability, ability > M1x3, dash-in + M1x4 and your own
	    recorded combos. Each plan is scored per distance band; plans that land get used more.
	  * VARIANTS: "Find ability variants" on the Test tab probes the sibling remotes of every ability
	    (R / special / hold versions). The AI then picks the variant that hits best at that distance.
	  * LEARNS FAST: every attempt updates a small win/loss table straight away (no waiting for hundreds
	    of samples).  Dash / jump / side dash are checked by watching whether you really moved.

	v4.1 FIX  (the script would not load at all)
	  v4 had more than 200 top-level "local" names in one chunk. Roblox's Luau compiler refuses
	  that ("Out of local registers" / "too many local variables"), so nothing ran.
	  Internals are now wrapped in do ... end blocks so only ~100 locals stay alive.
	  Behaviour is identical to v4.

	WHAT v4 DOES (all taken from your Cobalt screenshots)
	  M1 / punch   GojoService.RE.Activated(false, target)
	  Block (hold) BlockService.RE.Activated(target)  ...later...  BlockService.RE.Deactivated()
	  4th slot     TwofoldKickService.RE.Activated(Character.Moveset["Twofold Kick"], nil)
	  * Every item in Character.Moveset is found automatically (<ItemName>Service.RE.Activated).
	  * Works with ZERO recording: it closes in, M1 chains, uses abilities, blocks / dashes when the
	    enemy attacks.  Recording and fighting then make it better.
	  * FAST LEARNING: it notices the moment one of its hits lands and immediately chases a follow-up.
	    Follow-ups that keep landing get used more, ones that don't fade out.  Ability cooldowns are
	    learned on the fly.  Enemy attacks that hurt you get blocked / dodged more often.
	  * "Test" tab: test M1 / Block / 4th slot one by one (it tells you if the move reacted),
	    "Auto-fix core moves" tries argument variants if one doesn't react.

	HOW TO USE (phone)
	  1. Fight tab -> AI Fighter ON, stand near a dummy.  It works right away.
	  2. Test tab -> if a move does nothing, press its Test button and read the result (or Log tab).
	  3. (Optional) Record tab -> Recording ON, fight with your buttons, Save profile.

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
local TICK = 0.12          -- recorder + bot decision rate (must match)
local COMBO_GAP = 0.65     -- max seconds between presses to count as a combo
local FIGHT_RANGE = 60     -- studs: enemy this close = "in a fight" (recorder)
local CROWD_RANGE = 15     -- studs: enemies this close count as a crowd
local DIR = "JJS_AI"
local SERVICES = { "ReplicatedStorage", "Knit", "Knit", "Services" }

local cfg = {
	aggr = 6, reaction = 160, humanize = 20, explore = 8, learnRate = 45, learn = true,
	smart = true,           -- v5 layer: range check, defence engine, combo plans, spacing
	predict = true,         -- read enemy move order / timing and use it
	plans = true,           -- combo plans (M1x4, M1x4+jump+M1, ...)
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
		cdl = {},     -- [act] = learned cooldown (seconds)   ["@dash"] = shared dash cooldown
		bd = {},      -- [key] = {n, w}  fast win/loss table: "a|act|band" (hit by distance), "p|plan|band"
	}
end

local function newFoe()
	-- opp[animId] = {name, seen, hit, dtSum, dtN (anim start -> my hp drops), reachSum, reachN, durSum, durN, def = {arm = {n, w}}}
	-- seq[prevAnim][nextAnim] = count   gap = time between one enemy move ending and the next starting
	return { encounters = 0, lastSeen = 0, opp = {}, seq = {}, gap = { n = 0, sum = 0 } }
end

local function newBrain()
	return { version = 5, minds = {}, foes = {} }
end

-- shared helpers for the v5 layer (one table = no extra top-level locals)
local K = {}
function K.bmean(t, key, prior, k) -- win rate with a prior worth k samples
	local e = t[key]
	k = k or 2
	if not e then return prior end
	return (e.w + prior * k) / (e.n + k)
end
function K.badd(t, key, r) -- add one result (0..1); old data fades slowly
	local e = t[key]
	if not e then e = { n = 0, w = 0 } t[key] = e end
	e.n = e.n + 1
	e.w = e.w + r
	if e.n > 60 then e.n, e.w = e.n * 0.8, e.w * 0.8 end
end
function K.bn(t, key) local e = t[key] return e and e.n or 0 end
function K.band(d) -- distance band 1..6
	if d <= 4 then return 1 elseif d <= 7 then return 2 elseif d <= 11 then return 3
	elseif d <= 16 then return 4 elseif d <= 24 then return 5 end
	return 6
end
function K.predDist(st, t) -- flat distance to the enemy t seconds from now (both moving)
	local p = st.flat + ((st.ev or Vector3.zero) - (st.mv or Vector3.zero)) * t
	return math.sqrt(p.X * p.X + p.Z * p.Z)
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
	local d = m.rem[act]
	if not d then
		if act == "m1" then return "m1" end
		if act == "jump" then return "jump" end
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
		role = "m1"
	end
	d.role = role
	return role
end

local cdOf, holdOf
do
	local ROLE_HOLD = { block = 0.7 }
	local ROLE_CD = { m1 = 0.3, block = 0.9, dash = 0.8, ult = 8, ability = 2, jump = 0.9 }

	function cdOf(m, act)
		local c = m.cdl[act]
		if c then return c end
		local s = m.actions[act]
		if not s or #s.gaps < 3 then return ROLE_CD[roleOf(m, act)] or 0.3 end
		local g = {}
		for i, v in ipairs(s.gaps) do g[i] = v end
		table.sort(g)
		return math.min(g[math.max(1, math.ceil(#g * 0.2))], 15)
	end

	function holdOf(m, act)
		local s = m.actions[act]
		if s and s.holdN > 0 then return clamp(s.holdSum / s.holdN, 0.04, 2.5) end
		return ROLE_HOLD[roleOf(m, act)] or 0.06
	end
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
local scanAnim, playingIds, parseNames, getTargets, countNear
local observe, entityChar, myChar, refreshMyChar, noteFoe
do
local ACTION_PRI = {
	[Enum.AnimationPriority.Action] = true,
	[Enum.AnimationPriority.Action2] = true,
	[Enum.AnimationPriority.Action3] = true,
	[Enum.AnimationPriority.Action4] = true,
}

-- returns (animId, animName) of a currently playing attack-like animation
function scanAnim(hum)
	local animator = hum:FindFirstChildOfClass("Animator")
	if not animator then return nil end
	for _, tr in ipairs(animator:GetPlayingAnimationTracks()) do
		if ACTION_PRI[tr.Priority] and not tr.Looped and tr.WeightCurrent > 0.1 and tr.Length < 8 then
			local id = tr.Animation and tr.Animation.AnimationId or ""
			local digits = id:match("(%d+)%s*$")
			return digits and digits:sub(-7) or tr.Name, tr.Name, tr.TimePosition
		end
	end
	return nil
end

-- every action-priority animation that is playing right now (used to see if a move "reacted")
function playingIds(hum)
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

function parseNames(s)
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
function getTargets()
	local now = os.clock()
	if now - tcache.t >= 0.1 then
		tcache.list = listTargets(math.max(cfg.acquire, FIGHT_RANGE))
		tcache.t = now
	end
	return tcache.list
end

function countNear(list, d)
	local c = 0
	for _, e in ipairs(list) do
		if e.dist <= d then c = c + 1 end
	end
	return c
end

-- character identification --------------------------------------------------
local idc = setmetatable({}, { __mode = "k" }) -- [model] = {anims, name, src, t}
local CHAR_KEYS = { "character", "char", "moveset", "class", "hero", "style", "fighter", "selected" }

function observe(model, id)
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

function entityChar(e) return identify(e.ch, e.player) end

myChar = { name = "Unknown", src = "none" }
function refreshMyChar()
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
function noteFoe(e)
	if foeSeen[e.ch] then return end
	foeSeen[e.ch] = true
	local f = getFoe(entityChar(e))
	f.encounters = f.encounters + 1
	f.lastSeen = os.time()
end
end -- world reading

----------------------------------------------------------------------
-- fight state
----------------------------------------------------------------------
local function readState(meChar, enChar)
	local mh = meChar:FindFirstChildOfClass("Humanoid")
	local eh = enChar:FindFirstChildOfClass("Humanoid")
	local mr = meChar:FindFirstChild("HumanoidRootPart")
	local er = enChar:FindFirstChild("HumanoidRootPart")
	if not (mh and eh and mr and er) then return nil end
	local d = er.Position - mr.Position
	local flat = Vector3.new(d.X, 0, d.Z)
	local evv, mvv = er.AssemblyLinearVelocity, mr.AssemblyLinearVelocity
	local st = {
		mh = mh, eh = eh, mr = mr, er = er, flat = flat, dist = flat.Magnitude,
		dy = d.Y, ev = Vector3.new(evv.X, 0, evv.Z), mv = Vector3.new(mvv.X, 0, mvv.Z),
		myHp = mh.Health / math.max(mh.MaxHealth, 1),
		enHp = eh.Health / math.max(eh.MaxHealth, 1),
		es = "idle", crowd = 0,
	}
	if math.abs(er.AssemblyLinearVelocity.Y) > 18 then st.es = "air" end
	local id, nm, tp = scanAnim(eh)
	if id then
		st.es, st.anim, st.animName, st.apos = "atk", id, nm, tp
		observe(enChar, id)
	end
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

-- learns which enemy moves hurt, per enemy character
local trackOpponent
do
	local oppTrack = { active = false, anim = nil, t = 0, my = 1, hit = false, o = nil }
	function trackOpponent(st, now)
		local wasAtk = oppTrack.active
		oppTrack.active = (st.es == "atk")
		if oppTrack.active and st.anim and (not wasAtk or oppTrack.anim ~= st.anim) then
			oppTrack.anim, oppTrack.t, oppTrack.my, oppTrack.hit = st.anim, now, st.myHp, false
			local foe = getFoe(st.entity and entityChar(st.entity) or "Unknown")
			local o = foe.opp[st.anim]
			if not o then o = { name = st.animName or "?", seen = 0, hit = 0 } foe.opp[st.anim] = o end
			o.seen = o.seen + 1
			oppTrack.o = o
		end
		if oppTrack.o and not oppTrack.hit and now - oppTrack.t < 0.9 and st.myHp < oppTrack.my - 0.015 then
			oppTrack.hit = true
			oppTrack.o.hit = oppTrack.o.hit + 1
		end
	end
end

----------------------------------------------------------------------
-- ENEMY READER (v5): how long each enemy move takes to hurt, how far it reaches, what they do next
----------------------------------------------------------------------
do
local fw = { ch = nil, foe = nil, anim = nil, t0 = 0, apos = 0, my = 1, hit = false, o = nil, lastAnim = nil, lastEnd = -99, d0 = 0 }
K.fw = fw

function K.oppOf(foe, anim, name)
	local o = foe.opp[anim]
	if not o then o = { name = name or "?", seen = 0, hit = 0 } foe.opp[anim] = o end
	o.dtSum, o.dtN = o.dtSum or 0, o.dtN or 0
	o.reachSum, o.reachN = o.reachSum or 0, o.reachN or 0
	o.durSum, o.durN = o.durSum or 0, o.durN or 0
	o.def = o.def or {}
	return o
end

local function closeMove(now)
	local o = fw.o
	if o then
		local dur = now - fw.t0
		if dur > 0.05 and dur < 4 then o.durSum, o.durN = o.durSum + dur, o.durN + 1 end
	end
	fw.lastAnim, fw.lastEnd = fw.anim, now
	fw.anim, fw.o = nil, nil
end

-- call every frame (bot) or every recorder tick with the state of the enemy being watched
function K.foeWatch(st, now)
	local ent = st.entity
	if not ent then return end
	if fw.ch ~= ent.ch then
		fw.ch, fw.anim, fw.o, fw.lastAnim, fw.hit = ent.ch, nil, nil, nil, false
		fw.foe = getFoe(entityChar(ent))
	end
	local foe = fw.foe
	local atk = (st.es == "atk") and st.anim or nil
	if fw.anim and (atk ~= fw.anim or (st.apos and st.apos < fw.apos - 0.08)) then
		closeMove(now)
	end
	fw.apos = st.apos or 0
	if atk and not fw.anim then -- a new enemy move starts
		local o = K.oppOf(foe, atk, st.animName)
		fw.anim, fw.o, fw.t0, fw.my, fw.hit, fw.d0 = atk, o, now, st.myHp, false, st.dist
		if fw.lastAnim then
			local gap = now - fw.lastEnd
			if gap < 3 then
				bump(foe.seq, fw.lastAnim, atk)
				foe.gap.n, foe.gap.sum = foe.gap.n + 1, foe.gap.sum + gap
			end
		end
	end
	if fw.anim and not fw.hit and st.myHp < fw.my - 0.012 and now - fw.t0 < 1.3 then
		fw.hit = true -- their move landed on me: remember how long it took and from how far
		local o = fw.o
		o.dtSum, o.dtN = o.dtSum + (now - fw.t0), o.dtN + 1
		o.reachSum, o.reachN = o.reachSum + st.dist, o.reachN + 1
	end
end

-- most likely next enemy move after `last`: anim id, probability, samples (nil if unknown)
function K.predictNext(foe, last)
	local t = last and foe.seq[last]
	if not t then return nil end
	local tot, best, bn = 0, nil, 0
	for a, n in pairs(t) do
		tot = tot + n
		if n > bn then best, bn = a, n end
	end
	if tot < 2 then return nil end
	return best, bn / tot, tot
end

-- 0..1.5: how due is the next enemy move (they usually wait this long between moves)
function K.attackDue(foe, now)
	if fw.anim or fw.lastEnd < 0 or foe.gap.n < 3 then return 0 end
	local avg = foe.gap.sum / foe.gap.n
	if avg <= 0.05 then return 0 end
	return clamp((now - fw.lastEnd) / avg, 0, 1.5)
end
end -- enemy reader

----------------------------------------------------------------------
-- REMOTE LAYER: turn the game's remote calls into saved "moves" and fire them again later
----------------------------------------------------------------------
local selfFire = false -- true while THIS script fires remotes (so the recorder hook ignores them)
local blocked = setmetatable({}, { __mode = "k" }) -- [def] = os.clock() until which a broken move is skipped
local pathOf, resolvePath, encodeArg, shortName, makeKey, fireDef, touchDown, touchUp
do
function pathOf(inst) -- names from the top-level service down to inst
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

function resolvePath(names)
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
function encodeArg(v, depth)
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
function shortName(path)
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

function makeKey(path, args, n)
	return shortName(path) .. sigOf(args, n)
end

local rinst = setmetatable({}, { __mode = "k" }) -- [def] = remote instance (never saved)

-- fire a saved remote move. foe = character model of the current target (or nil)
function fireDef(def, foe)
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

function touchDown(def, id)
	if not VIM then return false, "no VirtualInputManager" end
	local x, y = tapXY(def)
	if not x then return false, "no screen spot learned" end
	return pcall(function() VIM:SendTouchEvent(id, 0, x, y) end)
end

function touchUp(def, id)
	if not VIM then return end
	local x, y = tapXY(def)
	if not x then return end
	pcall(function() VIM:SendTouchEvent(id, 2, x, y) end)
end
end -- remote layer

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
}
local rq = {} -- remote calls heard by the hook, waiting to be processed

local function recMind() return getMind(myChar.name, true) end

local function commitChain()
	if #rec.chain >= 2 then
		local m = recMind()
		local k = table.concat(rec.chain, ">")
		m.combos[k] = (m.combos[k] or 0) + 1
	end
	rec.chain = {}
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
	if en and en.dist <= FIGHT_RANGE then
		s.distSum = s.distSum + en.dist
		s.distN = s.distN + 1
	end

	if rec.prevAct and (now - rec.prevT) <= COMBO_GAP then
		local tr = m.trans[rec.prevAct]
		if not tr then tr = {} m.trans[rec.prevAct] = tr end
		local e = tr[act]
		if not e then e = { n = 0, gap = 0 } tr[act] = e end
		e.n = e.n + 1
		e.gap = e.gap + (now - rec.prevT)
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
end

local function recorderTick(now)
	if now - rec.prevT > COMBO_GAP and #rec.chain > 0 then commitChain() end
	local acts = rec.pendingActs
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
	rec.lastSeen, rec.lastEnHp = now, st.enHp
	if not rec.fighting then
		rec.fighting, rec.counted = true, false
		m.fights = m.fights + 1
		log("Fight detected - recording as " .. myChar.name)
	end
	noteFoe(en)
	trackOpponent(st, now)
	K.foeWatch(st, now)

	local coarse, fine, base = makeKeys(st, st.es, st.anim)
	if #acts == 0 then acts = { "none" } end
	for _, a in ipairs(acts) do
		bump(m.policy, coarse, a)
		if base ~= coarse then bump(m.policy, base, a) end
		if fine then bump(m.policy, fine, a) end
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

local ingestRemote
do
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

function ingestRemote(item)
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
	recordPress(act, now)
end
end -- remote hook helpers

----------------------------------------------------------------------
-- KNOWN MOVES: built from your Cobalt logs + everything in Character.Moveset
----------------------------------------------------------------------
local A_FOE = { t = "foe", p = {} }                 -- the character we are fighting
local A_NIL = { t = "nil" }
local function A_V(v) return { t = "v", v = v } end
local warnedM1 = {}
local ensureCore, findRole, slotAct
do
local function RE(service, remote)
	return { "ReplicatedStorage", "Knit", "Knit", "Services", service, "RE", remote }
end
local function A_MOVE(name) return { t = "mine", p = { "Moveset", name } } end -- my Moveset item

-- { remote, arguments, release remote, role }
local KNOWN = {
	{ RE("BlockService", "Activated"), { A_FOE }, RE("BlockService", "Deactivated"), "block" },
	{ RE("MovementService", "Dash"), { A_V("Back") }, nil, "dash" },
	{ RE("MovementService", "Dash"), { A_V("Front") }, nil, "dash" },
	{ RE("MovementService", "Dash"), { A_V("Left") }, nil, "dash" },   -- side dashes: names are a guess,
	{ RE("MovementService", "Dash"), { A_V("Right") }, nil, "dash" },  -- the AI checks that they really move you
	{ RE("GojoService", "Ultimate"), {}, nil, "ult" },
	{ RE("GojoService", "RightActivated"), { A_FOE }, nil, "ability" },
	{ RE("GojoService", "Chase"), { A_V(false), A_V("Front"), A_NIL }, nil, "ability" },
}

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

-- makes sure M1, Block, dashes and every Moveset ability exist in this profile
function ensureCore(m)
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
				local _, isNew = addDef(m, RE(sname, "Activated"), { A_MOVE(item.Name), A_NIL }, nil, "ability")
				if isNew then added = added + 1 end
			end
		end
	end
	if not m.actions["jump"] then
		getAct(m, "jump").n = 2 -- jumping is a normal move too (used in combos and as a dodge)
		added = added + 1
	end
	if added > 0 then log(string.format("Moves ready: +%d (M1, block, dashes, jump, Moveset abilities)", added)) end
	return added
end

function findRole(m, role, pref)
	local best
	for act in pairs(m.rem) do
		if roleOf(m, act) == role then
			if pref and act:find(pref, 1, true) then return act end
			best = best or act
		end
	end
	return best
end

function slotAct(m)
	local nm = (cfg.slot4:gsub("[^%w]", ""))
	if nm == "" then return nil end
	local act = nm .. ".Activated"
	if m.rem[act] then return act end
	return nil
end
end -- known moves

----------------------------------------------------------------------
-- BOT
----------------------------------------------------------------------
local bot = {
	on = false, pending = {}, held = {}, info = {}, lastFire = {}, intent = "hold", intentAt = 0,
	nextAct = nil, nextAt = 0, depth = 0, atkSince = nil, reactDelay = 0.18, cancelFor = nil,
	nextDecideAt = 0, fired = 0, lastAct = "-", lastActT = 0, prevKeys = nil,
	prevMyHp = 1, status = "off", st = nil, view = nil, lastKeys = nil, lastErr = "",
	target = nil, retargetAt = 0, mind = nil, mindName = "-", mindNote = nil, mindAt = -99,
	crowd = 0, touchN = 0, failMsg = "", testing = false,
	lastP = nil, hits = 0, resp = {}, okCount = 0, blockUntil = 0, coreAt = -99,
	lastDashT = -99, chk = nil, df = nil, plan = nil, punishUntil = 0, wantAct = nil, wantT = -99,
	dfCount = 0, planCount = 0, lastPlanName = "-", lastDef = "-", predTxt = "",
}
local releaseAll, pressAction, resolveBotMind, botStep
do
local function keyDown(name) pcall(function() if VIM then VIM:SendKeyEvent(true, Enum.KeyCode[name], false, game) end end) end
local function keyUp(name) pcall(function() if VIM then VIM:SendKeyEvent(false, Enum.KeyCode[name], false, game) end end) end
local function mouse(btn, down)
	pcall(function()
		if not VIM then return end
		local p = UIS:GetMouseLocation()
		VIM:SendMouseButtonEvent(p.X, p.Y, btn, down, game, 0)
	end)
end

-- let go of an action (end of a hold)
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
	bot.held, bot.info = {}, {}
end

local function noteFail(act, why)
	local msg = act .. ": " .. tostring(why)
	if msg ~= bot.failMsg then
		bot.failMsg = msg
		log("could not play " .. msg)
	end
end

-- press an action: a learned remote move (fire the remote / tap the screen) or a plain key / mouse button
function pressAction(m, act, hold)
	if act == "jump" then -- plain jump, no remote
		local jch = LP.Character
		local jh = jch and jch:FindFirstChildOfClass("Humanoid")
		if not jh then return false, "no character" end
		pcall(function() jh:ChangeState(Enum.HumanoidStateType.Jumping) end)
		jh.Jump = true
		return true
	end
	local token = {}
	bot.held[act] = token
	local okAll, why = true, nil
	local def = m.rem[act]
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
	if okAll and roleOf(m, act) == "dash" then -- remember where I was: K.chkMove checks that I really moved
		local dch = LP.Character
		local dr = dch and dch:FindFirstChild("HumanoidRootPart")
		bot.lastDashT = os.clock()
		if dr then bot.chk = { act = act, t = bot.lastDashT, p0 = dr.Position } end
	end
	task.delay(clamp(hold, 0.03, 2.5), function()
		if bot.held[act] == token then
			release(act)
			bot.held[act] = nil
		end
	end)
	return okAll, why
end

local function ready(m, act, now)
	if bot.held[act] then return false end
	local d = m.rem[act]
	if d and (blocked[d] or 0) > now then return false end
	if d and roleOf(m, act) == "dash" and now - bot.lastDashT < (m.cdl["@dash"] or 1.4) then return false end -- one shared dash cooldown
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

-- did the follow-up B land after A landed?  (learned in fights)
local function fuScore(m, a, b)
	local t = m.fu[a]
	local e = t and t[b]
	if not e then return 0.5 end
	return (e.hit + 1) / (e.n + 2)
end

local function learn(p, st)
	local gain = p.en - st.enHp
	local loss = p.my - st.myHp
	local landed = p.hit or gain > 0.003
	p.landed = landed
	if not p.bdone and p.band and p.role ~= "block" and p.role ~= "dash" and p.role ~= "jump" then
		p.bdone = true -- fast range learning: did this move hit from this distance band?
		K.badd(p.m.bd, "a|" .. p.act .. "|" .. p.band .. (p.air and "a" or "g"), landed and 1 or 0)
	end

	-- follow-up learning: A landed, then B was thrown - did B land too?
	if cfg.learn and p.prev and p.prev.landed then
		local pm = p.m
		local t = pm.fu[p.prev.act]
		if not t then t = {} pm.fu[p.prev.act] = t end
		local e = t[p.act]
		if not e then e = { n = 0, hit = 0 } t[p.act] = e end
		e.n = e.n + 1
		if landed then e.hit = e.hit + 1 end
	end

	if not cfg.learn then return end
	local r = clamp((gain - loss) * 12, -1, 1)
	if p.atk and loss <= 0.01 then -- survived an enemy attack (blocking / dodging is worth more)
		r = math.max(r, (p.role == "block" or p.role == "dash") and 0.3 or 0.12)
	end
	scaleKeys(p.m, p.c, p.f, p.b, p.act, 1 + (cfg.learnRate / 100) * r)
end

local function evaluatePending(st, now)
	local i = 1
	while i <= #bot.pending do
		local p = bot.pending[i]
		if now - p.t >= 0.7 then
			learn(p, st)
			table.remove(bot.pending, i)
		else
			i = i + 1
		end
	end
end

-- cooldown learning: did an ability actually do something?  (new action animation or damage)
local function resolveResp(r)
	local m, act = r.m, r.act
	local good = r.seen or (r.p and r.p.hit)
	if good then
		local c = m.cdl[act]
		if c then m.cdl[act] = math.max(0.3, c * 0.85) end -- try a little sooner next time
		bot.okCount = bot.okCount + 1
	else
		m.cdl[act] = clamp((m.cdl[act] or cdOf(m, act)) * 1.6 + 0.3, 0.3, 12)
	end
end

local function pollResp(me, now)
	local list = bot.resp
	if #list == 0 then return end
	local cur = playingIds(me:FindFirstChildOfClass("Humanoid"))
	local i = 1
	while i <= #list do
		local r = list[i]
		if not r.seen then
			for id in pairs(cur) do
				if not r.base[id] then r.seen = true break end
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

-- which character's data the AI plays with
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
		local w = e.n * (0.4 + 1.6 * fuScore(m, act, a)) -- follow-ups that keep landing win
		list[#list + 1] = { a, w, e.gap / e.n }
		tot = tot + w
	end
	local r = math.random() * tot
	local pick, gap
	for _, e in ipairs(list) do
		r = r - e[2]
		if r <= 0 then pick, gap = e[1], e[3] break end
	end
	if not pick then bot.depth = 0 return end
	bot.nextAct = pick
	bot.nextAt = now + jitter(gap)
	bot.depth = bot.depth + 1
end

-- my last move just LANDED: line up the follow-up right away
local function pickFollowUp(m, act, now)
	if bot.nextAct or bot.depth >= 6 or bot.plan then return end
	local cands, total = {}, 0
	local function add(a, w, gap)
		if w <= 0 then return end
		if not ready(m, a, now + gap) then return end
		cands[#cands + 1] = { a, w, gap }
		total = total + w
	end
	local r0 = roleOf(m, act)
	local ex = cfg.explore / 10
	for a, e in pairs(m.trans[act] or {}) do
		add(a, e.n * (0.4 + 1.6 * fuScore(m, act, a)) * 1.5, e.gap / e.n)
	end
	for a, e in pairs(m.fu[act] or {}) do
		if not (m.trans[act] and m.trans[act][a]) then
			add(a, 2 * (e.hit + 1) / (e.n + 2), 0.33)
		end
	end
	for a in pairs(m.actions) do
		local r = roleOf(m, a)
		if r == "m1" then
			add(a, (r0 == "m1") and 1.6 or 1.4, 0.36)
		elseif r == "ability" and a ~= act then
			add(a, 0.9 + ex, 0.3)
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
	bot.nextAt = now + jitter(pick[3])
	bot.depth = bot.depth + 1
end

local function fire(m, act, st, coarse, fine, base, now)
	if not ready(m, act, now) then
		bot.nextAct, bot.depth = nil, 0
		return false
	end
	local ok = pressAction(m, act, jitter(holdOf(m, act)))
	if not ok then
		bot.nextAct, bot.depth = nil, 0
		return false
	end
	bot.lastFire[act] = now
	bot.lastAct, bot.lastActT = act, now
	bot.fired = bot.fired + 1
	local p = {
		m = m, act = act, c = coarse, f = fine, b = base, t = now,
		my = st.myHp, en = st.enHp, atk = (st.es == "atk"), hit = false, role = roleOf(m, act),
		band = K.band(K.predDist(st, 0.1)), air = (st.dy or 0) > 3, -- distance band when I threw it (range learning)
	}
	local prev = bot.lastP
	if prev and prev.act ~= act and now - prev.t <= 0.9 then p.prev = prev end
	bot.lastP = p
	bot.pending[#bot.pending + 1] = p
	if p.role == "ability" or p.role == "ult" then
		local ch = LP.Character
		local mh = ch and ch:FindFirstChildOfClass("Humanoid")
		bot.resp[#bot.resp + 1] = { act = act, m = m, t = now, base = playingIds(mh), seen = false, p = p }
	end
	if not bot.plan then scheduleNext(m, act, now) end
	return true
end

-- sensible behaviour with no recording at all: what is each move worth right now?
local function priorWeights(m, view, es, now)
	local d = view.dist
	local agg = (cfg.aggr - 5) / 5
	local danger = 0.3
	if es == "atk" and view.anim and view.entity then
		local foe = Brain.foes[entityChar(view.entity)]
		local o = foe and foe.opp[view.anim]
		if o and o.seen > 0 then danger = math.min(1, o.hit / o.seen) end
	end
	local near, mid = d <= 7, d <= 16
	local W, sum = {}, 0
	local function put(a, w)
		if w > 0 then
			W[a] = w
			sum = sum + w
		end
	end
	for act in pairs(m.actions) do
		if ready(m, act, now) then
			local role = roleOf(m, act)
			local w = 0
			if role == "m1" then
				w = near and 3.0 or (mid and 0.5 or 0)
			elseif role == "ability" then
				w = near and 1.4 or (mid and 1.6 or 0.4)
			elseif role == "block" then
				if es == "atk" and (near or mid) then w = 2.5 + 5 * danger else w = near and 0.25 or 0 end
			elseif role == "dash" then
				if act:find("Front", 1, true) then
					w = (d > 16) and 2.0 or (mid and 0.4 or 0)
				else
					w = (es == "atk" and near) and (1.0 + 2 * danger) or 0.15
				end
			elseif role == "ult" then
				w = near and 0.15 or 0.05
			else
				w = 0.4
			end
			if role == "m1" or role == "ability" or role == "ult" then
				w = w * (1 + 0.5 * agg)
			elseif role == "block" or role == "dash" then
				w = w * (1 - 0.4 * agg)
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

	local prior, psum = priorWeights(m, view, es, now)
	local agg = (cfg.aggr - 5) / 5
	local mf, mc = fine and m.mult[fine], m.mult[coarse]

	-- learned weights: confidence grows fast with every recorded sample
	local alpha, lsum, lw = 0, 0, {}
	if tbl then
		alpha = tsum(tbl) / (tsum(tbl) + 5)
		for a, n in pairs(tbl) do
			if a == "none" or ready(m, a, now) then
				lw[a] = n
				lsum = lsum + n
			end
		end
	end

	local list, total = {}, 0
	local function push(a, w)
		if w <= 0 then return end
		w = w * ((mf and mf[a]) or 1) * ((mc and mc[a]) or 1)
		if a == "none" then w = w * (1 - 0.6 * agg) end
		if cfg.smart and a ~= "none" then w = w * K.smartMul(m, a, view, now) end -- range / defence-engine rules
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
		local rl = roleOf(m, a)
		local skip = (rl == "ult") or (cfg.smart and (rl == "jump" or rl == "block" or rl == "dash"))
		if s.n >= 2 and not skip and ready(m, a, now) then pool[#pool + 1] = a end
	end
	if #pool == 0 then return nil end
	return pool[math.random(1, #pool)]
end

----------------------------------------------------------------------
-- v5 SMART LAYER, part 1: moves by role, dash check, range learning
----------------------------------------------------------------------
local function actsOfRole(m, role) -- sorted list of this profile's acts with that role
	local out = {}
	for act in pairs(m.rem) do
		if roleOf(m, act) == role then out[#out + 1] = act end
	end
	table.sort(out)
	return out
end

local function dashAct(m, dir, now) -- a ready dash in that direction ("Back", "Front", "Left", "Right")
	for _, act in ipairs(actsOfRole(m, "dash")) do
		if act:find(dir, 1, true) and ready(m, act, now) then return act end
	end
	return nil
end

-- did my dash really move me?  Learns the shared dash cooldown and switches off dashes that never work
function K.chkMove(m, mr, now)
	local c = bot.chk
	if not c or now - c.t < 0.45 then return end
	bot.chk = nil
	local d = m.rem[c.act]
	local p1 = mr.Position
	local moved = (Vector3.new(p1.X, 0, p1.Z) - Vector3.new(c.p0.X, 0, c.p0.Z)).Magnitude
	local cdA = m.cdl["@dash"] or 1.4
	if moved >= 4 then
		bot.lastDashOk = now
		m.cdl["@dash"] = math.max(0.6, cdA * 0.92)
		if d then d.fails = 0 end
	elseif now - (bot.lastDashOk or -99) < 5 then -- probably still on cooldown: wait longer next time
		m.cdl["@dash"] = math.min(4, cdA * 1.4 + 0.2)
	elseif d and not c.act:find("Front", 1, true) then
		d.fails = (d.fails or 0) + 1
		if d.fails >= 3 then
			blocked[d] = now + 90
			d.fails = 0
			log("Dash " .. c.act .. " never moved me - switched off for 90s (name may be wrong)")
		end
	end
end

-- how likely is this move to hit from each distance band?  prior first, then my own results
local M1_PRIOR = { 0.75, 0.5, 0.08, 0.02, 0.01, 0.01 }
local BAND_MID = { 2.5, 5.5, 9, 13.5, 20, 30 }

local function hitPrior(m, act, band)
	local role = roleOf(m, act)
	if role == "m1" then return M1_PRIOR[band] end
	local s = m.actions[act]
	if s and s.distN >= 3 then -- where YOU used it while recording
		local b0 = K.band(s.distSum / s.distN)
		return (math.abs(b0 - band) <= 1) and 0.55 or 0.15
	end
	if role == "ult" then return 0.3 end
	return (band <= 4) and 0.4 or 0.2
end

local function rangeMul(m, act, view) -- (multiplier 0.02..3, hit chance)
	local band = K.band(K.predDist(view, 0.15))
	local air = (view.dy or 0) > 3
	local key = "a|" .. act .. "|" .. band .. (air and "a" or "g")
	local p = K.bmean(m.bd, key, hitPrior(m, act, band), 2)
	local mul = (p / 0.4) ^ 1.5
	if K.bn(m.bd, key) < 2 then mul = mul * (1 + cfg.explore / 20) end -- unproven distance: try it now and then
	return clamp(mul, 0.02, 3), p
end

function K.inRange(m, act, view) -- hard check before throwing a move
	local role = roleOf(m, act)
	if role == "block" or role == "dash" or role == "jump" then return true end
	if cfg.explore > 0 and math.random() < 0.04 then return true end -- sometimes test the limits
	local _, p = rangeMul(m, act, view)
	return p >= 0.2 or (role == "ult" and p >= 0.12)
end

-- weight multiplier used inside buildWeights (0 = never pick it that way)
function K.smartMul(m, a, view, now)
	local role = roleOf(m, a)
	if role == "block" or role == "jump" then return 0 end -- defence engine and combo plans own these
	if role == "dash" then
		if a:find("Front", 1, true) and view.dist > 14 then return 1 end
		return 0
	end
	local mul = rangeMul(m, a, view)
	return mul
end

local function bestBand(m, act, air) -- the distance where this move has hit best
	local bb, bp = 2, -1
	for b = 1, 6 do
		local p = K.bmean(m.bd, "a|" .. act .. "|" .. b .. (air and "a" or "g"), hitPrior(m, act, b), 2)
		if p > bp + 0.001 then bb, bp = b, p end
	end
	return BAND_MID[bb]
end

-- best ready ability for the current distance (this is where R / special variants compete)
local function pickAbility(m, view, now)
	local best, bs
	for _, act in ipairs(actsOfRole(m, "ability")) do
		if ready(m, act, now) then
			local mul, p = rangeMul(m, act, view)
			if p >= 0.2 then
				local s = mul * (0.8 + math.random() * 0.4)
				if not bs or s > bs then best, bs = act, s end
			end
		end
	end
	return best
end

----------------------------------------------------------------------
-- v5 SMART LAYER, part 2: defence engine (when to block / dash back / side dash / jump / take it)
----------------------------------------------------------------------
-- arm = {response, lead}: lead = how many seconds BEFORE the enemy move should land the response is used.
-- Every arm has its own win rate per enemy move, so it learns the right answer AND the right timing.
local ARMS = {
	{ "block", 0.10 }, { "block", 0 }, { "back", 0.18 }, { "back", 0.08 },
	{ "side", 0.18 }, { "side", 0.08 }, { "jump", 0.12 }, { "none", 0 },
}
local ARM_PRIOR = { block = 0.6, back = 0.5, side = 0.5, jump = 0.25, none = 0.3 }

local function armKey(a) return a[1] .. "@" .. a[2] end

local function armAct(m, a, now) -- the move an arm would use right now (nil = not possible)
	local r = a[1]
	if r == "block" then
		local b = findRole(m, "block")
		if b and ready(m, b, now) then return b end
		return nil
	elseif r == "back" then
		return dashAct(m, "Back", now)
	elseif r == "side" then
		local l, rt = dashAct(m, "Left", now), dashAct(m, "Right", now)
		if l and rt then return (math.random() < 0.5) and l or rt end
		return l or rt
	elseif r == "jump" then
		if m.actions["jump"] and ready(m, "jump", now) then return "jump" end
		return nil
	end
	return "none"
end

local function endPlan(m, view, now) -- score a combo plan (damage dealt minus damage taken) and drop it
	local p = bot.plan
	if not p then return end
	bot.plan = nil
	local r = clamp((p.en0 - view.enHp) * 6 - math.max(0, p.my0 - view.myHp) * 3, 0, 1)
	K.badd(m.bd, "p|" .. p.name .. "|" .. p.band, r)
end

local function resolveDefense(m, df, view, now)
	df.done = true
	local ok = (df.hp0 - view.myHp) <= 0.012
	if df.threat then K.badd(df.o.def, armKey(df.arm), ok and 1 or 0) end
	bot.lastDef = string.format("%s@%.2f %s", df.arm[1], df.arm[2], ok and "ok" or "HIT")
	if ok then bot.punishUntil = now + 0.8 end -- they whiffed or got blocked: counter-attack now
end

local function startDefense(m, view, now)
	local ent = view.entity
	if not ent or not view.anim then return end
	local foe = getFoe(entityChar(ent))
	local o = K.oppOf(foe, view.anim, view.animName)
	local dt = (o.dtN >= 2) and (o.dtSum / o.dtN) or 0.28            -- seconds until it hurts
	local reach = (o.reachN >= 2) and (o.reachSum / o.reachN + 3) or 13  -- studs it can reach
	local df = {
		anim = view.anim, apos = view.apos, t0 = now, o = o, dt = dt, hp0 = view.myHp, done = false, fired = false,
		threat = K.predDist(view, dt) <= reach, resolveAt = now + dt + 0.55, arm = { "none", 0 }, act = "none",
	}
	bot.df = df
	if not df.threat then df.freeAt = 0 return end -- it can't reach me: leave it and punish the miss
	-- pick the arm: learned win rate (+ what YOU did here while recording) + a little curiosity
	local _, fineKey = makeKeys(view, "atk", view.anim)
	local human = fineKey and m.policy[fineKey]
	local htot = human and tsum(human) or 0
	local best, bs, bact
	for _, a in ipairs(ARMS) do
		local act = armAct(m, a, now)
		if act then
			local prior = ARM_PRIOR[a[1]]
			if htot >= 2 and a[1] ~= "none" then
				local share = 0
				for ac, n in pairs(human) do
					local role = roleOf(m, ac)
					if (a[1] == "block" and role == "block") or ((a[1] == "back" or a[1] == "side") and role == "dash") then
						share = share + n
					end
				end
				prior = prior + 0.3 * share / htot
			end
			local key = armKey(a)
			local n = K.bn(o.def, key)
			local s = K.bmean(o.def, key, prior, 2) + (cfg.explore / 10) * 0.35 / math.sqrt(n + 1) + math.random() * 0.06
			if not bs or s > bs then best, bs, bact = a, s, act end
		end
	end
	if not best then return end
	df.arm, df.act = best, bact
	local rd = (bot.atkSince and now - bot.atkSince < 0.05) and bot.reactDelay or (jitter(cfg.reaction / 1000) * 0.7)
	df.fireAt = now + math.max(rd, dt - best[2] - 0.03)
	df.hold = (best[1] == "block") and clamp(dt + 0.32 - best[2], 0.35, 1.3) or 0.06
	df.freeAt = df.fireAt + ((best[1] == "block") and df.hold or 0.3)
	if best[1] ~= "none" then -- stop whatever I was doing: defend first
		endPlan(m, view, now)
		bot.nextAct, bot.depth = nil, 0
	end
end

local function runDefense(m, df, view, now)
	if df.fired or not df.fireAt or now < df.fireAt then return end
	df.fired = true
	local a = df.arm
	if a[1] == "none" then return end
	local act = armAct(m, a, now) or df.act
	if not act or act == "none" then return end
	if pressAction(m, act, df.hold) then
		bot.lastFire[act] = now
		bot.lastAct, bot.lastActT = act, now
		bot.fired = bot.fired + 1
		bot.dfCount = bot.dfCount + 1
	end
end

----------------------------------------------------------------------
-- v5 SMART LAYER, part 3: combo plans, punish, spacing / movement
----------------------------------------------------------------------
local PM, PA, PJ = { k = "m1" }, { k = "ab" }, { k = "jump" }

local function planCatalog(m)
	local out = {}
	local function add(name, prior, steps) out[#out + 1] = { name = name, prior = prior, steps = steps } end
	local m1 = findRole(m, "m1", "(false)")
	local hasAb = #actsOfRole(m, "ability") > 0
	local hasJump = m.actions["jump"] ~= nil
	if m1 then
		add("M1x4", 0.5, { PM, PM, PM, PM })
		if hasJump then add("M1x4+Jump+M1", 0.45, { PM, PM, PM, PM, PJ, PM }) end
		if hasAb then
			add("M1x3>Ability", 0.4, { PM, PM, PM, PA })
			add("Ability>M1x3", 0.4, { PA, PM, PM, PM })
			add("M1x4>Ability", 0.4, { PM, PM, PM, PM, PA })
			if hasJump then add("M1x4+Jump+Ability", 0.35, { PM, PM, PM, PM, PJ, PA }) end
		end
		add("DashIn+M1x4", 0.4, { { k = "dash", dir = "Front" }, PM, PM, PM, PM })
	end
	-- your own recorded combos become plans too
	for i, e in ipairs(sortedKeys(m.combos, function(c) return c end)) do
		if i > 3 or e[2] < 2 then break end
		local steps = {}
		for tok in e[1]:gmatch("[^>]+") do
			if m.rem[tok] or m.actions[tok] then steps[#steps + 1] = { k = "act", act = tok } end
		end
		if #steps >= 2 then add("rec:" .. e[1], 0.45, steps) end
	end
	return out
end

local function stepAct(m, s, view, now)
	if s.k == "m1" then return findRole(m, "m1", "(false)") end
	if s.k == "ab" then return pickAbility(m, view, now) end
	if s.k == "act" then return s.act end
	if s.k == "dash" then return dashAct(m, s.dir, now) end
	if s.k == "jump" then return "jump" end
	return nil
end

local function gapFor(m, s, nxt, act) -- seconds between this step and the next
	if s.k == "m1" and nxt.k == "m1" then
		local tr = m.trans[act]
		local e = tr and tr[act]
		if e and e.n >= 3 then return clamp(e.gap / e.n, 0.2, 0.9) end -- your own M1 rhythm
		return math.max(cdOf(m, act) * 1.05, 0.36)
	end
	if nxt.k == "jump" or s.k == "jump" or s.k == "dash" then return 0.30 end
	return 0.42
end

function K.planTick(m, view, coarse, fine, base, now)
	local p = bot.plan
	if not p then return false end
	if p.finishing then -- last step is out: wait for its damage to show, then score the plan
		if now >= p.endAt then endPlan(m, view, now) end
		return false
	end
	if now - p.t0 > 7 then endPlan(m, view, now) return false end
	if now < p.nextAt then return true end
	local s = p.steps[p.i]
	-- did the previous attack land?  two whiffs in a row = stop the combo
	if p.i > 1 and p.lastWasAtk and p.evalI ~= p.i then
		p.evalI = p.i
		local lp = bot.lastP
		p.prevLanded = (lp and lp.act == p.lastFired and lp.hit) and true or false
		if p.prevLanded then p.misses = 0 else p.misses = p.misses + 1 end
		if p.misses >= 2 then endPlan(m, view, now) return false end
	end
	if s.k == "jump" and not p.prevLanded then endPlan(m, view, now) return false end -- no jump-follow-up after a whiff
	local act = stepAct(m, s, view, now)
	local can = act and ready(m, act, now) and (s.k == "jump" or s.k == "dash" or K.inRange(m, act, view))
	if not can then -- wrong distance or still on cooldown: let the mover fix it, give up after 0.7s
		p.wait = p.wait or now
		if now - p.wait > 0.7 then endPlan(m, view, now) return false end
		if act then bot.wantAct, bot.wantT = act, now end
		return true
	end
	p.wait = nil
	local ok
	if s.k == "jump" then
		ok = pressAction(m, "jump", 0)
		bot.lastFire["jump"] = now
	else
		ok = fire(m, act, view, coarse, fine, base, now)
	end
	if not ok then endPlan(m, view, now) return false end
	p.lastFired = act
	p.lastWasAtk = (s.k ~= "jump" and s.k ~= "dash")
	p.i = p.i + 1
	local nxt = p.steps[p.i]
	if not nxt then
		p.finishing, p.endAt = true, now + 0.4
	else
		p.nextAt = now + jitter(gapFor(m, s, nxt, act))
	end
	return true
end

-- choose a combo plan for this moment (act = the move the normal picker wanted, or "punish")
function K.startPlan(m, view, act, coarse, fine, base, now)
	if bot.plan then return false end
	local role = (act == "punish") and "m1" or roleOf(m, act)
	if role ~= "m1" and role ~= "ability" then return false end
	if act ~= "punish" and math.random() > 0.8 then return false end -- sometimes a single press, like you
	local band = K.band(K.predDist(view, 0.2))
	local m1 = findRole(m, "m1", "(false)")
	local best, bs
	for _, pl in ipairs(planCatalog(m)) do
		local f = pl.steps[1]
		local viable
		if f.k == "m1" then viable = m1 and ready(m, m1, now) and K.inRange(m, m1, view)
		elseif f.k == "ab" then viable = pickAbility(m, view, now) ~= nil
		elseif f.k == "dash" then viable = view.dist > 9 and dashAct(m, f.dir, now) ~= nil
		elseif f.k == "act" then viable = ready(m, f.act, now) and K.inRange(m, f.act, view) end
		if viable then
			local key = "p|" .. pl.name .. "|" .. band
			local n = K.bn(m.bd, key)
			local sc = K.bmean(m.bd, key, pl.prior, 2) + (cfg.explore / 10) * 0.3 / math.sqrt(n + 1) + math.random() * 0.08
			if not bs or sc > bs then best, bs = pl, sc end
		end
	end
	if not best then return false end
	bot.plan = {
		name = best.name, steps = best.steps, i = 1, nextAt = now, t0 = now, en0 = view.enHp, my0 = view.myHp,
		band = band, misses = 0, prevLanded = true, lastWasAtk = false, evalI = 0,
	}
	bot.planCount = bot.planCount + 1
	bot.lastPlanName = best.name
	bot.nextAct, bot.depth = nil, 0
	return K.planTick(m, view, coarse, fine, base, now)
end

-- one call per frame: enemy-move bookkeeping -> defence -> punish -> combo plan.  true = this tick is used up
function K.smartTick(m, view, es, anim, coarse, fine, base, now)
	local atk = (view.es == "atk") and view.anim or nil
	local df = bot.df
	if atk then
		local again = df and view.apos and df.apos and view.apos < df.apos - 0.08 -- same move started again
		if not df or df.anim ~= atk or again or now - df.t0 > 1.6 then
			if df and not df.done then resolveDefense(m, df, view, now) end
			startDefense(m, view, now)
			df = bot.df
		end
		if df then df.apos = view.apos end
	end
	if df and not df.done then
		if now >= df.resolveAt then resolveDefense(m, df, view, now) else runDefense(m, df, view, now) end
	end
	df = bot.df
	-- while a block / dodge is pending or running, nothing else happens
	if df and not df.done and df.threat and df.arm[1] ~= "none" and now < (df.freeAt or 0) then return true end

	-- reading the enemy: if they are due to attack again and I know what comes, raise the guard early
	if cfg.predict and not atk and not bot.plan and now > (bot.preAt or 0) and view.entity then
		local foe = getFoe(entityChar(view.entity))
		local nxt, pr = K.predictNext(foe, K.fw.lastAnim)
		if nxt and pr >= 0.5 then
			local o = K.oppOf(foe, nxt)
			local due = K.attackDue(foe, now)
			bot.predTxt = string.format("next: %s %d%% due %d%%", tostring(o.name), math.floor(pr * 100), math.floor(due * 100))
			local reach = (o.reachN >= 2) and (o.reachSum / o.reachN + 3) or 13
			if due >= 0.85 and o.hit > 0 and K.predDist(view, 0.3) <= reach then
				bot.preAt = now + 1.6
				local b = findRole(m, "block")
				if b and ready(m, b, now) and math.random() < 0.5 then
					pressAction(m, b, 0.55)
					bot.lastFire[b] = now
					bot.lastDef = "pre-guard (expected " .. tostring(o.name) .. ")"
					return true
				end
			end
		else
			bot.predTxt = ""
		end
	end

	-- punish: the enemy move just ended without hurting me -> counter at once
	if now < bot.punishUntil and not bot.plan and not atk then
		bot.punishUntil = 0
		if cfg.plans and K.startPlan(m, view, "punish", coarse, fine, base, now) then return true end
	end
	if bot.plan then return K.planTick(m, view, coarse, fine, base, now) end
	return false
end

-- movement: stand where the move I want to use actually hits, strafe while waiting
function K.smartIntent(m, st, now)
	if now < bot.intentAt then return end
	bot.intentAt = now + jitter(0.2)
	local air = (st.dy or 0) > 3
	local p = bot.plan
	local wa
	if p and not p.finishing then
		local s = p.steps[p.i]
		if s and s.k == "m1" then wa = findRole(m, "m1", "(false)")
		elseif s and s.k == "ab" then wa = pickAbility(m, st, now)
		elseif s and s.k == "act" then wa = s.act end
	end
	if not wa and now - bot.wantT < 1.0 then wa = bot.wantAct end
	local target
	if wa and roleOf(m, wa) ~= "block" and roleOf(m, wa) ~= "dash" and roleOf(m, wa) ~= "jump" then
		target = bestBand(m, wa, air)
	end
	if not target then -- neutral spacing: just outside where my M1 hits best (blended with your recorded range)
		local m1 = findRole(m, "m1", "(false)")
		local base = m1 and (bestBand(m, m1, air) + 1.5) or 7
		if m.range.n >= 20 then base = (base + m.range.sum / m.range.n) / 2 end
		target = clamp(base - 1.2 * (cfg.aggr - 5) / 5 * 2, 3, 20)
	end
	local dp = K.predDist(st, 0.25)
	local it
	if st.dist > 35 or now < bot.punishUntil then
		it = "toward"
	elseif dp > target + 2.5 then
		it = "toward"
	elseif dp < target - 2 and target >= 5 then
		it = "away"
	else
		bot.strafe = bot.strafe or { dir = "left", flipAt = 0 }
		if now >= bot.strafe.flipAt then
			bot.strafe.dir = (math.random() < 0.5) and "left" or "right"
			bot.strafe.flipAt = now + 0.6 + math.random() * 1.2
		end
		it = (p and not p.finishing) and "hold" or bot.strafe.dir
	end
	if it == "toward" and st.dist < 3 then it = "hold" end
	bot.intent = it
end

-- view = primary target state, or the state of a nearby enemy that is attacking us
local function decide(m, view, now)
	local es, anim = view.es, view.anim
	if es == "atk" then
		if not bot.atkSince then
			bot.atkSince = now
			bot.reactDelay = jitter(cfg.reaction / 1000)
		end
		if now - bot.atkSince < bot.reactDelay then es, anim = "idle", nil end
	else
		bot.atkSince = nil
	end
	local coarse, fine, base = makeKeys(view, es, anim)
	bot.lastKeys = { coarse, fine, base }

	evaluatePending(view, now)

	-- got hit while doing nothing -> idling in this spot is less attractive
	if bot.prevKeys and cfg.learn and view.myHp < bot.prevMyHp - 0.02 and (now - bot.lastActT) > 0.7 then
		local pk = bot.prevKeys
		scaleKeys(m, pk[1], pk[2], pk[3], "none", 1 - (cfg.learnRate / 100) * 0.5)
	end
	bot.prevMyHp = view.myHp

	-- instant hit confirmation: my last move landed -> reinforce it and chase a follow-up NOW
	local lp = bot.lastP
	if lp and not lp.hit and now - lp.t < 0.8 and view.enHp < lp.en - 0.003 then
		lp.hit = true
		bot.hits = bot.hits + 1
		if cfg.learn then
			scaleKeys(lp.m, lp.c, lp.f, lp.b, lp.act, 1 + (cfg.learnRate / 100) * 0.7)
		end
		if not lp.bdone and lp.band and lp.role ~= "block" and lp.role ~= "dash" and lp.role ~= "jump" then
			lp.bdone = true -- fast range learning: it landed from this distance band
			K.badd(m.bd, "a|" .. lp.act .. "|" .. lp.band .. (lp.air and "a" or "g"), 1)
		end
		pickFollowUp(m, lp.act, now)
	end

	-- v5: defence engine + combo plans + punish (returns true when it used this tick)
	if cfg.smart then
		if K.smartTick(m, view, es, anim, coarse, fine, base, now) then return end
	elseif bot.plan or bot.df then
		bot.plan, bot.df = nil, nil -- smart layer switched off mid-fight: drop its state
	end

	-- an enemy attack started while a combo is queued: sometimes stop and defend instead
	if not cfg.smart and bot.nextAct and es == "atk" and bot.cancelFor ~= bot.atkSince then
		bot.cancelFor = bot.atkSince
		local agg = (cfg.aggr - 5) / 5
		if roleOf(m, bot.nextAct) ~= "block" and math.random() < 0.55 - 0.3 * agg then
			bot.nextAct, bot.depth = nil, 0
		end
	end

	-- continue a combo that is already in flight
	if bot.nextAct then
		if now >= bot.nextAt then
			local a = bot.nextAct
			bot.nextAct = nil
			fire(m, a, view, coarse, fine, base, now)
		end
		return
	end

	if now < bot.nextDecideAt then return end
	bot.nextDecideAt = now + TICK

	local act
	if cfg.explore > 0 and view.dist <= 16 and math.random() < (cfg.explore / 100) * 0.3 then
		act = randomReady(m, now)
	end
	if not act then
		local list, total = buildWeights(m, view, coarse, fine, base, now, es)
		act = sample(list, total)
	end
	bot.prevKeys = { coarse, fine, base }
	if act and act ~= "none" and cfg.smart and not K.inRange(m, act, view) then
		bot.wantAct, bot.wantT = act, now -- too far / too close for that move: the mover fixes the distance first
		act = nil
	end
	if act and act ~= "none" then
		bot.depth = 0
		if cfg.smart and cfg.plans and K.startPlan(m, view, act, coarse, fine, base, now) then return end
		fire(m, act, view, coarse, fine, base, now)
	end
end

local function pickIntent(m, st, now)
	if now < bot.intentAt then return end
	bot.intentAt = now + jitter(0.3)
	if st.dist > 35 then bot.intent = "toward" return end
	local k = bot.lastKeys
	local tbl = k and m.moves[k[1]]
	if (not tbl or tsum(tbl) < 5) and k then tbl = m.moves[k[3]] end
	if not tbl or tsum(tbl) < 5 then
		bot.intent = (st.dist > 4.5) and "toward" or "hold"
		return
	end
	local agg = (cfg.aggr - 5) / 5
	local w = {
		toward = (tbl.toward or 0) * (1 + 0.5 * agg),
		away = (tbl.away or 0) * (1 - 0.4 * agg),
		left = tbl.left or 0, right = tbl.right or 0, hold = tbl.hold or 0,
	}
	local total = 0
	for _, v in pairs(w) do total = total + v end
	local r = math.random() * total
	for key, v in pairs(w) do
		r = r - v
		if r <= 0 then bot.intent = key break end
	end
	if bot.intent == "toward" and st.dist < 3 then bot.intent = "hold" end
end

local function applyMove(m, st, now)
	if os.clock() < bot.blockUntil then -- standing still while blocking
		st.mh:Move(Vector3.zero, false)
		return
	end
	if cfg.smart then K.smartIntent(m, st, now) else pickIntent(m, st, now) end
	if st.flat.Magnitude < 0.1 then return end
	local f = st.flat.Unit
	local r = f:Cross(Vector3.yAxis)
	local d = Vector3.zero
	local it = bot.intent
	if it == "toward" then d = f
	elseif it == "away" then d = -f
	elseif it == "left" then d = -r
	elseif it == "right" then d = r end
	st.mh:Move(d, false)
end

-- picks the primary target out of every player / NPC in range, with hysteresis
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
	v.es, v.anim, v.animName, v.dist, v.entity = s2.es, s2.anim, s2.animName, s2.dist, e
	v.flat, v.ev, v.mv, v.dy, v.er, v.apos = s2.flat, s2.ev, s2.mv, s2.dy, s2.er, s2.apos
	return v
end

function botStep(dt, now)
	local me = LP.Character
	local mh = me and me:FindFirstChildOfClass("Humanoid")
	local mr = me and me:FindFirstChild("HumanoidRootPart")
	if not (mh and mr) or mh.Health <= 0 then
		bot.status, bot.st, bot.view, bot.nextAct = "waiting for respawn", nil, nil, nil
		return
	end
	mh.AutoRotate = false

	if now - bot.mindAt > 0.5 then
		bot.mindAt = now
		local m, name, note = resolveBotMind()
		if name ~= bot.mindName then
			bot.pending, bot.nextAct, bot.resp, bot.lastP = {}, nil, {}, nil
			bot.plan, bot.df = nil, nil
			if note then log("Character: " .. note) end
		end
		bot.mind, bot.mindName, bot.mindNote = m, name, note
		if now - bot.coreAt > 8 then
			bot.coreAt = now
			ensureCore(m)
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
		bot.status, bot.st, bot.view, bot.target = "no target", nil, nil, nil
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
	trackOpponent(view, now)
	K.foeWatch(view, now)
	K.chkMove(m, mr, now)
	pollResp(me, now)

	if st.flat.Magnitude > 0.5 then
		local look = CFrame.new(mr.Position, mr.Position + Vector3.new(st.flat.X, 0, st.flat.Z))
		mr.CFrame = mr.CFrame:Lerp(look, 0.35)
	end
	if cfg.camLock then
		local cam = workspace.CurrentCamera
		if cam then cam.CFrame = CFrame.new(cam.CFrame.Position, st.er.Position) end
	end

	decide(m, view, now)
	applyMove(m, st, now)
end
end -- bot

----------------------------------------------------------------------
-- tools: test every core move, auto-fix arguments, hook self-test
----------------------------------------------------------------------
local addKnown, runTest, calibrate, hookSelfTest
do
function addKnown()
	local m, name = resolveBotMind()
	local n = ensureCore(m)
	log(string.format("Scanned moves for '%s' (+%d new)", name, n))
end

-- fires one move and watches whether my character reacts (a new action animation starts)
local function probe(m, act)
	local ch = LP.Character
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	if not hum then return false, "no character" end
	local base = playingIds(hum)
	local root = ch:FindFirstChild("HumanoidRootPart")
	local p0 = root and root.Position
	local ok, why = pressAction(m, act, holdOf(m, act))
	if not ok then return false, tostring(why) end
	local t0 = os.clock()
	while os.clock() - t0 < 0.7 do
		task.wait(0.05)
		for id in pairs(playingIds(hum)) do
			if not base[id] then return true, "animation started" end
		end
		if root and p0 then -- dashes and jumps may have no animation: did I move?
			local dp = root.Position - p0
			if Vector3.new(dp.X, 0, dp.Z).Magnitude >= 4 then return true, "you moved" end
			if root.AssemblyLinearVelocity.Y > 18 then return true, "you jumped" end
		end
	end
	return false, "sent, but nothing reacted (cooldown, too far, or wrong arguments)"
end

local function coreAct(m, which)
	if which == "m1" then return findRole(m, "m1", "(false)") end
	if which == "block" then return findRole(m, "block") end
	if which == "slot4" then return slotAct(m) end
	if which == "jump" then return m.actions["jump"] and "jump" or nil end
	if which == "dashL" or which == "dashR" or which == "dashB" then
		local pref = (which == "dashL") and "Left" or ((which == "dashR") and "Right" or "Back")
		for act in pairs(m.rem) do
			if roleOf(m, act) == "dash" and act:find(pref, 1, true) then return act end
		end
	end
	return nil
end

function runTest(which)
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

function calibrate()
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

-- R / special variants: try every sibling remote of each ability (RightActivated, SpecialActivated ...)
-- with the ability's own arguments and keep the ones that make my character react
function K.findVariants()
	if bot.testing then log("A test is already running") return end
	if bot.on then log("Turn the AI off first") return end
	bot.testing = true
	task.spawn(function()
		local ok, err = pcall(function()
			local m = resolveBotMind()
			ensureCore(m)
			local tgt = getTargets()[1]
			bot.target = tgt
			if not tgt then log("Variants: no target in range - stand near a dummy") return end
			local bases = {}
			for act, def in pairs(m.rem) do
				if roleOf(m, act) == "ability" and def.p and not def.bad then bases[#bases + 1] = act end
			end
			table.sort(bases)
			local found, tried = 0, 0
			for _, act in ipairs(bases) do
				local def = m.rem[act]
				local parent = {}
				for i = 1, #def.p - 1 do parent[i] = def.p[i] end
				local folder = resolvePath(parent)
				local sibs = {}
				if folder then
					for _, c in ipairs(folder:GetChildren()) do
						if c:IsA("RemoteEvent") and c.Name ~= def.p[#def.p] and not c.Name:find("Deactivated", 1, true) then
							sibs[#sibs + 1] = c.Name
						end
					end
				end
				table.sort(sibs)
				for _, nm in ipairs(sibs) do
					local path = {}
					for i, v in ipairs(def.p) do path[i] = v end
					path[#path] = nm
					local act2 = makeKey(path, def.a or {}, def.n or 0)
					if not m.rem[act2] and tried < 14 then
						tried = tried + 1
						local trial = { p = path, n = def.n, a = def.a, role = "ability" }
						local relName = (nm:gsub("Activated$", "Deactivated"))
						if relName ~= nm and folder:FindFirstChild(relName) then
							local rp = {}
							for i, v in ipairs(path) do rp[i] = v end
							rp[#rp] = relName
							trial.rel = { p = rp, n = 0, a = {} }
						end
						m.rem[act2] = trial
						getAct(m, act2).n = 2
						local good = probe(m, act2)
						if good then
							found = found + 1
							log("Variant FOUND: " .. act2 .. " (press Save profile)")
						else
							m.rem[act2], m.actions[act2] = nil, nil
							log("Variant no reaction: " .. act2)
						end
						task.wait(1.3)
					end
				end
			end
			log(string.format("Variant search finished: %d found, %d tried", found, tried))
		end)
		if not ok then log("Variant search error: " .. tostring(err)) end
		bot.testing = false
	end)
end

function hookSelfTest()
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
end -- tools

----------------------------------------------------------------------
-- save / load
----------------------------------------------------------------------
local saveBrain, loadBrain
do
local function profilePath(name)
	local clean = tostring(name):gsub("[^%w_%-]", "_")
	return DIR .. "/" .. clean .. ".json"
end

function saveBrain(name)
	if not (writefile and makefolder and isfolder) then log("Your executor has no writefile - can't save") return false end
	pcall(function() if not isfolder(DIR) then makefolder(DIR) end end)
	local p = profilePath(name)
	local ok, err = pcall(function() writefile(p, HttpService:JSONEncode(Brain)) end)
	log(ok and ("Saved " .. p) or ("Save failed: " .. tostring(err)))
	if ok then rec.dirty = false end
	return ok
end

function loadBrain(name)
	if not (readfile and isfile) then log("Your executor has no readfile - can't load") return false end
	local p = profilePath(name)
	if not isfile(p) then log("No profile at " .. p) return false end
	local ok, data = pcall(function() return HttpService:JSONDecode(readfile(p)) end)
	if not ok or type(data) ~= "table" then log("Load failed (bad file)") return false end
	Brain = normalizeBrain(data)
	bot.mindAt = -99
	log(string.format("Loaded %s  (%d characters, %d foes)", p, countKeys(Brain.minds), countKeys(Brain.foes)))
	return true
end
end -- save / load

----------------------------------------------------------------------
-- reports
----------------------------------------------------------------------
local brainReport
do
local function topThreat(foe)
	local best, bh = nil, 0
	for _, o in pairs(foe.opp) do
		if o.hit > bh then best, bh = o, o.hit end
	end
	return best
end

function brainReport()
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

	add("RANGE (hit% by distance band 1=0-4 2=4-7 3=7-11 4=11-16 5=16-24 6=24+)")
	local byAct, nAct = {}, 0
	for key, e in pairs(m.bd) do
		local act, band = key:match("^a|(.+)|(%d)g$")
		if act and e.n >= 2 then
			local t = byAct[act]
			if not t then t = {} byAct[act] = t end
			t[tonumber(band)] = e
		end
	end
	for act, t in pairs(byAct) do
		nAct = nAct + 1
		if nAct > 6 then break end
		local parts = {}
		for b = 1, 6 do
			local e = t[b]
			if e then parts[#parts + 1] = string.format("%d:%d%%", b, math.floor(100 * e.w / e.n + 0.5)) end
		end
		add(" " .. act .. "  " .. table.concat(parts, " "))
	end
	if nAct == 0 then add(" nothing yet - fight a dummy") end

	add("COMBO PLANS (score by distance band)")
	local pls = {}
	for key, e in pairs(m.bd) do
		local name, band = key:match("^p|(.+)|(%d)$")
		if name then pls[#pls + 1] = { name .. " b" .. band, e.w / e.n, e.n } end
	end
	table.sort(pls, function(x, y) return x[2] > y[2] end)
	for i = 1, math.min(6, #pls) do
		add(string.format(" %s  %d%% (%d tries)", pls[i][1], math.floor(pls[i][2] * 100 + 0.5), pls[i][3]))
	end
	if #pls == 0 then add(" none tried yet") end

	add("DEFENCE (best answer per enemy move)")
	local dl = 0
	for fname, f in pairs(Brain.foes) do
		for _, o in pairs(f.opp) do
			if o.def and dl < 6 then
				local bk, bp, bn = nil, -1, 0
				for k2, e in pairs(o.def) do
					if e.n >= 2 and e.w / e.n > bp then bk, bp, bn = k2, e.w / e.n, e.n end
				end
				if bk then
					dl = dl + 1
					local ht = ((o.dtN or 0) > 0) and (o.dtSum / o.dtN) or 0
					local rc = ((o.reachN or 0) > 0) and (o.reachSum / o.reachN) or 0
					add(string.format(" %s '%s': %s %d%% (%d) | hurts after %.2fs, reach %.0f", fname, tostring(o.name), bk, math.floor(bp * 100 + 0.5), bn, ht, rc))
				end
			end
		end
	end
	if dl == 0 then add(" none yet - needs an enemy that attacks") end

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
end -- reports

----------------------------------------------------------------------
-- GUI
----------------------------------------------------------------------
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
	Text = "  JJS Sparring AI v5", TextColor3 = C.text, Font = Enum.Font.GothamBold,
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
		Size = UDim2.new(1 / 6, -3, 1, 0), BackgroundColor3 = C.panel, Text = name, TextColor3 = C.text,
		Font = Enum.Font.GothamBold, TextSize = 10, BorderSizePixel = 0, LayoutOrder = order,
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
		bot.chk, bot.df, bot.plan, bot.punishUntil, bot.wantAct = nil, nil, nil, 0, nil
		bot.held, bot.info = {}, {}
		log("AI Fighter ON (replay: " .. cfg.replay .. ")")
	else
		releaseAll()
		bot.nextAct, bot.status = nil, "off"
		local mh = LP.Character and LP.Character:FindFirstChildOfClass("Humanoid")
		if mh then mh.AutoRotate = true mh:Move(Vector3.zero, false) end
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
local pBrain = mkPage("Brain", 5)
local pLog = mkPage("Log", 6)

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
wToggle(pFight, "Smart AI (range + defence + plans)", cfg.smart, function(v) cfg.smart = v end)
wToggle(pFight, "Read enemy moves (predict)", cfg.predict, function(v) cfg.predict = v end)
wToggle(pFight, "Combo plans (M1x4+jump+M1 ...)", cfg.plans, function(v) cfg.plans = v end)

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
wButton(pRec, "Save profile", function() saveBrain(cfg.profile) end, C.on)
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
wButton(pRec, "Wipe brain (new empty profile)", function() Brain = newBrain() bot.mindAt = -99 log("Brain wiped") end, C.bad)

-- Test
local testLbl = wLabel(pTest, "...")
wLabel(pTest, "Stand near a dummy, AI OFF, then test:")
wButton(pTest, "Test M1 / punch", function() runTest("m1") end)
wButton(pTest, "Test Block (hold)", function() runTest("block") end)
wButton(pTest, "Test 4th slot", function() runTest("slot4") end)
wButton(pTest, "Test jump", function() runTest("jump") end)
wButton(pTest, "Test side dash LEFT", function() runTest("dashL") end)
wButton(pTest, "Test side dash RIGHT", function() runTest("dashR") end)
wButton(pTest, "Find ability variants (R / special)", K.findVariants, C.on)
wButton(pTest, "Auto-fix core moves", calibrate, C.on)
wButton(pTest, "Test ALL my moves", function() runTest("all") end)
wButton(pTest, "Re-scan my moves", addKnown, C.off)
wButton(pTest, "Hook self-test (recording)", function() task.spawn(hookSelfTest) end, C.off)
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
	recordPress(act, now)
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

-- phone / PC jump button while recording -> the AI learns when you jump
conn(UIS.JumpRequest:Connect(function()
	if rec.on and not bot.on then recordPress("jump", os.clock()) end
end))

conn(LP.CharacterAdded:Connect(function()
	releaseAll()
	bot.nextAct, bot.pending, bot.atkSince, bot.resp, bot.lastP = nil, {}, nil, {}, nil
	bot.plan, bot.df, bot.chk = nil, nil, nil
	bot.coreAt = -99
end))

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
			if cfg.smart then
				local pl = bot.plan
				lines[#lines + 1] = string.format("Plan: %s | plans run %d", pl and (pl.name .. " " .. pl.i .. "/" .. #pl.steps) or "-", bot.planCount)
				lines[#lines + 1] = string.format("Defence: %s | used %d", bot.lastDef, bot.dfCount)
				if bot.predTxt ~= "" then lines[#lines + 1] = "Reads " .. bot.predTxt end
			end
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

		if pages.Brain.Visible then brainLbl.Text = brainReport() end
		if pages.Log.Visible then
			local from = math.max(1, #logLines - 24)
			logLbl.Text = table.concat(logLines, "\n", from, #logLines)
		end
	end
end))

log("v5 ready (" .. (IS_MOBILE and "phone" or "PC") .. "). Turn the AI on near a dummy; Test tab: 'Find ability variants' once. Hook: " .. hookState)
