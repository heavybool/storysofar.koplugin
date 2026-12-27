local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local Core = dofile(DIR .. "core.lua")

local PART_BYTES = 200000   -- most new book text sent in one request
local RECENT_BYTES = 100000 -- unsummarised text sent with a question
local NOVEL = 1000000       -- characters in the example book behind the menu's prices
local PAGE_STEP = 10
local KEYS = DataStorage:getSettingsDir() .. "/storysofar_keys.lua"
local ARCHIVE = DataStorage:getSettingsDir() .. "/storysofar_series.lua" -- notes by series, for later books

local StorySoFar = WidgetContainer:extend{ name = "storysofar", is_doc_only = true }

local function say(text) UIManager:show(InfoMessage:new{ text = text }) end

local function setting(name) return G_reader_settings:readSetting("storysofar_" .. name) end

-- The service and model in use.
local function chosen()
    return Core.choice(setting("provider"), setting("model"), setting("custom_url"))
end

-- Keys typed on the device have their own file, away from the plugin (so updating it
-- keeps them) and from KOReader's main settings (which people post in bug reports).
local function apiKey(service)
    local typed = LuaSettings:open(KEYS):readSetting(service)
    if type(typed) == "string" and typed ~= "" then return typed end
    local ok, keys = pcall(dofile, DIR .. "keys.lua")
    local key = ok and type(keys) == "table" and keys[service]
    if type(key) == "string" and key ~= "" then return key end
end

-- The Kobo's old glibc reads the DNS servers once and never again, so a lookup made
-- while Wi-Fi was off can break every later one until KOReader restarts.
local function refreshDNS()
    pcall(function()
        local ffi = require("ffi")
        pcall(ffi.cdef, "int __res_init(void);")
        ffi.C.__res_init()
    end)
end

-- Not runWhenOnline: when Wi-Fi is up but its DNS check fails, that reconnects and
-- silently drops the callback. Here the request always runs and reports its own error.
local function whenConnected(callback)
    if NetworkMgr.pending_connection then
        return say(_("Wi-Fi is still connecting. Please try again in a few seconds."))
    end
    NetworkMgr:runWhenConnected(function()
        refreshDNS()
        callback()
    end)
end

