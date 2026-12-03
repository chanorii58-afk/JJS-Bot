--[[
	JJS Sparring AI v6  -  private-server sparring partner (executor script, phone friendly)

	NEW IN v6
	  * MOVE KNOWLEDGE: every ability gets a close / mid / far profile (built-in JJS data + learned reach),
	    knows its R / Special variants, and which combos it belongs to.  Close variants are used up close.
	  * EVADE-BAR CANCEL: when you are stunned / ragdolled and the evade bar is full the AI dashes
	    left / right / back to cancel it (direction is learned per enemy move).
	  * PERFECT BLOCK: pre-blocks when the enemy front-dashes or is about to M1, holds the block until the
	    enemy's M1 string / blockable move is over, lets go, then counter-attacks immediately.
	  * M1 STRING: M1 x3 > jump > air M1 > (land) M1, with faster, self-tuning timing.
	  * MIMIC: your recorded combos are replayed with YOUR timing and in the situations you used them;
	    whiffs / mistakes while recording are filtered out.
	  * COMMUNITY COMBOS for Gojo, Vessel, Gambler, Ten Shadows, Mahito + generic slot combos.
	  * CHIPS tab: type or record your own combo ("m1 x3, ability 3, special R, ability 1, front dash ...").
	    Chips are stored in their own file and never wiped.
	  * MISTAKES are only remembered for the session; a mistake is saved only after it happened 7 times.
	    Everything that worked is saved right away (autosave + save on stop / unload).

	USE (phone): Fight tab -> AI Fighter ON near a dummy.  Chips tab -> add your combos.
	             Test tab -> "Find evade bar" once, so the cancel knows where your evade bar is.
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
local TICK = 0.12          -- recorder rate
local BOT_TICK = 0.05      -- bot decision rate (v5 was 0.12)
local MISTAKE_SAVE = 7     -- a mistake is only saved after it happened this many times
local COMBO_GAP = 0.65     -- max seconds between presses to count as a combo
local FIGHT_RANGE = 60     -- studs: enemy this close = "in a fight" (recorder)
local CROWD_RANGE = 15     -- studs: enemies this close count as a crowd
local DIR = "JJS_AI"
local SERVICES = { "ReplicatedStorage", "Knit", "Knit", "Services" }

local cfg = {
	aggr = 7, reaction = 110, humanize = 12, explore = 8, learnRate = 45, learn = true,
	target = "",
	fightPlayers = true, fightNpcs = true,
	targetMode = 1,
	acquire = 200,
	charName = "",
	playAs = "",
	camLock = false, autosave = true, profile = "main",
	source = "remote",
	replay = "remote",
	ignore = "camera,update,debug,teleport",
	m1Service = "GojoService",
	variantRemote = "RightActivated,Special",
	train = false, combos = true, smartDef = true, predict = true,
	slot1 = "", slot2 = "", slot3 = "", slot4 = "Twofold Kick", -- move names of your ability slots (blank = auto)
	chips = true, chipBoost = 2.2, mimic = 2,
	perfectBlock = true, cancelDash = true, fastCombos = true,
	evadeName = "",         -- name of your evade bar (attribute / value / gui), blank = auto search
}
local MODES = { "Nearest", "Lowest HP", "Threat" }

----------------------------------------------------------------------
-- brain (everything that gets saved)
----------------------------------------------------------------------
local function newMind()
	return {
		fights = 0, wins = 0, losses = 0, samples = 0, lastUsed = 0,
		range = { sum = 0, n = 0 },
		actions = {}, policy = {}, moves = {}, combos = {}, trans = {}, mult = {},
		anims = {}, animNames = {}, rem = {}, fu = {}, cdl = {},
		reach = {},   -- [act]["b3"] = {h}   hits by distance band (misses live in the session mistake table)
		dmg = {},     -- [act] = {n, s}
		cmb = {},     -- [comboKey] = {steps, n, r, p0, gaps, ctx}
		def = {},     -- [enemyAnim][option] = {ok}
		bad = {},     -- mistakes that happened MISTAKE_SAVE times (the only mistakes that are saved)
		gapAdj = {},  -- ["a>b"] = learned safe gap between two steps
		cancel = {},  -- [enemyAnim|any][dir] = {ok}
		use = {},     -- [act] = {n, d = {band = n}, es = {state = n}}  when the player used each move
	}
end

local function newFoe()
	return { encounters = 0, lastSeen = 0, opp = {}, seq = {} }
end

local function newBrain()
	return { version = 5, minds = {}, foes = {} }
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
	elseif type(d.policy) == "table" then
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
	if #logLines > 80 then table.remove(logLines, 1) end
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

-- MISTAKES: remembered for this session only.  A mistake that happened MISTAKE_SAVE times in a row of
-- bad luck (counted per kind+key) is committed to m.bad, which is the only mistake data that is saved.
local MS = { sess = setmetatable({}, { __mode = "k" }), neg = {}, gapS = {} } -- gapS: session-only step-gap stretch
function MS.add(m, kind, key)
	local s = MS.sess[m]
	if not s then s = {} MS.sess[m] = s end
	local k = kind .. "|" .. key
	local n = (s[k] or 0) + 1
	if n >= MISTAKE_SAVE then
		s[k] = 0
		m.bad[k] = (m.bad[k] or 0) + MISTAKE_SAVE
		return n, true
	end
	s[k] = n
	return n, false
end
function MS.count(m, kind, key)
	local k = kind .. "|" .. key
	local s = MS.sess[m]
	return (s and s[k] or 0) + (m.bad[k] or 0)
end
function MS.nm(key, act) return MS.neg[tostring(key) .. "|" .. act] or 1 end

-- K = move knowledge (filled in below): names, distance bands, close / far data, combos
local K = { EDGES = { 3, 5, 7, 10, 14, 20, 30 }, DB = {}, have = {}, slots = {}, combos = {} }
function K.nrm(s) return (tostring(s):lower():gsub("[^%w]", "")) end
function K.binOf(d)
	local e = K.EDGES
	for i = 1, #e do
		if d <= e[i] then return i end
	end
	return #e + 1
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
		role = "m1"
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

local function purgeAct(m, act)
	m.actions[act], m.rem[act], m.trans[act], m.use[act] = nil, nil, nil, nil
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
local scanAnim, playingIds, parseNames, getTargets, countNear, observe, entityChar, myChar, refreshMyChar, noteFoe
do
local ACTION_PRI = {
	[Enum.AnimationPriority.Action] = true,
	[Enum.AnimationPriority.Action2] = true,
	[Enum.AnimationPriority.Action3] = true,
	[Enum.AnimationPriority.Action4] = true,
}

-- returns (animId, animName, length, holding) of a currently playing attack-like animation
function scanAnim(hum)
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
	if now - tcache.t >= 0.08 then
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
end

----------------------------------------------------------------------
-- my own state: stun / ragdoll, and the EVADE BAR
----------------------------------------------------------------------
local ME, EV, stunOf, updateMe, evFind, evadeReady
do
local function hasWord(s, words)
	s = tostring(s):lower()
	for _, w in ipairs(words) do
		if s:find(w, 1, true) then return true end
	end
	return false
end

local STUN_WORDS = { "stun", "ragdoll", "knock", "stagger", "downed" }
local STUN_STATES = {
	[Enum.HumanoidStateType.Physics] = true,
	[Enum.HumanoidStateType.FallingDown] = true,
	[Enum.HumanoidStateType.PlatformStanding] = true,
}
pcall(function() STUN_STATES[Enum.HumanoidStateType.Ragdoll] = true end)

-- true while a character is stunned / ragdolled (attributes, bool values, humanoid state)
local function readStun(ch, hum)
	local on = false
	pcall(function()
		for k, v in pairs(ch:GetAttributes()) do
			if v == true and hasWord(k, STUN_WORDS) then on = true return end
		end
		for k, v in pairs(hum:GetAttributes()) do
			if v == true and hasWord(k, STUN_WORDS) then on = true return end
		end
		for _, c in ipairs(ch:GetChildren()) do
			if c:IsA("BoolValue") and c.Value and hasWord(c.Name, STUN_WORDS) then on = true return end
		end
		if STUN_STATES[hum:GetState()] then on = true return end
		if hum.PlatformStand then on = true end
	end)
	return on
end

local stunCache = setmetatable({}, { __mode = "k" })
function stunOf(ch, hum, now)
	local c = stunCache[ch]
	if c and now - c.t < 0.1 then return c.v end
	local v = readStun(ch, hum)
	stunCache[ch] = { t = now, v = v }
	return v
end

ME = { stunned = false, stunSince = 0, stunEnd = -9, cancels = 0, cancelOk = 0 }
function updateMe(now, ch, hum)
	local s = readStun(ch, hum)
	if s and not ME.stunned then ME.stunSince = now end
	if (not s) and ME.stunned then ME.stunEnd = now end
	ME.stunned = s
	return s
end

-- the evade bar: looked up by name (attribute / value / gui).  Falls back to a learned timer.
EV = { cand = nil, scanAt = -99, scanning = false, val = nil, src = "none", last = -99, cd = 6 }
local EV_WORDS = { "evade", "evasion", "ragdollcancel", "rcancel" }

local function evWords()
	if cfg.evadeName ~= "" then return parseNames(cfg.evadeName) end
	return EV_WORDS
end

local function frac(v, mx)
	if type(v) == "boolean" then return v and 1 or 0 end
	if type(v) ~= "number" or v ~= v then return nil end
	if mx and mx > 0 then return clamp(v / mx, 0, 1) end
	if v > 1.001 then return clamp(v / 100, 0, 1) end
	return clamp(v, 0, 1)
end

local BAR_WORDS = { "fill", "bar", "progress", "amount", "meter", "inner" }

local function evRead(c)
	local ok, v = pcall(function()
		if c.kind == "attr" then return frac(c.inst:GetAttribute(c.key)) end
		if c.kind == "value" then return frac(c.inst.Value) end
		local g = c.inst
		if not g.Parent then return nil end
		for _, k in ipairs(g:GetDescendants()) do
			if k:IsA("GuiObject") and hasWord(k.Name, BAR_WORDS) and g.AbsoluteSize.X > 0 then
				return clamp(k.AbsoluteSize.X / g.AbsoluteSize.X, 0, 1)
			end
		end
		local p = g.Parent
		if p and p:IsA("GuiObject") and p.AbsoluteSize.X > 0 and hasWord(g.Name, { "fill", "bar" }) then
			return clamp(g.AbsoluteSize.X / p.AbsoluteSize.X, 0, 1)
		end
		if g:IsA("TextLabel") then
			local n = tonumber(g.Text:match("(%d+%.?%d*)"))
			if n then return frac(n) end
		end
		return nil
	end)
	if ok then return v end
	return nil
end

-- searches attributes, values and the gui for the evade bar (runs in its own thread; may yield)
function evFind(verbose)
	if EV.scanning then return end
	EV.scanning = true
	EV.scanAt = os.clock()
	task.spawn(function()
		pcall(function()
			local words = evWords()
			local cands = {}
			local function add(kind, inst, key, label)
				cands[#cands + 1] = { kind = kind, inst = inst, key = key, label = label }
			end
			local ch = LP.Character
			local hum = ch and ch:FindFirstChildOfClass("Humanoid")
			for _, h in ipairs({ ch or false, hum or false, LP }) do
				if h then
					for k, v in pairs(h:GetAttributes()) do
						if (type(v) == "number" or type(v) == "boolean") and hasWord(k, words) then
							add("attr", h, k, h.Name .. "@" .. k)
						end
					end
				end
			end
			for _, root in ipairs({ ch or false, LP }) do
				if root then
					for _, d in ipairs(root:GetDescendants()) do
						if (d:IsA("NumberValue") or d:IsA("IntValue") or d:IsA("BoolValue")) and hasWord(d.Name, words) then
							add("value", d, nil, d:GetFullName())
						end
					end
				end
			end
			local pg = LP:FindFirstChildOfClass("PlayerGui")
			if pg then
				local n = 0
				for _, d in ipairs(pg:GetDescendants()) do
					n = n + 1
					if n % 2500 == 0 then task.wait() end
					if d:IsA("GuiObject") and not d:IsA("GuiButton") and hasWord(d.Name, words) then
						add("gui", d, nil, d:GetFullName())
					end
				end
			end
			if verbose then
				log("Evade bar search: " .. #cands .. " candidate(s)")
				for i = 1, math.min(#cands, 8) do
					log(string.format(" %s [%s] = %s", cands[i].label, cands[i].kind, tostring(evRead(cands[i]))))
				end
				if ch then
					local keys = {}
					for k, v in pairs(ch:GetAttributes()) do keys[#keys + 1] = k .. "=" .. tostring(v) end
					table.sort(keys)
					log("Character attributes: " .. (#keys > 0 and table.concat(keys, ", "):sub(1, 400) or "(none)"))
				end
			end
			EV.cand = nil
			for _, c in ipairs(cands) do
				if evRead(c) ~= nil then EV.cand = c break end
			end
			if EV.cand then
				EV.src = EV.cand.label
				if verbose then log("Using evade bar: " .. EV.cand.label) end
			else
				EV.src = "timer (bar not found)"
				if verbose then log("No evade bar found - using a timer. Type the bar's name in Test tab > Evade bar name.") end
			end
		end)
		EV.scanning = false
	end)
end

-- returns ready (bool), real (true when read from an actual bar)
function evadeReady(now)
	local c = EV.cand
	local f = c and evRead(c)
	if f ~= nil then
		EV.val = f
		return f >= 0.97, true
	end
	EV.val = nil
	if now - EV.scanAt > 6 then evFind(false) end
	return (now - EV.last) >= EV.cd, false
end

end

----------------------------------------------------------------------
-- fight state
----------------------------------------------------------------------
local attrCache = setmetatable({}, { __mode = "k" })
local function readState(meChar, enChar)
	local mh = meChar:FindFirstChildOfClass("Humanoid")
	local eh = enChar:FindFirstChildOfClass("Humanoid")
	local mr = meChar:FindFirstChild("HumanoidRootPart")
	local er = enChar:FindFirstChild("HumanoidRootPart")
	if not (mh and eh and mr and er) then return nil end
	local d = er.Position - mr.Position
	local flat = Vector3.new(d.X, 0, d.Z)
	local ev, mv = er.AssemblyLinearVelocity, mr.AssemblyLinearVelocity
	local pd = Vector3.new(d.X + (ev.X - mv.X) * 0.16, 0, d.Z + (ev.Z - mv.Z) * 0.16).Magnitude
	local now = os.clock()
	local fu = (flat.Magnitude > 0.1) and flat.Unit or Vector3.zero
	local st = {
		mh = mh, eh = eh, mr = mr, er = er, flat = flat, dist = flat.Magnitude, pdist = pd, dy = d.Y,
		myHp = mh.Health / math.max(mh.MaxHealth, 1),
		enHp = eh.Health / math.max(eh.MaxHealth, 1),
		es = "idle", crowd = 0, espd = Vector3.new(ev.X, 0, ev.Z).Magnitude,
		eTo = -(ev.X * fu.X + ev.Z * fu.Z), -- enemy speed towards me (studs/s)
		eAirborne = (math.abs(ev.Y) > 18) or (d.Y > 4.5),
	}
	if math.abs(ev.Y) > 18 then st.es = "air" end
	local id, nm, len, hold = scanAnim(eh)
	if id then
		st.es, st.anim, st.animName, st.alen = "atk", id, nm, len
		observe(enChar, id)
	end
	st.eBlk = hold or false
	local ac = attrCache[enChar]
	if not ac or now - ac.t > 0.2 then
		ac = { t = now, block = false }
		attrCache[enChar] = ac
		for k, v in pairs(enChar:GetAttributes()) do
			if v == true and k:lower():find("block", 1, true) then ac.block = true break end
		end
	end
	if ac.block then st.eBlk = true end
	st.eStun = stunOf(enChar, eh, now)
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
-- connects, how far it reaches, how long it lasts - and what the enemy tends to do next.
-- v6: also M1 strings (how many M1s in a row), front dashes at me, enemy stun
local ET = setmetatable({}, { __mode = "k" })
local function ewma(old, x, a)
	if not old then return x end
	return old + (x - old) * (a or 0.35)
end

local function isM1Name(name, len)
	local n = tostring(name or ""):lower()
	if n:find("m1", 1, true) or n:find("punch", 1, true) or n:find("swing", 1, true)
		or n:find("attack", 1, true) or n:find("slash", 1, true) or n:find("hit", 1, true) then
		return true
	end
	return (len or 9) <= 0.7
end

local function trackOpponent(st, now)
	local ent = st.entity
	if not ent then return nil end
	local E = ET[ent.ch]
	if not E then
		E = { key = "I", t = 0, endT = 0, dashT = -9, ended = false, hitDone = false, m1n = 0, lastAtkT = -9, fd = -9, fdT = -9 }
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
	if cur then E.lastAtkT = now end
	if cur and cur ~= E.anim then -- a new enemy attack starts
		event("A" .. cur)
		E.anim, E.t, E.hitDone, E.hp0, E.lastA = cur, now, false, st.myHp, cur
		E.m1 = isM1Name(st.animName, st.alen)
		if E.m1 and now - E.endT < 0.9 then E.m1n = E.m1n + 1 elseif E.m1 then E.m1n = 1 else E.m1n = 0 end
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
	if not cur and (st.espd or 0) > 40 and now - E.dashT > 0.8 then
		E.dashT = now
		event("D")
	end
	-- a dash straight at me (usually "dash + M1" next)
	if (st.espd or 0) > 34 and (st.eTo or 0) > 26 and now - E.fdT > 0.6 then
		E.fd, E.fdT = now, now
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
end

----------------------------------------------------------------------
-- RECORDER  (v6: only CLEAN strings are copied, whiffs and panic presses are left out)
----------------------------------------------------------------------
local rec, rq, chipRec, recMind, commitChain, pressRec, recorderTick, ingestRemote, inputToAction, HOOK
local hookS = { state = "not installed", probe = nil, hit = false }
do
local SKIP = {
	W = 1, A = 1, S = 1, D = 1, Tab = 1, Escape = 1, Slash = 1, Return = 1, Backquote = 1,
	RightControl = 1, RightShift = 1, Unknown = 1, Up = 1, Down = 1, Left = 1, Right = 1,
}

function inputToAction(i)
	local t = i.UserInputType
	if t == Enum.UserInputType.MouseButton1 then return "m1" end
	if t == Enum.UserInputType.MouseButton2 then return "m2" end
	if t == Enum.UserInputType.Keyboard then
		local n = i.KeyCode.Name
		if not SKIP[n] then return n end
	end
	return nil
end

rec = {
	on = false, acc = 0, events = 0, downAt = {}, lastPress = {}, prevAct = nil, prevT = 0,
	chain = {}, chainEv = {}, evs = {}, pendingActs = {}, fighting = false, counted = false, lastSeen = 0,
	lastEnHp = 1, saveAcc = 0, dirty = false,
	downAct = {}, lastTouch = nil, jumps = {},
	lastDist = nil, lastEs = "idle", lastBlk = false, lastStun = false, prevEn = nil, prevMy = nil,
	cleaned = 0, dropped = 0,
}
rq = {} -- remote calls heard by the hook, waiting to be processed
chipRec = { on = false, steps = {}, t0 = 0 } -- "record chip": every press is collected as a chip

function recMind() return getMind(myChar.name, true) end

local function isDamageRole(m, act)
	local r = roleOf(m, act)
	return r == "m1" or r == "ability" or r == "ult"
end

-- a recorded press that connected: it teaches reach, damage and WHEN you use that move
local function learnLanded(m, ev, gain)
	if not isDamageRole(m, ev.act) or not ev.dist then return end
	local act, b = ev.act, ev.band
	local s = m.reach[act]
	if not s then s = {} m.reach[act] = s end
	local c = s["b" .. b]
	if not c then c = { n = 0, h = 0 } s["b" .. b] = c end
	c.n, c.h = c.n + 1, c.h + 1
	local u = m.use[act]
	if not u then u = { n = 0, d = {}, es = {} } m.use[act] = u end
	u.n = u.n + 1
	u.d["b" .. b] = (u.d["b" .. b] or 0) + 1
	u.es[ev.es] = (u.es[ev.es] or 0) + 1
	local d = m.dmg[act]
	if not d then d = { n = 0, s = 0 } m.dmg[act] = d end
	d.n, d.s = d.n + 1, d.s + math.max(gain, 0)
end

local function markLanded(m, now, gain)
	for i = #rec.evs, 1, -1 do
		local ev = rec.evs[i]
		if not ev.landed and not ev.done and now - ev.t <= 0.6 then
			ev.landed, ev.gain = true, gain
			learnLanded(m, ev, gain)
			return
		end
	end
end

local function markHurt(now)
	for i = #rec.evs, 1, -1 do
		local ev = rec.evs[i]
		if now - ev.t <= 0.5 then ev.hurt = true end
	end
end

-- presses that never connected are MISTAKES: only counted for the session, saved after MISTAKE_SAVE of them
local function sweepEvents(m, now)
	local i = 1
	while i <= #rec.evs do
		local ev = rec.evs[i]
		if not ev.landed and not ev.done and now - ev.t > 0.8 then
			ev.done = true
			if isDamageRole(m, ev.act) and ev.dist and not ev.blk and not ev.stun then
				local _, commit = MS.add(m, "reach", ev.act .. "|b" .. ev.band)
				if commit then
					local s = m.reach[ev.act]
					if not s then s = {} m.reach[ev.act] = s end
					local c = s["b" .. ev.band]
					if not c then c = { n = 0, h = 0 } s["b" .. ev.band] = c end
					c.n = c.n + MISTAKE_SAVE
				end
			end
		end
		if ev.done and now - ev.t > 3 then
			table.remove(rec.evs, i)
		else
			i = i + 1
		end
	end
end

-- a finished string -> cleaned -> a mimic combo (your steps, your timing, your situation)
function commitChain()
	local chain, evs = rec.chain, rec.chainEv
	rec.chain, rec.chainEv = {}, {}
	if #chain < 2 then return end
	local m = recMind()
	local rawKey = table.concat(chain, ">")
	m.combos[rawKey] = (m.combos[rawKey] or 0) + 1
	local steps, gaps, landedN, total, lastT = {}, {}, 0, 0, nil
	local firstEv
	for i, a in ipairs(chain) do
		local ev = evs[i]
		local role = roleOf(m, a)
		if ev and ev.hurt and #steps >= 2 and role ~= "block" and role ~= "dash" then break end -- got hit: the rest was a reaction
		local keep = true
		if ev and isDamageRole(m, a) and not ev.landed and not ev.blk and not ev.stun then
			keep = false -- a whiff is a mistake, don't copy it
			rec.dropped = rec.dropped + 1
		end
		if keep and ev then
			if #steps > 0 and lastT then gaps[#steps] = clamp(ev.t - lastT, 0.08, 0.9) end
			steps[#steps + 1] = a
			lastT = ev.t
			firstEv = firstEv or ev
			if ev.landed then
				landedN = landedN + 1
				total = total + (ev.gain or 0)
			end
		end
	end
	-- trailing setup moves (dash / jump / block) are not a finisher: cut them
	while #steps > 0 do
		local r = roleOf(m, steps[#steps])
		if r == "dash" or r == "jump" or r == "block" then
			steps[#steps] = nil
			gaps[#steps] = nil
		else
			break
		end
	end
	local nonM1 = false
	for _, a in ipairs(steps) do
		if roleOf(m, a) ~= "m1" then nonM1 = true break end
	end
	if #steps < 3 or landedN < 2 or total < 0.015 or not nonM1 then
		MS.add(m, "chain", rawKey)
		return
	end
	local key = "rec:" .. table.concat(steps, ">")
	local c = m.cmb[key]
	if c then
		c.u = (c.u or 1) + 1
		for i = 1, #steps - 1 do
			local g = gaps[i] or 0.35
			c.gaps[i] = c.gaps[i] and (c.gaps[i] * 0.5 + g * 0.5) or g
		end
		c.dmg = (c.dmg or total) * 0.6 + total * 0.4
	else
		local n = 0
		for _, x in pairs(m.cmb) do
			if x.rec then n = n + 1 end
		end
		if n >= 70 then return end
		m.cmb[key] = {
			steps = steps, gaps = gaps, n = 0, r = 0, p0 = 0.85, rec = true, u = 1, dmg = total,
			ctx = { b = firstEv and firstEv.band or 1, es = firstEv and firstEv.es or "idle" },
		}
		rec.cleaned = rec.cleaned + 1
		log(string.format("Learned your combo (%d steps): %s", #steps, table.concat(steps, " > "):sub(1, 90)))
	end
	rec.dirty = true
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
	if chipRec.on and act ~= "JUMP" then chipRec.steps[#chipRec.steps + 1] = act end

	-- the press itself, with the situation it happened in (so landing / whiffing can be told apart later)
	local ev = {
		act = act, t = now, en0 = rec.prevEn, dist = rec.lastDist,
		band = rec.lastDist and K.binOf(rec.lastDist) or 1, es = rec.lastEs or "idle",
		blk = rec.lastBlk, stun = rec.lastStun, landed = false, done = (rec.lastDist == nil),
	}
	rec.evs[#rec.evs + 1] = ev

	if rec.prevAct and (now - rec.prevT) <= COMBO_GAP then
		local tr = m.trans[rec.prevAct]
		if not tr then tr = {} m.trans[rec.prevAct] = tr end
		local e = tr[act]
		if not e then e = { n = 0, gap = 0 } tr[act] = e end
		e.n = e.n + 1
		e.gap = e.gap + (now - rec.prevT)
		rec.chain[#rec.chain + 1] = act
		rec.chainEv[#rec.chainEv + 1] = ev
		if #rec.chain >= 14 then commitChain() end
	else
		commitChain()
		rec.chain, rec.chainEv = { act }, { ev }
	end
	rec.prevAct, rec.prevT = act, now
	rec.pendingActs[#rec.pendingActs + 1] = act
	rec.events = rec.events + 1
	rec.dirty = true
end

-- a move pressed while another HOLD input (R / Special / block) is down is a variant form: "Special+Move"
function pressRec(act, now)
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
	local isMove = roleOf(m, act) == "ability" or (not m.rem[act] and act ~= "m1" and act ~= "m2")
	if modAct and isMove then
		local key = modAct .. "+" .. act
		if not m.rem[key] then
			m.rem[key] = { mod = modAct, base = act, gap = clamp(now - modT, 0.05, 0.6), mh = math.max(0.5, holdOf(m, modAct)), role = "ability" }
			getAct(m, key)
			log("Learned variant form: " .. key)
		end
		act = key
	end
	recordPress(act, now)
end

function recorderTick(now)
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

	local aid, anm = scanAnim(mh)
	if aid then
		m.anims[aid] = (m.anims[aid] or 0) + 1
		m.animNames[aid] = anm
		observe(me, aid)
	end

	local list = getTargets()
	local en = list[1]
	if not en or en.dist > FIGHT_RANGE then
		rec.lastDist, rec.prevEn = nil, nil
		if rec.fighting and not rec.counted and rec.lastEnHp < 0.2 then
			m.wins = m.wins + 1
			rec.counted = true
		end
		if rec.fighting and now - rec.lastSeen > 5 then rec.fighting = false end
		sweepEvents(m, now)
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

	-- landing / being hit, matched to the presses that just happened
	if rec.prevEn and rec.prevEn - st.enHp > 0.003 then markLanded(m, now, rec.prevEn - st.enHp) end
	if rec.prevMy and rec.prevMy - st.myHp > 0.012 then markHurt(now) end
	rec.prevEn, rec.prevMy = st.enHp, st.myHp
	rec.lastDist, rec.lastEs, rec.lastBlk, rec.lastStun = st.dist, st.eAirborne and "air" or st.es, st.eBlk, st.eStun
	sweepEvents(m, now)

	for _, t in ipairs(jl) do recordPress("JUMP", t) end

	local coarse, fine, base = makeKeys(st, st.es, st.anim)
	if #acts == 0 then acts = { "none" } end
	for _, a in ipairs(acts) do
		bump(m.policy, coarse, a)
		if base ~= coarse then bump(m.policy, base, a) end
		if fine then bump(m.policy, fine, a) end
	end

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
HOOK = genv.JJS_AI_HOOK
if HOOK and HOOK.ok then
	hookS.state = "ok"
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
	hookS.state = ok and "ok" or ("failed: " .. tostring(err))
else
	hookS.state = "missing (executor has no hookmetamethod)"
end

if HOOK and HOOK.ok then
	HOOK.fn = function(self, ...)
		if hookS.probe and self == hookS.probe then hookS.hit = true return end
		if selfFire or not rec.on or cfg.source ~= "remote" then return end
		if typeof(self) ~= "Instance" then return end
		local cn = self.ClassName
		if cn ~= "RemoteEvent" and cn ~= "UnreliableRemoteEvent" then return end
		if checkcaller and checkcaller() then return end
		if #rq < 300 then rq[#rq + 1] = { r = self, t = os.clock(), a = table.pack(...) } end
	end
end

local rcache = setmetatable({}, { __mode = "k" })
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

	local lt, cam = rec.lastTouch, workspace.CurrentCamera
	if lt and cam and now - lt.t < 0.4 then
		local vs = cam.ViewportSize
		if vs.X > 0 and vs.Y > 0 then def.tap = { x = lt.x / vs.X, y = lt.y / vs.Y } end
	end

	rec.downAct[ri.pkey] = { act = act, t = now }
	pressRec(act, now)
end
end

----------------------------------------------------------------------
-- MOVE KNOWLEDGE: what each move is (close / mid / far, goes through block, launcher ...)
-- Names come from community guides; the ranges are STARTING GUESSES - the AI corrects them from
-- what it sees (reach table) and from what you do while recording.
----------------------------------------------------------------------
K.PRI = { -- chance a move connects per distance band: <=3, <=5, <=7, <=10, <=14, <=20, <=30, farther
	close = { 0.8, 0.85, 0.55, 0.12, 0.02, 0, 0, 0 },
	mid = { 0.35, 0.5, 0.7, 0.7, 0.5, 0.2, 0.05, 0 },
	far = { 0.05, 0.15, 0.3, 0.5, 0.6, 0.55, 0.3, 0.1 },
}
do
local function db(name, d) K.DB[name] = d end
-- Honored One (Gojo): all of his skills go through block
db("lapseblue", { r = "mid", thru = true })
db("reversalred", { r = "mid", thru = true, var = "R" })
db("rapidpunches", { r = "close", thru = true })
db("twofoldkick", { r = "close", thru = true, launch = true })
-- Vessel (Yuji / Sukuna)
db("cursedstrikes", { r = "close" })
db("crushingblow", { r = "close", var = "air" })
db("divergentfist", { r = "close" })
db("manjikick", { r = "close", launch = true })
-- Restless Gambler (Hakari)
db("reserveballs", { r = "mid" })
db("shutterdoors", { r = "close" })
db("roughenergy", { r = "close" })
db("feverbreaker", { r = "close" })
db("luckyvolley", { r = "mid" })
-- Perfection (Mahito): Stockpile goes through block and launches
db("stockpile", { r = "mid", thru = true, launch = true })
db("focusstrike", { r = "close" })
db("bodyrepel", { r = "close" })
db("bladedash", { r = "mid" })
db("widespreadstrikes", { r = "close" })
-- Ten Shadows (Megumi)
db("divinedog", { r = "mid" })
db("divinedogs", { r = "mid" })
db("divinedogtotality", { r = "mid" })
db("nue", { r = "far" })
db("toad", { r = "mid" })
db("rabbitescape", { r = "far" })
db("greatserpent", { r = "mid" })
db("maxelephant", { r = "far" })
-- Blood Manipulator (Choso)
db("piercingblood", { r = "far" })
db("flowingredscale", { r = "close" })
db("supernova", { r = "far" })
db("bloodedge", { r = "mid" })

end
-- characters (so numbered slots "ability 1..4" mean the right move) - names are normalized
K.CHARS = {
	gojo = { "lapseblue", "reversalred", "rapidpunches", "twofoldkick" },
	vessel = { "cursedstrikes", "crushingblow", "divergentfist", "manjikick" },
	gambler = { "reserveballs", "shutterdoors", "roughenergy", "feverbreaker" },
	mahito = { "stockpile", "focusstrike", "bodyrepel", "bladedash" },
}

-- the name of the move behind an action key: "TwofoldKick.Activated" -> "twofoldkick"
function K.nameOf(act)
	local base = act:match("^[^+]+%+(.+)$") or act
	local nm = base:match("^([^%.%(#]+)") or base
	return K.nrm(nm)
end

function K.names() -- DB names, longest first (so "divinedogtotality" wins over "divinedog")
	if not K.nc then
		local nc = {}
		for k in pairs(K.DB) do nc[#nc + 1] = k end
		table.sort(nc, function(a, b)
			if #a ~= #b then return #a > #b end
			return a < b
		end)
		K.nc = nc
	end
	return K.nc
end

--[[PARSER-BEGIN]]
-- one comma-separated piece of text -> steps.   Tokens:
--   $M1 $M1A(air m1) $1..$9(ability slot) $R(special R) $R<n>(R variant of ability n) $DASHF $BACK $SIDE $DASHL $DASHR
--   JUMP LAND(wait until landed) $BLOCK $ULT W<seconds>(wait) @name(move by name)
function K.parseSeg(raw, out, unk)
	local s = raw:lower():match("^%s*(.-)%s*$")
	if s == "" then return end
	local flat = (s:gsub("[^%w]", ""))
	-- 1) a move NAME wins ("Rapid Punches" is an ability, "Blade Dash" is not a dash)
	for _, key in ipairs(K.names()) do
		if flat == key or (#key >= 5 and flat:find(key, 1, true)) then
			out[#out + 1] = "@" .. key
			return
		end
	end
	if s:find("^wait") or s:find("^delay") or s:find("^pause") then
		out[#out + 1] = "W" .. tostring(tonumber(s:match("(%d+%.?%d*)")) or 0.3)
		return
	end
	-- 2) special R (alone, or as the variant of a numbered ability)
	if s:find("^special%s*r%f[%W]") or s:find("^r%f[%W]") then
		local d = s:match("with.-(%d)") or s:match("ability%s*(%d)")
		out[#out + 1] = d and ("$R" .. d) or "$R"
		return
	end
	local n0 = #out
	local hasM1 = s:find("m1", 1, true) or s:find("punch", 1, true) or s:find("attack", 1, true)
	if s:find("jump", 1, true) then out[#out + 1] = "JUMP" end
	if s:find("land", 1, true) then out[#out + 1] = "LAND" end
	if s:find("dash", 1, true) or s:find("dodge", 1, true) or s:find("evade", 1, true) then
		if s:find("front", 1, true) or s:find("forward", 1, true) then out[#out + 1] = "$DASHF"
		elseif s:find("back", 1, true) then out[#out + 1] = "$BACK"
		elseif s:find("left", 1, true) then out[#out + 1] = "$DASHL"
		elseif s:find("right", 1, true) then out[#out + 1] = "$DASHR"
		elseif s:find("side", 1, true) then out[#out + 1] = "$SIDE"
		else out[#out + 1] = "$DASHF" end
	end
	if s:find("block", 1, true) or s:find("guard", 1, true) then out[#out + 1] = "$BLOCK" end
	if s:find("%f[%a]ult") or s:find("domain", 1, true) then out[#out + 1] = "$ULT" end
	if hasM1 then
		local cnt = tonumber(s:match("m1s?%s*x?%s*(%d+)") or s:match("(%d+)%s*x?%s*m1")
			or s:match("x%s*(%d+)") or s:match("(%d+)%s*x") or s:match("(%d+)%s*times?")) or 1
		cnt = clamp(cnt, 1, 8)
		local tok = (s:find("air", 1, true) or s:find("jump", 1, true)) and "$M1A" or "$M1"
		for _ = 1, cnt do out[#out + 1] = tok end
	end
	if #out > n0 then return end
	-- 3) a numbered ability
	local d = s:match("ability%s*(%d)") or s:match("skill%s*(%d)") or s:match("move%s*(%d)") or s:match("slot%s*(%d)")
		or s:match("^a(%d)$") or s:match("^(%d)$") or s:match("^(%d)%a%a$")
	if d then
		out[#out + 1] = "$" .. d
		return
	end
	-- 4) any other word: maybe the name of one of YOUR moves
	if #flat >= 4 and flat:match("^%a+$") then
		out[#out + 1] = "@" .. flat
		return
	end
	unk[#unk + 1] = raw
end

function K.parse(text)
	local s = tostring(text):lower()
	s = s:gsub("(%f[%w]r)%s*%+%s*", "%1 with ")
	for _, sep in ipairs({ "->", "=>", "\226\134\146", ">", ";", "\n", "\r", ",", "+", " then ", " and ", " & ", " after ", " next ", " followed by " }) do
		local out, i = {}, 1
		while true do
			local a, b = s:find(sep, i, true)
			if not a then out[#out + 1] = s:sub(i) break end
			out[#out + 1] = s:sub(i, a - 1)
			i = b + 1
		end
		s = table.concat(out, "|")
	end
	local steps, unk = {}, {}
	for seg in s:gmatch("[^|]+") do K.parseSeg(seg, steps, unk) end
	return steps, unk
end

K.TOKTXT = {
	["$M1"] = "m1", ["$M1A"] = "air m1", JUMP = "jump", LAND = "land", ["$DASHF"] = "front dash", ["$BACK"] = "back dash",
	["$SIDE"] = "side dash", ["$DASHL"] = "left dash", ["$DASHR"] = "right dash", ["$BLOCK"] = "block",
	["$ULT"] = "ultimate", ["$R"] = "special R",
}
function K.tokText(t)
	if K.TOKTXT[t] then return K.TOKTXT[t] end
	local d = t:match("^%$R(%d)$")
	if d then return "special R + ability " .. d end
	d = t:match("^%$(%d)$")
	if d then return "ability " .. d end
	d = t:match("^W(.+)$")
	if d and tonumber(d) then return "wait " .. d end
	if t:sub(1, 1) == "@" then return t:sub(2) end
	return t
end

function K.unparse(steps)
	local out, i = {}, 1
	while i <= #steps do
		local t = steps[i]
		if t == "$M1" then
			local j = i
			while steps[j + 1] == "$M1" do j = j + 1 end
			local n = j - i + 1
			out[#out + 1] = (n > 1) and ("m1 x" .. n) or "m1"
			i = j
		else
			out[#out + 1] = K.tokText(t)
		end
		i = i + 1
	end
	return table.concat(out, ", ")
end
--[[PARSER-END]]

-- built-in combos: { who, name, text, p0 }   who = nil (every character) or a K.CHARS key
-- sources: Pro Game Guides "All Character Combos", Twinfinite "Best Gojo Combos", Critical Hits "Todos os Combos"
K.SRC = {
	-- M1 strings (generic)
	{ nil, "M1x3 > Jump > M1 > Land > M1", "m1 x3, jump, air m1, land, m1", 0.82 },
	{ nil, "M1x4 > Jump > M1", "m1 x4, jump, air m1", 0.7 },
	{ nil, "M1x3 > Side > M1", "m1 x3, side dash, m1", 0.55 },
	{ nil, "Front dash > M1x3", "front dash, m1 x3", 0.6 },
	{ nil, "Front dash > M1x3 > Jump > M1", "front dash, m1 x3, jump, air m1, land, m1", 0.6 },
	{ nil, "M1x4", "m1 x4", 0.5 },
	-- generic skill strings (Critical Hits: 3 M1s + 1 + 2 + 3 / 4 M1s + 1 + 2 + 3 / Front Dash + 3 M1s + 1 + 2 + 3)
	{ nil, "M1x3 > 1 > 2 > 3", "m1 x3, ability 1, ability 2, ability 3", 0.45 },
	{ nil, "M1x4 > 1 > 2 > 3", "m1 x4, ability 1, ability 2, ability 3", 0.45 },
	{ nil, "Front dash > M1x3 > 1 > 2 > 3", "front dash, m1 x3, ability 1, ability 2, ability 3", 0.45 },
	-- Honored One (Gojo)
	{ "gojo", "Gojo A: 4M1 > 3 > 4 > 3M1 > Dash > 2", "m1 x4, ability 3, ability 4, m1 x3, side dash, ability 2", 0.8 },
	{ "gojo", "Gojo B: 2 > 5M1 > Jump > 4 > 3 > 4M1 > 1", "ability 2, m1 x5, jump, ability 4, ability 3, m1 x4, ability 1", 0.7 },
	{ "gojo", "Gojo C: 5M1 > Jump > 3 > 4 > Dash > 1 > 2", "m1 x5, jump, ability 3, ability 4, side dash, ability 1, ability 2", 0.7 },
	{ "gojo", "Gojo burst: 3M1 > 3 > Dash > 4 > 1 > R+2", "m1 x3, ability 3, side dash, ability 4, ability 1, special r + ability 2", 0.75 },
	{ "gojo", "Gojo short: 3M1 > 3 > 1 > 2", "m1 x3, ability 3, ability 1, ability 2", 0.7 },
	{ "gojo", "Gojo mid: 3M1 > 3 > Dash > 4 > 2 > 1", "m1 x3, ability 3, side dash, ability 4, ability 2, ability 1", 0.7 },
	{ "gojo", "Gojo dash: Dash > 3M1 > 4 > 3 > 1 > 2", "front dash, m1 x3, ability 4, ability 3, ability 1, ability 2", 0.75 },
	-- Vessel
	{ "vessel", "Vessel A: 1 > 4M1 > 2 > 4M1 > 1 > 3M1", "ability 1, m1 x4, ability 2, m1 x4, ability 1, m1 x3", 0.7 },
	{ "vessel", "Vessel B: 1 > 4M1 > Dash > 4M1 > 3 > 4 > 4M1 > 2", "ability 1, m1 x4, side dash, m1 x4, ability 3, ability 4, m1 x4, ability 2", 0.6 },
	{ "vessel", "Vessel C: 3M1 > 4 > 4M1 > 1 > Jump > 2", "m1 x3, ability 4, m1 x4, ability 1, jump, ability 2", 0.7 },
	{ "vessel", "Vessel D: 3M1 > 2 > 1 > 3M1 > 3", "m1 x3, ability 2, ability 1, m1 x3, ability 3", 0.75 },
	-- Restless Gambler
	{ "gambler", "Gambler A: 4M1 > 2 > 3M1 > 1 > 3 > Dash > 5M1", "m1 x4, ability 2, m1 x3, ability 1, ability 3, side dash, m1 x5", 0.7 },
	{ "gambler", "Gambler B: 1 > 4M1 > 3 > Jump > 4 > 4M1 > 2", "ability 1, m1 x4, ability 3, jump, ability 4, m1 x4, ability 2", 0.6 },
	{ "gambler", "Gambler C: 4M1 > 2 > 1 > Dash > 3", "m1 x4, ability 2, ability 1, side dash, ability 3", 0.75 },
	{ "gambler", "Gambler D: 3M1 > 1 > 2 > 3", "m1 x3, ability 1, ability 2, ability 3", 0.7 },
	-- Perfection (Mahito): Stockpile launches, then Focus Strike / Body Repel extend
	{ "mahito", "Mahito A: Stockpile > Focus Strike > Body Repel", "stockpile, focus strike, body repel", 0.75 },
	{ "mahito", "Mahito B: 3M1 > Stockpile > Focus Strike", "m1 x3, stockpile, focus strike", 0.7 },
}

----------------------------------------------------------------------
-- CHIPS: your own combos, written as text or recorded, stored in their own file
----------------------------------------------------------------------
local Chips = { list = {}, loaded = false, err = nil, file = DIR .. "/chips.json" }

local function chipsSave()
	if not (writefile and makefolder and isfolder) then Chips.err = "no writefile" return false end
	pcall(function() if not isfolder(DIR) then makefolder(DIR) end end)
	local ok, err = pcall(function() writefile(Chips.file, HttpService:JSONEncode({ version = 1, chips = Chips.list })) end)
	if not ok then Chips.err = tostring(err) log("Chip save failed: " .. tostring(err)) end
	return ok
end

local function chipsLoad()
	Chips.loaded = true
	if not (readfile and isfile and isfile(Chips.file)) then return end
	local ok, data = pcall(function() return HttpService:JSONDecode(readfile(Chips.file)) end)
	if not ok or type(data) ~= "table" or type(data.chips) ~= "table" then
		log("chips.json could not be read - kept in memory only")
		return
	end
	Chips.list = {}
	for _, c in ipairs(data.chips) do
		if type(c) == "table" and type(c.steps) == "table" and #c.steps > 0 then
			Chips.list[#Chips.list + 1] = {
				id = tostring(c.id or (os.time() .. math.random(100, 999))), name = tostring(c.name or "chip"),
				text = tostring(c.text or K.unparse(c.steps)), steps = c.steps, char = tostring(c.char or "*"),
				on = c.on ~= false,
			}
		end
	end
	log("Loaded " .. #Chips.list .. " chip(s)")
end

-- text -> chip.  scope = "*" (every character) or a character name
local function chipAdd(text, name, scope)
	local steps, unk = K.parse(text)
	if #steps == 0 then return nil, "I could not read any move in that text" end
	local nm = (name and name ~= "") and name or ("chip " .. (#Chips.list + 1))
	local chip = {
		id = os.time() .. "_" .. math.random(100, 999), name = nm, text = K.unparse(steps),
		steps = steps, char = scope or "*", on = true,
	}
	Chips.list[#Chips.list + 1] = chip
	chipsSave()
	return chip, (#unk > 0) and ("could not read: " .. table.concat(unk, " / ")) or nil
end

local function chipDel(i)
	local c = Chips.list[i]
	if not c then return end
	table.remove(Chips.list, i)
	chipsSave()
end

----------------------------------------------------------------------
-- KNOWN MOVES: built from your Cobalt logs + everything in Character.Moveset
----------------------------------------------------------------------
local ensureCore, A_FOE, A_NIL, A_V
K.warnM1 = {}
do
local function RE(service, remote)
	return { "ReplicatedStorage", "Knit", "Knit", "Services", service, "RE", remote }
end
A_FOE = { t = "foe", p = {} }
A_NIL = { t = "nil" }
function A_V(v) return { t = "v", v = v } end
local function A_MOVE(name) return { t = "mine", p = { "Moveset", name } } end

-- { remote, arguments, release remote, role }
local KNOWN = {
	{ RE("BlockService", "Activated"), { A_FOE }, RE("BlockService", "Deactivated"), "block" },
	{ RE("MovementService", "Dash"), { A_V("Back") }, nil, "dash" },
	{ RE("MovementService", "Dash"), { A_V("Front") }, nil, "dash" },
	{ RE("MovementService", "Dash"), { A_V("Left") }, nil, "dash" },
	{ RE("MovementService", "Dash"), { A_V("Right") }, nil, "dash" },
	{ RE("GojoService", "Ultimate"), {}, nil, "ult" },
	{ RE("GojoService", "RightActivated"), { A_FOE }, nil, "ability" },
	{ RE("GojoService", "Chase"), { A_V(false), A_V("Front"), A_NIL }, nil, "ability" },
}

local function reSvc(name)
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

K.order = {} -- names of the live character's Moveset items, in the order the game lists them
K.orderSet = {}

function ensureCore(m)
	local added = 0
	-- Gojo-only remotes (RightActivated / Chase / Ultimate) are skipped when the Moveset belongs to another character
	local hasSet, gojoSet = false, false
	do
		local ch0 = LP.Character
		local ms0 = ch0 and ch0:FindFirstChild("Moveset")
		if ms0 then
			for _, item in ipairs(ms0:GetChildren()) do
				hasSet = true
				local nm = K.nrm(item.Name)
				for _, g in ipairs(K.CHARS.gojo) do
					if nm == g then gojoSet = true end
				end
			end
		end
	end
	for _, k in ipairs(KNOWN) do
		local gojoOnly = k[1][5] == "GojoService"
		if not (gojoOnly and hasSet and not gojoSet) and resolvePath(k[1]) then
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
		elseif not K.warnM1[m1] then
			K.warnM1[m1] = true
			log("M1 service '" .. m1 .. "' not found - set the right name in the Test tab")
		end
	end

	local ch = LP.Character
	local ms = ch and ch:FindFirstChild("Moveset")
	if ms then
		local order = {}
		for _, item in ipairs(ms:GetChildren()) do
			order[#order + 1] = K.nrm(item.Name)
			local sname = (item.Name:gsub("[^%w]", "")) .. "Service"
			local re = reSvc(sname)
			if re and re:FindFirstChild("Activated") then
				local _, isNew = addDef(m, RE(sname, "Activated"), { A_MOVE(item.Name), A_NIL }, nil, "ability")
				for v in cfg.variantRemote:gmatch("[^,%s]+") do
					if v ~= "Activated" and v ~= "Deactivated" and re:FindFirstChild(v) then
						local vargs = (v == "RightActivated") and { A_FOE } or { A_MOVE(item.Name), A_NIL }
						local _, vNew = addDef(m, RE(sname, v), vargs, nil, "ability")
						if vNew then added = added + 1 end
					end
				end
				if isNew then added = added + 1 end
			end
		end
		if #order > 0 then
			K.order = order
			K.orderSet = {}
			for _, n in ipairs(order) do K.orderSet[n] = true end
		end
	end
	if added > 0 then log(string.format("Moves ready: +%d (M1, block, dashes, Moveset abilities)", added)) end
	return added
end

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

local function findDash(m, dir)
	for act in pairs(m.rem) do
		if roleOf(m, act) == "dash" and act:find("(" .. dir .. ")", 1, true) then return act end
	end
	return nil
end

----------------------------------------------------------------------
-- move index: name -> actions, ability slots, variants
----------------------------------------------------------------------
K.idx = setmetatable({}, { __mode = "k" })
K.slotc = setmetatable({}, { __mode = "k" })

local function baseOf(list) -- the plain "Activated" form of a move
	local best
	for _, a in ipairs(list) do
		if not a:find("+", 1, true) then
			if a:find("%.Activated") then return a end
			best = best or a
		end
	end
	return best or list[1]
end

function K.index(m, now)
	local c = K.idx[m]
	if c and now - c.t < 2.5 then return c end
	local by = {}
	for act in pairs(m.rem) do
		local r = roleOf(m, act)
		if r == "ability" or r == "ult" then
			local nm = K.nameOf(act)
			local l = by[nm]
			if not l then l = {} by[nm] = l end
			l[#l + 1] = act
		end
	end
	c = { t = now, by = by }
	K.idx[m] = c
	return c
end

-- find one of MY moves by (normalized) name
function K.find(m, norm, now)
	local idx = K.index(m, now or os.clock())
	local l = idx.by[norm]
	if l then return baseOf(l) end
	if #norm >= 4 then
		for nm, list in pairs(idx.by) do
			if #nm >= 4 and (nm:find(norm, 1, true) or norm:find(nm, 1, true)) then return baseOf(list) end
		end
	end
	return nil
end

-- ability slot 1..4 -> action.  Known characters use their real order, otherwise the Moveset order,
-- and the slot names in Test tab (or Fight tab) override everything.
function K.slotMap(m, now)
	local c = K.slotc[m]
	if c and now - c.t < 2.5 then return c.map, c.char end
	local idx = K.index(m, now)
	local map, charKey = {}, nil
	local bestN = 1
	for key, list in pairs(K.CHARS) do
		local n = 0
		for _, nm in ipairs(list) do
			if idx.by[nm] then n = n + 1 end
		end
		if n > bestN then charKey, bestN = key, n end
	end
	local used = {}
	if charKey then
		for i, nm in ipairs(K.CHARS[charKey]) do
			if idx.by[nm] then
				map[i] = baseOf(idx.by[nm])
				used[map[i]] = true
			end
		end
	end
	local free = {}
	for _, nm in ipairs(K.order) do
		local l = idx.by[nm]
		local a = l and baseOf(l)
		if a and not used[a] then
			free[#free + 1] = a
			used[a] = true
		end
	end
	local fi = 1
	for i = 1, 4 do
		if not map[i] and free[fi] then
			map[i] = free[fi]
			fi = fi + 1
		end
	end
	for i, nm in ipairs({ cfg.slot1, cfg.slot2, cfg.slot3, cfg.slot4 }) do
		if nm ~= "" then
			local a = K.find(m, K.nrm(nm), now)
			if a then map[i] = a end
		end
	end
	K.slotc[m] = { t = now, map = map, char = charKey }
	return map, charKey
end

function K.charOf(m, now)
	local _, key = K.slotMap(m, now or os.clock())
	return key
end

-- all other forms of the same move (R variants, RightActivated ...)
function K.variants(m, act, now)
	local idx = K.index(m, now or os.clock())
	local nm = K.nameOf(act)
	local out = {}
	if not (K.orderSet[nm] or K.DB[nm]) then return out end -- only real Moveset moves have "forms"
	for _, a in ipairs(idx.by[nm] or {}) do
		if a ~= act and roleOf(m, a) == "ability" then out[#out + 1] = a end
	end
	return out
end

function K.dbOf(act) return K.DB[K.nameOf(act)] end
function K.thru(act)
	local d = K.dbOf(act)
	return d and d.thru or false
end

local function slotAct(m, n)
	return (K.slotMap(m, os.clock()))[n or 4]
end

----------------------------------------------------------------------
-- BOT v6
----------------------------------------------------------------------
function MS.sessCount(m, kind, key)
	local s = MS.sess[m]
	return s and s[kind .. "|" .. key] or 0
end
MS.cdx = {} -- session-only cooldown stretch per move (a move that "did nothing" is not thrown again instantly)

local bot = {
	on = false, pending = {}, held = {}, info = {}, lastFire = {}, intent = "-", intentAt = 0,
	nextAct = nil, nextAt = 0, depth = 0, nextDecideAt = 0, fired = 0, lastAct = "-", lastActT = 0,
	prevKeys = nil, prevMyHp = 1, status = "off", st = nil, view = nil, lastKeys = nil, lastErr = "",
	target = nil, retargetAt = 0, mind = nil, mindName = "-", mindNote = nil, mindAt = -99,
	touchN = 0, failMsg = "", testing = false, lastP = nil, hits = 0, resp = {}, okCount = 0,
	blockUntil = 0, coreAt = -99, script = nil, def = nil, defDone = nil, hurt = {},
	strafe = 1, strafeAt = 0, mode = "neutral", stratAt = 0, range = 4, rangeAt = 0,
	lastHitT = -99, hitSeen = -99, jumpAt = 0, antic = nil, punishUntil = 0, pred = "-", E = nil,
	-- v6
	blk = nil, blkLockUntil = 0, blkHits = 0, counterUntil = 0, counterDone = true,
	m1n = 0, m1hits = 0, lastM1 = -99, m1fin = false,
	cancel = nil, cancelAt = 0, dirty = false, why = "-", cl = nil, comboName = "-",
}
local releaseAll, pressAction, resolveBotMind, botStep, doJump, resolveTok, ensureCombos, hitProb, release
local ready, pickVariant, endScript, startScript
;(function() -- bot internals live in their own function (Lua allows only 200 locals per function)
local PRIOR = {
	m1 = { 0.85, 0.85, 0.45, 0.08, 0.02, 0, 0, 0 },
	ability = { 0.5, 0.6, 0.6, 0.5, 0.4, 0.3, 0.15, 0.05 },
}
PRIOR.ult = PRIOR.ability
local AS = setmetatable({}, { __mode = "k" }) -- [def] = {ok, fail}: did this remote ever do anything?

local function priorTable(m, act)
	local d = K.dbOf(act)
	if d and K.PRI[d.r] then return K.PRI[d.r] end
	return PRIOR[roleOf(m, act)] or PRIOR.ability
end

-- learned (and prior) chance that `act` connects when thrown at distance d.
-- misses seen this session count too, even though they are not saved yet
function hitProb(m, act, d)
	local b = K.binOf(d)
	local p0 = priorTable(m, act)[b] or 0.3
	local s = m.reach[act]
	local c = s and s["b" .. b]
	local h, n = 0, 0
	if c then h, n = c.h, c.n end
	n = n + MS.sessCount(m, "reach", act .. "|b" .. b)
	if n == 0 then return p0 end
	return (h + 2 * p0) / (n + 2)
end

-- distance where this move connects most often (and that chance)
local function bestRange(m, act)
	local best, bp = 4, -1
	local E = K.EDGES
	for b = 1, #E + 1 do
		local lo, hi = E[b - 1] or 0, E[b] or 36
		local c = (lo + hi) / 2
		local p = hitProb(m, act, c)
		if p >= bp - 0.03 then
			if p > bp then bp = p end
			best = c
		end
	end
	return best, bp
end

-- what the AI knows about one move: close range?  goes through block?  other forms?  combos?
function K.profile(m, act, now)
	local best, p = bestRange(m, act)
	local d = K.dbOf(act)
	local vs = K.variants(m, act, now or os.clock())
	local closeVar
	for _, v in ipairs(vs) do
		local vb = bestRange(m, v)
		if vb <= 6 and best > 7 then closeVar = v end
	end
	return { best = best, p = p, close = best <= 6, thru = d and d.thru or false, vars = vs, closeVar = closeVar }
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

-- let go of an action (end of a hold)
function release(act)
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
	bot.blk = nil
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
	if not mh or os.clock() - bot.jumpAt < 0.45 then return false end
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
	if okAll and roleOf(m, act) == "block" then bot.blockUntil = os.clock() + math.min(hold, 0.6) end
	task.delay(clamp(hold, 0.03, 5), function()
		if bot.held[act] == token then
			release(act)
			bot.held[act] = nil
		end
	end)
	return okAll, why
end

function ready(m, act, now)
	if act == "JUMP" then return now - bot.jumpAt > 0.7 end
	if bot.held[act] then return false end
	local d = m.rem[act]
	if d then
		if (blocked[d] or 0) > now then return false end
		local s = AS[d]
		if s and s.fail >= 4 and s.ok == 0 then return false end
		if d.mod and not (ready(m, d.base, now) and ready(m, d.mod, now)) then return false end
	end
	local cd = cdOf(m, act) * (MS.cdx[act] or 1)
	if cfg.fastCombos and roleOf(m, act) == "m1" then cd = cd * 0.88 end
	return now - (bot.lastFire[act] or -99) >= cd * 0.95
end

-- weights learned per situation. Good news is saved at once; bad news only stays for the session
-- (and is saved once the same mistake happened MISTAKE_SAVE times)
local function scaleMult(m, key, act, factor)
	if not key then return end
	if factor >= 1 then
		local t = m.mult[key]
		if not t then t = {} m.mult[key] = t end
		t[act] = clamp((t[act] or 1) * factor, 0.2, 5)
		bot.dirty = true
	else
		local k = key .. "|" .. act
		MS.neg[k] = clamp((MS.neg[k] or 1) * factor, 0.3, 1)
		local _, commit = MS.add(m, "mult", k)
		if commit then
			local t = m.mult[key]
			if not t then t = {} m.mult[key] = t end
			t[act] = clamp((t[act] or 1) * 0.6, 0.2, 5)
			bot.dirty = true
		end
	end
end

local function scaleKeys(m, c, f, b, act, factor)
	scaleMult(m, c, act, factor)
	scaleMult(m, f, act, factor)
	if b ~= c then scaleMult(m, b, act, factor) end
end

-- did the follow-up B land after A landed?
local function fuScore(m, a, b)
	local t = m.fu[a]
	local e = t and t[b]
	if not e then return 0.5 end
	local n = e.n + MS.sessCount(m, "fu", a .. ">" .. b)
	return (e.hit + 1) / (n + 2)
end

-- the gap between two combo steps: sped up when the second one keeps landing, slowed when it doesn't come out
local function gapMul(m, pair)
	return clamp((m.gapAdj[pair] or 1) * (MS.gapS[pair] or 1), 0.55, 1.6)
end
local function tuneGap(m, pair, ok)
	if ok then
		m.gapAdj[pair] = clamp((m.gapAdj[pair] or 1) * 0.97, 0.6, 1.5)
		MS.gapS[pair] = clamp((MS.gapS[pair] or 1) * 0.97, 1, 1.6)
		bot.dirty = true
	else
		MS.gapS[pair] = clamp((MS.gapS[pair] or 1) * 1.1, 1, 1.6)
		local _, commit = MS.add(m, "gap", pair)
		if commit then
			m.gapAdj[pair] = clamp((m.gapAdj[pair] or 1) * 1.15, 0.6, 1.5)
			bot.dirty = true
		end
	end
end

-- 0.7 s after a move: did it connect?  -> reach table, damage value, follow-ups, state weights
local function learn(p, st)
	local m = p.m
	local gain, loss = p.en - st.enHp, p.my - st.myHp
	local landed = p.hit or gain > 0.003
	p.landed = landed
	if not cfg.learn then return end
	local role = p.role
	if role == "m1" or role == "ability" or role == "ult" then
		local s = m.reach[p.act]
		if not s then s = {} m.reach[p.act] = s end
		local bk = "b" .. K.binOf(p.dist)
		local c = s[bk]
		if not c then c = { n = 0, h = 0 } s[bk] = c end
		if landed then
			c.n, c.h = c.n + 1, c.h + 1
			local d = m.dmg[p.act]
			if not d then d = { n = 0, s = 0 } m.dmg[p.act] = d end
			d.n, d.s = d.n + 1, d.s + math.max(gain, 0)
			bot.dirty = true
		elseif not p.eBlk and not p.eStun then -- a miss: session only, saved after MISTAKE_SAVE of them
			local _, commit = MS.add(m, "reach", p.act .. "|" .. bk)
			if commit then
				c.n = c.n + MISTAKE_SAVE
				bot.dirty = true
			end
		end
	end
	if p.prev and p.prev.landed then
		local t = m.fu[p.prev.act]
		if not t then t = {} m.fu[p.prev.act] = t end
		local e = t[p.act]
		if not e then e = { n = 0, hit = 0 } t[p.act] = e end
		local pair = p.prev.act .. ">" .. p.act
		if landed then
			e.n, e.hit = e.n + 1, e.hit + 1
			bot.dirty = true
			if p.fromScript then tuneGap(m, pair, true) end
		else
			local _, commit = MS.add(m, "fu", pair)
			if commit then e.n = e.n + MISTAKE_SAVE bot.dirty = true end
		end
	end
	local r = clamp((gain - loss) * 12, -1, 1)
	if p.atk and loss <= 0.01 then
		r = math.max(r, (role == "block" or role == "dash") and 0.3 or 0.12)
	end
	scaleKeys(m, p.c, p.f, p.b, p.act, 1 + (cfg.learnRate / 100) * r)
end

local function learnCombo(p, st)
	local c = p.m.cmb[p.key]
	if not c then return end
	local dmg, loss = p.en - st.enHp, p.my - st.myHp
	if dmg > 0.015 then
		c.n = c.n + 1
		c.r = c.r + clamp(0.1 + dmg * 12 - 0.5 * math.max(loss, 0) * 12, 0, 1)
		bot.dirty = true
	else
		local _, commit = MS.add(p.m, "cmb", p.key)
		if commit then c.n = c.n + MISTAKE_SAVE bot.dirty = true end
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
		MS.cdx[act] = nil
		bot.okCount = bot.okCount + 1
		if s then s.ok = s.ok + 1 end
		if r.pair then tuneGap(m, r.pair, true) end
	else
		-- it did nothing: wait longer before the next try (session only); saved after MISTAKE_SAVE failures
		MS.cdx[act] = clamp((MS.cdx[act] or 1) * 1.5, 1, 4)
		local _, commit = MS.add(m, "cd", act)
		if commit then
			m.cdl[act] = clamp((m.cdl[act] or cdOf(m, act)) * 1.6 + 0.3, 0.3, 12)
			bot.dirty = true
		end
		if s then s.fail = s.fail + 1 end
		if r.pair then tuneGap(m, r.pair, false) end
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

-- which FORM of a move to throw now: the one that connects best from here (close forms up close ...)
function pickVariant(m, act, view, now)
	local vs = K.variants(m, act, now)
	if #vs == 0 then return act end
	local pd = view.pdist or view.dist
	local best, bp = nil, -1
	if ready(m, act, now) then best, bp = act, hitProb(m, act, pd) end
	for _, v in ipairs(vs) do
		if ready(m, v, now) then
			local p = hitProb(m, v, pd)
			if not best or p > bp + 0.03 or (bp - p < 0.05 and math.random() < 0.15) then best, bp = v, p end
		end
	end
	return best or act
end

----------------------------------------------------------------------
-- combos: tokens -> real moves, library + chips + your recorded strings, step runner
----------------------------------------------------------------------
local function rAct(m) -- the "special R" press: a recorded R / Special remote, else the R key
	for act, d in pairs(m.rem) do
		if roleOf(m, act) == "ability" and not d.mod then
			local l = act:lower()
			if l:find("rightactivated", 1, true) or l:find("special", 1, true) then return act end
		end
	end
	if m.actions["R"] then return "R" end
	return nil
end

function resolveTok(m, tok, prev, now)
	now = now or os.clock()
	if tok == "JUMP" or tok == "LAND" then return tok end
	if tok == "$M1" or tok == "$M1A" then
		if tok == "$M1A" or prev == "JUMP" then -- an M1 after a jump is the air M1
			for act in pairs(m.rem) do
				if roleOf(m, act) == "m1" and act:find("(true)", 1, true) then return act end
			end
		end
		return findRole(m, "m1", "(false)")
	end
	if tok == "$SIDE" then
		local l, r = findDash(m, "Left"), findDash(m, "Right")
		if l and r then return (math.random() < 0.5) and l or r end
		return l or r
	end
	if tok == "$DASHF" then return findDash(m, "Front") end
	if tok == "$BACK" then return findDash(m, "Back") end
	if tok == "$DASHL" then return findDash(m, "Left") end
	if tok == "$DASHR" then return findDash(m, "Right") end
	if tok == "$BLOCK" then return findRole(m, "block") end
	if tok == "$ULT" then return findRole(m, "ult") end
	if tok == "$R" then return rAct(m) end
	local rn = tok:match("^%$R(%d)$")
	if rn then
		local base = (K.slotMap(m, now))[tonumber(rn)]
		local r = rAct(m)
		if base and r then
			local key = r .. "+" .. base
			if not m.rem[key] then
				m.rem[key] = { mod = r, base = base, gap = 0.12, mh = 0.5, role = "ability" }
				getAct(m, key)
			end
			return key
		end
		return base
	end
	local sn = tok:match("^%$(%d)$")
	if sn then return (K.slotMap(m, now))[tonumber(sn)] end
	local c1 = tok:sub(1, 1)
	if c1 == "@" then return K.find(m, tok:sub(2), now) end
	if c1 == "W" and tonumber(tok:sub(2)) then return "W" end
	if m.rem[tok] or m.actions[tok] then return tok end
	return nil
end

-- resolved steps of a combo (cached for a second so the weight builder stays cheap)
local RC = setmetatable({}, { __mode = "k" })
local function resolved(m, c, now)
	local r = RC[c]
	if r and now - r.t < 1.0 then return r end
	local acts, prev, missing, first = {}, nil, 0, nil
	for i, tok in ipairs(c.steps) do
		local a = resolveTok(m, tok, prev, now)
		acts[i] = a or false
		if not a then missing = missing + 1
		elseif not first and a ~= "W" and a ~= "LAND" then first = a end
		prev = tok
	end
	r = { t = now, acts = acts, missing = missing, first = first }
	RC[c] = r
	return r
end
K.resolved = resolved

local function ensureChips(m, name)
	local have = {}
	if cfg.chips then
		for _, chip in ipairs(Chips.list) do
			if chip.on and (chip.char == "*" or chip.char == name) then
				local key = "chip:" .. chip.id
				have[key] = true
				local c = m.cmb[key]
				if not c then
					m.cmb[key] = { steps = chip.steps, n = 0, r = 0, p0 = 0.9, chip = true }
				else
					c.steps, c.chip, c.p0 = chip.steps, true, 0.9
				end
			end
		end
	end
	for k, c in pairs(m.cmb) do
		if c.chip and not have[k] then m.cmb[k] = nil end
	end
end

local parsedSrc = {}
function ensureCombos(m)
	if not findRole(m, "m1") then return end
	local now = os.clock()
	local who = K.charOf(m, now)
	local keep = {}
	for _, r in ipairs(K.SRC) do
		if r[1] == nil or r[1] == who then
			local key = "lib:" .. r[2]
			keep[key] = true
			local steps = parsedSrc[r[2]]
			if not steps then
				steps = K.parse(r[3])
				parsedSrc[r[2]] = steps
			end
			local c = m.cmb[key]
			if not c then
				m.cmb[key] = { steps = steps, n = 0, r = 0, p0 = r[4], lib = true }
			else
				c.steps, c.p0, c.lib = steps, r[4], true
			end
		end
	end
	-- every ability is a starter, a finisher and a link for the others
	local slots = K.slotMap(m, now)
	local function put(key, steps, p0)
		keep[key] = true
		local c = m.cmb[key]
		if not c then
			m.cmb[key] = { steps = steps, n = 0, r = 0, p0 = p0, abil = true }
		else
			c.steps, c.abil = steps, true
		end
	end
	for i = 1, 4 do
		if slots[i] then
			local t = "$" .. i
			put("abil:M1x2>" .. t, { "$M1", "$M1", t }, 0.5)
			put("abil:" .. t .. ">M1x3", { t, "$M1", "$M1", "$M1" }, 0.5)
			put("abil:M1x4>" .. t, { "$M1", "$M1", "$M1", "$M1", t }, 0.5)
			for j = 1, 4 do
				if j ~= i and slots[j] then
					put("abil:M1x3>" .. t .. ">$" .. j, { "$M1", "$M1", "$M1", t, "$" .. j }, 0.4)
				end
			end
		end
	end
	for k, c in pairs(m.cmb) do
		if not (c.rec or c.chip or ((c.lib or c.abil) and keep[k])) then m.cmb[k] = nil end
	end
	ensureChips(m, bot.mindName)
end

-- seconds between two combo steps: YOUR timing when the combo was recorded, learned otherwise, a bit faster
local function gapFor(m, c, i, a, b)
	local base
	if c.gaps and c.gaps[i] then
		base = c.gaps[i]
	else
		local tr = m.trans[a]
		local e = tr and tr[b]
		if e and e.n >= 3 then
			base = clamp(e.gap / e.n, 0.12, 0.9)
		else
			local ra, rb = roleOf(m, a), roleOf(m, b)
			if a == "JUMP" then base = 0.3
			elseif b == "JUMP" then base = 0.28
			elseif ra == "m1" and rb == "m1" then base = 0.27
			elseif ra == "m1" then base = 0.31
			elseif ra == "dash" then base = 0.22
			elseif rb == "m1" then base = 0.3
			else base = 0.36 end
		end
	end
	if cfg.fastCombos then base = base * 0.9 end
	return clamp(base * gapMul(m, tostring(a) .. ">" .. tostring(b)), 0.1, 1.0)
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
		if r <= 0 then pick, gap = e[1], e[3] break end
	end
	if not pick then bot.depth = 0 return end
	bot.nextAct = pick
	bot.nextAt = now + jitter(gap * (cfg.fastCombos and 0.9 or 1))
	bot.depth = bot.depth + 1
end

local function fire(m, act, st, coarse, fine, base, now, pair)
	if not ready(m, act, now) then
		bot.nextAct, bot.depth = nil, 0
		return false
	end
	local ok = pressAction(m, act, jitter(holdOf(m, act)))
	if not ok then
		bot.nextAct, bot.depth = nil, 0
		return false
	end
	local d = m.rem[act]
	bot.lastFire[act] = now
	if d and d.base then bot.lastFire[d.base] = now end
	bot.lastAct, bot.lastActT = act, now
	bot.fired = bot.fired + 1
	local role = roleOf(m, act)
	if role == "m1" then
		if now - bot.lastM1 < 0.7 then
			bot.m1n = bot.m1n + 1
		else
			bot.m1n, bot.m1hits, bot.m1fin = 1, 0, false
		end
		bot.lastM1 = now
	elseif role == "ability" or role == "ult" then
		bot.m1n = 0
	end
	local p = {
		m = m, act = act, c = coarse, f = fine, b = base, t = now, my = st.myHp, en = st.enHp,
		atk = (st.es == "atk"), hit = false, role = role, dist = st.pdist or st.dist, eBlk = st.eBlk,
		eStun = st.eStun, fromScript = (bot.script ~= nil),
	}
	local prev = bot.lastP
	if prev and prev.act ~= act and now - prev.t <= 0.9 then p.prev = prev end
	bot.lastP = p
	bot.pending[#bot.pending + 1] = p
	if role == "ability" or role == "ult" or role == "dash" then
		local ch = LP.Character
		local mh = ch and ch:FindFirstChildOfClass("Humanoid")
		local rt = ch and ch:FindFirstChild("HumanoidRootPart")
		local v = rt and rt.AssemblyLinearVelocity
		bot.resp[#bot.resp + 1] = {
			act = act, m = m, t = now, base = playingIds(mh), seen = false, p = p, role = role, pair = pair,
			sp0 = v and Vector3.new(v.X, 0, v.Z).Magnitude or 0,
		}
	end
	if not bot.script then scheduleNext(m, act, now) end
	return true
end

-- my last move just LANDED: line up the follow-up right away
local function pickFollowUp(m, act, now)
	if bot.nextAct or bot.depth >= 6 then return end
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
		add(a, e.n * (0.4 + 1.6 * fuScore(m, act, a)) * 1.5, e.gap / e.n * 0.9)
	end
	for a, e in pairs(m.fu[act] or {}) do
		if not (m.trans[act] and m.trans[act][a]) then
			add(a, 2 * (e.hit + 1) / (e.n + 2), 0.3)
		end
	end
	for a in pairs(m.actions) do
		local r = roleOf(m, a)
		if r == "m1" then
			add(a, (r0 == "m1") and 1.6 or 1.4, 0.3)
		elseif r == "ability" and a ~= act then
			add(a, 0.9 + ex, 0.27)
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

function endScript(S, now)
	bot.script = nil
	bot.pending[#bot.pending + 1] = { kind = "cmb", m = S.m, key = S.key, t = now, my = S.my0, en = S.en0 }
end

function startScript(m, key, view, now, i0)
	local c = m.cmb[key]
	if not c or #c.steps == 0 then return false end
	bot.script = {
		key = key, c = c, m = m, i = i0 or 1, at = now, t0 = now, hits = 0, en0 = view.enHp, my0 = view.myHp,
		fails = 0, skipped = 0,
	}
	bot.nextAct = nil
	local label = (key:gsub("^%a+:", ""))
	if c.chip then
		local id = key:sub(6)
		for _, ch in ipairs(Chips.list) do
			if ch.id == id then label = "Chip: " .. ch.name break end
		end
	elseif c.rec then
		local parts = {}
		for i, a in ipairs(c.steps) do
			if i > 8 then parts[#parts + 1] = "..." break end
			local r = (type(a) == "string" and a:sub(1, 1) ~= "$") and roleOf(m, a) or nil
			if a == "JUMP" then parts[#parts + 1] = "jump"
			elseif r == "m1" then parts[#parts + 1] = "M1"
			elseif r == "dash" then parts[#parts + 1] = "dash " .. (a:match("%((%a+)%)") or "")
			elseif type(a) == "string" then parts[#parts + 1] = (a:match("^([^%.%(+]+)") or a) end
		end
		label = "Your combo: " .. table.concat(parts, " > ")
	end
	bot.comboName = label
	return true
end

local function grounded()
	local ch = LP.Character
	local h = ch and ch:FindFirstChildOfClass("Humanoid")
	if not h then return true end
	return h.FloorMaterial ~= Enum.Material.Air
end

-- runs one step of the active combo; returns true while the combo owns this tick
local function stepScript(m, view, now)
	local S = bot.script
	if not S then return false end
	if now < S.at then return true end
	local steps = S.c.steps
	local tok = steps[S.i]
	if not tok then endScript(S, now) return false end
	local pd = view.pdist or view.dist
	local maxd = (S.hits > 0) and 15 or 10
	if (ME.stunned and now - ME.stunSince < 3) or pd > maxd
		or (S.i > 2 and bot.hitSeen > now - 30 and S.hits == 0 and now - S.t0 > 0.75 and not S.c.chip) then
		endScript(S, now)
		return false
	end
	if tok == "LAND" then -- "when landing: M1"
		S.landT = S.landT or now
		if grounded() or now - S.landT > 1.1 then
			S.i, S.landT = S.i + 1, nil
		end
		S.at = now + 0.03
		return true
	end
	local wt = tok:sub(1, 1) == "W" and tonumber(tok:sub(2))
	if wt then
		S.i = S.i + 1
		S.at = now + wt
		return true
	end
	local idx = S.i
	local act, used = resolveTok(m, tok, steps[idx - 1], now), 1
	if tok == "$R" and act then -- "special R" then an ability = the R form of that ability
		local nxt = steps[idx + 1]
		local na = nxt and resolveTok(m, nxt, tok, now)
		if na and na ~= "JUMP" and roleOf(m, na) == "ability" then
			local key = act .. "+" .. na
			if not m.rem[key] then
				m.rem[key] = { mod = act, base = na, gap = 0.12, mh = 0.5, role = "ability" }
				getAct(m, key)
			end
			act, used = key, 2
		end
	end
	local soft = S.c.chip or S.c.rec -- chips / your recorded strings: skip a step that isn't possible instead of quitting
	if not act then
		if soft then
			S.skipped = S.skipped + 1
			S.i = S.i + used
			S.at = now
			if S.skipped == 1 then log("Combo step not available: " .. K.tokText(tok)) end
			return true
		end
		endScript(S, now)
		return false
	end
	local ok
	if act == "JUMP" then
		ok = doJump()
	else
		if S.c.lib or S.c.abil then act = pickVariant(m, act, view, now) end
		local role = roleOf(m, act)
		local thr = soft and 0.04 or 0.08
		if (role == "m1" or role == "ability") and idx > 1 and not cfg.train and hitProb(m, act, pd) < thr then
			if soft then
				S.i = S.i + used
				S.at = now
				return true
			end
			endScript(S, now)
			return false
		end
		local c, f, b = makeKeys(view, view.es, view.anim)
		ok = fire(m, act, view, c, f, b, now, S.lastAct and (S.lastAct .. ">" .. act) or nil)
	end
	if not ok then
		S.fails = S.fails + 1
		if roleOf(m, act) == "m1" and S.fails <= 4 then -- the swing is almost off cooldown
			S.at = now + 0.04
			return true
		end
		if soft then
			S.i, S.fails, S.at = S.i + used, 0, now
			return true
		end
		endScript(S, now)
		return false
	end
	S.fails = 0
	S.lastAct = act
	S.i = idx + used
	local nxt = steps[S.i]
	S.nextTok = nxt
	if nxt then
		if nxt == "LAND" or (nxt:sub(1, 1) == "W" and tonumber(nxt:sub(2))) then
			S.at = now + 0.05
		else
			local na = resolveTok(m, nxt, tok, now)
			S.at = now + jitter(gapFor(m, S.c, idx + used - 1, act, na or nxt))
		end
	else
		S.at = now + 0.1
	end
	return true
end

----------------------------------------------------------------------
-- defence: block / back dash / side dash / jump / trade, learned per enemy move
-- + PERFECT BLOCK (hold until the enemy is done, let go, hit back) + EVADE-BAR stun cancel
----------------------------------------------------------------------
local DEF_PRIOR = { block = 0.65, dashBack = 0.5, dashLeft = 0.55, dashRight = 0.55, jump = 0.3, trade = 0.3 }

local function defOptions(m, now)
	local out = {}
	local ba = findRole(m, "block")
	if ba and ready(m, ba, now) and now >= bot.blkLockUntil then out[#out + 1] = { "block", ba } end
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

-- tries / successes of one defence vs one enemy move (failures seen this session count as tries)
local function defStat(m, anim, opt)
	local t = m.def[anim]
	local c = t and t[opt]
	local n, ok = c and c.n or 0, c and c.ok or 0
	return n + MS.sessCount(m, "def", anim .. "|" .. opt), ok
end

-- UCB over the options, per enemy animation.  Short strikes are easy to block, long wind-ups easy to dash out of.
local function pickDefense(m, anim, opts, o)
	local N = 0
	for _, op in ipairs(opts) do
		local n = defStat(m, anim, op[1])
		N = N + n
	end
	local dur = o and (o.dur or o.len) or 0.6
	local best, bs
	for _, op in ipairs(opts) do
		local n, ok = defStat(m, anim, op[1])
		local pr = DEF_PRIOR[op[1]] or 0.4
		if dur >= 1.0 then
			if op[1]:sub(1, 4) == "dash" then pr = pr + 0.15 elseif op[1] == "block" then pr = pr - 0.1 end
		elseif dur <= 0.6 and op[1] == "block" then
			pr = pr + 0.1
		end
		local mean = (ok + 2 * pr) / (n + 2)
		local s = mean + 0.45 * math.sqrt(math.log(N + 2) / (n + 1)) + math.random() * 0.05
		if not bs or s > bs then best, bs = op, s end
	end
	return best
end

-- ---- block session: press once, keep it up while the enemy keeps attacking, release, counter ----
local function startBlock(m, now, why)
	if bot.blk or now < bot.blkLockUntil then return false end
	local act = findRole(m, "block")
	if not act or not ready(m, act, now) then return false end
	if not pressAction(m, act, 5) then return false end
	bot.lastFire[act] = now
	bot.blk = { act = act, t0 = now, last = now, why = why, hp0 = bot.view and bot.view.myHp or 1 }
	bot.blockUntil = now + 0.3
	bot.nextAct, bot.depth = nil, 0
	if bot.script then endScript(bot.script, now) end
	return true
end

local function endBlock(now, counter)
	local B = bot.blk
	if not B then return end
	bot.blk = nil
	bot.held[B.act] = nil
	release(B.act)
	bot.blockUntil = 0
	bot.blkLockUntil = now + 0.2
	if counter then
		bot.counterUntil = now + 0.9
		bot.counterDone = false
		bot.punishUntil = math.max(bot.punishUntil, now + 0.9)
	end
end

-- true while the block is being held
local function updateBlock(m, view, E, now)
	local B = bot.blk
	if not B then return false end
	local atk = view.es == "atk"
	local incoming = E and (now - E.fd) < 0.45 and view.dist < 18
	if atk or incoming then B.last = now end
	bot.blockUntil = now + 0.25 -- stand still and face the enemy while guarding
	if view.myHp < B.hp0 - 0.05 and not B.broken then
		B.broken = true -- hit through the guard: don't keep trusting it against this move
		if E and E.anim then MS.add(m, "def", E.anim .. "|block") end
	end
	local quiet = now - B.last
	local chain = E and E.m1 and E.m1n >= 1 and E.m1n < 4 -- an M1 string usually has more hits coming
	local wait = chain and 0.34 or 0.2
	if B.why == "dash" and not atk then wait = 0.5 end -- after a dash-in the M1 comes right after
	local done = (not atk) and (not incoming) and quiet >= wait
	if done or (now - B.t0) > 2.4 or B.broken or view.dist > 22 then
		endBlock(now, done and view.dist < 13 and not B.broken)
		return false
	end
	return true
end

-- pre-blocks: the enemy front-dashes at me, or the read says an attack is coming
local function blockTriggers(m, view, E, now)
	if bot.blk or not cfg.perfectBlock or now < bot.blkLockUntil then return false end
	if bot.script and bot.script.hits > 0 then return false end -- I'm landing a combo: keep going
	if view.eStun then return false end
	local d = view.pdist or view.dist
	if now - E.fd < 0.35 and view.dist <= 16 and d <= 12 then
		if startBlock(m, now, "dash") then bot.why = "block: enemy dashed in" return true end
	end
	if bot.antic and view.dist <= 9 then
		if startBlock(m, now, "read") then bot.why = "block: read their attack" return true end
	end
	return false
end

-- returns true while a defensive action owns this tick
local function defend(m, view, E, foe, now)
	local o = E.o
	if E.anim and o and bot.defDone ~= E.t then
		bot.defDone = E.t
		if not bot.blk then
			local reach = (o.seen >= 2 and o.rch) and (o.rch + 3) or (((o.len or 0.5) > 1) and 18 or 12)
			if (view.pdist or view.dist) <= reach then
				local pick = pickDefense(m, E.anim, defOptions(m, now), o)
				if pick then
					local tHit = o.hitT or clamp((view.alen or 0.5) * 0.35, 0.16, 0.5)
					local lead = (pick[1] == "block") and 0.12 or 0.17
					bot.def = {
						anim = E.anim, t0 = E.t, opt = pick[1], act = pick[2], done = false,
						at = E.t + math.max(cfg.reaction / 2000, tHit - lead), hp0 = view.myHp, en0 = view.enHp,
						dur = clamp(o.dur or 0.7, 0.3, 2),
					}
					if pick[1] ~= "trade" and bot.script then endScript(bot.script, now) end
				end
			end
		end
	end
	local D = bot.def
	if not D then return false end
	if not D.done and now >= D.at then
		D.done = true
		D.firedAt = now
		if D.opt == "block" then
			if startBlock(m, now, "attack") then bot.why = "block (perfect timing)" end
		elseif D.opt == "jump" then
			doJump()
			bot.why = "jump out"
		else
			local c, f, b = makeKeys(view, "atk", view.anim)
			fire(m, D.act, view, c, f, b, now)
			bot.why = D.opt == "trade" and "trade hits" or ("dodge: " .. D.opt)
		end
	end
	if now - D.t0 > D.dur + 0.45 then -- verdict: did I get hit?
		if cfg.learn then
			local ok = view.myHp >= D.hp0 - 0.012
			if D.opt == "trade" and not ok then ok = (D.en0 - view.enHp) > (D.hp0 - view.myHp) + 0.005 end
			local t = m.def[D.anim]
			if not t then t = {} m.def[D.anim] = t end
			local c = t[D.opt]
			if not c then c = { n = 0, ok = 0 } t[D.opt] = c end
			if ok then
				c.n, c.ok = c.n + 1, c.ok + 1
				bot.dirty = true
				bot.punishUntil = now + 0.7 -- dodged / blocked it: counter now
				if D.opt ~= "block" then
					bot.counterUntil, bot.counterDone = now + 0.7, false
				end
			else
				local _, commit = MS.add(m, "def", D.anim .. "|" .. D.opt) -- a mistake: saved only if it keeps happening
				if commit then c.n = c.n + MISTAKE_SAVE bot.dirty = true end
			end
		end
		bot.def = nil
		return false
	end
	return D.opt ~= "trade" and (not D.done or now - D.firedAt < 0.3)
end

-- ---- evade bar: when I'm stunned and the bar is full, dash out of it ----
local CANCEL_PRIOR = { Back = 0.6, Left = 0.55, Right = 0.55, Front = 0.35 }

local function pickCancelDir(m, ctx, view, E, now)
	local punish = E and not E.anim and E.ended and now - E.endT < 0.6 and view.dist < 12
	local best, bs
	for dir, pr in pairs(CANCEL_PRIOR) do
		local act = findDash(m, dir)
		if act and ready(m, act, now) then
			if dir == "Front" and punish then pr = 0.75 end
			local t = m.cancel[ctx]
			local c = t and t[dir]
			local n = (c and c.n or 0) + MS.sessCount(m, "cancel", ctx .. "|" .. dir)
			local s = ((c and c.ok or 0) + 2 * pr) / (n + 2) + math.random() * 0.05
			if not bs or s > bs then best, bs = { dir, act }, s end
		end
	end
	return best
end

-- returns true while the stun owns this tick (don't try to attack while ragdolled)
local function cancelStun(m, view, E, now)
	local C = bot.cancel
	if C and now - C.t > 0.65 then -- verdict on the cancel I did
		bot.cancel = nil
		local ok = ME.stunEnd > C.t and ME.stunEnd - C.t < 0.6 and C.stunAge >= 0.2
		local t = m.cancel[C.ctx]
		if not t then t = {} m.cancel[C.ctx] = t end
		local c = t[C.dir]
		if not c then c = { n = 0, ok = 0 } t[C.dir] = c end
		if ok then
			c.n, c.ok = c.n + 1, c.ok + 1
			ME.cancelOk = ME.cancelOk + 1
			EV.cd = math.max(3, EV.cd * 0.92)
			bot.dirty = true
		else
			local _, commit = MS.add(m, "cancel", C.ctx .. "|" .. C.dir)
			if commit then c.n = c.n + MISTAKE_SAVE bot.dirty = true end
			EV.cd = math.min(20, EV.cd * 1.2)
		end
	end
	if not ME.stunned then return false end
	local age = now - ME.stunSince
	if age > 3 then return false end -- stun detection is stuck: ignore it
	bot.nextAct, bot.depth = nil, 0
	if bot.script then endScript(bot.script, now) end
	if bot.blk then endBlock(now, false) end
	if bot.cancel or not cfg.cancelDash then return true end
	local readyNow = evadeReady(now)
	if not readyNow then bot.why = "stunned - evade bar not full" return true end
	if now < bot.cancelAt or age < 0.1 then return true end
	-- don't burn the cancel on the first hit of a string that is still going on
	local busy = view.es == "atk" and E and E.m1 and E.m1n < 3 and not E.hitDone
	if busy and age < 0.45 then return true end
	local ctx = (E and (E.anim or E.lastA)) or "any"
	local pick = pickCancelDir(m, ctx, view, E, now)
	if not pick then return true end
	local c, f, b = makeKeys(view, view.es, view.anim)
	if fire(m, pick[2], view, c, f, b, now) then
		bot.cancel = { t = now, ctx = ctx, dir = pick[1], stunAge = age }
		EV.last = now
		ME.cancels = ME.cancels + 1
		bot.cancelAt = now + 0.35
		bot.why = "evade cancel: dash " .. pick[1]
		if pick[1] == "Front" then bot.punishUntil = now + 0.8 end
	end
	return true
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
					-- the enemy is guarding: only moves that go through block are worth throwing
					if view.eBlk and not view.eStun then
						if K.thru(act) then w = w * 1.5 elseif role == "m1" then w = w * 0.3 else w = w * 0.45 end
					end
					-- WHEN do you use this move?  (landed uses seen while recording)
					local u = m.use[act]
					if u and u.n >= 3 then
						local fr = (u.d["b" .. K.binOf(pd)] or 0) / u.n
						w = w * (0.75 + 0.9 * math.min(fr * 2, 1) * math.min(cfg.mimic / 2, 1.5))
					end
				end
			elseif role == "block" then
				if not cfg.smartDef then
					w = (d <= 7) and 0.15 or 0
					if bot.antic and d <= 12 then w = w + 3 * bot.antic.p * bot.antic.danger end
					if es == "atk" and d <= 16 then w = 2.5 + 5 * danger end
				end
			elseif role == "dash" then
				if act:find("(Front)", 1, true) then
					w = (d > 12) and 2.4 or ((d > 8) and 1.0 or 0)
				elseif not cfg.smartDef then
					w = (es == "atk" and d <= 7) and (1.0 + 2 * danger) or 0.1
				end
			elseif role ~= "jump" then
				w = 0.4
			end
			put(act, w)
		end
	end
	put("none", 0.7)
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

	local alpha, lsum, lw = 0, 0, {}
	if tbl then
		local tot = tsum(tbl)
		alpha = tot / (tot + 3)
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
		local role = roleOf(m, a)
		if (role == "m1" or role == "ability" or role == "ult") and not cfg.train and hitProb(m, a, pd) < 0.12 then return end
		local f1 = fine and m.mult[fine]
		local f2 = m.mult[coarse]
		w = w * ((f1 and f1[a]) or 1) * ((f2 and f2[a]) or 1)
		if fine then w = w * MS.nm(fine, a) end
		w = w * MS.nm(coarse, a)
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

	-- combos: UCB score x chance the first move connects x situation x who wrote it (chips / you / library)
	bot.cl = nil
	if cfg.combos and not bot.script then
		local N = 0
		for _, c in pairs(m.cmb) do N = N + c.n end
		local mul = (now < bot.punishUntil and 1.8 or 1) * (now - bot.lastHitT < 0.9 and 1.5 or 1)
			* (bot.mode == "defend" and 0.5 or 1) * (es == "atk" and 0.4 or 1) * (1 + 0.5 * agg)
		if view.eStun or view.eAirborne then mul = mul * 1.5 end
		if view.eBlk and not view.eStun then mul = mul * 0.5 end
		if now < bot.counterUntil then mul = mul * 2 end
		if cfg.fastCombos then mul = mul * 1.2 end
		local myBand = K.binOf(pd)
		local cl = {}
		for key, c in pairs(m.cmb) do
			local r = resolved(m, c, now)
			local first = r.first
			local allowed = first and (r.missing == 0 or ((c.chip or c.rec) and r.missing * 2 <= #c.steps))
			if allowed and first ~= "JUMP" and first ~= "R" and ready(m, first, now) then
				local hp, okRange = 1, true
				local fr = roleOf(m, first)
				if fr == "dash" then
					okRange = pd > 6 and pd < 18
				elseif fr == "block" then
					okRange = false
				else
					hp = hitProb(m, first, pd)
					okRange = hp >= 0.25 or cfg.train
				end
				if okRange then
					local allReady = true
					for i = 2, #c.steps do
						local a = r.acts[i]
						if a and a ~= "JUMP" and a ~= "W" and a ~= "LAND" and roleOf(m, a) == "ability" and not ready(m, a, now + 0.6) then
							allReady = false
							break
						end
					end
					if allReady then
						local sf = MS.sessCount(m, "cmb", key)
						local score = (c.r + 2 * (c.p0 or 0.5)) / (c.n + sf + 2) + 0.3 * math.sqrt(math.log(N + 2) / (c.n + 1))
						local mc = 1
						if c.chip then
							mc = cfg.chipBoost
						elseif c.rec then
							mc = 1 + 0.4 * cfg.mimic
							if c.ctx then
								local bd = math.abs((c.ctx.b or myBand) - myBand)
								mc = mc * (bd == 0 and 1.3 or (bd == 1 and 1.1 or 0.7))
								if c.ctx.es == "air" and view.eAirborne then mc = mc * 1.2 end
							end
						end
						cl[#cl + 1] = { "cmb:" .. key, 0.8 * score * hp * mul * mc, first, key }
					end
				end
			end
		end
		local k = math.sqrt(math.max(#cl, 1))
		for _, e in ipairs(cl) do
			e[2] = e[2] / k
			list[#list + 1] = { e[1], e[2] }
			total = total + e[2]
		end
		bot.cl = cl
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

-- pressure / neutral / defend + the distance I want to stand at (close-range moves = stand close)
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
	if cfg.train then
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
	else
		local bv, bR = -1, 5
		for act in pairs(m.actions) do
			local role = roleOf(m, act)
			if (role == "m1" or (role == "ability" and mode ~= "pressure")) and ready(m, act, now + 0.35) then
				local r, p = K.profile(m, act, now).best, 0
				p = hitProb(m, act, r)
				local v = p * (role == "m1" and 1.25 or 1)
				if v > bv then bv, bR = v, r end
			end
		end
		R = bR
	end
	bot.range = R
end

local function applyMove(m, st, now)
	if ME.stunned or os.clock() < bot.blockUntil then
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
	if bot.script and d > 3.2 then -- stay on the enemy while a combo is running
		dir = f
	elseif d > R + tol then
		dir = f + r * bot.strafe * 0.2
	elseif d < R - tol then
		dir = f * -0.8 + r * bot.strafe * 0.5
	else
		dir = r * bot.strafe * ((bot.mode == "pressure") and 0.25 or 0.8) + f * ((d > R) and 0.15 or -0.1)
	end
	if not bot.script and now > bot.intentAt then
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
	local it = bot.script and "-" or bot.intent
	if it == "toward" then dir = f
	elseif it == "away" then dir = -f
	elseif it == "left" then dir = -r
	elseif it == "right" then dir = r
	elseif it == "hold" then dir = Vector3.zero end
	if dir.Magnitude > 1 then dir = dir.Unit end
	st.mh:Move(dir, false)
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
	v.es, v.anim, v.animName, v.dist, v.pdist, v.alen, v.entity = s2.es, s2.anim, s2.animName, s2.dist, s2.pdist, s2.alen, e
	v.eBlk, v.eStun, v.eTo, v.espd = s2.eBlk, s2.eStun, s2.eTo, s2.espd
	return v
end

-- the strongest ready combo from the list built by buildWeights this tick
local function startBestCombo(m, view, now, why)
	local best
	for _, e in ipairs(bot.cl or {}) do
		if not best or e[2] > best[2] then best = e end
	end
	if best and startScript(m, best[4], view, now) then
		stepScript(m, view, now)
		bot.why = why .. " (" .. bot.comboName .. ")"
		return true
	end
	return false
end

-- view = primary target state, or the state of a nearby enemy that is attacking us
local function decide(m, view, now)
	local E, foe = trackOpponent(view, now)
	bot.E = E
	local coarse, fine, base = makeKeys(view, view.es, view.anim)
	bot.lastKeys = { coarse, fine, base }
	evaluatePending(view, now)
	local pd = view.pdist or view.dist

	if view.myHp < bot.prevMyHp - 0.012 then bot.hurt[#bot.hurt + 1] = now end
	-- got hit while doing nothing -> idling in this spot is less attractive (session only until it repeats)
	if bot.prevKeys and cfg.learn and view.myHp < bot.prevMyHp - 0.02 and (now - bot.lastActT) > 0.7 then
		local pk = bot.prevKeys
		scaleKeys(m, pk[1], pk[2], pk[3], "none", 1 - (cfg.learnRate / 100) * 0.5)
	end
	bot.prevMyHp = view.myHp

	-- instant hit confirmation: my last move landed -> reinforce it, speed the combo up, chase a follow-up NOW
	local lp = bot.lastP
	if lp and not lp.hit and now - lp.t < 0.8 and view.enHp < lp.en - 0.003 then
		lp.hit = true
		bot.hits = bot.hits + 1
		bot.hitSeen, bot.lastHitT = now, now
		if lp.role == "m1" then bot.m1hits = bot.m1hits + 1 end
		local S = bot.script
		if S then
			S.hits = S.hits + 1
			local na = S.nextTok and resolveTok(m, S.nextTok, nil, now)
			if na and na ~= "JUMP" and roleOf(m, na) == "ability" and S.at > now + 0.07 then S.at = now + 0.07 end
		end
		if cfg.learn then scaleKeys(lp.m, lp.c, lp.f, lp.b, lp.act, 1 + (cfg.learnRate / 100) * 0.7) end
		if not S then pickFollowUp(m, lp.act, now) end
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

	-- 1) stunned: use the evade bar to dash out
	if cancelStun(m, view, E, now) then return end

	-- 2) guard / dodge: hold the block until their string is over, let go, then hit back
	if cfg.smartDef then
		if bot.blk and updateBlock(m, view, E, now) then return end
		if defend(m, view, E, foe, now) then return end
		if blockTriggers(m, view, E, now) then return end
	end

	-- 3) counter-strike right after a block / dodge
	if now < bot.counterUntil and not bot.counterDone and not bot.script and not bot.blk and view.es ~= "atk" then
		bot.counterDone = true
		buildWeights(m, view, coarse, fine, base, now, view.es)
		if startBestCombo(m, view, now, "counter") then return end
		local a = findRole(m, "m1", "(false)")
		if a and hitProb(m, a, pd) >= 0.2 and fire(m, a, view, coarse, fine, base, now) then
			bot.why = "counter M1"
			return
		end
	end

	if bot.script and stepScript(m, view, now) then return end

	-- continue a follow-up that is already queued
	if bot.nextAct then
		if now >= bot.nextAt then
			local a = bot.nextAct
			bot.nextAct = nil
			fire(m, a, view, coarse, fine, base, now)
		end
		return
	end

	-- M1 string: keep hitting M1 three times, then  M1 > jump > air M1 > (land) M1
	local m1a = findRole(m, "m1", "(false)")
	if m1a and bot.m1n >= 1 and now - bot.lastM1 < 0.55 and not bot.blk and cfg.combos then
		if bot.m1n < 3 then
			local guarded = view.eBlk and not view.eStun
			if (bot.m1n < 2 or bot.m1hits > 0) and not guarded and hitProb(m, m1a, pd) >= 0.25 then
				bot.nextAct = m1a
				bot.nextAt = bot.lastM1 + gapFor(m, {}, 1, m1a, m1a)
				bot.why = "M1 string " .. bot.m1n .. "/3"
				return
			end
		elseif bot.m1n == 3 and not bot.m1fin and bot.m1hits >= 2 then
			bot.m1fin = true
			local key = "lib:M1x3 > Jump > M1 > Land > M1"
			if m.cmb[key] and math.random() < 0.72 and startScript(m, key, view, now, 4) then
				bot.script.at = bot.lastM1 + gapFor(m, m.cmb[key], 3, m1a, "JUMP")
				bot.comboName = "M1x3 > jump > M1 > land M1"
				bot.why = "M1x3 > jump > M1 > land M1"
				return
			end
		end
	end

	if now < bot.nextDecideAt then return end
	bot.nextDecideAt = now + BOT_TICK

	local act
	if cfg.explore > 0 and view.dist <= 16 and math.random() < (cfg.explore / 100) * 0.3 then
		act = randomReady(m, now)
	end
	local list, total = buildWeights(m, view, coarse, fine, base, now, view.es)
	if not act then act = sample(list, total) end
	bot.prevKeys = { coarse, fine, base }
	if act and act ~= "none" then
		bot.depth = 0
		if act:sub(1, 4) == "cmb:" then
			if startScript(m, act:sub(5), view, now) then
				stepScript(m, view, now)
				bot.why = "combo: " .. bot.comboName
			end
		else
			local role = roleOf(m, act)
			if role == "ability" then
				act = pickVariant(m, act, view, now) -- the close form up close, the far form from far
				if cfg.combos and bot.cl and math.random() < 0.65 then -- a good combo that starts with this move?
					local best
					local nm = K.nameOf(act)
					for _, e in ipairs(bot.cl) do
						if K.nameOf(e[3]) == nm and (not best or e[2] > best[2]) then best = e end
					end
					if best and startScript(m, best[4], view, now) then
						stepScript(m, view, now)
						bot.why = "combo for " .. nm .. ": " .. bot.comboName
						return
					end
				end
			end
			local ok = fire(m, act, view, coarse, fine, base, now)
			if ok then
				bot.why = role .. ": " .. act
				if role == "dash" and act:find("(Front)", 1, true) and m1a then -- dash in, then hit
					bot.nextAct, bot.nextAt = m1a, now + 0.18
				end
			end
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
	updateMe(now, me, mh)

	if now - bot.mindAt > 0.5 then
		bot.mindAt = now
		local m, name, note = resolveBotMind()
		if name ~= bot.mindName then
			bot.pending, bot.nextAct, bot.resp, bot.lastP, bot.script = {}, nil, {}, nil, nil
			if note then log("Character: " .. note) end
		end
		bot.mind, bot.mindName, bot.mindNote = m, name, note
		if now - bot.coreAt > 5 then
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
		if bot.blk then
			bot.blk = nil
			releaseAll()
		end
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

	bot.st, bot.view, bot.status = st, view, ME.stunned and "stunned" or "fighting"
	pollResp(me, now)

	if st.flat.Magnitude > 0.5 and not ME.stunned then
		local look = CFrame.new(mr.Position, mr.Position + Vector3.new(st.flat.X, 0, st.flat.Z))
		mr.CFrame = mr.CFrame:Lerp(look, 0.45)
	end
	if cfg.camLock then
		local cam = workspace.CurrentCamera
		if cam then cam.CFrame = CFrame.new(cam.CFrame.Position, st.er.Position) end
	end

	decide(m, view, now)
	applyMove(m, st, now)
end
end)() -- bot

----------------------------------------------------------------------
-- tools: test every core move, auto-fix arguments, hook self-test, run a combo / chip once
----------------------------------------------------------------------
local T = {} -- everything the GUI calls lives here (keeps the main chunk under Lua's 200-locals limit)

function T.addKnown()
	local m, name = resolveBotMind()
	local n = ensureCore(m)
	ensureCombos(m)
	log(string.format("Scanned moves for '%s' (+%d new)", name, n))
end

;(function()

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
	local sn = which:match("^slot(%d)$")
	if sn then return slotAct(m, tonumber(sn)) end
	if which == "jump" then return "JUMP" end
	if which == "side" then
		for act in pairs(m.rem) do
			if roleOf(m, act) == "dash" and (act:find("(Left)", 1, true) or act:find("(Right)", 1, true)) then return act end
		end
	end
	return nil
end
T.coreAct = coreAct

function T.runTest(which)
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
				log("Test: no '" .. which .. "' move found - check the move names in the Test tab")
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

function T.calibrate()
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

function T.hookSelfTest()
	if not (HOOK and HOOK.ok) then log("Hook not installed: " .. hookS.state) return end
	hookS.hit = false
	hookS.probe = Instance.new("RemoteEvent")
	pcall(function() hookS.probe:FireServer("hook-test") end)
	task.wait(0.15)
	if hookS.hit then
		log("Hook self-test: OK - your button taps can be recorded")
	else
		log("Hook self-test: FAILED - recording can't hear remotes on this executor. The AI still plays from its built-in moves (Test tab).")
	end
	hookS.probe = nil
end

-- plays a list of combo tokens once with the AI off (a library combo or a chip) and reports the damage
function T.runSteps(label, steps)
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
			if not tgt then log("Combo test: no target in range - stand near a dummy") return end
			local hp0 = tgt.hum.Health
			local i, prev = 1, nil
			while i <= #steps do
				local tok = steps[i]
				local used = 1
				if tok == "LAND" then
					local t0 = os.clock()
					repeat
						task.wait(0.03)
						local h = LP.Character and LP.Character:FindFirstChildOfClass("Humanoid")
					until (not h) or h.FloorMaterial ~= Enum.Material.Air or os.clock() - t0 > 1.2
					log("  land")
				elseif tok:sub(1, 1) == "W" and tonumber(tok:sub(2)) then
					task.wait(tonumber(tok:sub(2)))
				else
					local act = resolveTok(m, tok, prev, os.clock())
					if tok == "$R" and act then
						local na = steps[i + 1] and resolveTok(m, steps[i + 1], tok, os.clock())
						if na and na ~= "JUMP" and roleOf(m, na) == "ability" then
							local key = act .. "+" .. na
							if not m.rem[key] then
								m.rem[key] = { mod = act, base = na, gap = 0.12, mh = 0.5, role = "ability" }
								getAct(m, key)
							end
							act, used = key, 2
						end
					end
					if not act then
						log(string.format("  step %d '%s': not available - skipped", i, K.tokText(tok)))
					else
						local good, why
						if act == "JUMP" then good = doJump() else good, why = pressAction(m, act, holdOf(m, act)) end
						log(string.format("  %s: %s", act, good and "sent" or tostring(why)))
						task.wait(0.27)
					end
				end
				prev = tok
				i = i + used
			end
			task.wait(0.6)
			log(string.format("%s: enemy lost %.1f HP", label, hp0 - tgt.hum.Health))
		end)
		if not ok then log("Combo error: " .. tostring(err)) end
		bot.testing = false
	end)
end

-- lists every remote inside each Moveset move's RE folder (the extras are the move's variants)
function T.scanVariants()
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

end)()

----------------------------------------------------------------------
-- save / load  (profile = what the AI learned, chips live in their own file)
----------------------------------------------------------------------
local function profilePath(name)
	local clean = tostring(name):gsub("[^%w_%-]", "_")
	return DIR .. "/" .. clean .. ".json"
end
T.profilePath = profilePath

-- JSON can't hold NaN / inf: scrub the brain before writing
local function scrub(t, depth)
	depth = depth or 0
	if depth > 12 then return end
	for k, v in pairs(t) do
		if type(v) == "number" and (v ~= v or v == math.huge or v == -math.huge) then
			t[k] = 0
		elseif type(v) == "table" then
			scrub(v, depth + 1)
		end
	end
end

function T.save(name, quiet)
	if not (writefile and makefolder and isfolder) then
		if not quiet then log("Your executor has no writefile - can't save") end
		return false
	end
	pcall(function() if not isfolder(DIR) then makefolder(DIR) end end)
	local p = profilePath(name)
	pcall(scrub, Brain)
	local ok, err = pcall(function() writefile(p, HttpService:JSONEncode(Brain)) end)
	if ok then
		rec.dirty, bot.dirty = false, false
		if not quiet then log("Saved " .. p) end
	else
		log("Save failed: " .. tostring(err))
	end
	return ok
end

function T.load(name)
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

function T.report()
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
			e[1], m.fights, m.wins, m.losses, countKeys(m.actions), countKeys(m.rem), countKeys(m.cmb), tag))
	end
	add(string.format("Detected now: %s (%s)", myChar.name, myChar.src))
	add(string.format("Record source: %s | remote hook: %s", cfg.source, hookS.state))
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
	local now = os.clock()
	add(string.format("EVADE BAR: %s%s | cancels %d (worked %d)", EV.src,
		EV.val and string.format(" = %d%%", math.floor(EV.val * 100)) or string.format(" (timer %.0fs)", EV.cd),
		ME.cancels, ME.cancelOk))

	add("MY MOVES (slot | range | through block | forms | combos)")
	local slots, who = K.slotMap(m, now)
	local shown = 0
	for i = 1, 4 do
		local act = slots[i]
		if act then
			shown = shown + 1
			local p = bot.mind == m and K.profile(m, act, now) or nil
			local nc = 0
			for _, c in pairs(m.cmb) do
				for _, a in ipairs(K.resolved(m, c, now).acts) do
					if a == act then nc = nc + 1 break end
				end
			end
			local nv = #K.variants(m, act, now)
			local d = K.dbOf(act)
			add(string.format(" %d %s | %s%s | %s | %d form(s)%s | %d combos", i, K.nameOf(act),
				d and d.r or "learned", p and string.format(" (best %.0f studs)", p.best) or "",
				(d and d.thru) and "goes through block" or "blockable", nv,
				(p and p.closeVar) and " (has a close form)" or "", nc))
		end
	end
	if shown == 0 then add(" no ability found yet - Test tab > Re-scan my moves") end
	add("Character kit: " .. tostring(who or "unknown (slots follow the Moveset order)"))

	local nChip, nRec, nLib = 0, 0, 0
	for _, c in pairs(m.cmb) do
		if c.chip then nChip = nChip + 1 elseif c.rec then nRec = nRec + 1 elseif c.lib then nLib = nLib + 1 end
	end
	add(string.format("COMBO BOOK: %d chips | %d of YOURS | %d community | %d total", nChip, nRec, nLib, countKeys(m.cmb)))
	local cs = {}
	for key, c in pairs(m.cmb) do
		if c.n > 0 then cs[#cs + 1] = { (key:gsub("^%a+:", "")), c.r / c.n, c.n } end
	end
	table.sort(cs, function(a, b) return a[2] > b[2] end)
	for i = 1, math.min(5, #cs) do add(string.format(" %s  %.2f (x%d)", cs[i][1]:sub(1, 46), cs[i][2], cs[i][3])) end
	if #cs == 0 then add(" none tried yet") end

	local sess = 0
	for _, v in pairs(MS.sess[m] or {}) do sess = sess + v end
	add(string.format("MISTAKES: %d remembered this session only | %d repeated 7x and saved", sess, countKeys(m.bad)))

	if m.range.n > 0 then add(string.format("Preferred range: %.1f studs", m.range.sum / m.range.n)) end
	add("SKILLS (presses | avg dist | hold | cooldown)")
	for i, e in ipairs(sortedKeys(m.actions, function(s) return s.n end)) do
		if i > 8 then break end
		local s = m.actions[e[1]]
		local dist = s.distN > 0 and string.format("%.1f", s.distSum / s.distN) or "-"
		add(string.format(" %s x%d | %s | %.2fs | %.1fs", e[1], s.n, dist, holdOf(m, e[1]), cdOf(m, e[1])))
	end

	add("REACH (hit rate by distance in studs)")
	local rl = 0
	for act, bins in pairs(m.reach) do
		if rl >= 5 then break end
		local parts = {}
		for b = 1, 8 do
			local c = bins["b" .. b]
			if c and c.n >= 2 then
				parts[#parts + 1] = string.format("%s:%d%%", b <= 7 and ("<=" .. K.EDGES[b]) or ">30", math.floor(c.h / c.n * 100))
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
	return table.concat(L, "\n")
end

----------------------------------------------------------------------
-- settings file, start / stop, main loop, input recording
----------------------------------------------------------------------
local UI = {} -- gui + runtime helpers (one table = one local)

;(function()

local SETFILE = DIR .. "/settings.json"
local PERSIST = {
	"aggr", "reaction", "humanize", "explore", "learnRate", "learn", "target", "fightPlayers", "fightNpcs", "targetMode",
	"acquire", "charName", "playAs", "camLock", "autosave", "profile", "source", "replay", "ignore", "m1Service",
	"variantRemote", "train", "combos", "smartDef", "predict", "slot1", "slot2", "slot3", "slot4", "chips", "chipBoost",
	"mimic", "perfectBlock", "cancelDash", "fastCombos", "evadeName",
}

local saveQueued = false
function UI.saveSettings()
	if saveQueued or not (writefile and makefolder and isfolder) then return end
	saveQueued = true
	task.delay(0.6, function()
		saveQueued = false
		local out = {}
		for _, k in ipairs(PERSIST) do out[k] = cfg[k] end
		pcall(function()
			if not isfolder(DIR) then makefolder(DIR) end
			writefile(SETFILE, HttpService:JSONEncode(out))
		end)
	end)
end

local function loadSettings()
	if not (readfile and isfile and isfile(SETFILE)) then return end
	local ok, d = pcall(function() return HttpService:JSONDecode(readfile(SETFILE)) end)
	if not ok or type(d) ~= "table" then return end
	for _, k in ipairs(PERSIST) do
		if d[k] ~= nil and type(d[k]) == type(cfg[k]) then cfg[k] = d[k] end
	end
end

-- AI on / off ---------------------------------------------------------------
function UI.setBot(on)
	if on == bot.on then return end
	if on and bot.testing then log("Wait for the running test to finish") return end
	bot.on = on
	releaseAll()
	local me = LP.Character
	local mh = me and me:FindFirstChildOfClass("Humanoid")
	if on then
		refreshMyChar()
		bot.pending, bot.resp, bot.nextAct, bot.script, bot.lastP, bot.def, bot.cancel = {}, {}, nil, nil, nil, nil, nil
		bot.m1n, bot.mindAt, bot.coreAt = 0, -99, -99
		log("AI ON - playing as " .. (cfg.playAs ~= "" and cfg.playAs or myChar.name))
	else
		if mh then
			mh.AutoRotate = true
			mh:Move(Vector3.zero, false)
		end
		bot.status, bot.script, bot.blk = "off", nil, nil
		if cfg.autosave then T.save(cfg.profile, true) end
		log("AI OFF")
	end
end

-- one chip step list from recorded actions (so chips work for other slots / characters too)
local function tokenFor(m, act, slots)
	if act == "JUMP" then return "JUMP" end
	local role = roleOf(m, act)
	if role == "m1" then return act:find("(true)", 1, true) and "$M1A" or "$M1" end
	if role == "dash" then
		if act:find("(Front)", 1, true) then return "$DASHF" end
		if act:find("(Back)", 1, true) then return "$BACK" end
		if act:find("(Left)", 1, true) then return "$DASHL" end
		if act:find("(Right)", 1, true) then return "$DASHR" end
	end
	if role == "block" then return "$BLOCK" end
	if role == "ult" then return "$ULT" end
	local d = m.rem[act]
	if d and d.mod then
		for i = 1, 4 do
			if slots[i] == d.base then return "$R" .. i end
		end
		return act
	end
	for i = 1, 4 do
		if slots[i] == act then return "$" .. i end
	end
	return act
end

function UI.stopChipRecord(name, scopeAll)
	chipRec.on = false
	local m = recMind()
	local slots = K.slotMap(m, os.clock())
	local steps = {}
	for _, a in ipairs(chipRec.steps) do
		steps[#steps + 1] = tokenFor(m, a, slots)
		if #steps >= 24 then break end
	end
	chipRec.steps = {}
	if #steps < 2 then
		log("Chip not saved: fewer than 2 moves were recorded")
		return nil
	end
	local chip = {
		id = os.time() .. "_" .. math.random(100, 999),
		name = (name and name ~= "") and name or ("recorded " .. (#Chips.list + 1)),
		text = K.unparse(steps), steps = steps, char = scopeAll and "*" or myChar.name, on = true,
	}
	Chips.list[#Chips.list + 1] = chip
	chipsSave()
	log("Chip recorded: " .. chip.text)
	return chip
end

-- the panel -----------------------------------------------------------------
local COL = {
	bg = Color3.fromRGB(22, 24, 30), card = Color3.fromRGB(33, 36, 45), card2 = Color3.fromRGB(44, 48, 60),
	text = Color3.fromRGB(235, 238, 245), dim = Color3.fromRGB(150, 156, 172), accent = Color3.fromRGB(88, 140, 255),
	good = Color3.fromRGB(64, 184, 116), bad = Color3.fromRGB(214, 76, 76),
}

local function mk(class, props, parent)
	local o = Instance.new(class)
	for k, v in pairs(props) do o[k] = v end
	if parent then o.Parent = parent end
	return o
end

local function buildGui()
	local FS = IS_MOBILE and 14 or 15
	local host
	pcall(function() host = (gethui and gethui()) or game:GetService("CoreGui") end)
	if not host then host = LP:WaitForChild("PlayerGui") end
	local gui = mk("ScreenGui", { Name = "JJS_AI_v6", ResetOnSpawn = false, ZIndexBehavior = Enum.ZIndexBehavior.Sibling, DisplayOrder = 50 })
	local okp = pcall(function() gui.Parent = host end)
	if not okp then gui.Parent = LP:WaitForChild("PlayerGui") end

	local W, H = IS_MOBILE and 330 or 400, IS_MOBILE and 330 or 460
	local panel = mk("Frame", { Size = UDim2.fromOffset(W, H), Position = UDim2.new(0, 14, 0.5, -H / 2), BackgroundColor3 = COL.bg, BorderSizePixel = 0, Active = true }, gui)
	mk("UICorner", { CornerRadius = UDim.new(0, 10) }, panel)
	local title = mk("TextLabel", {
		Size = UDim2.new(1, 0, 0, 30), BackgroundColor3 = COL.card, BorderSizePixel = 0, Text = "  JJS Sparring AI v6",
		TextColor3 = COL.text, Font = Enum.Font.GothamBold, TextSize = FS, TextXAlignment = Enum.TextXAlignment.Left, Active = true,
	}, panel)
	mk("UICorner", { CornerRadius = UDim.new(0, 10) }, title)
	local hide = mk("TextButton", { Size = UDim2.fromOffset(30, 30), Position = UDim2.new(1, -30, 0, 0), BackgroundTransparency = 1, Text = "-", TextColor3 = COL.text, Font = Enum.Font.GothamBold, TextSize = 20 }, panel)

	-- floating round button (always there, so the panel can come back on a phone)
	local fab = mk("TextButton", { Size = UDim2.fromOffset(44, 44), Position = UDim2.new(0, 8, 0, 70), BackgroundColor3 = COL.accent, Text = "AI", TextColor3 = COL.text, Font = Enum.Font.GothamBold, TextSize = 16, Visible = false, Active = true }, gui)
	mk("UICorner", { CornerRadius = UDim.new(1, 0) }, fab)
	hide.MouseButton1Click:Connect(function() panel.Visible = false fab.Visible = true end)
	fab.MouseButton1Click:Connect(function() panel.Visible = true fab.Visible = false end)

	-- dragging (title bar and floating button)
	local function draggable(handle, target)
		local dragging, start, startPos
		handle.InputBegan:Connect(function(i)
			if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
				dragging, start, startPos = true, i.Position, target.Position
			end
		end)
		handle.InputEnded:Connect(function(i)
			if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then dragging = false end
		end)
		conn(UIS.InputChanged:Connect(function(i)
			if dragging and (i.UserInputType == Enum.UserInputType.MouseMovement or i.UserInputType == Enum.UserInputType.Touch) then
				local d = i.Position - start
				target.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
			end
		end))
	end
	draggable(title, panel)
	draggable(fab, fab)

	-- tabs
	local tabBar = mk("Frame", { Size = UDim2.new(1, -12, 0, 28), Position = UDim2.fromOffset(6, 34), BackgroundTransparency = 1 }, panel)
	mk("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, tabBar)
	local pages, tabBtns = {}, {}
	local function showTab(name)
		for n, p in pairs(pages) do p.Visible = (n == name) end
		for n, b in pairs(tabBtns) do b.BackgroundColor3 = (n == name) and COL.accent or COL.card end
	end
	local order = { "Fight", "Chips", "Brain", "Test", "Log" }
	for i, n in ipairs(order) do
		local b = mk("TextButton", { Size = UDim2.new(1 / #order, -4, 1, 0), BackgroundColor3 = COL.card, Text = n, TextColor3 = COL.text, Font = Enum.Font.GothamBold, TextSize = FS - 1, LayoutOrder = i }, tabBar)
		mk("UICorner", { CornerRadius = UDim.new(0, 6) }, b)
		tabBtns[n] = b
		local pg = mk("ScrollingFrame", {
			Size = UDim2.new(1, -12, 1, -70), Position = UDim2.fromOffset(6, 66), BackgroundTransparency = 1, BorderSizePixel = 0,
			ScrollBarThickness = 5, AutomaticCanvasSize = Enum.AutomaticSize.Y, CanvasSize = UDim2.new(), Visible = false,
		}, panel)
		mk("UIListLayout", { Padding = UDim.new(0, 5), SortOrder = Enum.SortOrder.LayoutOrder }, pg)
		pages[n] = pg
		b.MouseButton1Click:Connect(function() showTab(n) end)
	end

	local lo = 0
	local function nextLO() lo = lo + 1 return lo end
	local function label(pg, text, color)
		local l = mk("TextLabel", {
			Size = UDim2.new(1, -4, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = COL.card, Text = text,
			TextColor3 = color or COL.text, Font = Enum.Font.Gotham, TextSize = FS - 1, TextWrapped = true,
			TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, LayoutOrder = nextLO(),
		}, pg)
		mk("UICorner", { CornerRadius = UDim.new(0, 6) }, l)
		mk("UIPadding", { PaddingLeft = UDim.new(0, 6), PaddingRight = UDim.new(0, 6), PaddingTop = UDim.new(0, 4), PaddingBottom = UDim.new(0, 4) }, l)
		return l
	end
	local function button(pg, text, cb, color)
		local b = mk("TextButton", { Size = UDim2.new(1, -4, 0, 30), BackgroundColor3 = color or COL.card2, Text = text, TextColor3 = COL.text, Font = Enum.Font.GothamBold, TextSize = FS - 1, LayoutOrder = nextLO() }, pg)
		mk("UICorner", { CornerRadius = UDim.new(0, 6) }, b)
		b.MouseButton1Click:Connect(function() local ok, e = pcall(cb, b) if not ok then log("Button error: " .. tostring(e)) end end)
		return b
	end
	local function row(pg, n)
		local r = mk("Frame", { Size = UDim2.new(1, -4, 0, 30), BackgroundTransparency = 1, LayoutOrder = nextLO() }, pg)
		mk("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, r)
		return r
	end
	local function rbtn(r, text, cb, w, color)
		local b = mk("TextButton", { Size = UDim2.new(w or 0.5, -3, 1, 0), BackgroundColor3 = color or COL.card2, Text = text, TextColor3 = COL.text, Font = Enum.Font.GothamBold, TextSize = FS - 2 }, r)
		mk("UICorner", { CornerRadius = UDim.new(0, 6) }, b)
		b.MouseButton1Click:Connect(function() local ok, e = pcall(cb, b) if not ok then log("Button error: " .. tostring(e)) end end)
		return b
	end
	local function toggle(pg, text, key, after)
		local b
		local function paint() b.Text = text .. ":  " .. (cfg[key] and "ON" or "off") b.BackgroundColor3 = cfg[key] and COL.good or COL.card2 end
		b = button(pg, text, function() cfg[key] = not cfg[key] paint() UI.saveSettings() if after then after() end end)
		paint()
		return b
	end
	local function stepper(pg, text, key, lo_, hi, step, fmt)
		local r = row(pg)
		local l = mk("TextLabel", { Size = UDim2.new(1, -92, 1, 0), BackgroundColor3 = COL.card, TextColor3 = COL.text, Font = Enum.Font.Gotham, TextSize = FS - 1, TextXAlignment = Enum.TextXAlignment.Left }, r)
		mk("UICorner", { CornerRadius = UDim.new(0, 6) }, l)
		mk("UIPadding", { PaddingLeft = UDim.new(0, 6) }, l)
		local function paint() l.Text = text .. ": " .. string.format(fmt or "%d", cfg[key]) end
		local function bump_(d) cfg[key] = clamp(cfg[key] + d, lo_, hi) paint() UI.saveSettings() end
		rbtn(r, "-", function() bump_(-step) end, 0, nil).Size = UDim2.fromOffset(42, 30)
		rbtn(r, "+", function() bump_(step) end, 0, nil).Size = UDim2.fromOffset(42, 30)
		paint()
	end
	local function input(pg, text, key, placeholder)
		local r = row(pg)
		mk("TextLabel", { Size = UDim2.new(0.42, -3, 1, 0), BackgroundColor3 = COL.card, Text = text, TextColor3 = COL.dim, Font = Enum.Font.Gotham, TextSize = FS - 2, TextWrapped = true }, r)
		local tb = mk("TextBox", { Size = UDim2.new(0.58, -3, 1, 0), BackgroundColor3 = COL.card2, Text = tostring(cfg[key]), PlaceholderText = placeholder or "", TextColor3 = COL.text, Font = Enum.Font.Gotham, TextSize = FS - 1, ClearTextOnFocus = false }, r)
		tb.FocusLost:Connect(function()
			cfg[key] = tb.Text
			UI.saveSettings()
			if key == "playAs" or key == "charName" then refreshMyChar() end
			if key:sub(1, 4) == "slot" then K.slotc = setmetatable({}, { __mode = "k" }) end
		end)
		return tb
	end

	------------------------------------------------------------ Fight tab
	local F = pages.Fight
	local aiBtn
	aiBtn = button(F, "AI Fighter: off", function() UI.setBot(not bot.on) end, COL.accent)
	local status = label(F, "...")
	local recBtn
	recBtn = button(F, "", function()
		rec.on = not rec.on
		if not rec.on then commitChain() end
	end)
	toggle(F, "Learn from fights", "learn")
	toggle(F, "Combos", "combos")
	toggle(F, "Fast combos + M1s", "fastCombos")
	toggle(F, "Smart defence (dodge)", "smartDef")
	toggle(F, "Perfect block (hold until they finish)", "perfectBlock")
	toggle(F, "Evade-bar cancel (dash out of stun)", "cancelDash")
	toggle(F, "Predict enemy attacks", "predict")
	toggle(F, "Use chips", "chips", function() bot.coreAt = -99 end)
	toggle(F, "Train mode (try every move at every range)", "train")
	toggle(F, "Auto-save", "autosave")
	toggle(F, "Camera lock", "camLock")
	toggle(F, "Fight players", "fightPlayers")
	toggle(F, "Fight NPCs / dummies", "fightNpcs")
	stepper(F, "Aggression", "aggr", 1, 10, 1)
	stepper(F, "Reaction ms", "reaction", 30, 400, 10)
	stepper(F, "Humanize %", "humanize", 0, 40, 2)
	stepper(F, "Explore %", "explore", 0, 40, 2)
	stepper(F, "Learn rate %", "learnRate", 5, 100, 5)
	stepper(F, "Copy-me strength", "mimic", 0, 4, 1)
	stepper(F, "Chip priority", "chipBoost", 1, 4, 0.2, "%.1f")
	stepper(F, "Find enemies within (studs)", "acquire", 20, 400, 20)
	button(F, "Target mode: " .. MODES[cfg.targetMode], function(b)
		cfg.targetMode = cfg.targetMode % #MODES + 1
		b.Text = "Target mode: " .. MODES[cfg.targetMode]
		UI.saveSettings()
	end)
	input(F, "Only fight (names, comma)", "target")
	input(F, "Play as (character)", "playAs", "blank = auto")

	------------------------------------------------------------ Chips tab
	local C = pages.Chips
	label(C, "CHIP STORAGE - write a combo and the AI learns and uses it. Saved to its own file, it stays.\nExample:\nm1 3 times, ability 3, special R, ability 1, front dash, m1 3 times, side dash, ability 2\nWords: m1 xN, air m1, ability 1-4 (or a move name), special R, R + ability 2, front/back/side/left/right dash, jump, land, block, wait 0.3, ultimate")
	local nameBox = mk("TextBox", { Size = UDim2.new(1, -4, 0, 30), BackgroundColor3 = COL.card2, Text = "", PlaceholderText = "Chip name (optional)", TextColor3 = COL.text, Font = Enum.Font.Gotham, TextSize = FS - 1, ClearTextOnFocus = false, LayoutOrder = nextLO() }, C)
	mk("UICorner", { CornerRadius = UDim.new(0, 6) }, nameBox)
	local textBox = mk("TextBox", { Size = UDim2.new(1, -4, 0, 84), BackgroundColor3 = COL.card2, Text = "", PlaceholderText = "m1 3 times, ability 3, special R, ability 1, front dash, ...", TextColor3 = COL.text, Font = Enum.Font.Gotham, TextSize = FS - 1, ClearTextOnFocus = false, MultiLine = true, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, LayoutOrder = nextLO() }, C)
	mk("UICorner", { CornerRadius = UDim.new(0, 6) }, textBox)
	local preview = label(C, "(the AI shows how it reads your text here)", COL.dim)
	local scopeAll = false
	local scopeBtn
	scopeBtn = button(C, "", function() scopeAll = not scopeAll scopeBtn.Text = scopeAll and "Applies to: ALL characters" or "Applies to: this character only" end)
	scopeBtn.Text = "Applies to: this character only"
	textBox:GetPropertyChangedSignal("Text"):Connect(function()
		local steps, unk = K.parse(textBox.Text)
		if #steps == 0 then
			preview.Text = "(nothing readable yet)"
		else
			preview.Text = "reads as: " .. K.unparse(steps) .. ((#unk > 0) and ("\ncould not read: " .. table.concat(unk, " / ")) or "")
		end
	end)
	local listHost = mk("Frame", { Size = UDim2.new(1, -4, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, LayoutOrder = 9999 }, C)
	mk("UIListLayout", { Padding = UDim.new(0, 5), SortOrder = Enum.SortOrder.LayoutOrder }, listHost)
	local function rebuildChips()
		for _, c in ipairs(listHost:GetChildren()) do
			if not c:IsA("UIListLayout") then c:Destroy() end
		end
		if #Chips.list == 0 then
			mk("TextLabel", { Size = UDim2.new(1, 0, 0, 24), BackgroundTransparency = 1, Text = "no chips yet", TextColor3 = COL.dim, Font = Enum.Font.Gotham, TextSize = FS - 1, LayoutOrder = 1 }, listHost)
		end
		for i, chip in ipairs(Chips.list) do
			local card = mk("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = COL.card, LayoutOrder = i }, listHost)
			mk("UICorner", { CornerRadius = UDim.new(0, 6) }, card)
			mk("UIListLayout", { Padding = UDim.new(0, 3), SortOrder = Enum.SortOrder.LayoutOrder }, card)
			mk("UIPadding", { PaddingLeft = UDim.new(0, 6), PaddingRight = UDim.new(0, 6), PaddingTop = UDim.new(0, 4), PaddingBottom = UDim.new(0, 4) }, card)
			mk("TextLabel", {
				Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
				Text = string.format("%s  [%s]\n%s", chip.name, chip.char == "*" and "all characters" or chip.char, chip.text),
				TextColor3 = chip.on and COL.text or COL.dim, Font = Enum.Font.Gotham, TextSize = FS - 2, TextWrapped = true,
				TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = 1,
			}, card)
			local br = mk("Frame", { Size = UDim2.new(1, 0, 0, 26), BackgroundTransparency = 1, LayoutOrder = 2 }, card)
			mk("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 4) }, br)
			rbtn(br, "Test", function() T.runSteps(chip.name, chip.steps) end, 0.33)
			rbtn(br, chip.on and "On" or "Off", function() chip.on = not chip.on chipsSave() bot.coreAt = -99 rebuildChips() end, 0.33, chip.on and COL.good or COL.card2)
			rbtn(br, "Delete", function() chipDel(i) bot.coreAt = -99 rebuildChips() end, 0.34, COL.bad)
		end
	end
	UI.rebuildChips = rebuildChips
	button(C, "Add chip", function()
		local chip, warn = chipAdd(textBox.Text, nameBox.Text, scopeAll and "*" or myChar.name)
		if not chip then log("Chip not added: " .. tostring(warn)) preview.Text = tostring(warn) return end
		if warn then log("Chip added, but " .. warn) end
		log("Chip added: " .. chip.text)
		textBox.Text, nameBox.Text = "", ""
		bot.coreAt = -99
		rebuildChips()
	end, COL.good).LayoutOrder = nextLO()
	local recChipBtn
	recChipBtn = button(C, "Record chip (then do the combo yourself)", function()
		if chipRec.on then
			UI.stopChipRecord(nameBox.Text, scopeAll)
			nameBox.Text = ""
			recChipBtn.Text = "Record chip (then do the combo yourself)"
			recChipBtn.BackgroundColor3 = COL.card2
			bot.coreAt = -99
			rebuildChips()
		else
			if bot.on then UI.setBot(false) end
			rec.on = true
			chipRec.on, chipRec.steps = true, {}
			recChipBtn.Text = "RECORDING... tap here to stop and save"
			recChipBtn.BackgroundColor3 = COL.bad
			log("Recording a chip: do your combo now")
		end
	end)
	rebuildChips()

	------------------------------------------------------------ Brain tab
	local B = pages.Brain
	local report = label(B, "...")
	button(B, "Refresh", function() report.Text = T.report() end)
	button(B, "Save profile now", function() T.save(cfg.profile) end, COL.good)
	button(B, "Load profile", function() T.load(cfg.profile) report.Text = T.report() end)
	input(B, "Profile name", "profile")
	local wipeArmed = 0
	button(B, "Wipe this character's data (tap twice)", function(b)
		if os.clock() - wipeArmed < 4 then
			local name = (bot.on and bot.mindName) or myChar.name
			Brain.minds[name] = nil
			log("Wiped " .. name)
			wipeArmed = 0
			b.Text = "Wipe this character's data (tap twice)"
			report.Text = T.report()
		else
			wipeArmed = os.clock()
			b.Text = "Tap again to confirm"
		end
	end, COL.bad)

	------------------------------------------------------------ Test tab
	local TT = pages.Test
	label(TT, "Stand near a dummy, AI off. Each button fires that move once and says if your character reacted.")
	local r1 = row(TT)
	rbtn(r1, "M1", function() T.runTest("m1") end, 0.25)
	rbtn(r1, "Block", function() T.runTest("block") end, 0.25)
	rbtn(r1, "Jump", function() T.runTest("jump") end, 0.25)
	rbtn(r1, "Side dash", function() T.runTest("side") end, 0.25)
	local r2 = row(TT)
	for i = 1, 4 do rbtn(r2, "Ability " .. i, function() T.runTest("slot" .. i) end, 0.25) end
	button(TT, "Test ALL known moves", function() T.runTest("all") end)
	button(TT, "Auto-fix arguments (M1 / ability 4 / block)", function() T.calibrate() end)
	button(TT, "Re-scan my moves", function() T.addKnown() end)
	button(TT, "Show every remote of each ability (variants)", function() T.scanVariants() end)
	button(TT, "Hook self-test (can I record taps?)", function() task.spawn(T.hookSelfTest) end)
	button(TT, "Find the evade bar", function() evFind(true) end)
	input(TT, "Evade bar name", "evadeName", "blank = auto")
	input(TT, "Ability 1 name", "slot1", "blank = auto")
	input(TT, "Ability 2 name", "slot2", "blank = auto")
	input(TT, "Ability 3 name", "slot3", "blank = auto")
	input(TT, "Ability 4 name", "slot4", "blank = auto")
	input(TT, "M1 service", "m1Service")
	input(TT, "Variant remotes", "variantRemote")
	input(TT, "Ignore remotes", "ignore")
	button(TT, "Record source: " .. cfg.source, function(b)
		cfg.source = (cfg.source == "remote") and "input" or "remote"
		b.Text = "Record source: " .. cfg.source
		UI.saveSettings()
	end)
	button(TT, "Replay by: " .. cfg.replay, function(b)
		cfg.replay = (cfg.replay == "remote") and "touch" or "remote"
		b.Text = "Replay by: " .. cfg.replay
		UI.saveSettings()
	end)

	------------------------------------------------------------ Log tab
	local G = pages.Log
	local logLbl = label(G, "")
	button(G, "Copy log", function()
		local txt = table.concat(logLines, "\n")
		if setclipboard then setclipboard(txt) log("Log copied") else log("No clipboard on this executor") end
	end)

	showTab("Fight")
	report.Text = T.report()

	-- live refresh
	local acc = 0
	conn(RunService.Heartbeat:Connect(function(dt)
		acc = acc + dt
		if acc < 0.3 or not panel.Visible then return end
		acc = 0
		aiBtn.Text = bot.on and "AI Fighter: ON  (tap to stop)" or "AI Fighter: off  (tap to start)"
		aiBtn.BackgroundColor3 = bot.on and COL.good or COL.accent
		recBtn.Text = rec.on and string.format("Recording my moves: ON (%d events)", rec.events) or "Recording my moves: off"
		recBtn.BackgroundColor3 = rec.on and COL.good or COL.card2
		if pages.Fight.Visible then
			local L = {}
			L[#L + 1] = string.format("%s  |  %s", bot.on and "AI ON" or "AI off", bot.status)
			L[#L + 1] = string.format("You: %s (%s)%s", myChar.name, myChar.src, bot.on and ("   AI plays as: " .. bot.mindName) or "")
			local st = bot.st
			if st then
				L[#L + 1] = string.format("Target %s  %.0f studs | me %d%% / them %d%% | %s", bot.target and bot.target.name or "?", st.dist, math.floor(st.myHp * 100), math.floor(st.enHp * 100), bot.mode)
			end
			if bot.on then
				L[#L + 1] = "Doing: " .. bot.why
				if bot.script then L[#L + 1] = string.format("Combo: %s  (step %d)", bot.comboName, bot.script.i) end
				if bot.blk then L[#L + 1] = "BLOCKING (" .. bot.blk.why .. ")" end
				L[#L + 1] = string.format("M1 string %d/3 | enemy string %d | predicted: %s", bot.m1n, bot.E and bot.E.m1n or 0, bot.pred)
			end
			local rdy, real = evadeReady(os.clock())
			L[#L + 1] = string.format("Evade bar: %s | %s%s", rdy and "FULL" or "charging", real and "read from game" or "timer guess", ME.stunned and " | STUNNED" or "")
			L[#L + 1] = string.format("Recorder hook: %s | mistakes saved only after %dx", hookS.state, MISTAKE_SAVE)
			status.Text = table.concat(L, "\n")
		end
		if pages.Brain.Visible then report.Text = T.report() end
		if pages.Log.Visible then logLbl.Text = table.concat(logLines, "\n") end
	end))
	UI.gui, UI.panel = gui, panel
end

-- start-up -------------------------------------------------------------------
loadSettings()
chipsLoad()
refreshMyChar()
if isfile and isfile(T.profilePath(cfg.profile)) then T.load(cfg.profile) end
rec.on = true
local okg, errg = pcall(buildGui)
if not okg then log("Panel error: " .. tostring(errg)) warn("[JJS AI] panel failed: " .. tostring(errg)) end

-- remote events heard by the hook -> moves
local lastErr
conn(RunService.Heartbeat:Connect(function(dt)
	local now = os.clock()
	if #rq > 0 then
		local q = rq
		rq = {}
		for _, item in ipairs(q) do
			if rec.on and not bot.on then pcall(ingestRemote, item) end
		end
	end
	rec.acc = rec.acc + dt
	if rec.acc >= TICK then
		rec.acc = 0
		if rec.on and not bot.on then pcall(recorderTick, now) end
	end
	if bot.on then
		local ok, err = pcall(botStep, dt, now)
		if not ok then
			bot.lastErr = tostring(err)
			if lastErr ~= bot.lastErr then
				lastErr = bot.lastErr
				log("AI error: " .. bot.lastErr)
			end
		end
	end
	-- everything it learned is written to disk regularly (successes at once, mistakes only after 7x)
	rec.saveAcc = rec.saveAcc + dt
	if rec.saveAcc >= 20 then
		rec.saveAcc = 0
		if cfg.autosave and (rec.dirty or bot.dirty) then T.save(cfg.profile, true) end
	end
end))

conn(RunService.Heartbeat:Connect(function()
	-- identify my own character from time to time
	if os.clock() - (UI.idAt or 0) > 2 then
		UI.idAt = os.clock()
		refreshMyChar()
	end
end))

-- keys / touches: modifier detection, key-source recording, hold lengths
conn(UIS.InputBegan:Connect(function(i, gp)
	local t = i.UserInputType
	if t == Enum.UserInputType.Keyboard and not gp then
		if i.KeyCode == Enum.KeyCode.RightControl then UI.setBot(not bot.on) return end
		if i.KeyCode == Enum.KeyCode.RightShift and UI.panel then UI.panel.Visible = not UI.panel.Visible return end
	end
	if t == Enum.UserInputType.Touch then rec.lastTouch = { x = i.Position.X, y = i.Position.Y, t = os.clock() } end
	if gp or bot.on or not rec.on then return end
	local act = inputToAction(i)
	if not act then return end
	local now = os.clock()
	rec.downAt[act] = now
	if cfg.source == "input" then pressRec(act, now) end
end))

conn(UIS.InputEnded:Connect(function(i)
	local act = inputToAction(i)
	if not act then return end
	local t0 = rec.downAt[act]
	rec.downAt[act] = nil
	if t0 and cfg.source == "input" and rec.on and not bot.on then
		local s = getAct(recMind(), act)
		local h = os.clock() - t0
		if h > 0.05 and h < 8 then s.holdSum, s.holdN = s.holdSum + h, s.holdN + 1 end
	end
end))

-- jumps (a jump is a move too: M1 > jump > M1 strings)
local function bindChar(ch)
	local hum = ch:WaitForChild("Humanoid", 8)
	if not hum then return end
	conn(hum.StateChanged:Connect(function(_, new)
		if new == Enum.HumanoidStateType.Jumping and not bot.on then
			rec.jumps[#rec.jumps + 1] = os.clock()
			if chipRec.on then chipRec.steps[#chipRec.steps + 1] = "JUMP" end
		end
	end))
end
if LP.Character then task.spawn(bindChar, LP.Character) end
conn(LP.CharacterAdded:Connect(function(ch)
	bot.target, bot.script, bot.blk = nil, nil, nil
	bot.held, bot.info = {}, {}
	task.spawn(bindChar, ch)
	task.delay(1.5, refreshMyChar)
end))

-- clean unload (run the script again to reload it)
genv.JJS_AI_UNLOAD = function()
	if bot.on then UI.setBot(false) end
	pcall(function() if cfg.autosave then T.save(cfg.profile, true) end end)
	pcall(chipsSave)
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	if HOOK then HOOK.fn = nil end
	if UI.gui then pcall(function() UI.gui:Destroy() end) end
	genv.JJS_AI_UNLOAD = nil
end

log("JJS Sparring AI v6 ready. Fight tab -> AI Fighter ON near a dummy.")

end)()
