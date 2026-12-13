--[[--
Full-screen paged grid.

Two modes:
  "cover": book covers with title and author underneath.
  "text":  dense tiles of text (categories, writers).

Items are tables with `title`, optional `subtitle` and, in cover mode,
`cover` (URL) and `cover_path` (local file, filled in as covers arrive).

Covers are never fetched here: the caller prefetches them (in a background
process) and calls refreshCovers() to pick up new files from the cache.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local Screen = Device.screen
local T = require("ffi/util").template

local KBGrid = InputContainer:extend{
    title = "",
    mode = "cover",       -- or "text"
    items = nil,
    has_next = false,     -- more results available from the site
    load_more = nil,      -- function() -> items, has_next (or nil)
    on_select = nil,      -- function(item)
    on_close = nil,       -- function(grid)
    on_page = nil,        -- function(grid): page shown, start prefetching
    cover_lookup = nil,   -- function(item) -> cached cover path or nil
    covers_fullscreen = true,
}

function KBGrid:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.landscape = sw > sh
    self.page = 1
    self.gap = Size.padding.large

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    if Device:hasKeys() then
        self.key_events = {
            NextPage = { { Device.input.group.PgFwd } },
            PrevPage = { { Device.input.group.PgBack } },
            Close = { { Device.input.group.Back } },
        }
    end

    self.title_bar = TitleBar:new{
        width = sw,
        fullscreen = true,
        title = self.title,
        with_bottom_line = true,
        close_callback = function() self:onClose() end,
        show_parent = self,
    }
    self:buildFooter()

    if self.mode == "text" then
        self:layoutText()
    else
        self:layoutCovers()
    end
    self:update()
end

function KBGrid:buildFooter()
    local icon = Screen:scaleBySize(36)
    self.prev_button = Button:new{
        icon = "chevron.left", icon_width = icon, icon_height = icon,
        bordersize = 0, show_parent = self,
        callback = function() self:onPrevPage() end,
    }
    self.next_button = Button:new{
        icon = "chevron.right", icon_width = icon, icon_height = icon,
        bordersize = 0, show_parent = self,
        callback = function() self:onNextPage() end,
    }
    self.page_text = TextWidget:new{ text = "", face = Font:getFace("cfont", 18) }
    self.footer_h = self.prev_button:getSize().h
end

-- Height left for the grid between title bar and footer.
function KBGrid:gridHeight()
    return self.dimen.h - self.title_bar:getHeight() - self.footer_h
end

local function measure(widget)
    local h = widget:getSize().h
    widget:free()
    return h
end

function KBGrid:layoutCovers()
    self.cols = self.landscape and 6 or 4
    self.title_face = Font:getFace("cfont", 14)
    self.author_face = Font:getFace("cfont", 12)
    local w = 100
    self.title_h = measure(TextBoxWidget:new{ text = "অ\nA", face = self.title_face, bold = true, width = w })
    self.author_h = measure(TextBoxWidget:new{ text = "অA", face = self.author_face, width = w })
    self.text_block_h = Size.padding.small + self.title_h + self.author_h

    local grid_h = self:gridHeight()
    self.cell_w = math.floor((self.dimen.w - (self.cols + 1) * self.gap) / self.cols)
    -- Aim for covers about 1.35x as tall as wide, then fit whole rows.
    local ideal_h = math.floor(self.cell_w * 1.35) + self.text_block_h
    self.rows = math.max(1, math.floor((grid_h - self.gap) / (ideal_h + self.gap) + 0.5))
    self.cell_h = math.floor((grid_h - self.gap) / self.rows) - self.gap
    self.cover_h = self.cell_h - self.text_block_h
    if self.cover_h < self.cell_w then
        -- Rounding up a row made covers too squat: drop it.
        self.rows = math.max(1, self.rows - 1)
        self.cell_h = math.floor((grid_h - self.gap) / self.rows) - self.gap
        self.cover_h = self.cell_h - self.text_block_h
    end
    self.per_page = self.cols * self.rows
end

function KBGrid:layoutText()
    self.cols = self.landscape and 4 or 3
    self.tile_face = Font:getFace("cfont", 17)
    self.tile_pad = Size.padding.default
    local line2 = measure(TextBoxWidget:new{ text = "অ\nA", face = self.tile_face, width = 100 })
    self.cell_w = math.floor((self.dimen.w - (self.cols + 1) * self.gap) / self.cols)
    self.cell_h = line2 + 2 * self.tile_pad + 2 * Size.border.thin
    local grid_h = self:gridHeight()
    self.rows = math.max(1, math.floor((grid_h - self.gap) / (self.cell_h + self.gap)))
    self.per_page = self.cols * self.rows
end

function KBGrid:pageCount()
    return math.max(1, math.ceil(#self.items / self.per_page))
end

-- Items shown on page p (default: current page).
function KBGrid:pageItems(p)
    p = p or self.page
    local list = {}
    local first = (p - 1) * self.per_page + 1
    for i = first, math.min(first + self.per_page - 1, #self.items) do
        table.insert(list, self.items[i])
    end
    return list
end

function KBGrid:buildCover(item)
    local w, h = self.cell_w, self.cover_h
    if item.cover_path then
        -- ImageWidget decodes lazily; force it here so a broken file
        -- falls back to the placeholder instead of failing at paint time.
        local ok, img = pcall(function()
            local widget = ImageWidget:new{
                file = item.cover_path, width = w, height = h, scale_factor = 0,
            }
            widget:getSize()
            return widget
        end)
        if ok then
            return CenterContainer:new{ dimen = Geom:new{ w = w, h = h }, img }
        end
        logger.warn("KindleBangla: bad cover", item.cover_path, img)
        os.remove(item.cover_path)
        item.cover_path = nil
    end
    local b = Size.border.thin
    return FrameContainer:new{
        width = w, height = h,
        bordersize = b, padding = 0, margin = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = w - 2 * b, h = h - 2 * b },
            TextBoxWidget:new{
                text = item.title,
                face = self.title_face,
                width = w - 2 * b - 2 * Size.padding.default,
                alignment = "center",
            },
        },
    }
end

function KBGrid:buildCoverCell(item)
    return VerticalGroup:new{
        align = "center",
        self:buildCover(item),
        VerticalSpan:new{ width = Size.padding.small },
        TextBoxWidget:new{
            text = item.title,
            face = self.title_face,
            bold = true,
            width = self.cell_w,
            height = self.title_h,
            height_overflow_show_ellipsis = true,
            alignment = "center",
        },
        TextBoxWidget:new{
            text = (item.subtitle and item.subtitle ~= "") and item.subtitle or " ",
            face = self.author_face,
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            width = self.cell_w,
            height = self.author_h,
            height_overflow_show_ellipsis = true,
            alignment = "center",
        },
    }
end

function KBGrid:buildTextCell(item)
    local b = Size.border.thin
    local inner_w = self.cell_w - 2 * b - 2 * self.tile_pad
    local inner_h = self.cell_h - 2 * b - 2 * self.tile_pad
    return FrameContainer:new{
        width = self.cell_w, height = self.cell_h,
        bordersize = b, radius = Size.radius.default,
        padding = self.tile_pad, margin = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            TextBoxWidget:new{
                text = item.title,
                face = self.tile_face,
                width = inner_w,
                height = inner_h,
                height_overflow_show_ellipsis = true,
                alignment = "center",
            },
        },
    }
end

-- Rebuild the widget tree for the current page. quiet: don't notify
-- on_page (used for cover refreshes and empty load-more redraws).
function KBGrid:update(quiet)
    -- Free only the grid: the title bar and footer buttons are reused.
    if self.grid_widget then self.grid_widget:free() end

    local items = self:pageItems()
    local grid = VerticalGroup:new{ align = "left" }
    self.cells = {}
    local y = self.title_bar:getHeight() + self.gap
    local idx = 0
    for _r = 1, self.rows do
        table.insert(grid, VerticalSpan:new{ width = self.gap })
        local row = HorizontalGroup:new{ align = "top", HorizontalSpan:new{ width = self.gap } }
        local x = self.gap
        for _c = 1, self.cols do
            idx = idx + 1
            local item = items[idx]
            if item then
                if self.mode == "cover" then
                    if not item.cover_path and self.cover_lookup then
                        item.cover_path = self.cover_lookup(item)
                    end
                    table.insert(row, self:buildCoverCell(item))
                else
                    table.insert(row, self:buildTextCell(item))
                end
                table.insert(self.cells, {
                    item = item,
                    rect = Geom:new{ x = x, y = y, w = self.cell_w, h = self.cell_h },
                })
            end
            table.insert(row, HorizontalSpan:new{ width = self.gap + (item and 0 or self.cell_w) })
            x = x + self.cell_w + self.gap
        end
        table.insert(grid, row)
        y = y + self.cell_h + self.gap
    end
    self.grid_widget = grid

    -- Pad so the footer sits at the bottom whatever the rows measured.
    local used = self.title_bar:getHeight() + grid:getSize().h + self.footer_h
    local filler = math.max(0, self.dimen.h - used)
    if used > self.dimen.h then
        logger.warn("KindleBangla: grid overflows by", used - self.dimen.h)
    end

    local pages = self:pageCount()
    self.page_text:setText(T("%1 / %2%3", self.page, pages, self.has_next and "+" or ""))
    self.prev_button:enableDisable(self.page > 1)
    self.next_button:enableDisable(self.page < pages or self.has_next)

    self[1] = FrameContainer:new{
        width = self.dimen.w,
        height = self.dimen.h,
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0, padding = 0, margin = 0,
        VerticalGroup:new{
            align = "center",
            self.title_bar,
            grid,
            VerticalSpan:new{ width = filler },
            HorizontalGroup:new{
                align = "center",
                self.prev_button,
                HorizontalSpan:new{ width = Screen:scaleBySize(30) },
                self.page_text,
                HorizontalSpan:new{ width = Screen:scaleBySize(30) },
                self.next_button,
            },
        },
    }
    if self.shown then UIManager:setDirty(self, "ui") end
    if not quiet and self.on_page then self.on_page(self) end
end

-- Pick up covers that arrived in the cache since the last draw. Redraws
-- only if something new is visible. Returns the number of new covers.
function KBGrid:refreshCovers()
    if self.closed or self.mode ~= "cover" or not self.cover_lookup then return 0 end
    local found = 0
    for _i, item in ipairs(self:pageItems()) do
        if not item.cover_path and item.cover then
            local path = self.cover_lookup(item)
            if path then
                item.cover_path = path
                found = found + 1
            end
        end
    end
    if found > 0 then self:update(true) end
    return found
end

-- Number of items on the current page still waiting for a cover.
function KBGrid:missingCovers()
    local n = 0
    for _i, item in ipairs(self:pageItems()) do
        if item.cover and not item.cover_path then n = n + 1 end
    end
    return n
end

function KBGrid:onShow()
    self.shown = true
    -- UIManager:show() without a refresh type paints but never refreshes
    -- the panel; flash the whole screen so the previous one is fully gone.
    UIManager:setDirty(self, function() return "flashui", self.dimen end)
end

function KBGrid:onTap(_arg, ges)
    for _i, cell in ipairs(self.cells or {}) do
        if ges.pos:intersectWith(cell.rect) then
            if self.on_select then self.on_select(cell.item) end
            return true
        end
    end
    return false
end

function KBGrid:onSwipe(_arg, ges)
    local dir = ges.direction
    if dir == "west" then
        return self:onNextPage()
    elseif dir == "east" then
        return self:onPrevPage()
    end
    return false
end

function KBGrid:onNextPage()
    if self.page < self:pageCount() then
        self.page = self.page + 1
        self:update()
    elseif self.has_next and self.load_more then
        local more, has_next = self.load_more()
        if more and #more > 0 then
            for _i, item in ipairs(more) do table.insert(self.items, item) end
            self.has_next = has_next
            self.page = self.page + 1
            self:update()
        elseif more then
            self.has_next = false
            self:update(true)
        end
    end
    return true
end

function KBGrid:onPrevPage()
    if self.page > 1 then
        self.page = self.page - 1
        self:update()
    end
    return true
end

function KBGrid:onClose()
    if self.closed then return true end
    self.closed = true
    UIManager:close(self, "flashui")
    if self.on_close then self.on_close(self) end
    return true
end

function KBGrid:onCloseWidget()
    self.closed = true
    if self.grid_widget then self.grid_widget:free() end
end

return KBGrid
