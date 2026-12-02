--[[
	Single Race for Blur (Amax plugin)                                  v1.22

	Turns the DLC tab of the single-player main menu into a "Single Race" mode:
	pick any event, track, car and AI opponents and race offline, with working
	pause and retry. Under the hood it is the game's split-screen mode with one
	player (local race, so pause/retry work and the game spawns the AI itself).

	In the lobby: X = race settings, A = car select -> race, B = back to the
	single-player menu. After a race you return to the lobby.

	Install: put this folder in amax\plugins\ and add
	    require("single_race.single_race"),
	to amax\plugins\plugins.lua.

	Written defensively: it only uses Lua features the game's own scripts use,
	never wraps a function that Amax itself wraps (GoScreen, PushScreen: it
	uses Amax's plugin callbacks for those instead), and every piece of its own
	logic inside a wrapped function runs under pcall.
]]

-- Amax's ClearGlobals() deletes every global that is not in the game's own
-- snapshot of its globals, on screen changes. The game's Lua does not include
-- the standard library functions, so pcall, type, tostring, string... are
-- gone after the first screen change. Keep our own copies, taken while the
-- plugin loads. (Using one of them as a global later is an uncaught error
-- inside a game function, which crashes the game.)
local pcall, type, tostring, tonumber, print, pairs = pcall, type, tostring, tonumber, print, pairs
local G = _G
local str_gsub = string and string.gsub
local str_lower = string and string.lower

-- Optional diagnostics: amax\dlls\sr_probe.asi registers the global
-- sr_probe_log(msg) before Amax loads the plugins. It writes to
-- amax\log\single_race.log (survives crashes) and also logs crash details.
local probe_log = sr_probe_log
if type(probe_log) ~= "function" then probe_log = nil end
-- sr_set_ai(enabled, count): split-screen ignores the race settings' AI
-- count (it always adds 19 AI for one player); the .asi sets the engine's
-- own override instead. Required for the AI count to work.
local set_ai, set_text = sr_set_ai, sr_set_text
if type(set_ai) ~= "function" then set_ai = nil end

-- IMPORTANT (this is what crashed v1.0-1.6): Blur has its own Lua built
-- into Blur.exe, and Amax's lua5.1.dll is a second copy of Lua. This file's
-- top level runs in lua5.1.dll; later the game's Lua calls into it. An empty
-- table made here points at lua5.1.dll's static "dummynode". When the game's
-- Lua then adds the first key to it, it does not recognise that node and
-- writes into lua5.1.dll's read-only memory: crash. So every table created
-- at load time below starts with at least one key (placeholder "_"), and
-- tables that get filled later are created inside functions, at run time.

local M = { _ = false }

M.info = {
	name = "single race",
	description = "Single-player custom races against AI (split-screen with one player).",
	version = 1.22,
}

-- ---------------------------------------------------------------- settings
M.config = {
	-- Troubleshooting: how much of the plugin is switched on.
	--   0 = load only, does nothing
	--   1 = + Amax screen callbacks (GoScreen/Post_GoScreen/PushScreen), no hooks
	--   2 = + per-frame hook (FrameUpdate_Wrapper)
	--   3 = + AI count unlock hook (IsSplitScreen)
	--   4 = + menu tab hook (OpenApp) = everything (normal use)
	stage = 4,

	-- Single-player main menu tab that starts Single Race. Default: the DLC tab.
	entry_screen = "SinglePlayer\\SpDlcEntry.lua",

	-- The tab's label and help line. nil = leave the game's text alone.
	tab_title = "single race",
	tab_help = "Race any car on any track against AI opponents.",

	-- The tab's icon: an object in one of the menu icon scenes. nil = keep
	-- the game's icon. Other icons to try: "racing" in "fe_icons" (the lobby's
	-- race-in-progress icon), "steering_wheel" in "fe_icons", "quick_race"
	-- in "common_icons".
	tab_icon = nil,
	tab_icon_scene = nil,

	-- AI difficulty when Single Race opens: "Off", "Easy", "Medium" or "Hard".
	ai = "Medium",

	-- Number of AI opponents when Single Race opens (2..19). The race
	-- settings' "AI count" option changes it per race. Needs sr_probe.asi.
	ai_padding = 19,

	-- Show the "AI count" option in the advanced race settings
	-- (the game hides it in split-screen).
	unlock_ai_count = true,

	-- Race HUD: show the weapon slots behind the car like a normal race,
	-- instead of split-screen's flat weapon display at the side.
	full_hud = true,

	-- Race HUD: split-screen's race line (every racer's progress along a
	-- strip). Pointless with one player; false hides it.
	race_line = false,

	-- Race HUD: the career rear-view mirror instead of split-screen's.
	mirror = true,

	-- Car choice: the full garage (as in the online lobby) instead of the
	-- split-screen car select. false = split-screen car select.
	career_garage = true,

	-- Use the paint chosen in the garage for the race. false = factory colour.
	respray = true,

	-- Write what the plugin does to the Amax log (print_api) and, if
	-- sr_probe.dll is present, to amax\log\single_race.log.
	log = true,

	-- Also log entering/leaving each hooked function (first few calls each).
	trace = true,
}

-- ---------------------------------------------------------------- screens
local SCREEN = {
	modeselect = "multiplayer\\shared\\mpmodeselect.lua",
	signin     = "multiplayer\\mpsplitscreensignin.lua",
	advanced   = "multiplayer\\shared\\mpcustomraceadvanced.lua",
	spmain     = "singleplayer\\spmain.lua",
	mploading  = "loading\\loadingmpgame.lua",
	prep       = "loading\\preploading.lua",
	carselect  = "multiplayer\\mpsplitscreencarselect.lua",
	start      = "intro\\startscreen.lua",
}

