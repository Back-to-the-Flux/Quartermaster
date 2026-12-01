-- Quartermaster 2.17.1 - part of the Hoarder Deluxe collection (Dragon's Dogma 2, REFramework Lua)
-- Formerly "StorageStacker"; its settings (StorageStacker.json) are carried over on first run.
-- At home or inn storage, a panel beside the storage screen manages each party member's LOADOUT (keep amounts).
-- Deposit: the hotkey (F6 by default) puts the selected member's items into storage where storage already has a
-- stack, keeping the loadout amounts. Withdraw: it restocks the selected member up to those amounts.
-- Ctrl + hotkey does the whole party. Everyone uses the read-only "Default" loadout (keeps nothing) unless given their
-- own; "(none)" leaves a member out. Loadouts, amounts and locks are set on the panel; the REFramework menu only has
-- settings (hotkey, panel on/off, rotting food, tabs).
-- Only Curatives, Implements, Materials and Valuables are managed; equipment and anything else is never touched.
--
-- How it works (each piece was found with in-game probes during development; see the project notes):
--   * Stacks: app.ItemManager.StorageDict (Dictionary<CharacterID, List<StorageMasterData>>), read through the
--     StorageMasterData getters (get_ItemId / get_Num / get_StorageId / get_IsEquipped). The player is CharacterID
--     2891076981, the storage box is 65535. Counts come from ItemManager:getHaveNum(item, holder).
--   * Moves use number-only calls: deleteItem(item, count, from), getItem(item, count, to) and
--     setupPassItemDecayData(item, count, from, to, true), which carries rot timers over like a hand deposit.
--   * The storage screen's grid (GUI "ui060301_00") keeps references to the stacks it shows. After every move the
--     mod rebuilds it like the game does after a hand deposit: setGoodsList_WareHouseIn(), then setupItemSlotMixMat2/1,
--     setupItemSlotReturn, setupItemSlotKeep, setupItemSlot, inside the grid's own update().
--   * Storage is open when the grid GUI "ui060301_00" draws, is not a shop (ShopId -1) and its DispType is
--     Warehouse_In (Deposit) or Warehouse_Out (Withdraw); the item inventory uses the same grid with DispType Inventry.
--     The selected member is the grid's get_SelectedCharaID(), in both screens.
--   * Every move is checked: the carried count must drop and the storage count rise by the same amount.
-- Quest and unique key items (ItemCommonParam._Attr bit 0x04) are never managed either.
-- Item tabs: ItemCommonParam._Category 0 = Curatives/Implements (split by ItemDataParam._SubCategory: 0-1 Curatives,
-- other Implements), 1 = Materials, 2 = Valuables. Everything else (3 = gear) is never managed.
-- Also skipped: items with an equipped copy, the equipped lantern, blacklisted items, tabs turned off, and rotting
-- food when that is turned off.

local MOD = "Quartermaster"
local COLLECTION = "Hoarder Deluxe"
local VERSION = "2.17.1"
local CONFIG_FILE = MOD .. ".json"
local OLD_CONFIG_FILE = "StorageStacker.json" -- settings file of the former name
local PLAYER_ID = 2891076981
local STORAGE_ID = 65535
local FRAMES_BETWEEN_MOVES = 3
local GRID_GUI = "ui060301_00"
local TAB_ORDER = { "Curatives", "Implements", "Materials", "Valuables" }
-- ItemCommonParam._Attr bit 0x04 marks quest and unique key items (Provisioner's Note, Records of Treatment,
-- Makeshift Vault Key, Missive to the Captain, Howling Blizzard, Nation's Death Knell, Eternal Ferrystone,
-- Wyrmslife Crystal; item dump 2026-11-22). Those are never managed, like equipment.
local ATTR_SPECIAL = 0x04

-- Settings (reframework/data/Quartermaster.json).
--   Blacklist: item ID (text) -> name; never deposited.
--   TabOff: tab name -> true; that tab is never deposited.
--   Loadouts: loadout name -> { v = 1, items = { [item ID text] = { n = target, name = name } } }
--   Active: character ID (text) -> loadout name.
--   Keep: the 1.3 keep amounts; migrated into a loadout named "Default" for the Arisen, then cleared.
local config = { Hotkey = 0x75, DepositRotting = true,
    ShowPanel = true, PanelX = 0.008, PanelY = 0.15, PanelCollapsed = false, PanelLayout = 2,
    Blacklist = {}, TabOff = {}, Keep = {}, Loadouts = {}, Active = {}, Unlocked = {} }
local function save_config() json.dump_file(CONFIG_FILE, config) end
do
    local loaded = json.load_file(CONFIG_FILE)
    local migrated = false
    if type(loaded) ~= "table" then
        loaded = json.load_file(OLD_CONFIG_FILE)
        migrated = type(loaded) == "table"
    end
    if type(loaded) == "table" then
        for k, v in pairs(loaded) do if config[k] ~= nil and type(v) == type(config[k]) then config[k] = v end end
    end
    if migrated then save_config() end -- the old file is left in place, untouched
end
do
    local loaded = json.load_file(CONFIG_FILE)
    if type(loaded) == "table" and (type(loaded.PanelLayout) ~= "number" or loaded.PanelLayout < 2) then
        config.PanelX, config.PanelY, config.PanelLayout = 0.008, 0.15, 2
        save_config()
    end
end
local PANEL_W, PANEL_H = 300, 620 -- at 1080p; scaled with the screen height

-- 1.3 -> 2.0: per-item keep amounts become the "Default" loadout, used by the Arisen.
do
    local moved = false
    for k, v in pairs(config.Keep) do
        if type(v) == "table" and type(v.n) == "number" and v.n > 0 then
            config.Loadouts["Default"] = config.Loadouts["Default"] or { v = 1, items = {} }
            config.Loadouts["Default"].items[k] = { n = math.floor(v.n), name = v.name }
            moved = true
        end
    end
    if moved then
        if config.Active[tostring(PLAYER_ID)] == nil then config.Active[tostring(PLAYER_ID)] = "Default" end
        config.Keep = {}
        save_config()
    end
    for name, l in pairs(config.Loadouts) do
        if type(l) ~= "table" then config.Loadouts[name] = nil
        elseif type(l.items) ~= "table" then l.items = {} end
    end
end

local state = {
    pending = false,     -- a stash was requested; starts on the next game update
    job = nil,           -- the running stash
    preview = nil, preview_skipped = nil,
    result = nil,
    errors = {},
    notice = nil, notice_until = 0,
    binding = false,
    menu_open = false,
}

---------------------------------------------------------------------------------------------------
-- Game access
---------------------------------------------------------------------------------------------------
local im_t = sdk.find_type_definition("app.ItemManager")
local function method(sig) return im_t and im_t:get_method(sig) end
local m_delete = method("deleteItem(System.Int32, System.Int32, app.CharacterID)")
local m_add = method("getItem(System.Int32, System.Int32, app.CharacterID)")
local m_decay = method("setupPassItemDecayData(System.Int32, System.Int32, app.CharacterID, app.CharacterID, System.Boolean)")
local m_lantern = method("getEquipLanternStorageId(app.CharacterID)")
local m_have = method("getHaveNum(System.Int32, app.CharacterID)")
local m_item_data = method("getItemData(System.Int32)")
local m_members = method("getStorageMembers")
local gui_base_t = sdk.find_type_definition("app.GUIBase")
local m_item_name = gui_base_t and gui_base_t:get_method("getItemName(System.Int32)")
local m_chara_name = gui_base_t and gui_base_t:get_method("getName(app.CharacterID)")

local grid_t = sdk.find_type_definition("app.ui060301_00")
local m_grid_rebuild = grid_t and grid_t:get_method("setGoodsList_WareHouseIn")
local m_grid_update = grid_t and grid_t:get_method("update")
local m_slot_chain = {}
for _, sig in ipairs({ "setupItemSlotMixMat2()", "setupItemSlotMixMat1()", "setupItemSlotReturn()",
    "setupItemSlotKeep()", "setupItemSlot()" }) do
    local m = grid_t and grid_t:get_method(sig)
    if m then m_slot_chain[#m_slot_chain + 1] = m end
end

local function im() return sdk.get_managed_singleton("app.ItemManager") end

local function call0(obj, name)
    local ok, v = pcall(obj.call, obj, name)
    if ok then return v end
    return nil
end

-- What the storage grid shows. makeItemGrid(CharacterID, ...): a character in Deposit, the storage box in Withdraw.
local selected = { id = nil, holder = nil }
do
    local t = sdk.find_type_definition("app.GUIBase.ItemGrid2Ref")
    if t then
        for _, m in ipairs(t:get_methods()) do
            local okp, first = pcall(function()
                for _, pt in ipairs(m:get_param_types()) do return pt:get_full_name() end
            end)
            if m:get_name() == "makeItemGrid" and okp and first == "app.CharacterID" then
                pcall(sdk.hook, m, function(args)
                    local ok, id = pcall(function() return sdk.to_int64(args[3]) & 0xFFFFFFFF end)
                    if ok and id ~= 0 then
                        selected.holder = id
                        if id ~= STORAGE_ID then selected.id = id end
                    end
                end, nil)
            end
        end
    end
end
-- 2.8.0: the storage screen's get_SelectedCharaID() is the member highlighted in its party list, in Deposit AND
-- Withdraw (probe 2026-11-24: followed Arisen/Serafina/Diamonds/Bellemy clicks exactly). Before that, Withdraw's
-- selection was thought unreadable (CharaIDOnWarehouseOut is a placeholder). Falls back to the Deposit grid owner.
local screen_selected = function() return nil end -- defined with the storage screen code
local function source_id() return (state.menu_open and screen_selected()) or selected.id or PLAYER_ID end
local party_ids -- defined below
local function screen_mode()
    if not state.menu_open then return nil end
    if selected.holder == STORAGE_ID then return "withdraw" end
    return "deposit"
end

local name_cache = {}
-- 2.13.0: a member's own name (the Arisen's chosen name too, e.g. "Aegon"), for naming loadouts. Falls back to
-- chara_name ("Arisen") when the game gives nothing.
local own_name_cache = {}
local function own_name(id)
    if own_name_cache[id] then return own_name_cache[id] end
    local n = nil
    if m_chara_name then
        local ok, v = pcall(m_chara_name.call, m_chara_name, nil, id)
        if ok and type(v) == "string" and v ~= "" then n = v end
    end
    if n then own_name_cache[id] = n end
    return n
end
local function chara_name(id)
    if id == PLAYER_ID then return own_name(id) or "Arisen" end
    if name_cache[id] then return name_cache[id] end
    local n = nil
    if m_chara_name then
        local ok, v = pcall(m_chara_name.call, m_chara_name, nil, id)
        if ok and type(v) == "string" and v ~= "" then n = v end
    end
    name_cache[id] = n or "pawn"
    return name_cache[id]
end

-- 2.14.0: role shown after the name in the panel: Arisen, main pawn, pawn. The main pawn is found by its
-- app.CharacterID enum name (ch100000_00 is assumed); if that name isn't found, the first pawn in the party list
-- (the order the storage screen shows) counts as the main pawn.
local main_pawn_id = nil
local main_pawn_probed = false
local function role_of(id, party)
    if id == PLAYER_ID then return "Arisen" end
    if not main_pawn_probed then
        main_pawn_probed = true
        pcall(function()
            for _, f in ipairs(sdk.find_type_definition("app.CharacterID"):get_fields()) do
                if f:is_static() and f:get_name():lower() == "ch100000_00" then
                    local ok, v = pcall(f.get_data, f, nil)
                    if ok and type(v) == "number" then main_pawn_id = v & 0xFFFFFFFF end
                end
            end
        end)
    end
    if main_pawn_id then return id == main_pawn_id and "main pawn" or "pawn" end
    return (party and party[2] == id) and "main pawn" or "pawn"
end

-- The party: characters the item manager keeps inventories for, minus the storage box.
party_ids = function()
    local out = { PLAYER_ID }
    local mgr = im()
    if mgr == nil or m_members == nil then return out end
    pcall(function()
        local list = m_members:call(mgr)
        local n = list:call("get_Count") or 0
        for i = 0, n - 1 do
            local e = list:call("get_Item", i)
            local v = e
            if type(v) ~= "number" then
                pcall(function() v = e:get_field("value__") end)
                if type(v) ~= "number" then pcall(function() v = sdk.to_int64(e) end) end
            end
            if type(v) == "number" then
                v = v & 0xFFFFFFFF
                if v ~= STORAGE_ID and v ~= PLAYER_ID and v ~= 0 then out[#out + 1] = v end
            end
        end
    end)
    return out
end

-- The StorageMasterData list for one holder, or nil.
local function holder_list(mgr, holder)
    local dict = mgr.StorageDict
    if dict == nil then return nil end
    local ok, has = pcall(function() return dict:call("ContainsKey", holder) end)
    if not ok or has ~= true then return nil end
    local okl, list = pcall(function() return dict:call("get_Item", holder) end)
    if okl then return list end
    return nil
end

-- Calls fn(view, md) for every stack a holder has; view = { id, num, slot } as plain Lua numbers.
local function each_stack(mgr, holder, fn)
    local list = holder_list(mgr, holder)
    if list == nil then return false end
    local count = list:call("get_Count") or 0
    for i = 0, count - 1 do
        local md = list:call("get_Item", i)
        if md ~= nil then
            local view = { id = call0(md, "get_ItemId"), num = call0(md, "get_Num"), slot = call0(md, "get_StorageId") }
            if fn(view, md) == true then break end
        end
    end
    return true
end

local function count_of(mgr, holder, item)
    if m_have then
        local ok, n = pcall(m_have.call, m_have, mgr, item, holder)
        if ok and type(n) == "number" then return n end
    end
    local n = 0
    each_stack(mgr, holder, function(v) if v.id == item then n = n + (v.num or 0) end end)
    return n
end

---------------------------------------------------------------------------------------------------
-- Items, tabs, settings
---------------------------------------------------------------------------------------------------
local function tab_for(cat, sub)
    if cat == 0 then
        if sub == 0 or sub == 1 then return "Curatives" end
        return "Implements"
    end
    if cat == 1 then return "Materials" end
    if cat == 2 then return "Valuables" end
    return nil -- equipment (3) and anything else: not managed
end

-- Name, tab and "rots" for an item ID, cached as plain Lua values. tab == nil means not managed.
local info_cache = {}
local function item_info(mgr, id)
    local hit = info_cache[id]
    if hit then return hit end
    local info = { name = nil, cat = nil, sub = nil, rots = false, tab = nil, special = false, weight = nil, lantern = false }
    if m_item_name then
        local ok, n = pcall(m_item_name.call, m_item_name, nil, id)
        if ok and type(n) == "string" and n ~= "" then info.name = n end
    end
    if m_item_data then
        pcall(function()
            local d = m_item_data:call(mgr, id)
            local c, sc, dv = d:get_field("_Category"), d:get_field("_SubCategory"), d:get_field("_Decay")
            local attr = d:get_field("_Attr")
            local wt = d:get_field("_Weight") -- ItemCommonParam._Weight (GPO's weight tweaks change this field)
            if type(wt) == "number" then info.weight = wt end
            if type(attr) == "number" then info.special = (math.floor(attr) & ATTR_SPECIAL) ~= 0 end
            if type(c) == "number" then info.cat = c end
            if type(sc) == "number" then info.sub = sc end
            if type(dv) == "number" then info.rots = dv > 0 end
        end)
    end
    info.tab = (not info.special) and tab_for(info.cat, info.sub) or nil
    info.name = info.name or ("item #" .. id)
    -- 2.15.0: spare lanterns are locked unless unlocked by hand (Lantern Oil is not a lantern)
    local lname = info.name:lower()
    info.lantern = lname:find("^lantern") ~= nil and not lname:find("oil")
    info_cache[id] = info
    return info
end

-- 2.15.0: every member uses the built-in "Default" loadout (keeps nothing, so it stores everything storage has a
-- stack of) unless they are given another one. "No loadout" (left out of F6) has to be picked on purpose and is
-- saved as NONE. Default can't be deleted; it is recreated empty if missing.
local DEFAULT_LOADOUT = "Default"
local NONE = "(none)"
local function ensure_default()
    if type(config.Loadouts[DEFAULT_LOADOUT]) ~= "table" then
        config.Loadouts[DEFAULT_LOADOUT] = { v = 1, items = {} }
        save_config()
    end
end
ensure_default()
local function active_loadout_name(chara)
    local v = config.Active[tostring(chara)]
    if v == NONE then return nil end
    if v and config.Loadouts[v] then return v end
    ensure_default()
    return DEFAULT_LOADOUT
end
local function loadout(name) return name and config.Loadouts[name] or nil end
local function target_of(chara, id)
    local l = loadout(active_loadout_name(chara))
    local e = l and l.items[tostring(id)]
    if type(e) == "table" and type(e.n) == "number" and e.n > 0 then return math.floor(e.n) end
    return 0
end

-- Why an item would not be deposited by the user's settings, or nil.
local function filter_reason(id, info)
    if config.Blacklist[tostring(id)] then return "blacklisted" end
    if info.lantern and not (config.Unlocked or {})[tostring(id)] then return "lantern (locked by default)" end
    if config.TabOff[info.tab] then return info.tab .. " off" end
    if info.rots and not config.DepositRotting then return "rotting food off" end
    return nil
end

-- Deposit candidates for one character: { id, name, num (to move), carried, keep, stored, tab }, plus the items the
-- settings or the loadout hold back (second list, with .why).
local function find_candidates(mgr, src)
    -- 2.13.0: a member without a loadout is left out entirely (no "deposit everything" any more)
    if not loadout(active_loadout_name(src)) then
        return nil, "No loadout set for " .. chara_name(src) .. ": pick one in the panel first."
    end
    local stored = {}
    if not each_stack(mgr, STORAGE_ID, function(v)
        if v.id then stored[v.id] = (stored[v.id] or 0) + (v.num or 0) end
    end) then return nil, "Storage list not readable (load a save first)." end

    local lantern_slot = nil
    if m_lantern then
        local ok, s = pcall(m_lantern.call, m_lantern, mgr, src)
        if ok and type(s) == "number" and s > 0 then lantern_slot = s end
    end
    -- deleteItem works by item ID, so an item with any equipped stack is skipped entirely.
    local blocked = {}
    each_stack(mgr, src, function(v, md)
        if v.id and (v.slot == lantern_slot or call0(md, "get_IsEquipped") ~= false) then blocked[v.id] = true end
    end)

    local out, seen, skipped = {}, {}, {}
    if not each_stack(mgr, src, function(v)
        local id = v.id
        if not id or (v.num or 0) <= 0 or (stored[id] or 0) <= 0 or blocked[id] or seen[id] then return end
        seen[id] = true
        local info = item_info(mgr, id)
        if info.tab == nil then return end
        local carried, keep = count_of(mgr, src, id), target_of(src, id)
        local entry = { id = id, name = info.name, num = carried - keep, carried = carried, keep = keep,
            stored = stored[id], tab = info.tab }
        local why = filter_reason(id, info)
        if not why and entry.num <= 0 then why = string.format("loadout keeps %d (have %d)", keep, carried) end
        if why then entry.num = carried; entry.why = why; skipped[#skipped + 1] = entry else out[#out + 1] = entry end
    end) then return nil, "Inventory list not readable." end
    table.sort(out, function(a, b) return a.name < b.name end)
    table.sort(skipped, function(a, b) return a.name < b.name end)
    return out, nil, skipped
end

-- Restock list for one character: loadout items they hold fewer of than the target, that storage has.
-- { id, name, num (to take), carried, target, stored } plus the loadout items that can't be topped up (with .why).
local function find_restock(mgr, dst)
    local ln = active_loadout_name(dst)
    local l = loadout(ln)
    if not l then return nil, "No loadout set for " .. chara_name(dst) .. ": pick one in the panel first." end
    local out, skipped = {}, {}
    for k, e in pairs(l.items) do
        local id = tonumber(k)
        if id and type(e) == "table" and type(e.n) == "number" and e.n > 0 then
            local info = item_info(mgr, id)
            if info.tab ~= nil then
                local carried, stored = count_of(mgr, dst, id), count_of(mgr, STORAGE_ID, id)
                local want = math.floor(e.n) - carried
                local entry = { id = id, name = info.name, carried = carried, target = math.floor(e.n), stored = stored,
                    num = math.min(want, stored), tab = info.tab }
                if want <= 0 then entry.why = string.format("has %d (target %d)", carried, entry.target)
                elseif stored <= 0 then entry.why = "none in storage" end
                if entry.why then skipped[#skipped + 1] = entry else out[#out + 1] = entry end
            end
        end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    table.sort(skipped, function(a, b) return a.name < b.name end)
    return out, nil, skipped
end

-- Restock plan for the whole party: every member with an active loadout, Arisen first. Entries carry .dst (who
-- receives). Storage is shared, so each item's remaining storage count is drawn down member by member.
local function find_party_restock(mgr)
    local list, skipped, members = {}, {}, {}
    local left = {}
    for _, dst in ipairs(party_ids()) do
        if active_loadout_name(dst) then
            members[#members + 1] = chara_name(dst)
            local out, _, sk = find_restock(mgr, dst)
            for _, c in ipairs(out or {}) do
                if left[c.id] == nil then left[c.id] = c.stored end
                c.num = math.min(c.num, left[c.id])
                c.dst, c.who = dst, chara_name(dst)
                if c.num > 0 then
                    left[c.id] = left[c.id] - c.num
                    list[#list + 1] = c
                else
                    c.why = "storage used up by another party member"
                    skipped[#skipped + 1] = c
                end
            end
            for _, c in ipairs(sk or {}) do c.dst, c.who = dst, chara_name(dst); skipped[#skipped + 1] = c end
        end
    end
    if #members == 0 then return nil, "No party member has a loadout: pick one in the panel first.", {}, members end
    return list, nil, skipped, members
end

---------------------------------------------------------------------------------------------------
-- Storage screen
---------------------------------------------------------------------------------------------------
-- Every via.gui.GUI component in the current scene, as a Lua list.
local function gui_list()
    local sm = sdk.get_native_singleton("via.SceneManager")
    local smt = sdk.find_type_definition("via.SceneManager")
    local scene = sdk.call_native_func(sm, smt, "get_CurrentScene()")
    local arr = scene:call("findComponents(System.Type)", sdk.typeof("via.gui.GUI"))
    local list = {}
    if type(arr) == "table" then
        list = arr
        if #list == 0 then
            local okE, e = pcall(function() return arr:get_elements() end)
            if okE and type(e) == "table" then list = e end
        end
    else
        local okN, n = pcall(function() return #arr end)
        if okN and type(n) == "number" and n > 0 then
            for i = 1, n do list[i] = arr[i] end
        else
            local okE, e = pcall(function() return arr:get_elements() end)
            if okE and type(e) == "table" then list = e end
        end
        if #list == 0 then
            local okL, len = pcall(function() return arr:call("get_Length") end)
            if okL and type(len) == "number" then
                for i = 0, len - 1 do list[#list + 1] = arr:call("get_Item", i) end
            end
        end
    end
    return list
end

local grid_cache = nil
local grid_next_search = 0
local function storage_grid()
    if grid_cache ~= nil and call0(grid_cache.go, "get_Name") == GRID_GUI then return grid_cache.comp end
    grid_cache = nil
    -- Outside storage/shops the grid does not exist; search at most once a second instead of every frame.
    if os.clock() < grid_next_search then return nil end
    grid_next_search = os.clock() + 1
    pcall(function()
        for _, g in ipairs(gui_list()) do
            local go = call0(g, "get_GameObject")
            if go ~= nil and call0(go, "get_Name") == GRID_GUI then
                local comp = go:call("getComponent(System.Type)", sdk.typeof("app.ui060301_00"))
                if comp ~= nil then grid_cache = { go = go, comp = comp }; return end
            end
        end
    end)
    return grid_cache and grid_cache.comp or nil
end

-- Shops reuse the storage screens (ui01310301 + ui060301_00). The grid's ShopId field is -1 at storage (screen
-- snapshots, 2026-11-22) and a shop number in a shop. Unknown (grid not found / field unreadable) counts as storage.
screen_selected = function()
    local comp = storage_grid()
    if comp == nil then return nil end
    local ok, id = pcall(comp.call, comp, "get_SelectedCharaID")
    if ok and type(id) == "number" and id ~= 0 and id ~= STORAGE_ID then return id end
    return nil
end
local function storage_screen_kind()
    local comp = storage_grid()
    if comp == nil then return "none", nil, nil end
    local sid, wh = nil, nil
    pcall(function() sid = comp:get_field("ShopId") end)
    pcall(function() wh = comp:call("isWareHouse") end)
    if type(sid) == "number" and sid >= 0 then return "shop", sid, wh end
    return "storage", sid, wh
end

-- 2.4.1: storage is open when the item grid GUI (ui060301_00) exists, draws, is not closing, and is not a shop.
-- (ui01310301, used until 2.4.0, is the menu cursor/highlight: it also draws in dialogs such as the inn's
-- "Rest / Organize Storage / Talk" list and in shops.)
-- 2.5.2: the item inventory (pause menu > Items) uses the same grid GUI with ShopId -1, so ShopId alone let the
-- panel show there. The grid's DispType field (app.ui060301_00.DispType enum) says which screen it is: 3 at
-- storage (screen snapshots 2026-11-22). Its enum names are read at load; a screen counts as storage when its
-- DispType name mentions the warehouse/storage.
local disp_names = nil -- value -> enum name
local function disp_name(v)
    if disp_names == nil then
        disp_names = {}
        pcall(function()
            local fld = sdk.find_type_definition("app.ui060301_00"):get_field("DispType")
            local et = fld:get_type()
            for _, f in ipairs(et:get_fields()) do
                if f:is_static() then
                    local ok, val = pcall(f.get_data, f, nil)
                    if ok and type(val) == "number" then disp_names[val] = f:get_name() end
                end
            end
        end)
    end
    return disp_names[v]
end
local function is_storage_disp(v, name)
    if name ~= nil then
        local l = name:lower()
        return l:find("ware") ~= nil or l:find("storage") ~= nil or l:find("box") ~= nil
    end
    return v == 3 -- names unreadable: the one value confirmed at storage
end
local function storage_open()
    local comp = storage_grid()
    if comp == nil or grid_cache == nil then return false, "none" end
    if call0(grid_cache.go, "get_DrawSelf") ~= true then return false, "grid hidden" end
    if call0(comp, "get_IsEndGUI") == true then return false, "grid closing" end
    local kind, sid, wh = storage_screen_kind()
    state.shop_id, state.is_warehouse = sid, wh
    local disp = nil
    pcall(function() disp = comp:get_field("DispType") end)
    local dname = type(disp) == "number" and disp_name(disp) or nil
    state.disp_type, state.disp_name = disp, dname
    local ok = kind == "storage" and type(disp) == "number" and is_storage_disp(disp, dname)
    if kind == "storage" and not ok then return false, "not storage (DispType " .. tostring(dname or disp) .. ")" end
    return ok, kind
end

-- Rebuild the Deposit grid like the game does after a hand deposit. Returns nil on success, else an error text.
local function rebuild_deposit_grid()
    local comp = storage_grid()
    if comp == nil or m_grid_rebuild == nil then return "Deposit grid not found" end
    local ok, e = pcall(m_grid_rebuild.call, m_grid_rebuild, comp)
    if not ok then return "grid rebuild failed: " .. tostring(e) end
    for _, m in ipairs(m_slot_chain) do
        local okc, ec = pcall(m.call, m, comp)
        if not okc then return m:get_name() .. " failed: " .. tostring(ec) end
    end
    return nil
end

---------------------------------------------------------------------------------------------------
-- Deposit job
---------------------------------------------------------------------------------------------------
local function notify(text)
    text = text:gsub("^Quartermaster: ", "")
    state.notice, state.notice_until = text, os.clock() + 8
end

-- 2.12.0: weight moved by a job (kg, from ItemCommonParam._Weight), or nil when unknown.
local function plural(n, word) return n .. " " .. word .. (n == 1 and "" or "s") end
local function job_weight(job)
    local mgr = im()
    if mgr == nil or not job.log then return nil end
    local total, known = 0, false
    for _, m in ipairs(job.log) do
        local w = item_info(mgr, m.id).weight
        -- _Weight is in hundredths of a kg (Greenwarish = 10 = 0.10 kg; in-game check 2026-11-24)
        if w then total = total + w * m.n / 100; known = true end
    end
    return known and total or nil
end
local function finish_job(job)
    state.job = nil
    if job.kind == "undo" then
        state.result = string.format("Undone: %s (%s) put back.", plural(job.moved_types, "item type"), plural(job.moved_items, "item"))
        if #state.errors > 0 then state.result = state.result .. " Problems: " .. #state.errors end
        state.undo = nil
        notify(state.result)
        return
    end
    if job.kind == "restock" then
        state.result = string.format("Restocked %s (%s) for %s.", plural(job.moved_types, "item type"), plural(job.moved_items, "item"),
            table.concat(job.members or {}, ", "))
    else
        state.result = string.format("Stashed %s (%s) from %s.", plural(job.moved_types, "item type"), plural(job.moved_items, "item"),
            job.src and chara_name(job.src) or table.concat(job.members or {}, ", "))
    end
    local wt = job_weight(job)
    if wt and wt > 0 then
        state.result = state.result:gsub("%.$", "") ..
            string.format(job.kind == "restock" and " (+%.2f kg carried)." or " (-%.2f kg carried).", wt)
    end
    if #state.errors > 0 then state.result = state.result .. " Problems: " .. #state.errors end
    -- undo stays offered for 20 seconds while the storage screen is open
    if job.log and #job.log > 0 then state.undo = { log = job.log, until_t = os.clock() + 20, kind = job.kind } end
    notify("Quartermaster: " .. state.result)
end

-- 2.9.0: scope "one" = the member selected on the storage screen (F6), "party" = the whole party (Ctrl+F6),
-- in both Deposit and Withdraw.
local function start_stash(scope)
    if state.job then return end
    state.errors = {}
    local mode = screen_mode()
    if mode == nil then
        state.result = "Open the storage Deposit menu first."
        notify("Quartermaster: open the Deposit menu first")
        return
    end
    local mgr = im()
    if mgr == nil then state.result = "ItemManager not available (load a save first)."; return end
    if m_delete == nil or m_add == nil or m_grid_rebuild == nil or m_grid_update == nil then
        state.result = "Game methods not found (game update?). Nothing moved."
        return
    end
    if storage_grid() == nil then state.result = "Storage grid not found. Nothing moved."; return end
    if mode == "withdraw" then
        local list, rerr, skipped, members
        if scope == "party" then
            list, rerr, skipped, members = find_party_restock(mgr)
        else
            local dst = source_id()
            list, rerr, skipped = find_restock(mgr, dst)
            members = { chara_name(dst) }
            for _, c in ipairs(list or {}) do c.dst, c.who = dst, chara_name(dst) end
            for _, c in ipairs(skipped or {}) do c.dst, c.who = dst, chara_name(dst) end
        end
        if list == nil then state.result = rerr; notify("Quartermaster: " .. rerr); return end
        if #list == 0 then
            local why = {}
            for i, c in ipairs(skipped or {}) do
                if i > 3 then why[#why + 1] = string.format("+%d more", #skipped - 3); break end
                why[#why + 1] = c.who .. ": " .. c.name .. " " .. c.why
            end
            local detail = #why > 0 and (" (" .. table.concat(why, "; ") .. ")") or ""
            state.result = (scope == "party" and "Party is" or (members[1] .. " is")) .. " already at the loadout targets" .. detail
            notify("Quartermaster: " .. state.result)
            return
        end
        state.job = { kind = "restock", queue = list, i = 1, wait = 0, moved_types = 0, moved_items = 0, moved = {},
            members = members }
        state.result = string.format("Restocking %d item types for %s...", #list, table.concat(members, ", "))
        return
    end
    if scope == "party" then
        local queue, members = {}, {}
        for _, id in ipairs(party_ids()) do
            local cands = find_candidates(mgr, id)
            if cands and #cands > 0 then
                members[#members + 1] = chara_name(id)
                for _, c in ipairs(cands) do c.src = id; queue[#queue + 1] = c end
            end
        end
        if #queue == 0 then
            state.result = "Nothing to stash for anyone in the party with a loadout"
            notify("Quartermaster: " .. state.result)
            return
        end
        state.job = { kind = "deposit", queue = queue, i = 1, wait = 0, moved_types = 0, moved_items = 0, moved = {},
            members = members }
        state.result = string.format("Stashing %d item types from %s...", #queue, table.concat(members, ", "))
        return
    end
    local src = source_id()
    local cands, err, skipped = find_candidates(mgr, src)
    if cands == nil then state.result = err; notify(err); return end
    if #cands == 0 then
        local why = {}
        for i, c in ipairs(skipped or {}) do
            if i > 3 then why[#why + 1] = string.format("+%d more", #skipped - 3); break end
            why[#why + 1] = c.name .. " " .. c.why
        end
        local detail = #why > 0 and (": " .. table.concat(why, "; ")) or " (nothing you carry is already in storage)"
        state.result = "Nothing to stash for " .. chara_name(src) .. detail
        notify("Quartermaster: nothing to stash for " .. chara_name(src) .. detail)
        return
    end
    state.job = { kind = "deposit", queue = cands, i = 1, wait = 0, moved_types = 0, moved_items = 0, moved = {}, src = src }
    state.result = string.format("Stashing %d item types from %s...", #cands, chara_name(src))
end

-- Takes the next restock item out of storage for the character, mirroring a hand withdraw
-- (passItem from 65535 ends in setupPassItemDecayData(item, n, 65535, character, true); trace 2026-11-22).
local function step_restock(job, c)
    local dst = c.dst
    local mgr = im()
    if mgr == nil then state.errors[#state.errors + 1] = "ItemManager went away"; finish_job(job); return end
    local p0, s0 = count_of(mgr, dst, c.id), count_of(mgr, STORAGE_ID, c.id)
    local take = math.min(target_of(dst, c.id) - p0, s0)
    if take <= 0 then return end

    local err = nil
    local okd, ed = pcall(m_delete.call, m_delete, mgr, c.id, take, STORAGE_ID)
    local s_mid = count_of(mgr, STORAGE_ID, c.id)
    local gone = s0 - s_mid
    if gone <= 0 then
        err = "could not be taken from storage" .. (okd and "" or (": " .. tostring(ed)))
    else
        local oka, ea = pcall(m_add.call, m_add, mgr, c.id, gone, dst)
        local gained = count_of(mgr, dst, c.id) - p0
        if not oka or gained < gone then
            -- Whatever the character could not take goes straight back to storage: never lose items.
            local back = gone - math.max(gained, 0)
            if back > 0 then pcall(m_add.call, m_add, mgr, c.id, back, STORAGE_ID) end
            err = string.format("%s took only %d of %d; the rest went back to storage", chara_name(dst), math.max(gained, 0), gone)
        end
        if gained > 0 and m_decay then
            pcall(m_decay.call, m_decay, mgr, c.id, gained, STORAGE_ID, dst, true)
        end
        if gone ~= take and not err then err = string.format("storage gave %d of %d", gone, take) end
    end

    local grid_err = rebuild_deposit_grid() -- the same rebuild the game runs after a hand withdraw
    if grid_err then state.errors[#state.errors + 1] = grid_err end

    local p1, s1 = count_of(mgr, dst, c.id), count_of(mgr, STORAGE_ID, c.id)
    local moved = p1 - p0
    if moved > 0 and s1 == s0 - moved then
        job.moved_types, job.moved_items = job.moved_types + 1, job.moved_items + moved
        job.moved[#job.moved + 1] = string.format("%s x%d -> %s", c.name, moved, c.who or "?")
        job.log = job.log or {}
        job.log[#job.log + 1] = { id = c.id, n = moved, from = STORAGE_ID, to = dst, name = c.name }
    end
    if err then
        state.errors[#state.errors + 1] = c.name .. ": " .. err
        finish_job(job)
    elseif not (moved == take and s1 == s0 - take) then
        state.errors[#state.errors + 1] = string.format(
            "%s: counts did not add up (carried %d -> %d, storage %d -> %d, taking %d). Stopped.", c.name, p0, p1, s0, s1, take)
        finish_job(job)
    else
        state.result = string.format("Restocking... %d / %d", job.i - 1, #job.queue)
    end
end

-- 2.12.0 undo: moves c.n of item c.id from c.from to c.to (storage or a character), checking the counts like the
-- other steps and never losing items.
local function step_move(job, c)
    local mgr = im()
    if mgr == nil then state.errors[#state.errors + 1] = "ItemManager went away"; finish_job(job); return end
    local f0, t0 = count_of(mgr, c.from, c.id), count_of(mgr, c.to, c.id)
    local n = math.min(c.n, f0)
    if n <= 0 then state.errors[#state.errors + 1] = c.name .. ": none left to put back"; return end
    local err = nil
    local okd, ed = pcall(m_delete.call, m_delete, mgr, c.id, n, c.from)
    local gone = f0 - count_of(mgr, c.from, c.id)
    if gone <= 0 then
        err = "could not be taken" .. (okd and "" or (": " .. tostring(ed)))
    else
        local oka = pcall(m_add.call, m_add, mgr, c.id, gone, c.to)
        local gained = count_of(mgr, c.to, c.id) - t0
        if not oka or gained < gone then
            local back = gone - math.max(gained, 0)
            if back > 0 then pcall(m_add.call, m_add, mgr, c.id, back, c.from) end
            err = string.format("only %d of %d could be put back; the rest stayed", math.max(gained, 0), gone)
        end
        if gained > 0 and m_decay then pcall(m_decay.call, m_decay, mgr, c.id, gained, c.from, c.to, true) end
    end
    local grid_err = rebuild_deposit_grid()
    if grid_err then state.errors[#state.errors + 1] = grid_err end
    local moved = count_of(mgr, c.to, c.id) - t0
    if moved > 0 then job.moved_types, job.moved_items = job.moved_types + 1, job.moved_items + moved end
    if err then state.errors[#state.errors + 1] = c.name .. ": " .. err; finish_job(job)
    else state.result = string.format("Undoing... %d / %d", job.i - 1, #job.queue) end
end
local function start_undo()
    local u = state.undo
    if state.job or not u or os.clock() > u.until_t then return end
    local queue = {}
    for i = #u.log, 1, -1 do
        local m = u.log[i]
        queue[#queue + 1] = { id = m.id, n = m.n, from = m.to, to = m.from, name = m.name }
    end
    state.errors = {}
    state.undo = nil
    state.job = { kind = "undo", queue = queue, i = 1, wait = 0, moved_types = 0, moved_items = 0, moved = {} }
    state.result = string.format("Undoing %d item types...", #queue)
end
state.start_undo = start_undo

-- Moves the next item. Runs inside the storage grid's update(), once per frame, while a job is running.
local function step_stash()
    local job = state.job
    if job.wait > 0 then job.wait = job.wait - 1; return end
    local c = job.queue[job.i]
    if c == nil then finish_job(job); return end
    job.i, job.wait = job.i + 1, FRAMES_BETWEEN_MOVES
    if job.kind == "restock" then step_restock(job, c); return end
    if job.kind == "undo" then step_move(job, c); return end

    local src = c.src or job.src
    local mgr = im()
    if mgr == nil then state.errors[#state.errors + 1] = "ItemManager went away"; finish_job(job); return end
    local p0, s0 = count_of(mgr, src, c.id), count_of(mgr, STORAGE_ID, c.id)
    local num = p0 - target_of(src, c.id) -- leave the loadout amount with the character
    if num <= 0 then return end

    local err = nil
    local okd, ed = pcall(m_delete.call, m_delete, mgr, c.id, num, src)
    -- Judge by the counts, not by whether deleteItem raised (it can raise after removing the items).
    local p_mid = count_of(mgr, src, c.id)
    if p_mid == p0 then
        err = "could not be removed from the inventory" .. (okd and "" or (": " .. tostring(ed)))
    elseif p_mid ~= p0 - num then
        local gone = p0 - p_mid
        pcall(m_add.call, m_add, mgr, c.id, gone, STORAGE_ID)
        err = string.format("only %d of %d left the inventory; those went to storage", gone, num)
    else
        local oka, ea = pcall(m_add.call, m_add, mgr, c.id, num, STORAGE_ID)
        if not oka then
            pcall(m_add.call, m_add, mgr, c.id, num, src) -- never lose items: give them back
            err = "storage refused it (" .. tostring(ea) .. "); returned to the inventory"
        elseif m_decay then
            pcall(m_decay.call, m_decay, mgr, c.id, num, src, STORAGE_ID, true)
        end
    end

    local grid_err = rebuild_deposit_grid() -- before anything else reads the old grid entries
    if grid_err then state.errors[#state.errors + 1] = grid_err end

    local p1, s1 = count_of(mgr, src, c.id), count_of(mgr, STORAGE_ID, c.id)
    if err then
        state.errors[#state.errors + 1] = c.name .. ": " .. err
        finish_job(job)
    elseif p1 == p0 - num and s1 == s0 + num then
        job.moved_types, job.moved_items = job.moved_types + 1, job.moved_items + num
        job.moved[#job.moved + 1] = c.src and string.format("%s x%d (%s)", c.name, num, chara_name(c.src))
            or string.format("%s x%d", c.name, num)
        job.log = job.log or {}
        job.log[#job.log + 1] = { id = c.id, n = num, from = src, to = STORAGE_ID, name = c.name }
        state.result = string.format("Stashing... %d / %d", job.i - 1, #job.queue)
    else
        state.errors[#state.errors + 1] = string.format(
            "%s: counts did not add up (carried %d -> %d, storage %d -> %d, moving %d). Stopped.", c.name, p0, p1, s0, s1, num)
        finish_job(job)
    end
end

local function run_step()
    local ok, e = pcall(step_stash)
    if not ok then
        state.errors[#state.errors + 1] = "Error: " .. tostring(e)
        if state.job then pcall(finish_job, state.job) end
        state.job = nil
    end
end

-- Moves run inside the storage grid's own update(), where the game does its own deposits.
if m_grid_update then
    pcall(sdk.hook, m_grid_update, function(args)
        if not state.job then return end
        local comp = storage_grid()
        local okp, this = pcall(sdk.to_int64, args[2])
        if comp == nil or not okp or this ~= comp:get_address() then return end
        run_step()
    end, nil)
end

re.on_pre_application_entry("UpdateBehavior", function()
    local okm, open, why = pcall(storage_open)
    state.menu_open = okm and open or false
    state.screen_kind = okm and why or ("error: " .. tostring(open))
    if state.undo_pending then
        state.undo_pending = false
        pcall(start_undo)
    end
    if state.undo and not state.menu_open then state.undo = nil end -- leaving storage ends the undo offer
    if state.pending then
        local scope = (state.pending == "party") and "party" or "one"
        state.pending = false
        local ok, e = pcall(start_stash, scope)
        if not ok then state.result = "Error: " .. tostring(e) end
    end
    if state.job and (state.job.kind == "undo" and screen_mode() == nil
        or state.job.kind ~= "undo" and screen_mode() ~= (state.job.kind == "restock" and "withdraw" or "deposit")) then
        state.errors[#state.errors + 1] = "Storage screen changed or closed; stopped"
        pcall(finish_job, state.job)
        state.job = nil
    end
end)

---------------------------------------------------------------------------------------------------
-- Hotkey, prompt, on-screen messages
---------------------------------------------------------------------------------------------------
local VK_NAMES = { [0x08] = "Backspace", [0x09] = "Tab", [0x0D] = "Enter", [0x10] = "Shift", [0x11] = "Ctrl",
    [0x12] = "Alt", [0x14] = "CapsLock", [0x20] = "Space", [0x21] = "PageUp", [0x22] = "PageDown", [0x23] = "End",
    [0x24] = "Home", [0x2D] = "Insert", [0x2E] = "Delete" }
local function key_name(vk)
    if vk == 0 then return "none" end
    if VK_NAMES[vk] then return VK_NAMES[vk] end
    if (vk >= 0x30 and vk <= 0x39) or (vk >= 0x41 and vk <= 0x5A) then return string.char(vk) end
    if vk >= 0x70 and vk <= 0x87 then return "F" .. (vk - 0x6F) end
    if vk >= 0x60 and vk <= 0x69 then return "Num" .. (vk - 0x60) end
    return string.format("key 0x%02X", vk)
end

local key_was_down = false
local has_keys = reframework ~= nil and reframework.is_key_down ~= nil

local function screen_size()
    local w, h = 1920, 1080
    pcall(function() local sz = imgui.get_display_size(); w, h = sz.x, sz.y end)
    return w, h
end

local draw_panel -- defined below
local panel_visible = function() return false end -- replaced below
local panel_d2d = function() return false end -- replaced below
local panel_has_pointer = function() return false end -- replaced below
local draw_pointer_now = function() end -- replaced below

-- The frame callback is wrapped so an error is shown in the REFramework menu instead of stopping the script.
local function frame_body()
    if has_keys then
        if state.binding then
            for vk = 0x08, 0xFE do
                -- skip Escape (cancels), Insert (REFramework menu) and the left/right Shift/Ctrl/Alt variants
                if vk ~= 0x1B and vk ~= 0x2D and not (vk >= 0xA0 and vk <= 0xA5) and reframework:is_key_down(vk) then
                    config.Hotkey = vk; state.binding = false; key_was_down = true; save_config(); break
                end
            end
            if reframework:is_key_down(0x1B) then state.binding = false end
        elseif config.Hotkey ~= 0 then
            local down = reframework:is_key_down(config.Hotkey)
            if down and not key_was_down and not state.job and state.menu_open then
                state.pending = reframework:is_key_down(0x11) and "party" or "one" -- Ctrl = whole party
            end
            key_was_down = down
        end
    end
    -- 2.9.1: no prompts or notices outside the panel any more; the panel shows progress and results.
    -- The storage panel: drawn by the mod (REFramework windows get no mouse while its menu is closed).
    if not panel_d2d() and state.menu_open and config.ShowPanel and not reframework:is_drawing_ui() then
        local okp, ep = pcall(draw_panel)
        if not okp then state.panel_err = tostring(ep) end
        if panel_has_pointer() then pcall(draw_pointer_now) end
    end
end
re.on_frame(function()
    local ok, e = pcall(frame_body)
    if not ok then state.panel_err = tostring(e) end
end)

---------------------------------------------------------------------------------------------------
-- Loadout edits (used by the panel)
---------------------------------------------------------------------------------------------------
local function set_target(lname, id, n, name)
    local l = config.Loadouts[lname]
    if not l or lname == "Default" then return end -- 2.15.1: Default is read-only (keeps nothing)
    n = math.max(0, math.floor(n or 0))
    if n == 0 then l.items[tostring(id)] = nil else l.items[tostring(id)] = { n = n, name = name } end
    save_config()
end

-- Replace the loadout's targets with what the character carries now (managed items only).
local function snapshot_bag(lname, chara)
    local mgr = im()
    local l = config.Loadouts[lname]
    if mgr == nil or not l or lname == "Default" then return 0 end
    local items, seen, count = {}, {}, 0
    each_stack(mgr, chara, function(v)
        if not v.id or seen[v.id] or (v.num or 0) <= 0 then return end
        seen[v.id] = true
        local info = item_info(mgr, v.id)
        if info.tab == nil then return end
        items[tostring(v.id)] = { n = count_of(mgr, chara, v.id), name = info.name }
        count = count + 1
    end)
    l.items = items
    save_config()
    return count
end

---------------------------------------------------------------------------------------------------
-- REFramework menu
---------------------------------------------------------------------------------------------------
local function blacklist_add(id, name)
    config.Blacklist[tostring(id)] = name
    if config.Unlocked then config.Unlocked[tostring(id)] = nil end
    save_config()
end
local function blacklist_remove(id)
    config.Blacklist[tostring(id)] = nil
    local info = info_cache[id]
    if info and info.lantern then config.Unlocked[tostring(id)] = info.name end -- unlocking a lantern sticks
    save_config()
end
-- locked: blacklisted, or a lantern that was never unlocked
local function is_locked(id)
    if config.Blacklist[tostring(id)] then return true end
    local info = info_cache[id]
    return info ~= nil and info.lantern and not config.Unlocked[tostring(id)]
end

---------------------------------------------------------------------------------------------------
-- Storage panel (2.3.0): drawn by the mod next to the game's storage screen, clicked with the game's own cursor.
-- REFramework windows get no mouse input while its menu is closed (2.2.5 probe: imgui mouse = -FLT_MAX), so the panel
-- uses draw.* for shapes and text, via.hid.Mouse:get_ScreenCursorPosition() for the cursor and the left button state.
-- The game still receives the same clicks, so the panel sits by default in the empty area under the item description.
---------------------------------------------------------------------------------------------------
local hid_t = sdk.find_type_definition("via.hid.Mouse")
-- 2.7.0: Noto Sans (SIL OFL, shipped in reframework/fonts with the mod); Medium for titles and headings.
-- 2.10.0: two renderers behind one small drawing layer (G). With the REFramework D2D plugin (reframework-d2d, the
-- one Team Damage Meter uses) the panel is drawn by Direct2D: smooth rounded shapes and Windows fonts (Segoe UI for
-- text, Georgia for headings), in the meter's warm brass style. Without the plugin, the older draw.* renderer with
-- the shipped Noto Sans is used. All colours here are ARGB (0xAARRGGBB); the draw.* path converts them.
-- 2.7.0: Noto Sans (SIL OFL, shipped in reframework/fonts with the mod); Medium for titles and headings.
local FONT_FILES = { "HoarderDeluxe-NotoSans-Regular.ttf", "LinLibertine_R.ttf", "Sovngarde Light.ttf" }
local FONT_FILES_BOLD = { "HoarderDeluxe-NotoSans-Medium.ttf", "HoarderDeluxe-NotoSans-Regular.ttf", "LinLibertine_R.ttf" }
local font_cache, font_file = {}, nil
local function font(px, bold)
    px = math.max(10, math.floor(px + 0.5))
    local key = px * 2 + (bold and 1 or 0)
    if font_cache[key] ~= nil then return font_cache[key] or nil end
    local f = false
    for _, file in ipairs(bold and FONT_FILES_BOLD or FONT_FILES) do
        local ok, h = pcall(imgui.load_font, file, px)
        if ok and h then f = h; if not bold then font_file = file end; break end
    end
    font_cache[key] = f
    return f or nil
end

local G = { d2d = false, ready = false, fade = 1, last = nil, fonts = {}, wcache = {}, wcount = 0 }
local function abgr(c) return (c & 0xFF00FF00) | ((c >> 16) & 0xFF) | ((c & 0xFF) << 16) end
-- (2.15.5 tried a gamma pre-correction for D2D colours; it washed the panel out, so 2.15.6 removed it.)
local function fa(c) -- the panel's fade-in, applied to a colour's alpha
    if G.fade >= 1 then return c end
    return (math.floor(((c >> 24) & 0xFF) * G.fade) << 24) | (c & 0x00FFFFFF)
end
local function alpha(c, a) return (math.floor(math.max(0, math.min(1, a)) * 255) << 24) | (c & 0x00FFFFFF) end
-- an opaque blend of colour b over colour a (t = 0..1). G.box draws its border as a full shape under the fill, so
-- see-through fills would show the border colour through them (2.10.0: the Stash pill turned solid green).
local function mix(a, b, t)
    local function ch(sh) return math.floor(((a >> sh) & 0xFF) * (1 - t) + ((b >> sh) & 0xFF) * t + 0.5) end
    return 0xFF000000 | (ch(16) << 16) | (ch(8) << 8) | ch(0)
end
-- the D2D font closest in size with the wanted weight/family
local function dfont(px, bold, serif)
    local best, bd = nil, 1e9
    for _, e in ipairs(G.fonts) do
        if e.bold == (bold and true or false) and e.serif == (serif and true or false) then
            local d = math.abs(e.px - px)
            if d < bd then best, bd = e, d end
        end
    end
    return best or G.fonts[1]
end
function G.text_w(s, px, bold, serif)
    local key = s .. "\1" .. px .. (bold and "b" or "") .. (serif and "s" or "")
    local w = G.wcache[key]
    if w then return w end
    if G.d2d then
        local e = dfont(px, bold, serif)
        local ok, mw = pcall(function() return e.f:measure(s) end)
        w = (ok and type(mw) == "number") and mw or #s * px * 0.5
    else
        local f = font(px, bold)
        if f then imgui.push_font(f) end
        local ok, v = pcall(imgui.calc_text_size, s)
        if f then imgui.pop_font() end
        w = (ok and v and v.x) and v.x or #s * px * 0.5
    end
    if G.wcount > 4000 then G.wcache, G.wcount = {}, 0 end
    G.wcache[key], G.wcount = w, G.wcount + 1
    return w
end
function G.text(s, x, y, col, px, bold, serif)
    if G.d2d then
        local e = dfont(px, bold, serif)
        -- DirectWrite places text by its line box; centre the glyphs where the draw.* path put them
        pcall(d2d.text, e.f, s, x, y - (e.h - px) * 0.5, fa(col))
    else
        local f = font(px, bold)
        if f then imgui.push_font(f) end
        pcall(draw.text, s, x + 1, y + 1, 0xA0000000)
        pcall(draw.text, s, x, y, abgr(col))
        if f then imgui.pop_font() end
    end
end
function G.rect(x, y, w, h, col)
    if G.d2d then pcall(d2d.fill_rect, x, y, w, h, fa(col)) else G.rect(x, y, w, h, abgr(col)) end
end
function G.rrect(x, y, w, h, r, col)
    if G.d2d then pcall(d2d.fill_rounded_rect, x, y, w, h, r, r, fa(col)) else G.rect(x, y, w, h, abgr(col)) end
end
-- a rounded box with a 1px border: border colour behind, fill inset by the border width (as Team Damage Meter does)
function G.box(x, y, w, h, r, fill, border, bw)
    bw = bw or 1
    if G.d2d then
        if border then pcall(d2d.fill_rounded_rect, x, y, w, h, r, r, fa(border)) end
        pcall(d2d.fill_rounded_rect, x + bw, y + bw, w - bw * 2, h - bw * 2, math.max(0, r - bw), math.max(0, r - bw), fa(fill))
    else
        G.rect(x, y, w, h, abgr(fill))
        if border then G.outline(x, y, w, h, abgr(border)) end
    end
end
function G.outline(x, y, w, h, col)
    if G.d2d then
        pcall(d2d.fill_rect, x, y, w, 1, fa(col)); pcall(d2d.fill_rect, x, y + h - 1, w, 1, fa(col))
        pcall(d2d.fill_rect, x, y, 1, h, fa(col)); pcall(d2d.fill_rect, x + w - 1, y, 1, h, fa(col))
    else G.outline(x, y, w, h, abgr(col)) end
end
function G.line(x1, y1, x2, y2, col, th)
    th = th or 1
    if G.d2d then pcall(d2d.line, x1, y1, x2, y2, th, fa(col)) else G.line(x1, y1, x2, y2, abgr(col), th) end
end
function G.quad(x1, y1, x2, y2, x3, y3, x4, y4, col)
    if G.d2d then pcall(d2d.fill_quad, x1, y1, x2, y2, x3, y3, x4, y4, fa(col))
    else G.quad(x1, y1, x2, y2, x3, y3, x4, y4, abgr(col)) end
end
local function text(s, x, y, col, px, bold, serif) G.text(s, x, y, col, px, bold, serif) end
local function text_w(s, px, bold, serif) return G.text_w(s, px, bold, serif) end

-- 2.10.2 "Aged bronze" palette (ARGB), chosen by the user: the Team Damage Meter layout ideas, but toned down
-- (dark brown panel, tarnished bronze accents, soft greens/reds) so it is quieter than the meter and its own look.
-- 2.15.4: less orange, closer to the game's own menus: neutral dark browns with a desaturated brass.
-- 2.15.4 palette (restored in 2.15.7 at the user's request): neutral dark browns with a desaturated brass.
local BRASS = 0xFF8F8566 -- rims, scrollbar, active tab
local PANEL_RGB = 0xFF1A1714
local COL = { bg = 0xEB1A1714, border = alpha(BRASS, 0.45), text = 0xFFDAD4C8, dim = 0xFFA29C90, muted = 0xFF878074,
    btn = 0xE6282420, hover = 0xF0363029, btn_line = alpha(BRASS, 0.25), good = 0xFF7FA874, bad = 0xFFC07F70,
    gold = 0xFFA89B74, tab = 0xFF968A68, take = 0xFF6FA3A8, line = alpha(BRASS, 0.30), popup = 0xF71E1B17,
    rots = 0xFF93AD7E, row_hover = alpha(BRASS, 0.10), faint = 0xFF6B655B }
local TAB_SHORT = { Curatives = "Cur", Implements = "Imp", Materials = "Mat", Valuables = "Val" }

local panel = { show_storage = false, mouse_x = 0, mouse_y = 0, down = false, was_down = false, clicked = false, drag = nil,
    chara = nil, chara_follow = true, scroll = 0, tab = nil, rows = nil, rows_key = nil, rows_at = 0,
    confirm = nil, confirm_at = 0, popup = nil, freeze = false, help = nil, wheel = 0 }

-- 2.6.0: mouse wheel. via.hid.Mouse's wheel getter is found by name at first use (methods with "Wheel" in the name
-- and no parameters; "Delta" ones are per-frame deltas, others are running totals). What was found is shown in
-- 2.6.1 found it on the mouse device: get_WheelDelta.
local wheel = { probed = false, names = {}, all = {}, sig = nil, delta = false, last = nil, value = nil, err = nil,
    dtype = nil }
-- 2.6.1: the wheel is on the mouse DEVICE (via.hid.Mouse get_Device(), as the Hotkeys library reads buttons),
-- not on via.hid.Mouse itself (2.6.0 found no "Wheel" method there).
local function mouse_device()
    local dev = sdk.get_native_singleton("via.hid.Mouse")
    return sdk.call_native_func(dev, hid_t, "get_Device")
end
local function wheel_probe()
    wheel.probed = true
    local ok, e = pcall(function()
        local d = mouse_device()
        if d == nil then wheel.err = "no mouse device"; return end
        local td = d:get_type_definition()
        wheel.dtype = td:get_full_name()
        local t = td
        while t ~= nil do
            for _, m in ipairs(t:get_methods()) do
                local n = m:get_name()
                if m:get_num_params() == 0 then
                    wheel.all[#wheel.all + 1] = n
                    if n:find("Wheel") then wheel.names[#wheel.names + 1] = n end
                end
            end
            t = t:get_parent_type()
            if t and t:get_full_name() == "System.Object" then break end
        end
    end)
    if not ok then wheel.err = tostring(e) end
    table.sort(wheel.names, function(a, b)
        local da, db = a:find("Delta") and 0 or 1, b:find("Delta") and 0 or 1
        if da ~= db then return da < db end
        return a < b
    end)
    wheel.sig = wheel.names[1]
    wheel.delta = wheel.sig ~= nil and wheel.sig:find("Delta") ~= nil
end
local function read_wheel()
    if not wheel.probed then wheel_probe() end
    if not wheel.sig then return 0 end
    local ok, v = pcall(function() return mouse_device():call(wheel.sig) end)
    if not ok then wheel.err = tostring(v); return 0 end
    if type(v) ~= "number" then
        local okv, y = pcall(function() return v.y end)
        if okv and type(y) == "number" then v = y else wheel.err = "returns " .. type(v); return 0 end
    end
    wheel.value = v
    if wheel.delta then return v end
    local d = wheel.last and (v - wheel.last) or 0
    wheel.last = v
    return d
end

local function read_mouse()
    local ok, v = pcall(function()
        local dev = sdk.get_native_singleton("via.hid.Mouse")
        return sdk.call_native_func(dev, hid_t, "get_ScreenCursorPosition()")
    end)
    if ok and v then panel.mouse_x, panel.mouse_y = v.x, v.y end
    panel.down = reframework:is_key_down(0x01)
    panel.clicked = panel.down and not panel.was_down
    panel.was_down = panel.down
    local rdown = reframework:is_key_down(0x02)
    panel.rclicked = rdown and not panel.rwas_down
    panel.rwas_down = rdown
    panel.shift = reframework:is_key_down(0x10)
    panel.wheel = read_wheel()
end
local function inside(x, y, w, h)
    return panel.mouse_x >= x and panel.mouse_x <= x + w and panel.mouse_y >= y and panel.mouse_y <= y + h
end
-- Hover help: the line at the bottom of the panel explains whatever the mouse is over.
local function hint(x, y, w, h, s)
    if not panel.freeze and inside(x, y, w, h) then panel.help = s end
end
-- A clickable box; returns true on the frame the left button goes down inside it. While a popup is open the
-- panel underneath is frozen (no hover, no clicks).
local function button(label, x, y, w, h, px, col, help, active, tint, pill)
    local hov = not panel.freeze and inside(x, y, w, h)
    local rad = pill and h / 2 or math.max(3, h * 0.2)
    if tint then -- tinted (action buttons, active tabs): soft colour wash with a stronger rim
        G.box(x, y, w, h, rad, mix(PANEL_RGB, tint, hov and 0.22 or 0.12), mix(PANEL_RGB, tint, hov and 0.65 or 0.42))
    else
        G.box(x, y, w, h, rad, hov and COL.hover or COL.btn, active and COL.gold or COL.btn_line)
    end
    if label ~= "" then
        local tw = text_w(label, px)
        text(label, x + (w - tw) / 2, y + (h - px) / 2 - px * 0.1, col or COL.text, px)
    end
    if hov and help then panel.help = help end
    return hov and panel.clicked
end
local function fit(s, px, maxw)
    if text_w(s, px) <= maxw then return s end
    local t = s
    while #t > 2 and text_w(t .. ".", px) > maxw do t = t:sub(1, #t - 1) end
    return t .. "."
end
-- A small padlock: shackle closed when locked, lifted when open.
local function draw_lock(x, y, s, col, locked)
    G.rect(x + s * 0.18, y + s * 0.48, s * 0.64, s * 0.42, col)
    local sx = locked and (x + s * 0.3) or (x + s * 0.44)
    local sy = locked and (y + s * 0.14) or (y + s * 0.04)
    G.outline(sx, sy, s * 0.4, s * 0.4, col)
end
local function down_arrow(x, y, s, col)
    G.quad(x, y, x + s, y, x + s / 2, y + s * 0.6, x + s / 2, y + s * 0.6, col)
end

local function ensure_loadout(chara)
    local ln = active_loadout_name(chara)
    if ln and config.Loadouts[ln] then return ln end
    local base = own_name(chara) or chara_name(chara)
    local name, n = base, 2
    while config.Loadouts[name] do name = base .. " " .. n; n = n + 1 end
    config.Loadouts[name] = { v = 1, items = {} }
    config.Active[tostring(chara)] = name
    save_config()
    return name
end

-- Rows for one character: loadout items plus managed items they carry (plus storage items when switched on), by tab
-- then name, each with what F6 would do to it now (.f6: deposit = moved to storage, withdraw = taken for this
-- character). Also the action total for the button. Cached half a second.
local function panel_rows(mgr, chara, mode)
    local ln = active_loadout_name(chara)
    local key = table.concat({ tostring(chara), tostring(ln), tostring(panel.show_storage), tostring(mode),
        tostring(source_id()) }, "|")
    if panel.rows and panel.rows_key == key and os.clock() - panel.rows_at < 0.5 then return panel.rows, panel.total, panel.total_party end
    local l = loadout(ln)
    local ids = {}
    if l then for k in pairs(l.items) do local id = tonumber(k); if id then ids[id] = true end end end
    each_stack(mgr, chara, function(v) if v.id and (v.num or 0) > 0 then ids[v.id] = true end end)
    if panel.show_storage then
        each_stack(mgr, STORAGE_ID, function(v) if v.id and (v.num or 0) > 0 then ids[v.id] = true end end)
    end
    -- what F6 would do
    local f6, total, total_party = {}, 0, 0
    if mode == "deposit" then
        for _, id in ipairs(party_ids()) do
            local out = find_candidates(mgr, id)
            for _, c in ipairs(out or {}) do
                total_party = total_party + c.num
                if id == chara then f6[c.id] = c.num; total = total + c.num end
            end
        end
    elseif mode == "withdraw" then
        local out = find_restock(mgr, chara)
        for _, c in ipairs(out or {}) do f6[c.id] = c.num; total = total + c.num end
        for _, c in ipairs(find_party_restock(mgr) or {}) do total_party = total_party + c.num end
    end
    local order = {}
    for i, t in ipairs(TAB_ORDER) do order[t] = i end
    local rows = {}
    for id in pairs(ids) do
        local info = item_info(mgr, id)
        if info.tab ~= nil then
            local e = l and l.items[tostring(id)]
            rows[#rows + 1] = { id = id, name = info.name, tab = info.tab, rots = info.rots,
                have = count_of(mgr, chara, id), stored = count_of(mgr, STORAGE_ID, id),
                target = (type(e) == "table" and e.n) or 0, never = is_locked(id),
                f6 = f6[id] or 0, why = filter_reason(id, info) }
        end
    end
    table.sort(rows, function(a, b)
        if a.tab ~= b.tab then return (order[a.tab] or 9) < (order[b.tab] or 9) end
        return a.name < b.name
    end)
    panel.rows, panel.total, panel.total_party, panel.rows_key, panel.rows_at = rows, total, total_party, key, os.clock()
    return rows, total, total_party
end
local function rows_dirty() panel.rows = nil end

local function new_loadout(chara)
    local base = own_name(chara) or chara_name(chara)
    local name, n = base, 2
    while config.Loadouts[name] do name = base .. " " .. n; n = n + 1 end
    config.Loadouts[name] = { v = 1, items = {} }
    config.Active[tostring(chara)] = name
    save_config(); rows_dirty(); panel.scroll = 0
    notify("Quartermaster: created '" .. name .. "' for " .. chara_name(chara))
    return name
end
-- 2.14.0: copy another member's keep amounts into this member's own loadout (replaces its amounts), or into a new
-- loadout named after this member when they have none or share theirs with someone else.
local function copy_from_member(chara, other)
    local src = loadout(active_loadout_name(other))
    if not src then return end
    local items, n = {}, 0
    for k, v in pairs(src.items) do items[k] = { n = v.n, name = v.name }; n = n + 1 end
    local cur = active_loadout_name(chara)
    local shared = false
    for k, v in pairs(config.Active) do if v == cur and k ~= tostring(chara) then shared = true end end
    if cur == DEFAULT_LOADOUT then shared = true end
    local target = cur
    if not (cur and config.Loadouts[cur]) or shared then target = new_loadout(chara) end
    config.Loadouts[target].items = items
    save_config(); rows_dirty()
    notify(string.format("Quartermaster: '%s' now has %s's amounts (%d items)", target, chara_name(other), n))
end
local function copy_loadout(chara, ln)
    local name, n = ln .. " copy", 2
    while config.Loadouts[name] do name = ln .. " copy " .. n; n = n + 1 end
    local items = {}
    for k, v in pairs(config.Loadouts[ln].items) do items[k] = { n = v.n, name = v.name } end
    config.Loadouts[name] = { v = 1, items = items }
    config.Active[tostring(chara)] = name
    save_config(); rows_dirty()
    notify("Quartermaster: copied to '" .. name .. "'")
end
local function delete_loadout(ln)
    if ln == DEFAULT_LOADOUT then return end
    for k, v in pairs(config.Active) do if v == ln then config.Active[k] = nil end end -- back to Default
    config.Loadouts[ln] = nil
    save_config(); rows_dirty()
    notify("Quartermaster: deleted '" .. ln .. "'")
end

-- Popups (loadout list, the ... menu) are drawn last, over the panel. Clicking outside one closes it.
local function draw_popup(chara, ln, sc, small)
    local p = panel.popup
    local bh = math.floor(24 * sc)
    local pad = math.floor(6 * sc)
    local entries = {}
    if p.kind == "loadouts" then
        entries[#entries + 1] = { label = "(none: left out)", col = COL.dim, current = ln == nil,
            help = "No loadout: this member is left out of F6 and Ctrl+F6, and amounts can't be set.",
            act = function() config.Active[tostring(chara)] = NONE end }
        local names = {}
        for n in pairs(config.Loadouts) do if n ~= DEFAULT_LOADOUT then names[#names + 1] = n end end
        table.sort(names)
        table.insert(names, 1, DEFAULT_LOADOUT)
        for _, n in ipairs(names) do
            local users = {}
            for _, id in ipairs(party_ids()) do if active_loadout_name(id) == n then users[#users + 1] = chara_name(id) end end
            entries[#entries + 1] = { label = n, current = n == ln,
                help = (n == DEFAULT_LOADOUT and "Everyone's starting loadout: stores everything storage has (lanterns locked). " or "") ..
                    (#users > 0 and ("Used by " .. table.concat(users, ", ")) or "Not used by anyone in the party."),
                act = function() config.Active[tostring(chara)] = n end }
        end
    else
        if panel.confirm and os.clock() - panel.confirm_at > 4 then panel.confirm = nil end
        local who = chara_name(chara)
        entries[#entries + 1] = { label = "New loadout (empty)", help = "Create an empty loadout named after " .. who .. ".",
            act = function() new_loadout(chara) end }
        entries[#entries + 1] = { label = "New loadout from current bag",
            help = "Create a loadout that keeps exactly what " .. who .. " carries now.",
            act = function()
                local name = new_loadout(chara)
                local n = snapshot_bag(name, chara)
                notify(string.format("Quartermaster: created '%s' keeping %d items from %s's bag", name, n, who))
            end }
        -- copy from another member's loadout
        local cur = (ln and config.Loadouts[ln]) and ln or nil
        local cur_has = false
        if cur then for _ in pairs(config.Loadouts[cur].items) do cur_has = true; break end end
        for _, other in ipairs(party_ids()) do
            local oln = active_loadout_name(other)
            if other ~= chara and oln and config.Loadouts[oln] and oln ~= cur then
                local key = "copy" .. tostring(other)
                local oname = chara_name(other)
                entries[#entries + 1] = {
                    label = (panel.confirm == key) and ("Click again: replace with " .. oname .. "'s") or ("Copy from " .. oname),
                    col = (panel.confirm == key) and COL.gold or nil,
                    keep_open = cur_has and panel.confirm ~= key,
                    help = "Give " .. who .. " the same keep amounts as " .. oname .. " ('" .. oln .. "')." ..
                        (cur_has and " Replaces " .. who .. "'s current amounts; asks once more." or ""),
                    act = function()
                        if cur_has and panel.confirm ~= key then panel.confirm, panel.confirm_at = key, os.clock(); return end
                        copy_from_member(chara, other); panel.confirm = nil
                    end }
            end
        end
        if cur and cur ~= DEFAULT_LOADOUT then
            entries[#entries + 1] = { label = panel.confirm == "del" and "Click again to delete" or ("Delete '" .. cur .. "'"),
                col = COL.bad, keep_open = panel.confirm ~= "del",
                help = "Delete this loadout for everyone using it. Asks once more.",
                act = function()
                    if panel.confirm == "del" then delete_loadout(cur); panel.confirm = nil
                    else panel.confirm, panel.confirm_at = "del", os.clock() end
                end }
        end
    end
    local w = p.w
    for _, e in ipairs(entries) do w = math.max(w, math.floor(text_w(e.label, small) + pad * 4)) end
    local h = #entries * (bh + 2) + pad * 2 - 2
    local x, y = p.x, p.y
    if p.right then x = p.x - w end
    G.box(x, y, w, h, math.floor(6 * sc), COL.popup, alpha(BRASS, 0.6))
    local cy = y + pad
    local clicked_entry = false
    for _, e in ipairs(entries) do
        if button(e.label, x + pad, cy, w - pad * 2, bh, small, e.col or COL.text, e.help, e.current) then
            e.act(); clicked_entry = true
            save_config(); rows_dirty(); panel.scroll = 0
            if not e.keep_open then panel.popup = nil end
        end
        cy = cy + bh + 2
    end
    if panel.clicked and not clicked_entry and not inside(x, y, w, h) then panel.popup = nil; panel.confirm = nil end
    panel.clicked = false
end

-- 2.11.0: help page, opened with the ? button in the header. Drawn over the panel body, scrolled with the wheel.
-- Entries: { h = heading } | { t = text, col = colour, icon = "lock"|"lock_open"|"pill"|"swatch", ic = icon colour }
local function help_entries()
    local k = key_name(config.Hotkey)
    return {
        { h = "What it does" },
        { t = "Deposit: " .. k .. " puts the selected member's items into storage, but only items storage already has a stack of. Each item keeps its loadout amount in the bag." },
        { t = "Only members with a loadout take part. Without one, a member is left out entirely." },
        { t = "Withdraw: " .. k .. " restocks the selected member from storage up to their loadout amounts." },
        { t = "Hold Ctrl (Ctrl+" .. k .. ") to do the whole party at once. Holding Ctrl also switches the button at the bottom to the party version." },
        { t = "The panel always shows the member selected in the game's party list." },
        { h = "Columns" },
        { t = "bag: how many the member carries.  box: how many are in storage." },
        { t = "keep: how many stay in the bag. Use - and + to change it (Shift: 5 at a time); click the number to keep exactly what the bag holds now. It is saved in the loadout." },
        { t = "F6: what " .. k .. " would do to that item right now:" },
        { t = "-3  stashes 3 into storage", col = COL.bad },
        { t = "+2  takes 2 from storage (Withdraw)", col = COL.good },
        { t = ".   nothing to do (already at the keep amount)", col = COL.muted },
        { t = "new  storage has none yet, so there is no stack to add to. Deposit one by hand once; after that " .. k .. " handles it.", col = COL.dim },
        { h = "Icons and colours" },
        { t = "Open lock: click to lock an item.", icon = "lock_open", ic = COL.faint },
        { t = "Red lock: locked, never deposited. Shows 'never' in the keep column.", icon = "lock", ic = COL.bad },
        { t = "Green name: perishable (food that rots).", icon = "swatch", ic = COL.rots },
        { t = "Grey name: locked item.", icon = "swatch", ic = COL.muted },
        { t = "Blue number pill: the loadout keeps some of this item.", icon = "pill", ic = COL.take },
        { t = "Status line under the button: progress, then the result with the weight moved (red if something went wrong)." },
        { t = "Undo: for 20 seconds after a stash or restock, the Undo button puts everything back (while storage stays open)." },
        { h = "What is managed" },
        { t = "Only Curatives, Implements, Materials and Valuables." },
        { t = "Never touched: equipment, quest and key items, items with an equipped copy, and the equipped lantern." },
        { t = "Also skipped: locked items, tabs turned off and (if turned off) food that rots. Those two settings are in the REFramework menu under Hoarder Deluxe: Quartermaster." },
        { h = "Loadouts" },
        { t = "A loadout is a list of keep amounts. Each party member uses one; several members can share one." },
        { t = "Everyone starts on 'Default': it keeps nothing, so it stores everything storage has a stack of. Default can't be changed or deleted; to set amounts, make a loadout (... > New loadout)." },
        { t = "Lanterns are locked by default (Lantern Oil is not). Click a lantern's lock to unlock it." },
        { t = "Pick a member's loadout with the Loadout box. Picking 'none' leaves that member out of F6 and Ctrl+F6 entirely." },
        { t = "New loadout (in the ... menu) is named after the member: 'Aegon', then 'Aegon 2', 'Aegon 3'..." },
        { t = "The ... menu: New loadout (empty), New loadout from current bag (keeps exactly what the member carries now), Copy from another member (asks before replacing amounts), and Delete (asks twice)." },
        { t = "The 'storage items' box above the list also shows items that are only in storage, so you can add them to a loadout for restocking." },
        { h = "Panel" },
        { t = "Drag the title bar to move the panel; click it to fold or unfold." },
        { t = "Point at anything for a hint in the line at the bottom. Scroll the list with the mouse wheel." },
        { t = "Tabs (All, Cur, Imp, Mat, Val) filter the list like the game's tabs." },
    }
end
local help_cache = { w = nil, lines = nil }
local function wrap_words(str, px, maxw)
    local out, line = {}, ""
    for word in str:gmatch("%S+") do
        local try = (line == "") and word or (line .. " " .. word)
        if line ~= "" and text_w(try, px) > maxw then out[#out + 1] = line; line = word else line = try end
    end
    if line ~= "" then out[#out + 1] = line end
    return out
end
local function draw_help(x, y, w, h, sc, small, rowf, pad)
    G.box(x, y, w, h, math.floor(6 * sc), COL.popup, alpha(BRASS, 0.6))
    local inner_w = w - pad * 3 - math.floor(6 * sc)
    local icon_w = math.floor(20 * sc)
    if help_cache.w ~= inner_w then
        local lines = {}
        for _, e in ipairs(help_entries()) do
            if e.h then
                if #lines > 0 then lines[#lines + 1] = { gap = true } end
                lines[#lines + 1] = { h = e.h }
            else
                local wrapped = wrap_words(e.t, rowf, inner_w - (e.icon and icon_w or 0))
                for i, l in ipairs(wrapped) do
                    lines[#lines + 1] = { t = l, col = e.col, icon = (i == 1) and e.icon or nil, ic = e.ic, indent = e.icon ~= nil }
                end
            end
        end
        help_cache.w, help_cache.lines = inner_w, lines
    end
    local lines = help_cache.lines
    local close_w, bh = math.floor(60 * sc), math.floor(22 * sc)
    text("How it works", x + pad, y + pad, COL.gold, small, true, true)
    if button("Close", x + w - pad - close_w, y + pad - 2 * sc, close_w, bh, rowf, COL.dim, "Close the help page.") then
        panel.popup = nil
        panel.clicked = false
        return
    end
    local top = y + pad + bh + math.floor(4 * sc)
    G.line(x + pad, top - 2 * sc, x + w - pad, top - 2 * sc, COL.line, 1)
    local lh = rowf + math.floor(5 * sc)
    local per = math.max(1, math.floor((y + h - pad - top) / lh))
    local max_scroll = math.max(0, #lines - per)
    if panel.wheel ~= 0 and inside(x, y, w, h) then
        panel.help_scroll = (panel.help_scroll or 0) + (panel.wheel > 0 and -3 or 3)
    end
    panel.help_scroll = math.max(0, math.min(max_scroll, panel.help_scroll or 0))
    for i = 1, per do
        local l = lines[panel.help_scroll + i]
        if l == nil then break end
        local ly = top + (i - 1) * lh
        if l.h then
            text(l.h, x + pad, ly, COL.tab, rowf, true, true)
        elseif l.t then
            local tx = x + pad + (l.indent and icon_w or 0)
            if l.icon == "lock" or l.icon == "lock_open" then
                local s2 = math.floor(14 * sc)
                draw_lock(x + pad + 1 * sc, ly + (rowf - s2) / 2 + 2 * sc, s2, l.ic, l.icon == "lock")
            elseif l.icon == "swatch" then
                G.rrect(x + pad + 2 * sc, ly + rowf * 0.25, 12 * sc, rowf * 0.6, 3 * sc, l.ic)
            elseif l.icon == "pill" then
                G.rrect(x + pad, ly + 1 * sc, 16 * sc, rowf, rowf / 2, alpha(l.ic, 0.16))
                text("3", x + pad + 5 * sc, ly, l.ic, rowf)
            end
            text(l.t, tx, ly, l.col or COL.text, rowf)
        end
    end
    if max_scroll > 0 then
        local sbw = math.floor(5 * sc)
        local sx, sh = x + w - pad - sbw, y + h - pad - top
        G.rrect(sx, top, sbw, sh, sbw / 2, alpha(BRASS, 0.12))
        local th = math.max(10 * sc, sh * per / #lines)
        G.rrect(sx, top + (sh - th) * panel.help_scroll / max_scroll, sbw, th, sbw / 2, alpha(BRASS, 0.75))
    end
    if panel.clicked and not inside(x, y, w, h) then panel.popup = nil end
    panel.clicked = false
end

draw_panel = function()
    local mgr = im()
    if mgr == nil then return end
    read_mouse()
    local W, H = screen_size()
    local sc = H / 1080
    local px, small, rowf = math.floor(19 * sc), math.floor(15 * sc), math.floor(14 * sc)
    local pw, ph = math.floor(PANEL_W * sc), math.floor(PANEL_H * sc)
    local x = math.floor(config.PanelX * W)
    local y = math.floor(config.PanelY * H)
    local head_h, row_h, pad = math.floor(30 * sc), math.floor(22 * sc), math.floor(7 * sc)
    panel.help = nil
    panel.freeze = panel.popup ~= nil

    -- drag by the header (a click without moving collapses/expands)
    if panel.drag then
        if panel.down then
            config.PanelX = math.max(0, math.min(1 - pw / W, (panel.mouse_x - panel.drag.dx) / W))
            config.PanelY = math.max(0, math.min(1 - head_h / H, (panel.mouse_y - panel.drag.dy) / H))
            x, y = math.floor(config.PanelX * W), math.floor(config.PanelY * H)
            if math.abs(panel.mouse_x - panel.drag.sx) + math.abs(panel.mouse_y - panel.drag.sy) > 4 * sc then panel.drag.moved = true end
        else
            if not panel.drag.moved then config.PanelCollapsed = not config.PanelCollapsed end
            panel.drag = nil
            save_config()
        end
    end

    -- character: the member selected on the storage screen
    -- 2.6.2: whenever the storage screen switches character, the panel follows again (the arrows only look at
    -- someone else until then). 2.8.0: works in Withdraw too (get_SelectedCharaID).
    -- 2.9.0: always the member selected on the storage screen (no arrows any more)
    local src_now = source_id()
    if panel.chara ~= src_now then panel.chara = src_now; panel.scroll = 0; rows_dirty() end
    local mode = screen_mode()
    if mode == "withdraw" and panel.chara == STORAGE_ID then panel.chara = PLAYER_ID end

    -- frame: rounded umber panel with a bronze rim (2.15.3: top bar removed)
    local rad = math.floor(8 * sc)
    local fh = config.PanelCollapsed and head_h or ph
    G.box(x, y, pw, fh, rad, COL.bg, COL.border)
    -- header: Georgia title, mode on the right
    local mode_label = mode == "deposit" and "Deposit" or (mode == "withdraw" and "Withdraw" or "Storage")
    text("Quartermaster", x + pad + 2 * sc, y + (head_h - px) / 2 + sc, COL.gold, px, true, true)
    local cm = config.PanelCollapsed and "+" or "-"
    local cmx = x + pw - pad - text_w(cm, px)
    text(cm, cmx, y + (head_h - px) / 2, COL.dim, px)
    local mlx = cmx - pad - text_w(mode_label, small)
    text(mode_label, mlx, y + (head_h - small) / 2 + sc, COL.dim, small)
    if not config.PanelCollapsed then
        local qs = math.floor(20 * sc)
        local qx, qy = mlx - pad - qs, y + (head_h - qs) / 2 + sc
        local open = panel.popup and panel.popup.kind == "help"
        if button("?", qx, qy, qs, qs, small, COL.gold, "How it works: columns, icons, colours, loadouts.", open, nil, true) then
            panel.popup = { kind = "help" }
            panel.help_scroll = 0
            panel.clicked = false
        end
    end
    hint(x, y, pw, head_h, "Drag to move the panel. Click to " .. (config.PanelCollapsed and "open" or "fold") .. " it.")
    if not panel.freeze and inside(x, y, pw, head_h) and panel.clicked and not panel.drag then
        panel.drag = { dx = panel.mouse_x - x, dy = panel.mouse_y - y, sx = panel.mouse_x, sy = panel.mouse_y, moved = false }
        panel.clicked = false
    end
    if config.PanelCollapsed then return end

    local by = y + head_h
    G.line(x + pad, by, x + pw - pad, by, COL.line, 1)
    local cy = by + pad
    local bw, bh = math.floor(24 * sc), math.floor(24 * sc)

    -- character line: follows the selection in the game's party list
    local chara = panel.chara
    local cname = chara_name(chara)
    local role = "(" .. role_of(chara, party_ids()) .. ")"
    local nw, rw = text_w(cname, px, true, true), text_w(role, small)
    local nx0 = x + (pw - nw - rw - 6 * sc) / 2
    text(cname, nx0, cy + (bh - px) / 2, COL.text, px, true, true)
    text(role, nx0 + nw + 6 * sc, cy + (bh - small) / 2 + 2 * sc, COL.dim, small)
    hint(x + pad, cy, pw - pad * 2, bh, "Select a party member in the game's list to see their bag and loadout.")
    cy = cy + bh + pad

    -- loadout line: label, dropdown, ... menu
    local ln = active_loadout_name(chara)
    if ln and not config.Loadouts[ln] then ln = nil end
    local lab = "Loadout"
    text(lab, x + pad, cy + (bh - small) / 2, COL.dim, small)
    local dx = x + pad + text_w(lab, small) + pad
    local mw = bw + math.floor(6 * sc)
    local dw = x + pw - pad - mw - pad - dx
    local lo_label = fit(ln or "none", small, dw - pad * 2 - 12 * sc)
    if button("", dx, cy, dw, bh, small, nil, "Pick which loadout " .. cname .. " uses.") then
        panel.popup = { kind = "loadouts", x = dx, y = cy + bh + 2, w = dw }
        panel.clicked = false
    end
    text(lo_label, dx + pad, cy + (bh - small) / 2, ln and COL.text or COL.dim, small)
    down_arrow(dx + dw - pad - 10 * sc, cy + bh / 2 - 3 * sc, 10 * sc, COL.dim)
    if button("...", x + pw - pad - mw, cy, mw, bh, small, nil, "New, copy or delete loadouts; keep current bag; show storage items.") then
        panel.popup = { kind = "menu", x = x + pw - pad, y = cy + bh + 2, w = math.floor(200 * sc), right = true }
        panel.confirm = nil
        panel.clicked = false
    end
    cy = cy + bh + pad

    -- tab filter, like the game's tabs
    local tabs = { "All", "Curatives", "Implements", "Materials", "Valuables" }
    local tw = math.floor((pw - pad * 2 - 4 * 4) / 5)
    for i, t in ipairs(tabs) do
        local active = (t == "All" and panel.tab == nil) or panel.tab == t
        local label = t == "All" and "All" or TAB_SHORT[t]
        if button(label, x + pad + (i - 1) * (tw + 4), cy, tw, bh, small, active and COL.gold or COL.dim,
            t == "All" and "Show every tab." or ("Show " .. t .. " only."), active, active and BRASS or nil, true) then
            panel.tab = (t ~= "All") and t or nil; panel.scroll = 0
        end
    end
    cy = cy + bh + pad

    -- columns (right-anchored): F6 | keep [-] n [+] | box | bag ; lock and name on the left
    local bsz = math.floor(17 * sc)
    local sbw = math.floor(5 * sc)
    local right = x + pw - pad - sbw - math.floor(4 * sc)
    local f6w = math.floor(30 * sc)
    local numw = math.floor(22 * sc)
    local keep_r = right - f6w - math.floor(4 * sc)
    local keep_l = keep_r - (bsz * 2 + numw)
    local box_r = keep_l - math.floor(6 * sc)
    local bag_r = box_r - math.floor(28 * sc)
    local name_x = x + pad + bsz + math.floor(5 * sc)
    local name_w = bag_r - math.floor(26 * sc) - name_x
    local function rtext(s, rx, ty, col, f) text(s, rx - text_w(s, f), ty, col, f) end
    local hy = cy
    -- 2.14.0: "storage items" checkbox (was in the ... menu): also list items that are only in storage
    do
        local cb = math.floor(13 * sc)
        local cx0, cy0 = x + pad, hy + (small - cb) / 2 + 2 * sc
        local label = "storage items"
        local cw = cb + 5 * sc + text_w(label, small)
        local on = panel.show_storage
        G.box(cx0, cy0, cb, cb, 3 * sc, on and mix(PANEL_RGB, BRASS, 0.55) or COL.btn, on and BRASS or COL.btn_line)
        if on then
            G.line(cx0 + cb * 0.22, cy0 + cb * 0.52, cx0 + cb * 0.42, cy0 + cb * 0.74, COL.text, math.max(1.5, 1.6 * sc))
            G.line(cx0 + cb * 0.42, cy0 + cb * 0.74, cx0 + cb * 0.80, cy0 + cb * 0.28, COL.text, math.max(1.5, 1.6 * sc))
        end
        text(label, cx0 + cb + 5 * sc, hy, on and COL.gold or COL.dim, small)
        hint(cx0, hy - 2 * sc, cw, small + 4 * sc, on and "Showing storage items too. Click to show only what's in the bag and loadout."
            or "Also list items that are only in storage, so you can add them to the loadout.")
        if not panel.freeze and panel.clicked and inside(cx0, hy - 2 * sc, cw, small + 4 * sc) then
            panel.show_storage = not panel.show_storage; rows_dirty(); panel.scroll = 0
        end
    end
    rtext("bag", bag_r, hy, COL.dim, small)
    rtext("box", box_r, hy, COL.dim, small)
    text("keep", keep_l + (keep_r - keep_l - text_w("keep", small)) / 2, hy, COL.dim, small)
    rtext("F6", right, hy, COL.dim, small)
    hint(bag_r - 30 * sc, hy, 30 * sc, small, "How many " .. cname .. " carries.")
    hint(box_r - 26 * sc, hy, 26 * sc, small, "How many are in storage.")
    hint(keep_l, hy, keep_r - keep_l, small, "How many stay in the bag. F6 deposits the rest and restocks up to it.")
    hint(right - f6w, hy, f6w, small, mode == "withdraw" and "What F6 takes from storage for " .. cname .. "."
        or ("What F6 puts into storage from " .. cname .. "'s bag."))
    cy = cy + small + math.floor(4 * sc)
    G.line(x + pad, cy - 2 * sc, x + pw - pad, cy - 2 * sc, COL.line, 1)

    -- list: tab headings + rows, scrolled by the mouse wheel
    local rows, total, total_party = panel_rows(mgr, chara, mode)
    local lines = {}
    local last_tab = nil
    for _, r in ipairs(rows) do
        if panel.tab == nil or r.tab == panel.tab then
            if r.tab ~= last_tab then lines[#lines + 1] = { head = r.tab }; last_tab = r.tab end
            lines[#lines + 1] = r
        end
    end
    local foot_h = bh + pad * 2 + math.floor(small * 2.4) + rowf * 2 + math.floor(8 * sc)
    local list_top, list_bot = cy, y + ph - foot_h
    local per = math.max(1, math.floor((list_bot - list_top) / row_h))
    local max_scroll = math.max(0, #lines - per)
    if not panel.freeze and panel.wheel ~= 0 and inside(x, list_top, pw, list_bot - list_top) then
        panel.scroll = panel.scroll + (panel.wheel > 0 and -3 or 3)
    end
    panel.scroll = math.max(0, math.min(max_scroll, panel.scroll))
    for i = 1, per do
        local r = lines[panel.scroll + i]
        if r == nil then break end
        local ry = list_top + (i - 1) * row_h
        local ty = ry + (row_h - rowf) / 2
        if r.head then
            text(r.head, x + pad, ty, COL.tab, rowf, true, true)
            G.line(x + pad + text_w(r.head, rowf, true, true) + 6 * sc, ry + row_h / 2, right, ry + row_h / 2, COL.line, 1)
        else
            if not panel.freeze and inside(x + pad, ry, right - x - pad, row_h) then
                G.rrect(x + pad - 3 * sc, ry + 1, right - x - pad + 6 * sc, row_h - 2, 4 * sc, COL.row_hover)
            end
            -- lock
            local lx, lyy = x + pad, ry + (row_h - bsz) / 2
            if not ln then
                -- no loadout: rows are shown for reference only
                draw_lock(lx + 2 * sc, lyy + 2 * sc, bsz - 4 * sc, alpha(COL.faint, 0.5), r.never)
                text(fit(r.name, rowf, name_w), name_x, ty, COL.dim, rowf)
                rtext(tostring(r.have), bag_r, ty, COL.dim, rowf)
                rtext(tostring(r.stored), box_r, ty, COL.muted, rowf)
                text("-", keep_l + (keep_r - keep_l - text_w("-", rowf)) / 2, ty, COL.muted, rowf)
                rtext("-", right, ty, COL.muted, rowf)
                hint(x + pad, ry, right - x - pad, row_h, cname .. " has no loadout: pick or create one above to set amounts.")
            elseif button("", lx, lyy, bsz, bsz, rowf, nil,
                r.never and (r.name .. " is locked: never deposited. Click to unlock.")
                or ("Lock " .. r.name .. " so F6 never deposits it.")) then
                if r.never then blacklist_remove(r.id) else blacklist_add(r.id, r.name) end
                rows_dirty()
            end
            if ln then
            draw_lock(lx + 2 * sc, lyy + 2 * sc, bsz - 4 * sc, r.never and COL.bad or COL.faint, r.never)
            -- name, counts
            local ncol = r.never and COL.muted or (r.rots and COL.rots or COL.text)
            text(fit(r.name, rowf, name_w), name_x, ty, ncol, rowf)
            rtext(tostring(r.have), bag_r, ty, r.have > 0 and COL.text or COL.dim, rowf)
            rtext(tostring(r.stored), box_r, ty, COL.dim, rowf)
            -- keep
            local info = string.format("%s%s: %d in bag, %d in storage", r.name, r.rots and " (rots)" or "", r.have, r.stored)
            if r.never then
                local s = "never"
                text(s, keep_l + (keep_r - keep_l - text_w(s, rowf)) / 2, ty, COL.muted, rowf)
                rtext("-", right, ty, COL.dim, rowf)
                hint(name_x, ry, right - name_x, row_h, info .. ". Locked: never deposited.")
            else
                local ky = ry + (row_h - bsz) / 2
                local step = panel.shift and 5 or 1
                if ln == DEFAULT_LOADOUT then
                    -- 2.15.1: Default is read-only: it keeps nothing
                    text("0", keep_l + (keep_r - keep_l - text_w("0", rowf)) / 2, ty, COL.muted, rowf)
                    hint(keep_l, ry, keep_r - keep_l, row_h, "Default keeps nothing and can't be changed. To set amounts, use ... > New loadout.")
                else
                if button("-", keep_l, ky, bsz, bsz, rowf, nil, "Keep fewer " .. r.name .. " (Shift: 5 at a time).")
                    and r.target > 0 then
                    set_target(ensure_loadout(chara), r.id, math.max(0, r.target - step), r.name); rows_dirty()
                end
                local tl = tostring(r.target)
                if r.target > 0 then
                    G.rrect(keep_l + bsz + 2 * sc, ky, numw - 4 * sc, bsz, bsz / 2, alpha(COL.take, 0.16))
                end
                text(tl, keep_l + bsz + (numw - text_w(tl, rowf)) / 2, ty, r.target > 0 and COL.take or COL.muted, rowf)
                if button("+", keep_l + bsz + numw, ky, bsz, bsz, rowf, nil, "Keep more " .. r.name .. " (Shift: 5 at a time).") then
                    set_target(ensure_loadout(chara), r.id, r.target + step, r.name); rows_dirty()
                end
                local nx = keep_l + bsz
                hint(nx, ry, numw, row_h, "Click the number: keep exactly what the bag holds now (" .. r.have .. ").")
                if not panel.freeze and panel.clicked and inside(nx, ry, numw, row_h) then
                    set_target(ensure_loadout(chara), r.id, r.have, r.name); rows_dirty()
                end
                end -- not Default
                -- F6
                local s, col, what
                if r.f6 > 0 and mode == "withdraw" then s, col, what = "+" .. r.f6, COL.good, "F6 takes " .. r.f6 .. " for " .. cname
                elseif r.f6 > 0 then s, col, what = "-" .. r.f6, COL.bad, "F6 stashes " .. r.f6
                else
                    s, col = ".", COL.muted
                    -- 2.6.3: storage has none, so there is no stack to add to: say "new" instead of a dot
                    if mode ~= "withdraw" and not r.why and r.stored == 0 and r.have > r.target then s = "new" end
                    if mode == "withdraw" then
                        what = r.have >= r.target and "F6 leaves it (has enough)" or (r.stored == 0 and "none in storage" or "F6 leaves it")
                    elseif r.why then what = "F6 leaves it (" .. r.why .. ")"
                    elseif r.stored == 0 then what = "F6 leaves it: storage has none to stack onto. Deposit one by hand first"
                    elseif r.have <= r.target then what = "F6 leaves it (keeping " .. r.target .. ")"
                    else what = "F6 leaves it" end
                end
                rtext(s, right, ty, col, rowf)
                local keep_txt = r.target > 0 and (", keep " .. r.target) or ""
                hint(name_x, ry, keep_l - name_x, row_h, info .. keep_txt .. ". " .. what .. ".")
                hint(right - f6w, ry, f6w, row_h, info .. keep_txt .. ". " .. what .. ".")
            end
            end -- if ln
        end
    end
    if #lines == 0 then
        text(panel.tab and ("No " .. panel.tab .. " here.") or "Nothing managed in this bag.", x + pad, list_top, COL.dim, small)
    end
    -- scrollbar
    if max_scroll > 0 then
        local sx, sh = x + pw - pad - sbw, list_bot - list_top
        G.rrect(sx, list_top, sbw, sh, sbw / 2, alpha(BRASS, 0.12))
        local th = math.max(10 * sc, sh * per / #lines)
        local tyy = list_top + (sh - th) * panel.scroll / max_scroll
        G.rrect(sx, tyy, sbw, th, sbw / 2, alpha(BRASS, 0.75))
        hint(sx - 4 * sc, list_top, sbw + 8 * sc, sh, "Scroll with the mouse wheel, or click above/below the bar.")
        if not panel.freeze and panel.clicked and inside(sx - 4 * sc, list_top, sbw + 8 * sc, sh) then
            panel.scroll = panel.scroll + ((panel.mouse_y < tyy) and -per or per)
            panel.scroll = math.max(0, math.min(max_scroll, panel.scroll))
        end
    end

    -- action button
    local fy = list_bot + pad
    local key = key_name(config.Hotkey)
    local party_mode = reframework:is_key_down(0x11) -- holding Ctrl shows (and clicks) the whole-party version
    local n = party_mode and total_party or total
    local alabel, ahelp, acol
    if not ln and not party_mode then
        n = 0
        alabel = "Pick a loadout for " .. cname
        ahelp = cname .. " has no loadout, so F6 leaves them out. Pick one in the Loadout box or create one with ..."
        acol = COL.dim
    elseif mode == "withdraw" then
        if party_mode then
            alabel = n > 0 and string.format("Restock party: %d items  (Ctrl+%s)", n, key) or "Party is stocked"
        else
            alabel = n > 0 and string.format("Restock %s: %d items  (%s)", cname, n, key) or (cname .. " is stocked")
        end
        ahelp = "Takes items from storage up to the keep amounts. Hold Ctrl for the whole party."
        acol = n > 0 and COL.take or COL.dim
    else
        if party_mode then
            alabel = n > 0 and string.format("Stash party: %d items  (Ctrl+%s)", n, key) or "Party: nothing to stash"
        else
            alabel = n > 0 and string.format("Stash %d items  (%s)", n, key) or "Nothing to stash"
        end
        ahelp = "Stashes onto stacks storage already has, keeping loadout amounts. Hold Ctrl for the whole party."
        acol = n > 0 and COL.good or COL.dim
    end
    if button(alabel, x + pad, fy, pw - pad * 2, bh, small, acol, ahelp, false, n > 0 and acol or nil, true)
        and not state.job and n > 0 then
        state.pending = party_mode and "party" or "one"
    end

    -- popup over everything, then the help line
    if panel.popup then
        panel.freeze = false
        if panel.popup.kind == "help" then
            draw_help(x, y + head_h, pw, ph - head_h, sc, small, rowf, pad)
        else
            draw_popup(chara, ln, sc, small)
        end
    end
    if panel.popup and panel.popup.kind == "help" then return end -- the help page covers the status and hint lines
    -- status: progress while a job runs, then the result (and things like "created Loadout 2") for 8 seconds
    local sy = fy + bh + math.floor(4 * sc)
    local status, scol = nil, COL.gold
    if state.job then status = state.result or "Working..."
    elseif state.notice and os.clock() < (state.notice_until or 0) then
        status = state.notice
        scol = (state.errors and #state.errors > 0 and status:find("Problems")) and COL.bad or COL.good
    end
    local function wrap2(str, f, maxw2)
        if text_w(str, f) <= maxw2 then return str, nil end
        local cut = #str
        while cut > 1 and (text_w(str:sub(1, cut), f) > maxw2 or str:sub(cut + 1, cut + 1) ~= " ") do cut = cut - 1 end
        if cut <= 1 then return fit(str, f, maxw2), nil end
        return str:sub(1, cut), fit(str:sub(cut + 2), f, maxw2)
    end
    local undo_w = 0
    if not state.job and state.undo and os.clock() < state.undo.until_t then
        undo_w = math.floor(58 * sc)
        local left = math.ceil(state.undo.until_t - os.clock())
        if button("Undo", x + pw - pad - undo_w, sy - 1 * sc, undo_w, math.floor(20 * sc), rowf, COL.gold,
            "Put back what the last " .. (state.undo.kind == "restock" and "restock" or "stash") .. " moved (" .. left .. " s left).") then
            state.undo_pending = true
        end
        undo_w = undo_w + pad
    end
    if status then
        local s1, s2 = wrap2(status, rowf, pw - pad * 2 - undo_w)
        text(s1, x + pad, sy, scol, rowf)
        if s2 then text(s2, x + pad, sy + rowf + 2 * sc, scol, rowf) end
    end
    fy = fy + rowf * 2 + math.floor(8 * sc)
    local help = panel.help
    if help == nil then
        local k = key_name(config.Hotkey)
        if mode == "withdraw" then help = "Point at anything for help. " .. k .. " restocks " .. cname .. "; Ctrl+" .. k .. " the whole party."
        else help = "Point at anything for help. " .. k .. " stashes " .. cname .. "'s items; Ctrl+" .. k .. " the whole party." end
    end
    local hy2 = fy + bh + math.floor(4 * sc)
    G.line(x + pad, hy2, x + pw - pad, hy2, COL.line, 1)
    -- wrap the help text into two lines
    local maxw = pw - pad * 2
    local l1, rest = help, nil
    if text_w(help, rowf) > maxw then
        local cut = #help
        while cut > 1 and (text_w(help:sub(1, cut), rowf) > maxw or help:sub(cut + 1, cut + 1) ~= " ") do cut = cut - 1 end
        if cut <= 1 then cut = #help end
        l1, rest = help:sub(1, cut), help:sub(cut + 2)
    end
    text(l1, x + pad, hy2 + math.floor(3 * sc), COL.dim, rowf)
    if rest and rest ~= "" then text(fit(rest, rowf, maxw), x + pad, hy2 + math.floor(3 * sc) + rowf + 2 * sc, COL.dim, rowf) end
end

-- The panel is drawn over the game's interface, which hides the game's own cursor under it. While the cursor is over
-- the panel, draw a pointer on top at the same spot (an arrow: dark outline, white fill).
local function draw_pointer(sc)
    local mx, my = panel.mouse_x, panel.mouse_y
    local k = 1.15 * sc
    local pts = { { 0, 0 }, { 0, 17 }, { 4.5, 13 }, { 7.5, 20 }, { 10, 19 }, { 7, 12.5 }, { 12.5, 12.5 } }
    local function P(i) return mx + pts[i][1] * k, my + pts[i][2] * k end
    local function tri(a, b, c, col)
        local ax, ay = P(a); local bx, by = P(b); local cx, cy = P(c)
        G.quad(ax, ay, bx, by, cx, cy, cx, cy, col)
    end
    -- fill: the arrow head and the tail, as triangles
    tri(1, 2, 7, 0xFFFFFFFF)
    tri(3, 4, 6, 0xFFFFFFFF)
    tri(4, 5, 6, 0xFFFFFFFF)
    -- outline
    for i = 1, #pts do
        local j = i % #pts + 1
        local ax, ay = P(i); local bx, by = P(j)
        G.line(ax, ay, bx, by, 0xFF000000, math.max(1, math.floor(1.5 * sc)))
    end
end

panel_has_pointer = function()
    if panel.popup then return true end -- popups can reach past the panel
    if config.PanelCollapsed and not panel.drag then
        local W, H = screen_size()
        local sc = H / 1080
        return inside(math.floor(config.PanelX * W), math.floor(config.PanelY * H), math.floor(PANEL_W * sc), math.floor(30 * sc))
    end
    local W, H = screen_size()
    local sc = H / 1080
    return inside(math.floor(config.PanelX * W), math.floor(config.PanelY * H), math.floor(PANEL_W * sc), math.floor(PANEL_H * sc))
end
draw_pointer_now = function()
    local _, H = screen_size()
    draw_pointer(H / 1080)
end

-- 2.10.0: with the D2D plugin the panel (and its pointer) is drawn from D2D's own draw callback; frame_body then
-- leaves it alone. Fonts are made in D2D's init callback (Segoe UI regular/bold, Georgia bold) for the panel's sizes.
panel_visible = function() return state.menu_open and config.ShowPanel and not reframework:is_drawing_ui() end
-- D2D draws the panel once its fonts are ready; if its init never runs (plugin broken), fall back after 5 seconds.
local d2d_since = os.clock()
panel_d2d = function()
    if not G.d2d then return false end
    if G.ready then return true end
    if os.clock() - d2d_since > 5 then G.d2d = false; state.d2d_info = "D2D never initialised: using the basic renderer" end
    return G.d2d
end
if d2d ~= nil and d2d.register ~= nil then
    local okr, er = pcall(d2d.register, function()
        G.fonts, G.wcache, G.wcount = {}, {}, 0
        local H = 1080
        pcall(function() local _, h = d2d.surface_size(); if type(h) == "number" and h > 0 then H = h end end)
        local sc = H / 1080
        for _, base in ipairs({ 19, 15, 14 }) do
            local px = math.floor(base * sc)
            for _, v in ipairs({ { false, false }, { true, false }, { true, true } }) do
                local okf, f = pcall(d2d.Font.new, v[2] and "Georgia" or "Segoe UI", px, v[1])
                if okf and f then
                    local okm, _, lh = pcall(function() return f:measure("Mg") end)
                    G.fonts[#G.fonts + 1] = { px = px, bold = v[1], serif = v[2], f = f,
                        h = (okm and type(lh) == "number" and lh > 0) and lh or px * 1.3 }
                end
            end
        end
        G.ready = #G.fonts > 0
        state.d2d_info = string.format("D2D ready: %d fonts, surface height %d", #G.fonts, H)
    end, function()
        local now = os.clock()
        local dt = G.last and (now - G.last) or 0
        G.last = now
        if not G.ready then return end
        if not panel_visible() then G.fade = 0; return end
        G.fade = math.min(1, G.fade + dt / 0.18) -- quick fade-in when the storage screen opens
        local okp, ep = pcall(draw_panel)
        if not okp then state.panel_err = tostring(ep) end
        if panel_has_pointer() then pcall(draw_pointer_now) end
    end)
    G.d2d = okr
    if not okr then state.d2d_info = "D2D register failed: " .. tostring(er) end
else
    state.d2d_info = "D2D plugin not installed: using the basic renderer"
end

-- 2.17.0: the REFramework menu holds settings only; loadouts, keep amounts and locks live on the storage panel.
re.on_draw_ui(function()
    if not imgui.tree_node(COLLECTION .. ": " .. MOD .. " " .. VERSION) then return end
    imgui.text("Open home or inn storage and use the Quartermaster panel beside it.")
    imgui.text("Loadouts, keep amounts and locks are all set there; its ? button explains everything.")
    imgui.separator()

    if has_keys then
        imgui.text("Hotkey: " .. (state.binding and "press a key... (Esc cancels)" or key_name(config.Hotkey))
            .. "   (Ctrl + hotkey = whole party)")
        imgui.same_line()
        if imgui.button(state.binding and "Cancel" or "Change") then state.binding = not state.binding end
        if config.Hotkey ~= 0 and not state.binding then
            imgui.same_line()
            if imgui.button("Clear") then config.Hotkey = 0; save_config() end
        end
    else
        imgui.text("Hotkeys need a newer REFramework (no reframework:is_key_down).")
    end

    local changed, v = imgui.checkbox("Show the storage panel", config.ShowPanel)
    if changed then config.ShowPanel = v; save_config() end
    imgui.same_line()
    if imgui.button("Reset panel position") then
        config.PanelX, config.PanelY = 0.008, 0.15; config.PanelCollapsed = false; save_config()
    end

    imgui.separator()
    imgui.text("Never deposited, for every loadout:")
    changed, v = imgui.checkbox("Deposit food that rots", config.DepositRotting)
    if changed then config.DepositRotting = v; save_config() end
    for _, tab in ipairs(TAB_ORDER) do
        local c1, v1 = imgui.checkbox("Deposit " .. tab .. "##tab" .. tab, not config.TabOff[tab])
        if c1 then config.TabOff[tab] = (not v1) or nil; save_config() end
    end

    -- only shown when something needs attention
    if state.d2d_info and not G.d2d then
        imgui.separator()
        imgui.text("Panel look: basic (install the REFramework D2D plugin for the full look).")
    end
    if state.panel_err then imgui.text("Panel error: " .. state.panel_err) end
    imgui.tree_pop()
end)
