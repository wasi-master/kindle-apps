--[[--
Kindle Bangla: browse and download books from kindlebangla.com.

Menu location: Search (magnifying glass) > Kindle Bangla, in both the file
manager and the reader.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local KBApi = require("kbapi")
local KBBookView = require("kbbookview")
local KBGrid = require("kbgrid")
local Prefetch = require("kbprefetch")

local SETTING_DIR = "kindlebangla_download_dir"
local SETTING_LIST_VIEW = "kindlebangla_list_view" -- true: plain list instead of cover grid
-- Covers to prefetch for a list you haven't opened yet (roughly one portrait screen).
local COVERS_PER_PAGE = 12

local KindleBangla = WidgetContainer:extend{
    name = "kindlebangla",
    is_doc_only = false,
}

function KindleBangla:init()
    self.cache_dir = DataStorage:getDataDir() .. "/cache/kindlebangla"
    if lfs.attributes(self.cache_dir, "mode") ~= "directory" then
        util.makePath(self.cache_dir)
    end
    KBApi.cache_dir = self.cache_dir
    -- Cheap check (no DNS lookup); a failed request still falls back to cache.
    KBApi.is_online = function() return NetworkMgr:isConnected() end
    KBApi.before_network = function() Prefetch:stop() end
    self:cleanTempFiles()
    self.screens = {}
    self.ui.menu:registerToMainMenu(self)
end

function KindleBangla:addToMainMenu(menu_items)
    menu_items.kindlebangla = {
        text = _("Kindle Bangla"),
        sorting_hint = "search",
        sub_item_table = {
            {
                text = _("Browse books"),
                callback = function() self:openBrowser() end,
            },
            {
                text = _("Search"),
                callback = function() self:openBrowser(function() self:showSearchDialog() end) end,
            },
            {
                text = _("Show grids (covers, dense lists)"),
                checked_func = function()
                    return not G_reader_settings:isTrue(SETTING_LIST_VIEW)
                end,
                callback = function()
                    G_reader_settings:flipNilOrFalse(SETTING_LIST_VIEW)
                end,
            },
            {
                text_func = function()
                    return T(_("Clear cache (%1)"), self:cacheSizeText())
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    UIManager:show(ConfirmBox:new{
                        text = _("Delete all cached pages, lists, covers and download links? Books in your download folder are kept."),
                        ok_text = _("Clear"),
                        ok_callback = function()
                            require("ffi/util").purgeDir(self.cache_dir)
                            util.makePath(self.cache_dir)
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        end,
                    })
                end,
            },
            {
                text_func = function()
                    return T(_("Download folder: %1"), self:getDownloadDir())
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:chooseDownloadDir(touchmenu_instance)
                end,
            },
        },
    }
end

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

function KindleBangla:getDefaultDir()
    local home = G_reader_settings:readSetting("home_dir")
    if not home or lfs.attributes(home, "mode") ~= "directory" then
        local ok, fmutil = pcall(require, "apps/filemanager/filemanagerutil")
        home = ok and fmutil.getDefaultDir and fmutil.getDefaultDir() or DataStorage:getDataDir()
    end
    return home .. "/Kindle Bangla"
end

function KindleBangla:getDownloadDir()
    return G_reader_settings:readSetting(SETTING_DIR) or self:getDefaultDir()
end

function KindleBangla:chooseDownloadDir(touchmenu_instance)
    local DownloadMgr = require("ui/downloadmgr")
    DownloadMgr:new{
        onConfirm = function(path)
            G_reader_settings:saveSetting(SETTING_DIR, path)
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end,
    }:chooseDir(self:getDownloadDir())
end

function KindleBangla:cacheSizeText()
    local total = 0
    local ok = pcall(function()
        for f in lfs.dir(self.cache_dir) do
            local size = lfs.attributes(self.cache_dir .. "/" .. f, "size")
            if size and f ~= "." and f ~= ".." then total = total + size end
        end
    end)
    if not ok then return "?" end
    return util.getFriendlySize(total)
end

-- Remove temp files left by a prefetch that was stopped mid-write.
function KindleBangla:cleanTempFiles()
    pcall(function()
        for f in lfs.dir(self.cache_dir) do
            if f:match("%.part%.%d+$") or f:match("%.tmp%.%d+$") then
                os.remove(self.cache_dir .. "/" .. f)
            end
        end
    end)
end

function KindleBangla:ensureDownloadDir()
    local dir = self:getDownloadDir()
    if lfs.attributes(dir, "mode") ~= "directory" then
        util.makePath(dir)
    end
    if lfs.attributes(dir, "mode") ~= "directory" then
        return nil, T(_("Cannot create folder:\n%1"), dir)
    end
    return dir
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

function KindleBangla:showError(msg)
    UIManager:show(InfoMessage:new{ text = msg })
end

-- Like withLoading(), but first tries fn() from cache without the network
-- (fresh hits when online, any cached copy when offline), so a cached page
-- appears without a "Loading…" box (an extra e-ink flash).
function KindleBangla:load(text, fn, retry)
    KBApi.no_network = true
    local ok, a, b = pcall(fn)
    KBApi.no_network = false
    if ok and a ~= nil then return a, b end
    return self:withLoading(text, fn, retry)
end

-- Run fn() behind a "Loading…" message. fn returns the result or
-- nil, err. Returns what fn returns; shows an error on failure. When the
-- page is not cached and we're offline, turn Wi-Fi on and call retry().
function KindleBangla:withLoading(text, fn, retry)
    local msg = InfoMessage:new{ text = text }
    UIManager:show(msg)
    UIManager:forceRePaint()
    local ok, a, b = pcall(fn)
    UIManager:close(msg)
    if not ok then
        logger.warn("KindleBangla:", a)
        self:showError(T(_("Network error:\n%1"), tostring(a)))
        return nil
    end
    if a == nil then
        if b == KBApi.OFFLINE then
            if retry then
                NetworkMgr:runWhenOnline(retry)
            else
                self:showError(_("Not cached yet. Turn on Wi-Fi to load it."))
            end
        else
            self:showError(T(_("Could not load:\n%1"), tostring(b)))
        end
        return nil
    end
    return a, b
end

---------------------------------------------------------------------------
-- Screens: the root menu, then book lists (grids or plain lists) and
-- full-screen book pages
---------------------------------------------------------------------------

function KindleBangla:useGrids()
    return not G_reader_settings:isTrue(SETTING_LIST_VIEW)
end

function KindleBangla:openBrowser(after_open)
    if not self.menu then
        self.menu = Menu:new{
            title = _("Kindle Bangla"),
            item_table = self:rootItems(),
            covers_fullscreen = true,
            is_borderless = true,
            is_popout = false,
            title_bar_fm_style = true,
            title_bar_left_icon = "appbar.search",
            onLeftButtonTap = function() self:showSearchDialog() end,
            onMenuSelect = function(_menu, item)
                if item.callback then item.callback() end
                return true
            end,
            onReturn = function() self:goBack() end,
            close_callback = function() self:closeBrowser() end,
        }
        self.menu.paths = {}
        UIManager:show(self.menu)
        self:prefetchRoot()
    end
    if after_open then after_open() end
end

function KindleBangla:closeBrowser()
    Prefetch:stop()
    self:cleanTempFiles()
    local screens = self.screens
    self.screens = {}
    for i = #screens, 1, -1 do
        screens[i].on_close = nil
        screens[i]:onClose()
    end
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
end

function KindleBangla:pushScreen(widget)
    widget.on_close = function(w) self:popScreen(w) end
    table.insert(self.screens, widget)
    UIManager:show(widget)
end

function KindleBangla:popScreen(widget)
    for i, w in ipairs(self.screens) do
        if w == widget then table.remove(self.screens, i) break end
    end
    -- Resume prefetching for whatever is on top now.
    local top = self.screens[#self.screens]
    if top and top.on_page then
        top.on_page(top)
    elseif not top and self.menu then
        self:prefetchRoot()
    end
end

-- Replace the menu contents, remembering the current ones for "back".
-- Only used in list mode.
function KindleBangla:pushPage(title, items)
    table.insert(self.menu.paths, {
        title = self.menu.title,
        items = self.menu.item_table,
        page = self.menu.page,
    })
    self.menu.title = title
    self.menu:switchItemTable(title, items)
end

function KindleBangla:goBack()
    local prev = table.remove(self.menu.paths)
    if not prev then return end
    self.menu.title = prev.title
    -- Menu takes an item number; use the first item of the remembered page.
    local itemnumber = (prev.page - 1) * (self.menu.perpage or 1) + 1
    self.menu:switchItemTable(prev.title, prev.items, itemnumber)
end

function KindleBangla:rootItems()
    return {
        {
            text = _("New books"),
            callback = function()
                self:openBookList(_("New books"), function(page) return KBApi:getBooks(page) end, 1)
            end,
        },
        {
            text = _("Categories"),
            callback = function() self:openCategories() end,
        },
        {
            text = _("Writers"),
            callback = function() self:openWriters(1) end,
        },
        {
            text = _("Search…"),
            callback = function() self:showSearchDialog() end,
        },
    }
end

---------------------------------------------------------------------------
-- Prefetch plans. Each builds a list of jobs for the background process,
-- most urgent first. Everything lands in the disk cache.
---------------------------------------------------------------------------

local function coverJobs(jobs, books, from, to)
    for i = from or 1, math.min(to or #books, #books) do
        local book = books[i]
        if book and book.cover then
            table.insert(jobs, function() KBApi:getCover(book.cover) end)
        end
    end
end

local function detailJobs(jobs, books, from, to)
    for i = from or 1, math.min(to or #books, #books) do
        local book = books[i]
        if book then
            table.insert(jobs, function() KBApi:getBookDetails(book.slug) end)
        end
    end
end

-- A list page fetched in the background, then the covers of its first
-- `covers` books.
local function listJob(jobs, loader, page, covers)
    table.insert(jobs, function()
        local books = loader(page)
        if books and covers > 0 then
            for i = 1, math.min(covers, #books) do
                if books[i].cover then KBApi:getCover(books[i].cover) end
            end
        end
    end)
end

function KindleBangla:prefetchRoot()
    local jobs = {}
    listJob(jobs, function(p) return KBApi:getBooks(p) end, 1, COVERS_PER_PAGE)
    table.insert(jobs, function() KBApi:getCategories() end)
    table.insert(jobs, function() KBApi:getWriters(1) end)
    listJob(jobs, function(p) return KBApi:getBooks(p) end, 2, COVERS_PER_PAGE)
    Prefetch:start(jobs)
end

function KindleBangla:prefetchBookGrid(grid, loader, state)
    local jobs = {}
    local per = grid.per_page
    local first = (grid.page - 1) * per + 1
    local items = grid.items
    -- 1. what's on screen
    coverJobs(jobs, items, first, first + per - 1)
    -- 2. the next page, both ways
    coverJobs(jobs, items, first + per, first + 2 * per - 1)
    if first > 1 then coverJobs(jobs, items, first - per, first - 1) end
    -- 3. book pages for what's on screen, so opening a book is usually instant
    detailJobs(jobs, items, first, first + per - 1)
    -- 4. the next two site pages and their covers
    if grid.has_next then
        listJob(jobs, loader, state.last_page + 1, 2 * per)
        listJob(jobs, loader, state.last_page + 2, per)
    end
    -- 5. covers for everything else already loaded, details for the next screen
    coverJobs(jobs, items, first + 2 * per)
    detailJobs(jobs, items, first + per, first + 2 * per - 1)
    Prefetch:start(jobs, function(done)
        if not grid.closed then grid:refreshCovers() end
    end)
end

-- For a page of categories or writers: the visible tiles' first list
-- pages, then up to COVERS_PER_PAGE covers of each one's first page of books.
function KindleBangla:prefetchIndexGrid(grid, make_loader, next_index_page)
    local jobs = {}
    local visible = grid:pageItems()
    for _i, item in ipairs(visible) do
        listJob(jobs, make_loader(item), 1, 0)
    end
    if next_index_page then table.insert(jobs, next_index_page) end
    for _i, item in ipairs(visible) do
        listJob(jobs, make_loader(item), 1, COVERS_PER_PAGE)
    end
    Prefetch:start(jobs)
end

---------------------------------------------------------------------------
-- Book lists, categories, writers
---------------------------------------------------------------------------

-- loader(page) returns books, has_next or nil, err.
function KindleBangla:openBookList(title, loader, page)
    local books, has_next = self:load(_("Loading…"), function() return loader(page) end,
        function() self:openBookList(title, loader, page) end)
    if not books then return end
    if #books == 0 then
        self:showError(_("No books found."))
        return
    end
    if self:useGrids() then
        self:openBookGrid(title, loader, page, books, has_next)
        return
    end
    local items = {}
    for _i, book in ipairs(books) do
        table.insert(items, {
            text = book.title,
            mandatory = book.author,
            callback = function() self:showBook(book) end,
        })
    end
    if has_next then
        table.insert(items, {
            text = T(_("Next page (%1) ▸"), page + 1),
            callback = function() self:openBookList(title, loader, page + 1) end,
        })
    end
    local page_title = page > 1 and T("%1 (%2)", title, page) or title
    self:pushPage(page_title, items)
end

local function withSubtitles(books)
    for _i, b in ipairs(books) do b.subtitle = b.author end
    return books
end

function KindleBangla:openBookGrid(title, loader, page, books, has_next)
    local state = { last_page = page }
    self:pushScreen(KBGrid:new{
        title = title,
        mode = "cover",
        items = withSubtitles(books),
        has_next = has_next,
        load_more = function()
            local more, more_next = self:load(_("Loading…"), function()
                return loader(state.last_page + 1)
            end)
            if more then state.last_page = state.last_page + 1 end
            return more and withSubtitles(more), more_next
        end,
        on_select = function(book) self:showBook(book) end,
        cover_lookup = function(book) return KBApi:getCover(book.cover, true) end,
        on_page = function(grid) self:prefetchBookGrid(grid, loader, state) end,
    })
end

local function categoryLoader(cat)
    return function(page) return KBApi:getCategoryBooks(cat.slug, page) end
end

local function writerLoader(w)
    return function(page) return KBApi:getWriterBooks(w.slug, page) end
end

function KindleBangla:openCategories()
    local cats = self:load(_("Loading…"), function() return KBApi:getCategories() end,
        function() self:openCategories() end)
    if not cats then return end

    if self:useGrids() then
        for _i, c in ipairs(cats) do c.title = c.name end
        self:pushScreen(KBGrid:new{
            title = _("Categories"),
            mode = "text",
            items = cats,
            on_select = function(cat)
                self:openBookList(cat.name, categoryLoader(cat), 1)
            end,
            on_page = function(grid) self:prefetchIndexGrid(grid, categoryLoader) end,
        })
        return
    end

    local items = {}
    for _i, cat in ipairs(cats) do
        table.insert(items, {
            text = cat.name,
            callback = function() self:openBookList(cat.name, categoryLoader(cat), 1) end,
        })
    end
    self:pushPage(_("Categories"), items)
end

function KindleBangla:openWriters(page)
    local writers, has_next = self:load(_("Loading…"), function()
        return KBApi:getWriters(page)
    end, function() self:openWriters(page) end)
    if not writers then return end

    if self:useGrids() then
        local state = { last_page = page }
        for _i, w in ipairs(writers) do w.title = w.name end
        self:pushScreen(KBGrid:new{
            title = _("Writers"),
            mode = "text",
            items = writers,
            has_next = has_next,
            load_more = function()
                local more, more_next = self:load(_("Loading…"), function()
                    return KBApi:getWriters(state.last_page + 1)
                end)
                if more then
                    state.last_page = state.last_page + 1
                    for _i, w in ipairs(more) do w.title = w.name end
                end
                return more, more_next
            end,
            on_select = function(w)
                self:openBookList(w.name, writerLoader(w), 1)
            end,
            on_page = function(grid)
                local next_page = grid.has_next and function()
                    KBApi:getWriters(state.last_page + 1)
                end
                self:prefetchIndexGrid(grid, writerLoader, next_page)
            end,
        })
        return
    end

    local items = {}
    for _i, w in ipairs(writers) do
        table.insert(items, {
            text = w.name,
            callback = function() self:openBookList(w.name, writerLoader(w), 1) end,
        })
    end
    if has_next then
        table.insert(items, {
            text = T(_("Next page (%1) ▸"), page + 1),
            callback = function() self:openWriters(page + 1) end,
        })
    end
    self:pushPage(page > 1 and T(_("Writers (%1)"), page) or _("Writers"), items)
end

function KindleBangla:showSearchDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Search Kindle Bangla"),
        input = self.last_query or "",
        input_hint = _("Search term"),
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Search"),
                is_enter_default = true,
                callback = function()
                    local query = util.trim(dialog:getInputText() or "")
                    UIManager:close(dialog)
                    if query == "" then return end
                    self.last_query = query
                    self:openBookList(T(_("Search: %1"), query), function(page)
                        return KBApi:search(query, page)
                    end, 1)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

---------------------------------------------------------------------------
-- Book page and download
---------------------------------------------------------------------------

function KindleBangla:showBook(book)
    local details = self:load(_("Loading…"), function()
        return KBApi:getBookDetails(book.slug)
    end, function() self:showBook(book) end)
    if not details then return end
    if not book.cover_path then
        book.cover_path = KBApi:getCover(book.cover or details.cover, true)
    end
    self:pushScreen(KBBookView:new{
        book = book,
        details = details,
        on_download = function() self:startDownload(book, details) end,
    })
end

function KindleBangla:startDownload(book, details)
    local files = self:load(_("Finding files…"), function()
        return KBApi:getDownloadFiles(details.download_path)
    end, function() self:startDownload(book, details) end)
    if not files then return end

    -- Prefer real book files; fall back to archives (unpacked after download).
    local books, archives = {}, {}
    for _i, f in ipairs(files) do
        if f.is_book then
            table.insert(f.is_archive and archives or books, f)
        end
    end
    if #books == 0 then books = archives end
    if #books == 0 then
        self:showError(_("This book's folder has no readable files."))
        return
    end
    if #books == 1 then
        self:downloadFile(books[1])
        return
    end

    -- Several formats (for example EPUB and PDF): let the user pick.
    local dialog
    local buttons = {}
    for _i, f in ipairs(books) do
        table.insert(buttons, {{
            text = f.name,
            callback = function()
                UIManager:close(dialog)
                self:downloadFile(f)
            end,
        }})
    end
    table.insert(buttons, {{
        text = _("Cancel"),
        callback = function() UIManager:close(dialog) end,
    }})
    dialog = ButtonDialog:new{
        title = _("Choose a file to download"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function KindleBangla:downloadFile(file)
    local dir, err = self:ensureDownloadDir()
    if not dir then
        self:showError(err)
        return
    end

    local function doDownload()
        NetworkMgr:runWhenOnline(function()
            local path = self:withLoading(T(_("Downloading…\n%1"), file.name or ""), function()
                return KBApi:downloadFile(file.id, dir, file.name)
            end)
            if path and KBApi.isArchive(path) then
                path = self:unpack(path, dir)
            end
            if path then self:downloaded(path) end
        end)
    end

    if file.name then
        local path = dir .. "/" .. KBApi.safeFilename(file.name)
        if lfs.attributes(path, "mode") == "file" then
            UIManager:show(ConfirmBox:new{
                text = T(_("A file with this name already exists:\n%1\n\nOpen it, or download it again?"), file.name),
                ok_text = _("Open"),
                ok_callback = function() self:openBook(path) end,
                cancel_text = _("Download again"),
                cancel_callback = doDownload,
            })
            return
        end
    end
    doDownload()
end

-- Unpack a downloaded archive and delete it. On failure the archive is
-- kept, and withLoading shows the error.
function KindleBangla:unpack(archive_path, dir)
    local book_path, err = self:withLoading(_("Unpacking…"), function()
        return KBApi.extractBook(archive_path, dir)
    end)
    if not book_path then
        logger.warn("KindleBangla: unpack failed:", err)
        return nil
    end
    os.remove(archive_path)
    return book_path
end

function KindleBangla:downloaded(path)
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then
        FileManager.instance:onRefresh()
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("Downloaded:\n%1\n\nOpen it now?"), path),
        ok_text = _("Open"),
        ok_callback = function() self:openBook(path) end,
        cancel_text = _("Later"),
    })
end

function KindleBangla:openBook(path)
    self:closeBrowser()
    -- Open on the next tick, once our screens are really gone, then force a
    -- full e-ink refresh so nothing of them stays on the panel.
    UIManager:nextTick(function()
        local ReaderUI = require("apps/reader/readerui")
        ReaderUI:showReader(path)
        UIManager:scheduleIn(1.5, function() UIManager:setDirty(nil, "full") end)
    end)
end

return KindleBangla