local MP_ROOT_FALLBACK = "Multiplayer\\MpMain.lua"
local SP_MAIN = "SinglePlayer\\SpMain.lua"

-- ---------------------------------------------------------------- state
local S = {
	active = false,       -- a Single Race session is running
	pending = false,      -- { branch, ctx, screen } waiting for the next main-context frame
	in_advanced = false,  -- the advanced race settings screen is current
	in_hud = false,       -- the race HUD is current
	slots_fixed = 0,      -- times the weapon-slot fix was applied
	adv_extended = false, -- "19" added to the AI count spinner on this visit
	garage_open = false,  -- the garage is open over the lobby
	garage_car = false,   -- car id picked in the garage (false = none)
	garage_colour = 0,    -- respray id (id_xt) of the picked car, 0 = factory colour
	tab_icon_node = false, -- menu tab node whose icon was replaced
	garage_start = false, -- start the race on the next main-context frame
	blocked_gui = false,  -- lobby GUI marked finished to cancel its car select
	garage_base = false,  -- GUIBank.CurrentContext before the garage was pushed
	lobby_ctx = false,    -- screen context the lobby runs in
	relobby = false,      -- reload the lobby on its next frame (garage left without a car)
	hooks = { _ = false }, -- [name] = { orig = fn, wrapper = fn }
}
M.state = S

-- ---------------------------------------------------------------- helpers
local function log(msg)
	if not M.config.log then return end
	if probe_log then pcall(probe_log, "[single_race] " .. tostring(msg)) end
	local out = print_api
	if type(out) ~= "function" then out = print end
	if type(out) == "function" then
		pcall(out, "[single_race] " .. tostring(msg))
	end
end

local function is_fn(v) return type(v) == "function" end

local trace_counts = { _ = 0 }
local function trace(name, what)
	if not M.config.trace then return end
	local n = (trace_counts[name] or 0) + 1
	trace_counts[name] = n
	if n <= 6 then log("trace " .. name .. " " .. what .. " #" .. tostring(n)) end
end

local function norm(screen)
	if type(screen) ~= "string" then return nil end
	if not is_fn(str_lower) then return screen end
	local s = screen
	if is_fn(str_gsub) then s = str_gsub(s, "/", "\\") end
	return str_lower(s)
end

-- Runs fn(...) protected; logs and returns nil on error.
local function safe(label, fn, a, b, c)
	if not is_fn(fn) then
		log("missing: " .. label)
		return nil
	end
	local ok, res = pcall(fn, a, b, c)
	if not ok then
		log("error in " .. label .. ": " .. tostring(res))
		return nil
	end
	return true, res
end

-- Wraps the global _G[key] with make(call_orig) unless already wrapped.
-- Re-installs if the game has replaced the function since (screens and banks
-- redefine their globals when they load).
-- tbl[key] must already exist (it is replaced, never added: see the
-- dummynode note at the top).
local function hook_in(id, tbl, tbl_name, key, make)
	local cur = tbl[key]
	if not is_fn(cur) then return false end
	local h = S.hooks[id]
	if h and cur == h.wrapper then return true end
	h = { orig = cur }
	h.wrapper = make(h)
	S.hooks[id] = h
	tbl[key] = h.wrapper
	log("hooked " .. tbl_name .. key)
	return true
end

local function hook(id, key, make)
	return hook_in(id, G, "", key, make)
end

local function enum(group, name)
	if type(UIEnums) ~= "table" or type(UIEnums[group]) ~= "table" then return nil end
	return UIEnums[group][name]
end

-- ---------------------------------------------------------------- AI settings
local function apply_ai_defaults(settings)
	local ai = enum("MpAI", M.config.ai or "Medium")
	if ai ~= nil then settings.ai = ai end
	local pad = tonumber(M.config.ai_padding)
	if pad then
		if pad < 2 then pad = 2 elseif pad > 19 then pad = 19 end
		settings.ai_padding = pad - pad % 1
	end
end

local function describe(s)
	if type(s) ~= "table" then return tostring(s) end
	return "players=" .. tostring(s.num_players) .. " ai=" .. tostring(s.ai)
		.. " ai_padding=" .. tostring(s.ai_padding) .. " mode=" .. tostring(s.game_mode)
		.. " city=" .. tostring(s.city_id) .. " route=" .. tostring(s.route_id)
		.. " class=" .. tostring(s.class) .. " laps=" .. tostring(s.laps)
end

-- ---------------------------------------------------------------- tab text
local function rename_tab()
	if type(UIText) ~= "table" then return end
	-- UIText values are text ids. UIButtons.ChangeText also takes a text key
	-- string, looked up by the game's text finder (unknown keys show
	-- "<DATAFINDER ERROR>"). sr_probe.asi's sr_set_text adds "SR_..." keys to
	-- that finder; SpMain then shows them through UIText.
	if not is_fn(set_text) then return end
	if M.config.tab_title ~= nil and UIText.CMN_TITLE_DLC ~= nil
		and UIText.CMN_TITLE_DLC ~= "SR_TAB_TITLE" then
		if set_text("SR_TAB_TITLE", M.config.tab_title) == true then
			UIText.CMN_TITLE_DLC = "SR_TAB_TITLE"
			log("tab label set")
		else
			log("tab label: sr_set_text refused, label left alone")
		end
	end
	if M.config.tab_help ~= nil and UIText.RBU_TABHELP_DLC ~= nil
		and UIText.RBU_TABHELP_DLC ~= "SR_TAB_HELP" then
		if set_text("SR_TAB_HELP", M.config.tab_help) == true then
			UIText.RBU_TABHELP_DLC = "SR_TAB_HELP"
		end
	end
