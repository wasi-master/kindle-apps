--[[--
Full-screen book page: cover (when one decodes), title, author, category
(when listed), a scrollable description and Download / Close buttons.
]]

local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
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
local ScrollTextWidget = require("ui/widget/scrolltextwidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Screen = Device.screen
local _ = require("gettext")

local KBBookView = InputContainer:extend{
    book = nil,          -- list entry: title, author, category, cover_path
    details = nil,       -- parsed book page: title, author, description, download_path
    on_download = nil,   -- function()
    on_close = nil,      -- function(view)
    covers_fullscreen = true,
}

function KBBookView:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    local pad = Size.padding.large
    local inner_w = sw - 2 * pad

    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back } },
            ScrollDown = { { Device.input.group.PgFwd } },
            ScrollUp = { { Device.input.group.PgBack } },
        }
    end
    self.ges_events = {
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }

    local book, details = self.book, self.details or {}
    local title = details.title or book.title
    local author = details.author or book.author or ""

    local title_bar = TitleBar:new{
        width = sw,
        fullscreen = true,
        title = title,
        with_bottom_line = true,
        close_callback = function() self:onClose() end,
        show_parent = self,
    }

    -- Header: cover on the left, text on the right.
    local cover_w = math.floor(sw * 0.3)
    local cover_h = math.floor(cover_w * 1.45)
    local cover
    if book.cover_path then
        local ok, img = pcall(function()
            local w = ImageWidget:new{
                file = book.cover_path, width = cover_w, height = cover_h, scale_factor = 0,
            }
            w:getSize()
            return w
        end)
        if ok then cover = img end
    end
    local text_w = inner_w - (cover and (cover_w + pad) or 0)
    local info = VerticalGroup:new{
        align = "left",
        TextBoxWidget:new{
            text = title,
            face = Font:getFace("tfont", 22),
            bold = true,
            width = text_w,
        },
        VerticalSpan:new{ width = Size.padding.default },
        TextBoxWidget:new{
            text = author,
            face = Font:getFace("cfont", 18),
            width = text_w,
        },
    }
    if book.category and book.category ~= "" then
        table.insert(info, VerticalSpan:new{ width = Size.padding.small })
        table.insert(info, TextBoxWidget:new{
            text = book.category,
            face = Font:getFace("cfont", 15),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            width = text_w,
        })
    end
    local header = HorizontalGroup:new{ align = "top" }
    if cover then
        table.insert(header, CenterContainer:new{ dimen = Geom:new{ w = cover_w, h = cover_h }, cover })
        table.insert(header, HorizontalSpan:new{ width = pad })
    end
    table.insert(header, info)

    local buttons = ButtonTable:new{
        width = inner_w,
        buttons = {{
            {
                text = _("Close"),
                callback = function() self:onClose() end,
            },
            {
                text = _("Download"),
                enabled = details.download_path ~= nil,
                callback = function()
                    if self.on_download then self.on_download() end
                end,
            },
        }},
        zero_sep = true,
        show_parent = self,
    }

    local desc = details.description
    if not desc or desc == "" then desc = _("No description.") end
    local text_h = sh - title_bar:getHeight() - header:getSize().h - buttons:getSize().h - 4 * pad
    self.scroll_text = ScrollTextWidget:new{
        text = desc,
        face = Font:getFace("cfont", 18),
        width = inner_w,
        height = math.max(text_h, Screen:scaleBySize(80)),
        dialog = self,
    }

    self[1] = FrameContainer:new{
        width = sw, height = sh,
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0, padding = 0, margin = 0,
        VerticalGroup:new{
            align = "center",
            title_bar,
            VerticalSpan:new{ width = pad },
            CenterContainer:new{
                dimen = Geom:new{ w = sw, h = header:getSize().h },
                HorizontalGroup:new{ header, HorizontalSpan:new{ width = math.max(0, inner_w - header:getSize().w) } },
            },
            VerticalSpan:new{ width = pad },
            self.scroll_text,
            VerticalSpan:new{ width = pad },
            buttons,
        },
    }
end

function KBBookView:onShow()
    UIManager:setDirty(self, function() return "flashui", self.dimen end)
end

function KBBookView:onSwipe(_arg, ges)
    if ges.direction == "north" or ges.direction == "west" then
        self.scroll_text:scrollText(1)
        return true
    elseif ges.direction == "south" or ges.direction == "east" then
        self.scroll_text:scrollText(-1)
        return true
    end
    return false
end

function KBBookView:onScrollDown()
    self.scroll_text:scrollText(1)
    return true
end

function KBBookView:onScrollUp()
    self.scroll_text:scrollText(-1)
    return true
end

function KBBookView:onClose()
    if self.closed then return true end
    self.closed = true
    UIManager:close(self, "flashui")
    if self.on_close then self.on_close(self) end
    return true
end

return KBBookView
