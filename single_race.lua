--[[
  single_race.lua -- AMAX plugin for Blur (PC)

  A solo "Single Race": a Custom Game against AI, reusing the Split Screen flow
  with exactly one local player.  Entered from the Unlocks tab of the main menu,
  which is hijacked.

  Structure (the game's own):

      Unlocks --> MpSplitscreenLobby ---[Change Settings]--> MpCustomRace
                        |   ^                                     |
                        |   +-------------- Confirm / Back -------+
                        |
                        +--[Next]--> MpSplitscreenCarSelect --[Next]--> race
                        |
                      [Back]--> single-player main menu

  Redirected only:
    * entry (Unlocks replaces the pad prompt and the Playlists/Custom Game choice)
    * Back out of the lobby (its target, MpModeSelect, cannot proceed with one player)

  Also:
    * one viewport throughout -- the engine keeps four viewports in splitscreen
      mode regardless of player count, which quartered the car select and left
      dividers behind after quitting a race
    * the lobby's three unused player frames are hidden (it always clones four)
]]

local M = {}

M.info = {
	name = "Single Race",
	description = "Solo Custom Game against AI, entered from the Unlocks tab.",
	version = 1.1,
}

local DLC_SCREEN  = "SinglePlayer\\SpDlcEntry.lua"
local CUSTOM_RACE = "Multiplayer\\Shared\\MpCustomRace.lua"
local CAR_SELECT  = "Multiplayer\\MpSplitscreenCarSelect.lua"
local LOBBY       = "Multiplayer\\MpSplitscreenLobby.lua"
local MODE_SELECT = "Multiplayer\\Shared\\MpModeSelect.lua"
local SIGN_IN     = "Multiplayer\\MpSplitscreenSignIn.lua"
local MP_MENU     = "Multiplayer\\MpMain.lua"
local MAIN_MENU   = "SinglePlayer\\SpMain.lua"

local CFG = {
	force_ai        = true,      -- a one-racer grid ends at once (last-racer rule), so AI must be on
	ai_level        = "Medium",  -- UIEnums.MpAI key; ignored if that enum is missing
	hide_empty_slots = true,     -- hide the lobby's unused player frames
	car_select      = "split",     -- "garage" = career-style garage step, "split" = the splitscreen car select
	exit_to         = "main",    -- "main" = single-player menu, "multiplayer" = multiplayer menu
	verbose         = true,
}

M.config = CFG   -- exposed so the car step can be switched without editing the file

local installed   = false
local orig_set_next
local orig_clone
local warned_ui   = false
local screen_logs = 0
local lobby_frames = 0

local active       = false
local exit_pending = false
local warned_close = false
local nav_count = 0

--------------------------------------------------------------------------------
-- logging
--------------------------------------------------------------------------------

local function log(fmt, ...)
	local ok, msg = pcall(string.format, fmt, ...)
	if not ok then msg = tostring(fmt) end
	msg = "[single_race] " .. msg
	if type(print_api) == "function" then
		pcall(print_api, msg)
	elseif type(print) == "function" then
		pcall(print, msg)
	end
end

--------------------------------------------------------------------------------
-- helpers
--------------------------------------------------------------------------------

local function ensure_chunk(global_name, chunk_path)
	if _G[global_name] ~= nil then
		return true
	end
	if type(UISystem) == "table" and type(UISystem.LoadLuaScript) == "function" then
		pcall(UISystem.LoadLuaScript, chunk_path)
	end
	return _G[global_name] ~= nil
end

local function ai_enum(name)
	if type(UIEnums) == "table" and type(UIEnums.MpAI) == "table" then
		return UIEnums.MpAI[name]
	end
	return nil
end

local function one_viewport()
	if type(Amax) == "table" and type(Amax.SetNumViewports) == "function" then
		pcall(Amax.SetNumViewports, 1)
	end
end

-- Leave for the main menu.
--
-- The game never navigates to SpMain from here: CloseApp() *ends* the app's
-- screen (EndActive -> EndScreen / Outro timeline) and lets the carousel under
-- it show again, so there is no SetNextScreen to observe. Detect the state
-- change instead: closing the app either ends a screen, switches context, or
-- makes the main-context screen active.
local function call_ok(fn, ...)
	if type(fn) ~= "function" then return false end
	local ok = pcall(fn, ...)
	return ok
end

local function screen_ctx()
	if type(UIScreen) == "table" and type(UIScreen.Context) == "function" then
		local ok, c = pcall(UIScreen.Context)
		if ok then return c end
	end
	return nil
end

local function main_screen_active()
	if type(UIScreen) ~= "table" or type(ContextTable) ~= "table"
		or type(UIEnums) ~= "table" or type(UIEnums.Context) ~= "table" then
		return nil
	end
	local ok, res = pcall(function()
		local main = ContextTable[UIEnums.Context.Main].GUI
		return UIScreen.GetScreenActive(main.active_context)
	end)
	if ok then return res end
	return nil
end

local exit_phase, exit_frames

local function leave_to_main_menu()
	-- CloseApp() ends the app's screen and reveals the carousel underneath, but
	-- doing that while SpMain still thinks its app is open leaves the carousel
	-- stuck (splayed tabs, dead input). So close the app first, then rebuild the
	-- main menu on a later frame, once the multiplayer context is gone.
	exit_phase  = "closing"
	exit_frames = 0
	return MP_MENU
end

-- Called every frame by the game (FrameUpdate_Wrapper).
local function poll_exit()
	if exit_phase == nil then return end
	exit_frames = (exit_frames or 0) + 1

	if exit_phase == "closing" then
		if type(ForceCloseApp) ~= "function" then return end
		local ok, err = pcall(ForceCloseApp)
		if ok then
			log("closed the multiplayer app")
			exit_phase = "reopen"
		else
			log("ForceCloseApp failed: %s", tostring(err))
			exit_phase = nil
		end
		return
	end

	if exit_phase == "reopen" and exit_frames > 6 then
		-- the multiplayer context is gone; load the main menu fresh
		exit_phase = nil
		if type(orig_set_next) == "function" then
			local ctx = nil
			if type(ContextTable) == "table" and type(UIEnums) == "table"
				and type(UIEnums.Context) == "table" then
				local main = ContextTable[UIEnums.Context.Main]
				if type(main) == "table" and type(main.GUI) == "table" then
					ctx = main.GUI.active_context
				end
			end
			log("reopening the main menu")
			if ctx ~= nil then
				pcall(orig_set_next, MAIN_MENU, ctx)
			else
				pcall(orig_set_next, MAIN_MENU)
			end
		end
	end
end

local function player_count()
	if type(UIGlobals) == "table" and type(UIGlobals.Splitscreen) == "table"
		and type(UIGlobals.Splitscreen.players) == "table" then
		return #UIGlobals.Splitscreen.players
	end
	return 1
end

--------------------------------------------------------------------------------
-- lobby: hide the player frames the lobby clones but does not use
--------------------------------------------------------------------------------

local function install_clone_hook()
	if orig_clone or type(UIButtons) ~= "table" then
		return
	end
	if type(UIButtons.CloneXtGadgetByName) ~= "function" then
		return
	end

	orig_clone = UIButtons.CloneXtGadgetByName
	log("hooked CloneXtGadgetByName for lobby frames")
	UIButtons.CloneXtGadgetByName = function(screen, name, ...)
		local node = orig_clone(screen, name, ...)
		if CFG.hide_empty_slots and active and name == "frame"
			and type(screen) == "string"
			and screen:find("MpSplitscreenLobby", 1, true) then
			lobby_frames = lobby_frames + 1
			local want = player_count()
			if want < 1 then want = 1 end
			if lobby_frames > want and node ~= nil then
				pcall(UIButtons.SetActive, node, false)
				log("hid lobby frame %d", lobby_frames)
			end
		end
		return node
	end
end

--------------------------------------------------------------------------------
-- entering the mode
--------------------------------------------------------------------------------

local function start_single_race()
	ensure_chunk("net_MpEnter", "Screens\\NetworkBank.lua")
	ensure_chunk("Mp_ResetCustomRace", "Screens\\MpGuiBank.lua")

	local pad = Profile.GetPrimaryPad()
	if type(pad) ~= "number" or pad < 0 then
		log("no primary pad (%s) - leaving the Unlocks screen alone", tostring(pad))
		return false
	end

	UIGlobals.splitscreen_enter = true
	UIGlobals.splitscreen_primary_pad_original = pad
	UIGlobals.Splitscreen.players = { { pad = pad, car_id = 0, colour_id = 0 } }
	UIGlobals.Splitscreen.pad_to_player = { [pad] = 1 }

	if type(net_MpEnter) ~= "function" then
		log("net_MpEnter missing - NetworkBank did not load")
		return false
	end
	net_MpEnter(UIEnums.GameMode.SplitScreen)
	if type(net_SetRichPresence) == "function" and UIEnums.RichPresence then
		pcall(net_SetRichPresence, UIEnums.RichPresence.SplitScreen)
	end

	if type(Mp_ResetCustomRace) == "function" then
		Mp_ResetCustomRace()
	end
	if type(Multiplayer) == "table" and type(Multiplayer.SplitscreenResetScores) == "function" then
		pcall(Multiplayer.SplitscreenResetScores)
	end
	local settings = UIGlobals.CustomRaceSettings
	if type(settings) ~= "table" then
		log("CustomRaceSettings missing")
		return false
	end
	settings.num_players = 1
	if CFG.force_ai then
		local level = ai_enum(CFG.ai_level)
		if level ~= nil then
			settings.ai = level
		end
	end

	net_MpEnterPlayMode(UIEnums.PlayMode.CustomRace)
	Amax.SetupRace(settings)
	one_viewport()

	active = true
	lobby_frames = 0
	log("players=%d ai=%s -> lobby", #UIGlobals.Splitscreen.players, tostring(settings.ai))
	return true
end

--------------------------------------------------------------------------------
-- navigation
--------------------------------------------------------------------------------

local orig_frame_update
local poll_garage -- defined with the garage step below
local function install_frame_hook()
	if orig_frame_update or type(FrameUpdate_Wrapper) ~= "function" then
		return
	end
	orig_frame_update = FrameUpdate_Wrapper
	FrameUpdate_Wrapper = function(ctx, ...)
		pcall(poll_exit)
		pcall(poll_garage)
		return orig_frame_update(ctx, ...)
	end
	log("hooked FrameUpdate_Wrapper")
end

--------------------------------------------------------------------------------
-- car step: the garage instead of the splitscreen car select
--------------------------------------------------------------------------------

-- The LAN lobby opens the garage with just two calls (MpLobby):
--   UIGlobals.GarageMiniClassFilter = NetRace.GetGarageMiniClassFilters()
--   PushScreen("Shared\\Garage.lua")
-- Exiting it returns to the lobby, so the race is started from here by
-- replicating SplitscreenGarage_LoadRace (MpSplitscreenCarSelect).
local garage_state, garage_before, garage_gui

local function garage_car_id()
	if type(Garage_GetSelectedCar) ~= "function" then return nil end
	local ok, car = pcall(Garage_GetSelectedCar)
	if not ok or car == nil then return nil end
	if type(car) == "table" then
		return car.id or car.car_id or car.carId
	end
	if type(car) == "number" then return car end
	return nil
end

local function start_race_from_garage()
	local id = garage_car_id()
	if id ~= nil and type(UIGlobals) == "table" and type(UIGlobals.Splitscreen) == "table"
		and type(UIGlobals.Splitscreen.players) == "table" and UIGlobals.Splitscreen.players[1] then
		UIGlobals.Splitscreen.players[1].car_id = id
		UIGlobals.Splitscreen.players[1].colour_id = 0
		log("garage car id = %s", tostring(id))
	end
	if id == nil then
		log("garage closed without a readable car; using the current pick")
	end

	-- the tail of SplitscreenGarage_LoadRace
	if type(Amax) == "table" and type(Amax.SendMessage) == "function" and type(UIEnums) == "table"
		and type(UIEnums.GameFlowMessage) == "table" then
		pcall(Amax.SendMessage, UIEnums.GameFlowMessage.StopGameRendering)
		pcall(Amax.SendMessage, UIEnums.GameFlowMessage.StopGameUpdate)
	end
	if type(UIGlobals.Multiplayer) == "table" and type(UIEnums) == "table"
		and type(UIEnums.MpLaunchScreen) == "table" then
		UIGlobals.Multiplayer.LaunchScreen = UIEnums.MpLaunchScreen.SplitscreenLobby
	end
	if type(StoreScreen) == "function" and type(UIEnums) == "table"
		and type(UIEnums.ScreenStorage) == "table" and type(UIScreen) == "table"
		and type(UIScreen.GetCurrentScreen) == "function" then
		pcall(StoreScreen, UIEnums.ScreenStorage.FE_RETURN, UIScreen.GetCurrentScreen())
	end
	if type(UIGlobals.Splitscreen) == "table" then
		UIGlobals.Splitscreen.primary_pad = Profile.GetPrimaryPad()
		if type(UIEnums) == "table" and type(UIEnums.PlayMode) == "table"
			and type(Amax) == "table" and type(Amax.GetPlayMode) == "function" then
			local ok, mode = pcall(Amax.GetPlayMode)
			UIGlobals.Splitscreen.can_vote = ok and (mode == UIEnums.PlayMode.Playlist) or false
		end
	end
	if type(UIGlobals.Multiplayer) == "table" then
		UIGlobals.Multiplayer.LobbyLoad = true
	end
	if type(PlaySfxNext) == "function" then pcall(PlaySfxNext) end
	if type(StopFrontendMusic) == "function" then pcall(StopFrontendMusic) end
	UIGlobals.IsLoading = true
	if type(GoLoadingScreen) ~= "function" then
		log("GoLoadingScreen missing; cannot start the race")
		return
	end
	pcall(GoLoadingScreen, "Loading\\LoadingMpGame.lua")
	log("starting the race from the garage")
end

local function open_garage()
	if type(PushScreen) ~= "function" then
		log("PushScreen missing; falling back to the car select screen")
		return false
	end
	if type(NetRace) == "table" and type(NetRace.GetGarageMiniClassFilters) == "function" then
		local ok, filters = pcall(NetRace.GetGarageMiniClassFilters)
		if ok and filters ~= nil then
			UIGlobals.GarageMiniClassFilter = filters
		end
	end
	garage_before = _G.GUI
	garage_gui = nil
	garage_state = "opening"
	local ok, err = pcall(PushScreen, "Shared\\Garage.lua")
	if not ok then
		garage_state = nil
		log("garage push failed: %s", tostring(err))
		return false
	end
	return true
end

-- Runs every frame: notice the garage opening, then notice it closing and start
-- the race. GUI is the current screen's table, so it identifies the screen.
poll_garage = function()
	if garage_state == "opening" then
		if type(GUI) == "table" and GUI ~= garage_before then
			garage_gui = GUI
			garage_state = "open"
			log("garage opened")
		end
	elseif garage_state == "open" then
		if type(GUI) == "table" and GUI ~= garage_gui then
			garage_state = nil
			start_race_from_garage()
		end
	end
end
-- returns target[, context]
local function route(name)
	-- UIButtons is a Lua table created by GuiBank, which can load after this
	-- plugin starts, so retry the hook on every navigation until it sticks.
	install_clone_hook()
	install_frame_hook()

	if name == DLC_SCREEN then
		local started = start_single_race()
		return started and LOBBY or DLC_SCREEN
	end

	if not active then
		return name
	end

	if name == MAIN_MENU or name == MP_MENU then
		active = false
		return name
	end

	-- Behind the lobby sit the mode-select and pad-prompt screens, which cannot
	-- proceed with one player: leaving the mode is what Back must do there.
	if name == MODE_SELECT or name == SIGN_IN then
		active = false
		return leave_to_main_menu() or false
	end

	if name == LOBBY then
		lobby_frames = 0          -- the lobby is about to rebuild its player frames
	end

	-- the lobby's "Next" asks for the splitscreen car select; use the garage
	if name == CAR_SELECT and CFG.car_select == "garage" then
		if open_garage() then
			return false          -- handled: the garage is a pushed screen
		end
	end

	if name == CAR_SELECT then
		one_viewport()
		return name
	end

	one_viewport()
	return name
end

local function install()
	if installed then return true end
	if type(UIScreen) ~= "table" or type(UIScreen.SetNextScreen) ~= "function" then
		return false
	end

	orig_set_next = UIScreen.SetNextScreen
	UIScreen.SetNextScreen = function(name, ...)
		local ok, routed = pcall(route, name)
		local target
		if ok then
			if routed == false then
				return                    -- handled inside CloseCurrentApp
			end
			target = routed or name
		else
			log("route failed: %s", tostring(routed))
			target = name
		end
		nav_count = nav_count + 1
		return orig_set_next(target, ...)
	end

	install_clone_hook()
	install_frame_hook()

	installed = true
	log("installed; the Unlocks tab now opens a Single Race lobby")
	return true
end

--------------------------------------------------------------------------------
-- plugin interface
--------------------------------------------------------------------------------

function M.init()
	if not install() then
		log("UI Lua state not ready yet; waiting for the first screen change")
	end
	return true
end

function M.GoScreen(screen, _opts)
	if not installed and not install() and not warned_ui then
		warned_ui = true
		log("UIScreen is not reachable from this Lua state - this plugin needs")
		log("the game's UI state (see README: use the lua_load patch instead).")
	end
	if CFG.verbose and screen_logs < 12 then
		screen_logs = screen_logs + 1
		log("screen: %s", tostring(screen))
	end
end

return M