end

-- SpMain builds each tab from a "CarouselBranch" gadget: child "Title" gets
-- the label, child "Shape" the icon (UIShape.ChangeSceneName/ChangeObjectName;
-- the DLC tab uses object "unlock" in scene "fe_icons"). Swap the icon once
-- the tab exists.
local function patch_tab_icon()
	local obj = M.config.tab_icon
	if obj == nil or type(GUI) ~= "table" then return end
	local g = GUI
	if type(g.node_id) ~= "table" or type(g.screen_name) ~= "table" then return end
	local dlc = enum("RwBranch", "DLC")
	if dlc == nil or g.screen_name[dlc] == nil then return end   -- not SpMain
	local node = g.node_id[dlc]
	if type(node) ~= "number" or node == S.tab_icon_node then return end
	S.tab_icon_node = node
	if not (type(UIButtons) == "table" and is_fn(UIButtons.FindChildByName)
		and type(UIShape) == "table" and is_fn(UIShape.ChangeObjectName)) then return end
	local shape = UIButtons.FindChildByName(node, "Shape")
	if shape == nil then log("tab icon: no Shape on node " .. tostring(node)); return end
	if M.config.tab_icon_scene ~= nil and is_fn(UIShape.ChangeSceneName) then
		UIShape.ChangeSceneName(shape, M.config.tab_icon_scene)
	end
	UIShape.ChangeObjectName(shape, obj)
	log("tab icon set to " .. tostring(M.config.tab_icon_scene) .. "/" .. tostring(obj))
end

-- ---------------------------------------------------------------- enter
-- Everything enter_single_race() relies on. If something is missing the tab
-- keeps its normal behaviour.
local function can_enter()
	if type(Profile) ~= "table" or not is_fn(Profile.GetPrimaryPad) then return false, "Profile" end
	local pad = Profile.GetPrimaryPad()
	if type(pad) ~= "number" or pad < 0 then return false, "no primary pad" end
	if type(UIGlobals) ~= "table" then return false, "UIGlobals" end
	if enum("GameMode", "SplitScreen") == nil or enum("GameMode", "MultiPlayer") == nil
		or enum("GameMode", "SinglePlayer") == nil then return false, "UIEnums.GameMode" end
	if enum("PlayMode", "CustomRace") == nil then return false, "UIEnums.PlayMode" end
	if enum("MpLaunchScreen", "SplitscreenLobby") == nil then return false, "UIEnums.MpLaunchScreen" end
	if type(Amax) ~= "table" or not is_fn(Amax.SetGameMode) or not is_fn(Amax.SetupRace) then
		return false, "Amax"
	end
	if not is_fn(net_MpEnter) then return false, "net_MpEnter" end
	if not is_fn(net_MpEnterPlayMode) then return false, "net_MpEnterPlayMode" end
	if not is_fn(Mp_ResetCustomRace) then return false, "Mp_ResetCustomRace" end
	if not is_fn(GoScreen) then return false, "GoScreen" end
	if type(UIScreen) ~= "table" or not is_fn(UIScreen.SetNextScreen) then return false, "UIScreen" end
	return true
end

-- Mirrors, in order:
--   StartScreen   (Multiplayer chosen): Amax.SetGameMode(MultiPlayer)
--   MpMain        (Split Screen tab):   net_MpEnter(SplitScreen)
--   MpSplitscreenSignIn (one player):   Splitscreen.players, SetSplitscreenKeyboards
--   MpModeSelect  (Custom Race):        Mp_ResetCustomRace, net_MpEnterPlayMode, Amax.SetupRace
--   MpSplitscreenCarSelect / MpMain:    Multiplayer.LaunchScreen = SplitscreenLobby
--   StartScreen.EnterMpRaceBook:        SetUICarToMultiplayer, LoadSPProfileCar, GoScreen(MpMain)
local function enter_single_race()
	local pad = Profile.GetPrimaryPad()
	local GM = UIEnums.GameMode

	log("entering: game mode MultiPlayer")
	Amax.SetGameMode(GM.MultiPlayer)

	log("entering: split-screen")
	UIGlobals.splitscreen_enter = true
	net_MpEnter(GM.SplitScreen)
	if UIGlobals.splitscreen_primary_pad_original == nil or UIGlobals.splitscreen_primary_pad_original == -1 then
		UIGlobals.splitscreen_primary_pad_original = pad
	end

	if type(UIGlobals.Splitscreen) ~= "table" then UIGlobals.Splitscreen = {} end
	local prev = UIGlobals.Splitscreen.players and UIGlobals.Splitscreen.players[1]
	local car, colour = 0, 0
	if type(prev) == "table" and prev.pad == pad then
		car, colour = prev.car_id or 0, prev.colour_id or 0
	end
	UIGlobals.Splitscreen.players = { { pad = pad, car_id = car, colour_id = colour } }
	local p2p = {}
	p2p[pad] = 1
	UIGlobals.Splitscreen.pad_to_player = p2p
	safe("Amax.SetSplitscreenKeyboards", Amax.SetSplitscreenKeyboards, pad, -1)

	log("entering: custom race")
	if type(Multiplayer) == "table" then
		safe("Multiplayer.SplitscreenResetScores", Multiplayer.SplitscreenResetScores)
	end
	Mp_ResetCustomRace()
	net_MpEnterPlayMode(UIEnums.PlayMode.CustomRace)
	local settings = UIGlobals.CustomRaceSettings
	settings.num_players = 1
	apply_ai_defaults(settings)
	Amax.SetupRace(settings)
	log("race: " .. describe(settings))

	if type(UIGlobals.Multiplayer) ~= "table" then UIGlobals.Multiplayer = {} end
	UIGlobals.Multiplayer.LaunchScreen = UIEnums.MpLaunchScreen.SplitscreenLobby

	S.active = true
	log("entering: multiplayer menu")
	safe("Amax.SetUICarToMultiplayer", Amax.SetUICarToMultiplayer, false)
	if type(UIEnums.GameFlowMessage) == "table" then
		safe("Amax.SendMessage", Amax.SendMessage, UIEnums.GameFlowMessage.LoadSPProfileCar)
	end
	local root = MP_ROOT_FALLBACK
	if type(GUINetwork) == "table" and type(GUINetwork.multiplayer_root) == "string" then
		root = GUINetwork.multiplayer_root
	end
	GoScreen(root)
	safe("Amax.SetLoadStateIntoUI", Amax.SetLoadStateIntoUI)
	log("entered")
	return true
