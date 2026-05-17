local ButtonDialog = require("ui/widget/buttondialog")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local StardictBook = WidgetContainer:extend{
    name = "stardictbook",
    is_doc_only = true,
    title = _("Dictionary Book Reader"),
    selected_dictionary = nil,
    headwords = nil,
    current_index = 1,
}

local function getIfosInDir(path)
    local ifos = {}
    local ok, iter, dir_obj = pcall(lfs.dir, path)
    if ok then
        for name in iter, dir_obj do
            if name ~= "." and name ~= ".." and name ~= "res" then
                local fullpath = path .. "/" .. name
                local attributes = lfs.attributes(fullpath)
                if attributes ~= nil then
                    if attributes.mode == "directory" then
                        local child_ifos = getIfosInDir(fullpath)
                        for _, ifo in ipairs(child_ifos) do
                            table.insert(ifos, ifo)
                        end
                    elseif fullpath:match("%.ifo$") then
                        table.insert(ifos, fullpath)
                    end
                end
            end
        end
    end
    return ifos
end

local function readDictionaryName(ifo_path)
    local f = io.open(ifo_path, "r")
    if not f then
        return nil
    end
    local content = f:read("*all")
    f:close()
    return content:match("\nbookname=(.-)\r?\n")
end

local function getDictionaryDir()
    return G_defaults:readSetting("STARDICT_DATA_DIR") or
        os.getenv("STARDICT_DATA_DIR") or
        DataStorage:getDataDir() .. "/data/dict"
end

local function parseIdxFile(idx_path)
    local f = io.open(idx_path, "rb")
    if not f then
        return nil, _("Missing index file")
    end
    local content = f:read("*all")
    f:close()

    local words = {}
    local pos = 1
    local len = #content
    while pos <= len do
        local nul = content:find("\0", pos, true)
        if not nul then
            break
        end
        local word = content:sub(pos, nul - 1)
        if nul + 8 > len then
            break
        end
        local b1, b2, b3, b4 = content:byte(nul + 1, nul + 4)
        local b5, b6, b7, b8 = content:byte(nul + 5, nul + 8)
        if not b8 then
            break
        end
        table.insert(words, word)
        pos = nul + 9
    end
    return words
end

local function normalizeDefinitionText(text)
    if not text then
        return ""
    end
    local decode_entities = function(str)
        str = str:gsub("&nbsp;", " ")
        str = str:gsub("&lt;", "<")
        str = str:gsub("&gt;", ">")
        str = str:gsub("&amp;", "&")
        str = str:gsub("&quot;", '"')
        str = str:gsub("&#39;", "'")
        return str
    end
    text = decode_entities(text)
    text = text:gsub("<br ?/?>", "\n")
    text = text:gsub("<[^>]->", "")
    return text
end

function StardictBook:onDispatcherRegisterActions()
    Dispatcher:registerAction("stardictbook_open", {
        category = "none",
        event = "OpenStardictBook",
        title = _("Dictionary Book Reader"),
        reader = true,
    })
end

function StardictBook:init()
    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    self.selected_dictionary = nil
    self.headwords = {}
    self.current_index = 1
end

function StardictBook:addToMainMenu(menu_items)
    menu_items.stardict_book = {
        text = _("Dictionary book reader"),
        sorting_hint = "more_tools",
        callback = function()
            self:showMainMenu()
        end,
    }
end

function StardictBook:getAvailableDictionaries()
    local result = {}
    local dict_dir = getDictionaryDir()
    local dirs = { dict_dir }
    local dict_ext = dict_dir .. "_ext"
    if lfs.attributes(dict_ext, "mode") == "directory" then
        table.insert(dirs, dict_ext)
    end

    for _, base_dir in ipairs(dirs) do
        local ifos = getIfosInDir(base_dir)
        for _, ifo_path in ipairs(ifos) do
            local name = readDictionaryName(ifo_path)
            if name then
                table.insert(result, {
                    file = ifo_path,
                    name = name,
                })
            end
        end
    end

    table.sort(result, function(a, b)
        local al = a.name:lower()
        local bl = b.name:lower()
        if al == bl then
            return a.name < b.name
        end
        return al < bl
    end)
    return result
end

function StardictBook:ensureHeadwords()
    if not self.selected_dictionary then
        return false
    end
    if self.headwords and #self.headwords > 0 then
        return true
    end

    local idx_path = self.selected_dictionary.file:gsub("%.ifo$", ".idx")
    local words, err = parseIdxFile(idx_path)
    if not words then
        UIManager:show(InfoMessage:new{ text = err })
        return false
    end
    self.headwords = words
    self.current_index = 1
    return true
end