-- Runs in a subprocess so the screen stays responsive and a tap cancels.
local function call(choice, key, prompt, label)
    local done, out = Trapper:dismissableRunInSubprocess(function()
        local ok, result = pcall(function()
            local url, headers, body = Core.request(choice, key, prompt)
            local http = require(url:match("^https:") and "ssl.https" or "socket.http")
            local ltn12 = require("ltn12")
            local json = require("json")
            local socketutil = require("socketutil")
            body = json.encode(body)
            headers["Content-Type"] = "application/json"
            headers["Content-Length"] = tostring(#body)
            -- Wi-Fi can need a moment before lookups work. Nothing has been sent when
            -- a lookup fails, so trying again cannot be charged twice.
            local host = url:match("^https?://([^/:]+)")
            local socket = require("socket")
            for _ = 1, 5 do
                if socket.dns.toip(host) then break end
                socket.sleep(2)
                refreshDNS()
            end
            local sink = {}
            socketutil:set_timeout(120, 300)
            local _, status = http.request{ url = url, method = "POST", headers = headers,
                source = ltn12.source.string(body), sink = ltn12.sink.table(sink) }
            socketutil:reset_timeout()
            local decoded_ok, data = pcall(json.decode, table.concat(sink))
            if type(status) ~= "number" then return "ERR\nNo connection: " .. tostring(status) end
            local text, err = Core.reply(choice, status, decoded_ok and data or nil)
            return text and ("OK\n" .. text) or ("ERR\n" .. err)
        end)
        return ok and result or ("ERR\n" .. tostring(result))
    end, label .. "\n\n" .. _("Tap to cancel."), true)
    local logger = require("logger")
    if not done then
        logger.info("storysofar: request cancelled")
        return nil, _("Cancelled.")
    end
    local tag, rest = tostring(out):match("^(%u+)\n(.*)$")
    -- Some services quote the key back in their errors; keep it off the screen and out of the log.
    if tag ~= "OK" and rest and key then
        local at, to = rest:find(key, 1, true)
        while at do
            rest = rest:sub(1, at - 1) .. "[key]" .. rest:sub(to + 1)
            at, to = rest:find(key, at + 5, true)
        end
    end
    logger.info("storysofar: request", choice.service.id, choice.model, tag == "OK" and "ok" or ("failed: " .. tostring(rest)))
    if tag == "OK" then return rest end
    return nil, rest or _("No reply. Please try again.")
end

-- Position just after what is on screen. EPUBs use xpointers, which survive font changes.
function StorySoFar:here()
    local doc = self.ui.document
    local page = self.ui:getCurrentPage()
    if self.ui.rolling then
        local after = page + doc:getVisiblePageCount()
        local last = doc:getPageCount()
        return { xp = doc:getPageXPointer(math.min(after, last)) }
    end
    return { page = page }
end

-- 1: notes are behind the reader, 0: up to date, -1: notes go past this page.
function StorySoFar:compare(notes, here)
    if here.xp then
        if not notes.xp then return 1 end
        local r = self.ui.document:compareXPointers(notes.xp, here.xp)
        return r or 1
    end
    local seen = notes.page or 0
    return here.page > seen and 1 or (here.page == seen and 0 or -1)
end

-- Text between the saved position and `here`, in parts, each with the position it ends at.
function StorySoFar:parts(notes, here)
    local doc = self.ui.document
    local parts, buf, size = {}, {}, 0
    local function flush(mark)
        if size > 0 then parts[#parts + 1] = { text = table.concat(buf, "\n"), mark = mark } end
        buf, size = {}, 0
    end
    local function add(text, mark)
        if text and text ~= "" then buf[#buf + 1] = text; size = size + #text end
        if size >= PART_BYTES then flush(mark) end
    end
    local mark, chapter
    local function heading(page)
        local title = self.ui.toc and self.ui.toc:getTocTitleByPage(page)
        if not title or title == "" then title = "Untitled section" end
        -- Repeated at the top of each part so the model knows where it is.
        if title ~= chapter or size == 0 then buf[#buf + 1] = "[CHAPTER: " .. title .. "]" end
        chapter = title
    end
    -- First page of the next chapter after `page`, so no block spans two chapters.
    local function nextChapter(page)
        local best
        for _, entry in ipairs(self.ui.toc and self.ui.toc.toc or {}) do
            if entry.page > page and (not best or entry.page < best) then best = entry.page end
        end
        return best
    end
    if here.xp then
        if self.ui.toc then self.ui.toc:fillToc() end
        local from = notes and notes.xp or doc:getPageXPointer(1)
        local page = doc:getPageFromXPointer(from)
        local last = doc:getPageFromXPointer(here.xp)
        while page <= last do
            local start = page
            page = math.min(page + PAGE_STEP, nextChapter(page) or math.huge)
            local to = page <= last and doc:getPageXPointer(page) or here.xp
            mark = { xp = to }
            if doc:compareXPointers(from, to) == 1 then
                local text = doc:getTextFromXPointers(from, to)
                if text and text ~= "" then heading(start) end
                add(text, mark)
                from = to
            end
        end
    else
        for page = (notes and notes.page or 0) + 1, here.page do
            local words = {}
            for _, line in ipairs(doc:getPageTextBoxes(page) or {}) do
                for _, box in ipairs(line) do words[#words + 1] = box.word end
            end
            mark = { page = page }
            if #words > 0 then heading(page) end
            add(table.concat(words, " "), mark)
        end
    end
    flush(mark)
    return parts
end

function StorySoFar:notes() return self.ui.doc_settings:readSetting("storysofar") end

local TITLES = { recap = _("Story So Far"), xray = _("X-Ray"), chapters = _("Chapter notes") }

-- X-Ray as a list: section, then bold names, then one definition at a time.
function StorySoFar:showXray(sections)
    local function page(title, text)
        return function() UIManager:show(TextViewer:new{ title = title, text = text }) end
    end
    local items = {}
    for _, s in ipairs(sections) do
        if s.entries then
            local names = {}
            for _, e in ipairs(s.entries) do
                names[#names + 1] = { text = e.name, bold = true, callback = page(e.name, e.text) }
            end
            items[#items + 1] = { text = s.title, mandatory = #names, sub_item_table = names }
        else
            items[#items + 1] = { text = s.title, callback = page(s.title, s.text) }
        end
    end
    local menu
    menu = Menu:new{ title = TITLES.xray, item_table = items, is_borderless = true, covers_fullscreen = true }
    menu.close_callback = function() UIManager:close(menu) end
    -- The stock handler closes the list after a tap; keep it open under the definition.
    function menu:onMenuSelect(item)
        if item.sub_item_table then return Menu.onMenuSelect(self, item) end
        item.callback()
        return true
    end
    UIManager:show(menu)
end

function StorySoFar:show(kind)
    local notes = self:notes()
    local text = notes[kind]
    if kind == "xray" then
        local sections = self:sections(text)
        if #sections > 0 then return self:showXray(sections) end
    end
    if kind == "chapters" then text = Core.chapterText(notes.chapters) end
    if text == "" then text = _("No chapter notes yet. Use Rebuild from scratch to make them.") end
    UIManager:show(TextViewer:new{ title = TITLES[kind], text = text })
end

-- The model and key to use, or nil after asking for whatever is missing. `again` runs once it is there.
function StorySoFar:ready(again)
    local choice = chosen()
    local s = choice.service
    if s.own_url and not choice.url then self:askUrl(again) return end
    if not choice.model then self:askModel(s, again) return end
    local key = apiKey(s.id)
    if not key and not s.own_url then self:askKey(s, again) return end
    return choice, key
end

-- One line of text, saved through `save`, which may return a message to refuse it.
local function askText(title, hint, text, save, again, extra)
    local dialog
    local row = {
        { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
    }
    if extra then
        row[2] = { text = extra.text, callback = function() UIManager:close(dialog) extra.callback() end }
    end
    row[#row + 1] = { text = _("Save"), is_enter_default = true, callback = function()
        local value = dialog:getInputText():gsub("%s", "")
        if value == "" then return end
        local problem = save(value)
        if problem then return say(problem) end
        UIManager:close(dialog)
        if again then again() end
    end }
    dialog = InputDialog:new{ title = title, input = text, input_hint = hint, buttons = { row } }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function StorySoFar:askKey(s, again)
    local store = LuaSettings:open(KEYS)
    local function put(value)
        store:saveSetting(s.id, value)
        store:flush()
    end
    askText(_("API key") .. ": " .. s.label, _("Paste or type your key"), nil, put, again,
        store:readSetting(s.id) and { text = _("Remove"), callback = function() put(nil) end })
end

function StorySoFar:askModel(s, again)
    local typed = setting("provider") == s.id and setting("model") or nil
    askText(_("Model name") .. ": " .. s.label, s.id == "openrouter" and "company/model" or _("Exactly as the service writes it"), typed,
        function(value) self:useModel(s, value) end, again)
end

function StorySoFar:askUrl(again)
    askText(_("Server address (OpenAI format)"), "https://example.com/v1", setting("custom_url"), function(value)
        local url, problem = Core.checkUrl(value)
        if not url then return problem end
        G_reader_settings:saveSetting("storysofar_custom_url", url)
    end, again)
end

function StorySoFar:useModel(s, model)
    G_reader_settings:saveSetting("storysofar_provider", s.id)
    G_reader_settings:saveSetting("storysofar_model", model)
end

function StorySoFar:serviceMenu()
    local menu = {}
    for _i, s in ipairs(Core.services) do
        local items = {}
        local function using(model)
            local c = chosen()
            return c.service == s and c.model == model
        end
        for _j, m in ipairs(s.models) do
            items[#items + 1] = {
                text = string.format(_("%s (about $%.2f a novel)"), m.label, Core.estimate(m.price, NOVEL, NOVEL / PART_BYTES)),
                radio = true,
                checked_func = function() return using(m.id) end,
                callback = function()
                    self:useModel(s, m.id)
                    if not apiKey(s.id) then self:askKey(s) end
                end,
            }
        end
        items[#items + 1] = {
            text_func = function()
                local c = chosen()
                local other = c.service == s and c.model and not c.price
                return other and _("Other model") .. ": " .. c.model or _("Other model...")
            end,
            radio = true,
            checked_func = function()
                local c = chosen()
                return c.service == s and c.model ~= nil and not c.price
            end,
            callback = function()
                self:askModel(s, function() if not apiKey(s.id) and not s.own_url then self:askKey(s) end end)
            end,
        }
        if s.own_url then
            items[#items + 1] = {
                text_func = function() return _("Address") .. ": " .. (setting("custom_url") or _("not set")) end,
                callback = function() self:askUrl() end,
            }
        end
        items[#items + 1] = {
            text_func = function() return _("API key") .. ": " .. (apiKey(s.id) and _("saved") or s.own_url and _("none (optional)") or _("not set")) end,
            callback = function() self:askKey(s) end,
        }
        menu[#menu + 1] = {
            text = s.label,
            checked_func = function() return chosen().service == s end,
            sub_item_table = items,
        }
    end
    return menu
end

-- Bring the saved notes up to the current page, then show `kind`.
function StorySoFar:run(kind)
    local _s, settled = self:series()
    if not settled and not self.asked then
        self.asked = true -- once per opening, if put off
        return self:askSeries(function() self:run(kind) end)
    end
    local notes, here = self:notes(), self:here()
    if notes then
        local order = self:compare(notes, here)
        if order == 0 then return self:show(kind) end
        if order == -1 then
            UIManager:show(ConfirmBox:new{
                text = _("Your saved notes go past this page, so they may contain spoilers from here. Show them anyway?\n\nTo start again from this page, use Rebuild from scratch."),
                ok_text = _("Show"),
                ok_callback = function() self:show(kind) end,
            })
            return
        end
    end
    self:update(kind, notes, here)
end

function StorySoFar:update(kind, notes, here)
    local choice, key = self:ready(function() self:update(kind, notes, here) end)
    if not choice then return end
    Trapper:wrap(function()
        local parts = self:parts(notes, here)
        if #parts == 0 then
            if notes then return self:show(kind) end
            return say(_("No readable text found. Scanned pages are not supported."))
        end
        local chars = 0
        for _, p in ipairs(parts) do chars = chars + #p.text end
        local cost = Core.estimate(choice.price, chars, #parts)
        local question = string.format("%s\n\nNew text: about %d thousand characters, in %d part(s).\n%s",
            choice.label, math.ceil(chars / 1000), #parts,
            cost and (cost < 0.015 and "Rough cost: 1 cent or less." or string.format("Rough cost: %.0f cents.", cost * 100))
                or "Cost: not known for this model. Check its price first.")
        if not Trapper:confirm(question, _("Cancel"), _("Update")) then return end
        whenConnected(function()
            Trapper:wrap(function()
                for i, part in ipairs(parts) do
                    local reply, err = call(choice, key, Core.updatePrompt(notes, part.text),
                        string.format(_("Summarising part %d of %d..."), i, #parts))
                    local new = reply and Core.parseNotes(reply, notes)
                    if not new then
                        return say((err or _("The reply was not in the expected form.")) ..
                            (i > 1 and "\n\n" .. _("Earlier parts are saved; run it again to continue.") or ""))
                    end
                    new.xp, new.page = part.mark.xp, part.mark.page
                    notes = new
                    self.ui.doc_settings:saveSetting("storysofar", notes)
                    self.ui.doc_settings:flush()
                    self:archive()
                end
                self:show(kind)
            end)
        end)
    end)
end

function StorySoFar:ask()
    local dialog
    dialog = InputDialog:new{
        title = _("Ask about what you have read"),
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Ask"), is_enter_default = true, callback = function()
                local question = dialog:getInputText()
                if question == "" then return end
                UIManager:close(dialog)
                self:answer(question)
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function StorySoFar:answer(question)
    local choice, key = self:ready(function() self:answer(question) end)
    if not choice then return end
    whenConnected(function()
        Trapper:wrap(function()
            local notes, here = self:notes(), self:here()
            if notes and self:compare(notes, here) == -1 then notes = nil end
            -- Only the latest stretch of unsummarised text is sent.
            local from = notes
            local page = self.ui:getCurrentPage()
            if not from and here.page then from = { page = math.max(0, page - 250) } end
            local texts = {}
            for _, p in ipairs(self:parts(from, here)) do texts[#texts + 1] = p.text end
            local recent = Core.tail(table.concat(texts, "\n"), RECENT_BYTES)
            local reply, err = call(choice, key, Core.askPrompt(notes, recent, question), _("Thinking..."))
            UIManager:show(TextViewer:new{ title = question, text = reply or err })
        end)
    end)
end

function StorySoFar:rebuild()
    UIManager:show(ConfirmBox:new{
        text = _("Delete this book's saved notes and read it again from the start? This costs a full first run."),
        ok_text = _("Rebuild"),
        ok_callback = function() self:update("recap", nil, self:here()) end,
    })
end

local function seriesFile()
    local ok, data = pcall(dofile, DIR .. "series.lua")
    return ok and type(data) == "table" and data or {}
end

-- This book's series and number, or nil. Trusted only when the reader set it, here or in
-- KOReader's Book information: what comes inside a download is often missing or wrong.
-- The second result is true once there is nothing left to ask.
function StorySoFar:series()
    local set = self.ui.doc_settings:readSetting("storysofar_series")
    if set then return set.name and set or nil, true end
    local ok, custom = pcall(function()
        local file = self.ui.doc_settings:getCustomMetadataFile()
        return file and require("docsettings").openSettingsFile(file):readSetting("custom_props")
    end)
    if ok and custom and custom.series and tonumber(custom.series_index) then
        return { name = custom.series, index = tonumber(custom.series_index) }, true
    end
    return nil, false
end

-- Earlier books that apply to this one, newest first.
function StorySoFar:backs()
    local s = self:series()
    if not s then return {} end
    return Core.background(LuaSettings:open(ARCHIVE):readSetting("series", {}), seriesFile(), s.name, s.index)
end

-- Keeps a copy of this book's notes where later books in the series can find it.
function StorySoFar:archive()
    local ok, err = pcall(function()
        local s, notes = self:series(), self:notes()
        if not s or not notes then return end
        local doc = self.ui.document
        local page = notes.page or notes.xp and doc:getPageFromXPointer(notes.xp)
        local store = LuaSettings:open(ARCHIVE)
        local all = store:readSetting("series", {})
        if Core.archiveBook(all, s.name, { index = s.index, file = doc.file,
            title = self.ui.doc_props and self.ui.doc_props.display_title, xray = notes.xray, recap = notes.recap,
            read = page and math.floor(100 * page / math.max(1, doc:getPageCount())) }) then
            store:saveSetting("series", all)
            store:flush()
        end
    end)
    if not ok then require("logger").warn("storysofar: archive failed:", err) end
end

-- Asks which series this is, with a guess filled in, then runs `after`.
function StorySoFar:askSeries(after)
    local props, s = self.ui.doc_props or {}, self:series()
    local known, seen = {}, {}
    local function add(name)
        local key = Core.seriesKey(name)
        if not seen[key] then seen[key] = true; known[#known + 1] = name end
    end
    for name in pairs(seriesFile()) do add(name) end
    for _, v in pairs(LuaSettings:open(ARCHIVE):readSetting("series", {})) do add(v.name) end
    -- A folder inside a category ("Fantasy/Dune/") usually names the series.
    local home = G_reader_settings:readSetting("home_dir") or require("device").home_dir or ""
    local file, folder = self.ui.document.file or "", nil
    if home ~= "" and file:sub(1, #home + 1) == home .. "/" then
        folder = file:sub(#home + 2):match("^[^/]+/.-([^/]+)/[^/]*$")
    end
    local name, index = Core.guessSeries(props.title or props.display_title, folder, known)
    if s then name, index = s.name, s.index end
    name = name or props.series
    index = index or tonumber(props.series_index)
    local dialog
    local function done(value)
        self.ui.doc_settings:saveSetting("storysofar_series", value)
        self.ui.doc_settings:flush()
        UIManager:close(dialog)
        self:archive()
        if after then return after() end
        local list = {}
        for _, b in ipairs(self:backs()) do list[#list + 1] = b.label end
        say(#list > 0 and _("Earlier notes this book will use:") .. "\n\n" .. table.concat(list, "\n") or _("Saved. No notes on earlier books yet."))
    end
    dialog = MultiInputDialog:new{
        title = _("Which series is this book in?"),
        fields = {
            { description = _("Series"), text = name or "", hint = _("Series name") },
            { description = _("Book number"), text = index and string.format("%g", index) or "", hint = "1", input_type = "number" },
        },
        buttons = { {
            { text = _("Ask later"), id = "close", callback = function()
                UIManager:close(dialog)
                if after then after() end
            end },
            { text = _("Not a series"), callback = function() done({}) end },
            { text = _("Save"), callback = function()
                local f = dialog:getFields()
                local n = tonumber(f[2])
                if Core.seriesKey(f[1]) == "" or not n then return say(_("Please fill in both the series and the book number.")) end
                done({ name = f[1], index = n })
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- X-Ray sections from this book's notes plus earlier books in the series.
function StorySoFar:sections(xray)
    return Core.withSeries(Core.xraySections(xray), self:backs())
end

-- What earlier books left behind, for reading before starting this one. Costs nothing.
function StorySoFar:showEarlier()
    local _s, settled = self:series()
    if not settled then return self:askSeries(function() self:earlierList() end) end
    self:earlierList()
end

function StorySoFar:earlierList()
    local backs = self:backs()
    if #backs == 0 then return say(_("No notes on earlier books in this series.\n\nThey are kept from now on whenever you update a book. For a book you have already read, open it at the end and choose X-Ray.")) end
    local sections = Core.withSeries({}, backs)
    for i = 1, #backs do
        local b = backs[i]
        if b.recap then sections[#sections + 1] = { title = _("Recap") .. ", " .. b.label, text = b.recap } end
    end
    self:showXray(sections)
end

function StorySoFar:onReaderReady() self:archive() end

function StorySoFar:matches(word)
    local notes = self:notes()
    -- Notes written further on than this page would give things away.
    if notes and self:compare(notes, self:here()) == -1 then notes = nil end
    return Core.lookup(self:sections(notes and notes.xray), word)
end

function StorySoFar:showCard(found, highlight, from_dictionary)
    local parts = {}
    for _, e in ipairs(found) do
        parts[#parts + 1] = #found > 1 and (e.name:upper() .. "\n" .. e.text) or e.text
    end
    local card
    local buttons
    if from_dictionary then
        -- The dictionary stays open underneath.
        buttons = { { { text = _("Back to dictionary"), callback = function() card:onClose() end } } }
    end
    card = TextViewer:new{
        title = #found == 1 and found[1].name or _("X-Ray"),
        text = table.concat(parts, "\n\n"),
        buttons_table = buttons,
        add_default_buttons = true,
        close_callback = function()
            if highlight then highlight:clear() end
        end,
    }
    UIManager:show(card)
end

-- Offers an X-Ray button next to the dictionary when the held word is in it.
function StorySoFar:addXrayButtons()
    local function wanted() return G_reader_settings:nilOrTrue("storysofar_hold") end
    local function found_for(word)
        local ok, found = pcall(self.matches, self, word)
        local s = self:series() or {}
        require("logger").info("storysofar: lookup", word, "series", s.name, s.index,
            ok and ("matches " .. #found) or ("error " .. tostring(found)))
        return ok and found or {}
    end
    require("logger").info("storysofar: dictionary button",
        self.ui.dictionary and self.ui.dictionary.addToDictButtons and "registered" or "unavailable")
    if self.ui.dictionary and self.ui.dictionary.addToDictButtons then
        -- popup.word is what was held; popup.lookupword is the headword the
        -- dictionary settled on ("Donut" -> "donat").
        self.ui.dictionary:addToDictButtons({
            id = "storysofar_xray",
            text = _("X-Ray"),
            font_bold = true,
            conditional = true,
            show_func = function(popup)
                return wanted() and not popup.is_wiki and #found_for(popup.word) > 0
            end,
            callback = function(popup)
                self:showCard(found_for(popup.word), nil, true)
            end,
        })
    end
    -- Selections of several words open this menu instead of the dictionary.
    if self.ui.highlight then
        self.ui.highlight:addToHighlightDialog("12_storysofar", function(highlight)
            return {
                text = _("X-Ray"),
                callback = function()
                    local found = found_for(highlight.selected_text.text)
                    highlight:onClose(true)
                    if #found == 0 then
                        highlight:clear()
                        return say(_("Not in the X-Ray yet."))
                    end
                    self:showCard(found, highlight)
                end,
            }
        end)
    end
end

function StorySoFar:init()
    Dispatcher:registerAction("storysofar_recap", { category = "none", event = "StorySoFarRecap", title = _("Story So Far: recap"), reader = true })
    Dispatcher:registerAction("storysofar_xray", { category = "none", event = "StorySoFarXray", title = _("Story So Far: X-Ray"), reader = true })
    Dispatcher:registerAction("storysofar_ask", { category = "none", event = "StorySoFarAsk", title = _("Story So Far: ask"), reader = true })
    -- Put the entry first under Tools instead of wherever it would sort.
    local tools = require("ui/elements/reader_menu_order").tools
    if tools and tools[1] ~= "storysofar" then table.insert(tools, 1, "storysofar") end
    self.ui.menu:registerToMainMenu(self)
    self:addXrayButtons()
end

function StorySoFar:onStorySoFarRecap() self:run("recap") return true end
function StorySoFar:onStorySoFarXray() self:run("xray") return true end
function StorySoFar:onStorySoFarAsk() self:ask() return true end

function StorySoFar:addToMainMenu(menu_items)
    menu_items.storysofar = {
        text = _("Story So Far"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Recap"), callback = function() self:run("recap") end },
            { text = _("X-Ray"), callback = function() self:run("xray") end },
            { text = _("Chapter notes"), callback = function() self:run("chapters") end },
            { text = _("Ask a question"), callback = function() self:ask() end },
            { text = _("X-Ray button in the dictionary"),
                checked_func = function() return G_reader_settings:nilOrTrue("storysofar_hold") end,
                callback = function() G_reader_settings:flipNilOrTrue("storysofar_hold") end },
            { text = _("Earlier books in the series"), callback = function() self:showEarlier() end },
            { text_func = function()
                local s, settled = self:series()
                if s then return string.format("%s: %s, %g", _("Series"), s.name, s.index) end
                return settled and _("Series: none") or _("Series: not set")
            end, callback = function() self:askSeries() end },
            { text_func = function() return _("AI service") .. ": " .. (chosen().label or chosen().service.label) end,
                sub_item_table = self:serviceMenu() },
            { text = _("Rebuild from scratch"), callback = function() self:rebuild() end },
        },
    }
end

return StorySoFar