end

-- Undo as much of a failed entry as possible so the player is not stranded.
local function abort_entry(err)
	log("could not start Single Race: " .. tostring(err))
	S.active = false
	safe("net_MpLeave", net_MpLeave)
	safe("net_FlushEverything", net_FlushEverything)
	if type(Amax) == "table" then safe("Amax.SetGameMode", Amax.SetGameMode, enum("GameMode", "SinglePlayer")) end
	if type(UIGlobals) == "table" and type(UIGlobals.Multiplayer) == "table" then
		UIGlobals.Multiplayer.LaunchScreen = enum("MpLaunchScreen", "None")
	end
end

-- Engine AI-count override (see sr_set_ai above).
local function apply_ai_count(enabled)
	if not set_ai then return end
	local n = 19
	if enabled then
		local s = type(UIGlobals) == "table" and UIGlobals.CustomRaceSettings
		if type(s) == "table" then
			if s.ai ~= nil and s.ai == enum("MpAI", "Off") then
				n = 0
			elseif type(s.ai_padding) == "number" then
				n = s.ai_padding
			end
		end
	end
	local ok, res = pcall(set_ai, enabled and true or false, n)
	if ok then
		log("AI count: " .. (enabled and tostring(n) or "game default") .. (res and "" or " (not applied)"))
	else
		log("sr_set_ai failed: " .. tostring(res))
	end
end

-- The advanced settings' AI count spinner goes 2..18 (HUD code constants);
-- add 19 = full 20-car grid. Runs on the screen's first frame.
local function extend_ai_spinner()
	if S.adv_extended or not (S.active and S.in_advanced) then return end
	local gui = nil
	if type(GUI) == "table" and GUI.ai_padding_id ~= nil then gui = GUI end
	if not gui and type(ContextTable) == "table" and pairs then
		for _, c in pairs(ContextTable) do
			if type(c) == "table" and type(c.GUI) == "table" and c.GUI.ai_padding_id ~= nil then gui = c.GUI end
		end
	end
	if not gui then return end
	local GUI = gui
	S.adv_extended = true
	if type(UIButtons) ~= "table" or not is_fn(UIButtons.AddItem) then return end
	-- numbers are added the game's way: text key "GAME_NUM_<n>", looked up (true)
	UIButtons.AddItem(GUI.ai_padding_id, 19, "GAME_NUM_19", true)
	-- the option's help line explains the split-screen limits (8 AI with two
	-- players...), which don't apply here; show no help line for it instead
	if type(GUI.helptext) == "table" and type(GUI.options) == "table" and GUI.options.ai_padding ~= nil
		and GUI.helptext[GUI.options.ai_padding] ~= nil and type(UIText) == "table" and UIText.CMN_NOWT ~= nil then
		GUI.helptext[GUI.options.ai_padding] = UIText.CMN_NOWT
	end
	local s = UIGlobals.CustomRaceSettings
	if type(s) == "table" and s.ai_padding == 19 and is_fn(UIButtons.SetSelection) then
		UIButtons.SetSelection(GUI.ai_padding_id, 19)
	end
	log("AI count option: added 19")
end