function StardictBook:findHeadword(query)
    if not query or query == "" then
        return nil
    end
    local normalized_query = query:lower()
    for index, headword in ipairs(self.headwords) do
        if headword:lower() == normalized_query then
            return index
        end
    end
    for index, headword in ipairs(self.headwords) do
        if headword:lower():sub(1, #normalized_query) == normalized_query then
            return index
        end
    end
    return nil
end

function StardictBook:showEntryViewer(word, result)
    local cur = self.current_index
    local total = #self.headwords
    local title = T(_("%1 (%2/%3)"), word, cur, total)
    local text = T(_("%1\n\n%2"), word, normalizeDefinitionText(result.definition or _("No definition.")))

    -- Build neighbour rows: up to 3 before and 3 after current entry
    local CONTEXT = 3
    local buttons_table = {}

    local prev_indices = {}
    for i = math.max(1, cur - CONTEXT), cur - 1 do
        table.insert(prev_indices, i)
    end
    local next_indices = {}
    for i = cur + 1, math.min(total, cur + CONTEXT) do
        table.insert(next_indices, i)
    end

    -- Previous neighbours: oldest first so reading top-to-bottom = going back
    for nb_idx, nb in ipairs(prev_indices) do
        local nb_word = self.headwords[nb]
        local nb_i = nb
        table.insert(buttons_table, {{
            text = T(_("← %1"), nb_word),
            callback = function()
                UIManager:close(textviewer)
                self:openDictionaryEntry(nb_i)
            end,
        }})
    end

    -- Next neighbours
    for nb_idx, nb in ipairs(next_indices) do
        local nb_word = self.headwords[nb]
        local nb_i = nb
        table.insert(buttons_table, {{
            text = T(_("→ %1"), nb_word),
            callback = function()
                UIManager:close(textviewer)
                self:openDictionaryEntry(nb_i)
            end,
        }})
    end

    table.insert(buttons_table, {
        {
            text = _("Jump to headword"),
            callback = function()
                UIManager:close(textviewer)
                self:showHeadwordInput()
            end,
        },
        {
            text = _("Close"),
            callback = function()
                UIManager:close(textviewer)
            end,
        },
    })

    local textviewer = require("ui/widget/textviewer"):new{
        title = title,
        text = text,
        text_type = "lookup",
        buttons_table = buttons_table,
        add_default_buttons = false,
    }
    UIManager:show(textviewer)
end

function StardictBook:openDictionaryEntry(index)
    if not self.selected_dictionary then
        UIManager:show(InfoMessage:new{ text = _("No dictionary selected.") })
        return
    end
    if not self:ensureHeadwords() then
        return
    end
    if index < 1 or index > #self.headwords then
        UIManager:show(InfoMessage:new{ text = _("No more headwords in this dictionary.") })
        return
    end
    self.current_index = index

    local word = self.headwords[index]
    if not self.ui or not self.ui.dictionary then
        UIManager:show(InfoMessage:new{ text = _("Dictionary lookup is not available in this view.") })
        return
    end

    local results = self.ui.dictionary:startSdcv(word, { self.selected_dictionary.name }, false)
    if not results or #results == 0 then
        UIManager:show(InfoMessage:new{ text = _("No definition found for this headword.") })
        return
    end
    self:showEntryViewer(word, results[1])
end

function StardictBook:openCurrentEntry()
    if not self.selected_dictionary then
        UIManager:show(InfoMessage:new{ text = _("No dictionary selected.") })
        return
    end
    if not self:ensureHeadwords() then
        return
    end
    self:openDictionaryEntry(self.current_index)
end

function StardictBook:showHeadwordInput()
    if not self.selected_dictionary then
        UIManager:show(InfoMessage:new{ text = _("No dictionary selected.") })
        return
    end
    if not self:ensureHeadwords() then
        return
    end

    local dialog
    dialog = InputDialog:new{
        title = _("Jump to headword"),
        input = "",
        input_hint = _("Enter the headword to jump to"),
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("Go"),
                is_enter_default = true,
                callback = function()
                    local term = dialog:getInputText()
                    UIManager:close(dialog)
                    local index = self:findHeadword(term)
                    if index then
                        self:openDictionaryEntry(index)
                    else
                        UIManager:show(InfoMessage:new{ text = _("Headword not found.") })
                    end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function StardictBook:showDictionarySelection()
    local dictionaries = self:getAvailableDictionaries()
    if #dictionaries == 0 then
        UIManager:show(InfoMessage:new{ text = _("No StarDict dictionaries found in the dictionary path.") })
        return
    end

    local dialog
    local rows = {}
    for dict_idx, dict in ipairs(dictionaries) do
        table.insert(rows, {{
            text = dict.name,
            callback = function()
                self.selected_dictionary = dict
                self.headwords = {}
                self.current_index = 1
                UIManager:show(InfoMessage:new{ text = T(_("Selected dictionary: %1"), dict.name) })
                UIManager:close(dialog)
            end,
        }})
    end

    dialog = ButtonDialog:new{
        title = _("Choose a StarDict dictionary"),
        buttons = rows,
        shrink_unneeded_width = true,
    }
    UIManager:show(dialog)
end

function StardictBook:showMainMenu()
    local selected_name = self.selected_dictionary and self.selected_dictionary.name or _("None")
    local dialog
    dialog = ButtonDialog:new{
        title = _("Dictionary book reader"),
        buttons = {
            {{
                text = T(_("Selected dictionary: %1"), selected_name),
                callback = function() end,
            }},
            {{
                text = _("Select dictionary"),
                callback = function()
                    UIManager:close(dialog)
                    self:showDictionarySelection()
                end,
            }},
            {{
                text = _("Open first entry"),
                callback = function()
                    UIManager:close(dialog)
                    self:openDictionaryEntry(1)
                end,
            }},
            {{
                text = _("Open current entry"),
                callback = function()
                    UIManager:close(dialog)
                    self:openCurrentEntry()
                end,
            }},
            {{
                text = _("Open previous entry"),
                callback = function()
                    UIManager:close(dialog)
                    self:openDictionaryEntry(self.current_index - 1)
                end,
            }},
            {{
                text = _("Open next entry"),
                callback = function()
                    UIManager:close(dialog)
                    self:openDictionaryEntry(self.current_index + 1)
                end,
            }},
            {{
                text = _("Jump to headword"),
                callback = function()
                    UIManager:close(dialog)
                    self:showHeadwordInput()
                end,
            }},
        },
        shrink_unneeded_width = true,
    }
    UIManager:show(dialog)
end

return StardictBook