-- ---------------------------------------------------------------- leave
-- Mirrors MpSplitscreenSignIn's back-out (Splitscreen_Clear, reset controls),
-- MpMain.LeaveMultiplayerMode (net_MpLeave, net_FlushEverything) and
-- GuiBank.EnterSpRaceBook(true) (single-player main menu).
local function leave_single_race()
	S.active = false
	S.in_advanced = false
	log("leaving")
	apply_ai_count(false)
	if type(UIGlobals.Multiplayer) == "table" then
		UIGlobals.Multiplayer.LaunchScreen = enum("MpLaunchScreen", "None")
	end
	safe("Splitscreen_Clear", Splitscreen_Clear)
	UIGlobals.splitscreen_primary_pad_original = -1
	UIGlobals.splitscreen_enter = false
	safe("Amax.Options", Amax.Options, nil)
	safe("net_MpLeave", net_MpLeave)
	safe("net_FlushEverything", net_FlushEverything)
	Amax.SetGameMode(UIEnums.GameMode.SinglePlayer)
	if type(Profile) == "table" and is_fn(Profile.LockToPad) then
		safe("Profile.LockToPad", Profile.LockToPad, Profile.GetPrimaryPad())
	end
	safe("rename_tab", rename_tab)
	-- GuiBank.EnterSpRaceBook(true), but navigating with UIScreen.SetNextScreen
	-- directly: this runs right after the lobby's GoScreen(mode select), when
	-- the lobby is already "finished" and GoScreen would refuse.
	safe("Amax.StartCreateStatsOnlyMatchingSession", Amax.StartCreateStatsOnlyMatchingSession)
	UIGlobals.NetworkSessionStarted = false
	safe("Amax.SetUICarToMultiplayer", Amax.SetUICarToMultiplayer, false)
	if type(UIEnums.GameFlowMessage) == "table" then
		safe("Amax.SendMessage", Amax.SendMessage, UIEnums.GameFlowMessage.LoadSPProfileCar)
	end
	-- Leave the way GuiBank.ReturnToStartScreen does: switch the MAIN context
	-- (the multiplayer carousel) to SpMain, then close the carousel app the
	-- lobby lives in, which also drops the queued mode-select screen.
	local main = enum("Context", "Main") or 0
	GoScreen(SP_MAIN, main)
	if is_fn(UIScreen.CancelPopup) then safe("UIScreen.CancelPopup", UIScreen.CancelPopup) end
	safe("ForceCloseScreens", ForceCloseScreens)
	if type(FriendDemand) == "table" then safe("FriendDemand.RetrieveFromServer", FriendDemand.RetrieveFromServer, false) end
	safe("Amax.SetLoadStateIntoUI", Amax.SetLoadStateIntoUI)
	if type(LSP) == "table" then safe("LSP.GetLinkCode", LSP.GetLinkCode) end
	if type(Profile) == "table" then safe("Profile.FlushRemotePictures", Profile.FlushRemotePictures) end
	log("left")
end

-- ---------------------------------------------------------------- garage
-- The online lobby opens the full garage for car choice:
--     UIGlobals.GarageMiniClassFilter = NetRace.GetGarageMiniClassFilters()
--     PushScreen("Shared\\Garage.lua")
-- Garage.lua, with UIGlobals.Multiplayer.InLobby set: lists the multiplayer
-- garage limited to the class filter; A on a car -> Multiplayer.SetGarageCarByID
-- (id) and PopScreen(); B -> PopScreen(). It also tells the network session
-- about the local player (NetRace.ChangeLocalPlayerState / ...Vehicle), which
-- is skipped here because there is no session.
local GARAGE = "Shared\\Garage.lua"

local function class_filter()
	local any = enum("VehicleClass", "ANY")
	local s = UIGlobals.CustomRaceSettings
	local f = {}
	if type(s) == "table" and s.class ~= nil and s.class ~= any then
		f[s.class] = s.class
	elseif any ~= nil then
		f[any] = any
	end
	return f
end

local function open_garage()
	UIGlobals.GarageMiniClassFilter = class_filter()
	if type(UIGlobals.Multiplayer) == "table" then UIGlobals.Multiplayer.InLobby = true end
	S.garage_car = false
	S.garage_colour = 0
	S.garage_open = true
	S.garage_base = (type(GUIBank) == "table" and GUIBank.CurrentContext) or false
	S.lobby_ctx = (is_fn(UIScreen.Context) and UIScreen.Context()) or false
	PushScreen(GARAGE)
	-- The garage hides the online lobby with its "Hide_Lobby" timeline, which
	-- the split-screen lobby doesn't have, and the split-screen lobby's player
	-- cards and race card are runtime clones. End the lobby screen instead
	-- (the garage runs in its own sub-screen context); it is reloaded when the
	-- garage closes without a race.
	if S.lobby_ctx and is_fn(EndScreen) and S.garage_base ~= S.lobby_ctx then
		EndScreen(S.lobby_ctx)
	end
	log("car choice: garage (lobby ctx " .. tostring(S.lobby_ctx) .. " ended, garage ctx "
		.. tostring(S.garage_base) .. ")")
end

local function garage_closed()
	S.garage_open = false
	if type(UIGlobals.Multiplayer) == "table" then
		UIGlobals.Multiplayer.InLobby = false
		UIGlobals.Multiplayer.GarageActive = false
	end
	if S.garage_car then
		S.garage_start = true
		log("garage: car " .. tostring(S.garage_car) .. " picked")
	else
		-- the lobby screen was ended; load it again
		S.relobby = true
		log("garage: closed without a new car")
	end
end

-- The garage keeps each car's paint in GUI.resprays[car_id] = { id_xt, index }
-- (no entry = factory colour) and saves it to the multiplayer profile, read
-- back by GameProfile.GetResprays(true). The race takes a respray id in
-- Splitscreen.players[n].colour_id, the same ids Multiplayer.GetSplitscreenResprays
-- lists (0 = factory colour).
local function respray_entry(t, car)
	if type(t) ~= "table" then return nil end
	local e = t[car]
	if e == nil and type(car) == "number" then e = t[tostring(car)] end
	if type(e) == "table" and type(e.id_xt) == "number" then return e end
	return nil
end

local function garage_respray(car)
	if not M.config.respray then return 0, "off" end
	local e = respray_entry(type(GUI) == "table" and GUI.resprays, car)
	local src = "garage"
	if e == nil and type(GameProfile) == "table" and is_fn(GameProfile.GetResprays) then
		local ok, t = pcall(GameProfile.GetResprays, true)
		if ok then e = respray_entry(t, car); src = "profile" end
	end
	if e == nil or (type(e.index) == "number" and e.index < 0) then return 0, src .. ": factory" end
	return e.id_xt, src .. ": id " .. tostring(e.id_xt) .. " index " .. tostring(e.index)
end

local function respray_listed(id)
	if not (type(Multiplayer) == "table" and is_fn(Multiplayer.GetSplitscreenResprays)) then return "?" end
	local ok, t = pcall(Multiplayer.GetSplitscreenResprays)
	if not ok or type(t) ~= "table" then return "?" end
	local n = 0
	for _, c in pairs(t) do
		n = n + 1
		if type(c) == "table" and c.id == id then return "yes (of " .. tostring(n) .. "+)" end
	end
	return "no (" .. tostring(n) .. " listed)"
end

-- MpSplitscreenCarSelect's SplitscreenGarage_LoadRace, after the car loop.
local function start_race()
	local p = UIGlobals.Splitscreen and UIGlobals.Splitscreen.players and UIGlobals.Splitscreen.players[1]
	if type(p) == "table" then
		p.car_id = S.garage_car
		p.colour_id = S.garage_colour or 0
	end
	if S.garage_colour ~= 0 then
		log("paint " .. tostring(S.garage_colour) .. ", in split-screen list: " .. respray_listed(S.garage_colour))
	end
	S.garage_car = false
	S.garage_colour = 0
	local GFM = UIEnums.GameFlowMessage
	if type(GFM) == "table" then
		safe("SendMessage(StopGameRendering)", Amax.SendMessage, GFM.StopGameRendering)
		safe("SendMessage(StopGameUpdate)", Amax.SendMessage, GFM.StopGameUpdate)
	end
	UIGlobals.Multiplayer.LaunchScreen = UIEnums.MpLaunchScreen.SplitscreenLobby
	if type(UIEnums.ScreenStorage) == "table" then
		safe("StoreScreen", StoreScreen, UIEnums.ScreenStorage.FE_RETURN)
	end
	UIGlobals.Splitscreen.primary_pad = Profile.GetPrimaryPad()
	UIGlobals.Multiplayer.LobbyLoad = true
	UIGlobals.Splitscreen.can_vote = false
	safe("PlaySfxNext", PlaySfxNext)
	safe("StopFrontendMusic", StopFrontendMusic)
	UIGlobals.IsLoading = true
	GoLoadingScreen("Loading\\LoadingMpGame.lua")
	log("race started with car " .. tostring(p and p.car_id))
end

-- ---------------------------------------------------------------- decisions
-- These run under pcall inside the wrappers. They return true when the
-- original call must be skipped.

local ensure_hooks

local function on_open_app(branch, ctx, screen)
	if S.active or S.pending then return false end
	local target = screen
	if target == nil and type(GUI) == "table" and type(GUI.screen_name) == "table" then
		target = GUI.screen_name[branch]
	end
	if norm(target) ~= norm(M.config.entry_screen) then return false end
	local ok, why = can_enter()
	if not ok then
		log("not starting (" .. tostring(why) .. "), opening the normal screen")
		return false
	end
	S.pending = { branch = branch, ctx = ctx, screen = screen }
	log("entry requested")
	return true
end

local function on_frame()
	if S.relobby and S.active and not S.garage_open and is_fn(UIScreen.Context)
		and UIScreen.Context() == 0 then
		S.relobby = false
		-- the lobby's context was ended: load it there again (GoScreen goes
		-- straight to SetNextScreen for an inactive context)
		GoScreen("Multiplayer\\MpSplitscreenLobby.lua", S.lobby_ctx or nil)
		log("lobby reloaded")
		return
	end
	if S.garage_start and S.active and not S.garage_open then
		if type(UIScreen) ~= "table" or not is_fn(UIScreen.Context) or UIScreen.Context() == 0 then
			S.garage_start = false
			local ok, err = pcall(start_race)
			if not ok then log("race start failed: " .. tostring(err)) end
			return
		end
	end
	if type(UIScreen) == "table" and is_fn(UIScreen.Context) and UIScreen.Context() ~= 0 then return end
	if not S.active and M.config.tab_icon ~= nil then
		local ok, err = pcall(patch_tab_icon)
		if not ok then
			S.tab_icon_node = (type(GUI) == "table" and type(GUI.node_id) == "table"
				and GUI.node_id[enum("RwBranch", "DLC")]) or S.tab_icon_node
			log("tab icon error: " .. tostring(err))
		end
	end
	if S.pending then
		local args = S.pending
		S.pending = nil
		local ran, res = pcall(enter_single_race)
		if not ran or not res then
			abort_entry(res)
			-- fall back to what the tab normally does
			local h = S.hooks.OpenApp
			if h then safe("OpenApp (fallback)", h.orig, args.branch, args.ctx, args.screen) end
		end
	elseif not S.active and (M.config.stage or 4) >= 4 and is_fn(OpenApp) then
		local h = S.hooks.OpenApp
		if not h or OpenApp ~= h.wrapper then ensure_hooks() end
	end
end

-- Before every GoScreen (Amax callback): track the current screen.
local function before_go_screen(screen)
	local n = norm(screen)
	if S.active and (n == SCREEN.start or n == SCREEN.spmain) then
		S.active = false
		log("session ended via " .. tostring(screen))
		apply_ai_count(false)
	end
	if n ~= SCREEN.advanced then S.adv_extended = false end
	S.in_advanced = (n == SCREEN.advanced)
	if S.active and (n == SCREEN.prep or n == SCREEN.mploading) then
		apply_ai_count(true)
	end
	-- in a race: loading screen, intro screens, HUD, pause...
	local in_race = false
	if n == SCREEN.mploading then in_race = true
	elseif n ~= nil and str_lower and str_gsub then
		in_race = (str_gsub(n, "^ingame\\.*$", "") == "")
	end
	S.in_hud = in_race
end

-- HUD.lua Init, per player:
--   if IsSplitScreen() then   Perks_MainHUD: SetXtVar("bender", 0), moved for 2/4 players
--   else                      CloneXtGadgetByName("hud_objects", "Perks_Dummy")
-- With one player the split-screen branch leaves a flat weapon display at the
-- side. Do what the normal branch does instead: keep the 3D bend and clone the
-- Perks_Dummy anchor the weapon slots behind the car attach to.
local function on_set_xt_var(node, var, value)
	if not (S.active and S.in_hud and M.config.full_hud) then return false end
	if var ~= "bender" or value ~= 0 then return false end
	if type(UIButtons) == "table" and is_fn(UIButtons.CloneXtGadgetByName) then
		UIButtons.CloneXtGadgetByName("hud_objects", "Perks_Dummy")
	end
	S.slots_fixed = S.slots_fixed + 1
	log("HUD: weapon slots behind the car (split-screen flat display skipped)")
	return true
end

-- Rear-view mirror. HUD.lua, normal race:
--   before the per-player loop:  clone "Mirror_Copy_Read_On"
--   per player:                  clone "Mirror_Root" -> GUI.mirrorID
--   after the loop:              clone Mirror_Copy_State_On, Mirror_ImageL_Copy,
--                                Mirror_ImageR_Copy, Mirror_Copy_State_Off under `mirror`
-- Split-screen clones "Mirror_Root_SS" instead and skips the rest.
local MIRROR_COPIES = { "Mirror_Copy_State_On", "Mirror_ImageL_Copy", "Mirror_ImageR_Copy", "Mirror_Copy_State_Off" }

local function mirror_wanted(name)
	return name == "Mirror_Root_SS" and S.active and S.in_hud and M.config.mirror
end

-- returns the gadget name to clone instead, or nil
local function before_clone(orig, bank, name)
	if not mirror_wanted(name) then return nil end
	orig(bank, "Mirror_Copy_Read_On")
	return "Mirror_Root"
end

local function mirror_finish(id)
	if type(GUI) == "table" then GUI.mirrorID = id end
	local parent = mirror
	if parent == nil then
		log("HUD: career mirror cloned, but no `mirror` node for its copies")
		return
	end
	local J = enum("Justify", "TopCentre")
	local N = enum("Justify", "None")
	for i = 1, 4 do
		local cid = UIButtons.CloneXtGadgetByName("hud_objects", MIRROR_COPIES[i])
		if cid ~= nil and is_fn(UIButtons.SetParent) then
			UIButtons.SetParent(cid, parent, (i == 1 or i == 4) and N or J)
		end
	end
	log("HUD: career rear-view mirror")
end

-- HUD.lua (split-screen branch) clones "Ss_RaceLine_Main" and stretches it
-- to the screen width. Hide it in Single Race unless race_line is on.
local function after_clone(bank, name, id)
	if not (S.active and S.in_hud) or M.config.race_line then return end
	if name ~= "Ss_RaceLine_Main" or id == nil then return end
	if type(UIButtons) == "table" and is_fn(UIButtons.SetActive) then
		UIButtons.SetActive(id, false)
		log("HUD: split-screen race line hidden")
	end
end

-- After every GoScreen (Amax callback): B in the lobby has just queued the
-- multiplayer mode-select screen; replace it with the single-player menu.
local function after_go_screen(screen)
	local n = norm(screen)
	if S.active and (n == SCREEN.modeselect or n == SCREEN.signin) then
		local ok, err = pcall(leave_single_race)
		if not ok then
			log("leave failed: " .. tostring(err))
			S.active = false
		end
	end
end

-- ---------------------------------------------------------------- hooks
local function install_hooks()
	local stage = M.config.stage or 4

	if stage >= 2 then
		hook("FrameUpdate_Wrapper", "FrameUpdate_Wrapper", function(h)
			return function(dt, a, b)
				pcall(trace, "FrameUpdate_Wrapper", "in")
				local ok, err = pcall(on_frame)
				if not ok then log("frame hook error: " .. tostring(err)) end
				local r1, r2 = h.orig(dt, a, b)
				if S.in_advanced and not S.adv_extended then
					local ok2, err2 = pcall(extend_ai_spinner)
					if not ok2 then log("AI count option error: " .. tostring(err2)) end
				end
				pcall(trace, "FrameUpdate_Wrapper", "out")
				return r1, r2
			end
		end)
	end

	if stage >= 3 then
		hook("IsSplitScreen", "IsSplitScreen", function(h)
			return function()
				pcall(trace, "IsSplitScreen", "in")
				if S.active and S.in_advanced and M.config.unlock_ai_count then
					return false
				end
				local r = h.orig()
				pcall(trace, "IsSplitScreen", "out")
				return r
			end
		end)
	end

	if stage >= 4 and type(UIButtons) == "table" then
		hook_in("SetXtVar", UIButtons, "UIButtons.", "SetXtVar", function(h)
			return function(node, var, value, a, b)
				local ok, skip = pcall(on_set_xt_var, node, var, value)
				if ok and skip then return end
				if not ok then log("SetXtVar hook error: " .. tostring(skip)) end
				return h.orig(node, var, value, a, b)
			end
		end)
	end

	if stage >= 4 and type(UIButtons) == "table" then
		hook_in("CloneXtGadgetByName", UIButtons, "UIButtons.", "CloneXtGadgetByName", function(h)
			return function(bank, name, a, b, c)
				local ok0, sub = pcall(before_clone, h.orig, bank, name)
				if not ok0 then log("CloneXtGadgetByName (mirror) error: " .. tostring(sub)); sub = nil end
				local id, r2, r3 = h.orig(bank, sub or name, a, b, c)
				if sub then
					local okm, errm = pcall(mirror_finish, id)
					if not okm then log("mirror error: " .. tostring(errm)) end
				end
				local ok, err = pcall(after_clone, bank, name, id)
				if not ok then log("CloneXtGadgetByName hook error: " .. tostring(err)) end
				return id, r2, r3
			end
		end)
	end

	if stage >= 4 then
		hook("PopScreen", "PopScreen", function(h)
			return function(a, b, c)
				local r1, r2 = h.orig(a, b, c)
				local closed = S.garage_open
				if closed and S.garage_base and type(GUIBank) == "table" and type(GUIBank.CurrentContext) == "number" then
					closed = GUIBank.CurrentContext <= S.garage_base   -- not a sub-screen of the garage
				end
				if closed then
					local ok, err = pcall(garage_closed)
					if not ok then log("garage close error: " .. tostring(err)) end
				end
				return r1, r2
			end
		end)
		if type(Multiplayer) == "table" then
			hook_in("SetGarageCarByID", Multiplayer, "Multiplayer.", "SetGarageCarByID", function(h)
				return function(id, a, b)
					if S.garage_open then
						S.garage_car = id
						local ok, c, how = pcall(garage_respray, id)
						if ok then
							S.garage_colour = c
							log("garage paint (" .. tostring(how) .. ")")
						else
							S.garage_colour = 0
							log("garage paint error: " .. tostring(c))
						end
					end
					return h.orig(id, a, b)
				end
			end)
		end
		if type(NetRace) == "table" then
			hook_in("ChangeLocalPlayerState", NetRace, "NetRace.", "ChangeLocalPlayerState", function(h)
				return function(a, b, c)
					if S.active then return end   -- no network session in Single Race
					return h.orig(a, b, c)
				end
			end)
			hook_in("ChangeLocalPlayerVehicle", NetRace, "NetRace.", "ChangeLocalPlayerVehicle", function(h)
				return function(a, b, c)
					if S.active then return end
					return h.orig(a, b, c)
				end
			end)
		end
	end

	if stage >= 4 then
		hook("OpenApp", "OpenApp", function(h)
			return function(branch, ctx, screen, a, b)
				pcall(trace, "OpenApp", "in " .. tostring(branch))
				local ok, skip = pcall(on_open_app, branch, ctx, screen)
				if ok and skip then
					if not is_fn(FrameUpdate_Wrapper) then pcall(on_frame) end
					return
				end
				if not ok then log("OpenApp hook error: " .. tostring(skip)) end
				return h.orig(branch, ctx, screen, a, b)
			end
		end)
	end
end

ensure_hooks = function()
	local ok, err = pcall(install_hooks)
	if not ok then log("hook install failed: " .. tostring(err)) end
end

-- ---------------------------------------------------------------- Amax plugin API
-- Amax calls these around every GoScreen / PushScreen.
-- The lobby's A -> GoScreen(car select). Open the garage instead and make
-- the game's GoScreen decline (it refuses when the screen is "finished");
-- the lobby is un-finished again in Post_GoScreen.
local function maybe_open_garage(screen)
	if not (S.active and M.config.career_garage and norm(screen) == SCREEN.carselect) then return end
	if S.garage_open or type(GUI) ~= "table" or not is_fn(PushScreen) then return end
	open_garage()
	local ctx = is_fn(UIScreen.Context) and UIScreen.Context() or nil
	local g = GUI
	if ctx ~= nil and type(ContextTable) == "table" and type(ContextTable[ctx]) == "table"
		and type(ContextTable[ctx].GUI) == "table" then
		g = ContextTable[ctx].GUI
	end
	if g.finished ~= true then
		g.finished = true
		S.blocked_gui = g
	end
end

function M.GoScreen(screen, _ctx)
	if (M.config.stage or 4) < 1 then return end
	log("GoScreen " .. tostring(screen))
	local okg, errg = pcall(maybe_open_garage, screen)
	if not okg then log("garage open failed: " .. tostring(errg)) end
	local ok, err = pcall(before_go_screen, screen)
	if not ok then log("GoScreen callback error: " .. tostring(err)) end
	pcall(ensure_hooks)
	if norm(screen) == SCREEN.spmain then
		S.tab_icon_node = false
		pcall(rename_tab)
	end
end

function M.Post_GoScreen(screen, _ctx)
	if (M.config.stage or 4) < 1 then return end
	if S.blocked_gui then
		S.blocked_gui.finished = false
		S.blocked_gui = false
	end
	local ok, err = pcall(after_go_screen, screen)
	if not ok then log("Post_GoScreen callback error: " .. tostring(err)) end
end

function M.PushScreen(screen)
	if (M.config.stage or 4) < 1 then return end
	if S.active and norm(screen) == SCREEN.advanced then S.in_advanced = true end
end

function M.init()
	log("loading v" .. tostring(M.info.version) .. ", stage " .. tostring(M.config.stage)
		.. ", probe " .. (probe_log and "on" or "off") .. ", AI override " .. (set_ai and "available" or "MISSING"))
	apply_ai_count(false)
	if (M.config.stage or 4) >= 1 then
		ensure_hooks()
		pcall(rename_tab)
	end
	log("loaded")
	return true
end

return M
