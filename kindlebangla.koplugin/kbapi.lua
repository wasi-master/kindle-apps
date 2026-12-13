--[[--
Scraper for kindlebangla.com.

The site is server-rendered HTML. A book's download link usually redirects
to a public Google Drive folder, so a download takes up to three requests:
  1. /download/<slug>                 -> Location header (folder or file URL)
  2. drive.google.com/embeddedfolderview?id=<folder>  -> file list (folder only)
  3. drive.usercontent.google.com/download?id=<file>  -> the file itself
A direct file link skips step 2. Steps 1 and 2 are cached.

Parsing functions take an HTML string and have no KOReader dependencies,
so they can be tested with plain Lua.
]]

local KBApi = {
    -- Set by main.lua. When cache_dir is nil, nothing is cached.
    cache_dir = nil,
    -- Optional function returning false when the device is surely offline.
    is_online = nil,
    -- Error value returned when we are offline and have nothing cached.
    OFFLINE = "offline",
    -- Error value returned by a cache-only attempt (no_network) that missed.
    MISS = "miss",
    -- When true, nothing touches the network: fresh cache hits online,
    -- any cached copy when offline.
    no_network = false,
    -- Called before cached() produces a value over the network, and before
    -- a file download (main.lua pauses background prefetching so the two
    -- don't share slow Wi-Fi).
    before_network = nil,
    -- Cache lifetimes, in seconds. Stale entries are still used when the
    -- network fails.
    ttl = {
        list = 12 * 3600,           -- book lists, writers, search results
        index = 7 * 24 * 3600,      -- category index
        details = 30 * 24 * 3600,   -- book pages, download links, Drive folders
    },
    -- Cover width requested from Cloudinary, in pixels.
    cover_width = 320,
    -- Appended to temp file names; set per process so the background
    -- prefetcher and the UI never write the same temp file.
    tmp_suffix = "",

    base_url = "https://www.kindlebangla.com",
    user_agent = "KOReader-KindleBangla/1.0",
    -- File types worth offering; Drive folders also hold covers and .opf files.
    book_exts = { epub = true, pdf = true, mobi = true, azw3 = true, azw = true,
                  fb2 = true, djvu = true, cbz = true, txt = true, docx = true },
    -- Older books come as archives holding a Calibre folder (.epub, .kfx,
    -- cover, .opf). We download those and unpack the most preferred book file.
    archive_exts = { rar = true, zip = true, ["7z"] = true },
    -- Which file to take out of an archive, best first. KFX is left out:
    -- KOReader can't open it.
    book_preference = { "epub", "azw3", "mobi", "fb2", "pdf", "djvu", "cbz", "azw", "docx", "txt" },
}

---------------------------------------------------------------------------
-- String helpers
---------------------------------------------------------------------------

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local entities = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ",
    ndash = "–", mdash = "—", hellip = "…", lsquo = "‘", rsquo = "’",
    ldquo = "“", rdquo = "”",
}

local function utf8_char(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
                           0x80 + math.floor(cp / 0x40) % 0x40,
                           0x80 + cp % 0x40)
    else
        return string.char(0xF0 + math.floor(cp / 0x40000),
                           0x80 + math.floor(cp / 0x1000) % 0x40,
                           0x80 + math.floor(cp / 0x40) % 0x40,
                           0x80 + cp % 0x40)
    end
end

function KBApi.decodeEntities(s)
    s = s:gsub("&#[xX](%x+);", function(h) return utf8_char(tonumber(h, 16)) end)
    s = s:gsub("&#(%d+);", function(d) return utf8_char(tonumber(d)) end)
    s = s:gsub("&(%a+);", function(name) return entities[name] end)
    return s
end

function KBApi.cleanText(s)
    if not s then return nil end
    s = s:gsub("<br%s*/?>", "\n"):gsub("</p>", "\n"):gsub("<[^>]+>", "")
    s = KBApi.decodeEntities(s)
    s = s:gsub("[ \t\r]+", " "):gsub(" *\n *", "\n"):gsub("\n\n\n+", "\n\n")
    return trim(s)
end

-- Percent-encode everything except unreserved characters and the URL
-- structure characters we keep: / ? = & % :
function KBApi.encodeUrl(url)
    return (url:gsub("[^%w%-%._~/%?=&%%:]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

-- Encode a value for use inside a query string.
function KBApi.encodeQuery(s)
    return (s:gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

-- Build an absolute URL from a site-relative href ("book/x", "/book/x").
function KBApi:absolute(href)
    if href:match("^https?://") then return href end
    if href:sub(1, 1) ~= "/" then href = "/" .. href end
    return self.base_url .. href
end

---------------------------------------------------------------------------
-- HTML parsing (pure)
---------------------------------------------------------------------------

-- Book cards appear on /books, /category/x, /writer/x and search results.
-- Each card has a link to book/<slug>, then an <h3> title,
-- a <p> author and a <span> category.
function KBApi.parseBookList(html)
    local books, seen = {}, {}
    local positions = {}
    local init = 1
    while true do
        local s, e, slug = html:find('href="/?book/([^"]+)"', init)
        if not s then break end
        table.insert(positions, { s = s, e = e, slug = slug })
        init = e + 1
    end
    for i, pos in ipairs(positions) do
        local stop = positions[i + 1] and positions[i + 1].s - 1 or #html
        local chunk = html:sub(pos.e + 1, stop)
        local title = chunk:match("<h3[^>]*>(.-)</h3>")
        if title and not seen[pos.slug] then
            seen[pos.slug] = true
            local author = chunk:match("<p[^>]*>(.-)</p>")
            local category = chunk:match('<span[^>]*class="[^"]*rounded[^"]*"[^>]*>(.-)</span>')
            -- The cover <img> comes just before the link, after the
            -- previous card's link.
            local before = html:sub(i > 1 and positions[i - 1].e + 1 or 1, pos.s - 1)
            local cover
            for src in before:gmatch('<img src="([^"]+)"') do
                if src:find("book_cover", 1, true) then cover = src end
            end
            table.insert(books, {
                slug = KBApi.decodeEntities(pos.slug),
                title = KBApi.cleanText(title),
                author = author and KBApi.cleanText(author) or "",
                category = category and KBApi.cleanText(category) or "",
                cover = cover,
            })
        end
    end
    return books
end

-- Category and writer index pages: a link with a visible name.
function KBApi.parseCategories(html)
    local list, seen = {}, {}
    for slug, inner in html:gmatch('href="/?category/([^"]+)"[^>]*>(.-)</a>') do
        local name = inner:match("<span[^>]*>(.-)</span>") or inner
        name = KBApi.cleanText(name)
        if name ~= "" and not seen[slug] then
            seen[slug] = true
            table.insert(list, { slug = KBApi.decodeEntities(slug), name = name })
        end
    end
    return list
end

function KBApi.parseWriters(html)
    local list, seen = {}, {}
    for slug, inner in html:gmatch('href="/?writer/([^"]+)"(.-)</a>') do
        local name = inner:match('alt="([^"]*)"') or inner:match("<span[^>]*>(.-)</span>") or ""
        name = KBApi.cleanText(name)
        if name == "" then name = slug:gsub("%-", " ") end
        if not seen[slug] then
            seen[slug] = true
            table.insert(list, { slug = KBApi.decodeEntities(slug), name = name })
        end
    end
    return list
end

-- True if the page links to page n+1.
function KBApi.hasNextPage(html, page)
    return html:find("[?&]page=" .. (page + 1) .. "[\"&]") ~= nil
end

function KBApi.parseBookDetails(html)
    local details = {}
    -- First <h1> is the title, second (if any) the author.
    local h1s = {}
    for inner in html:gmatch("<h1[^>]*>(.-)</h1>") do
        table.insert(h1s, KBApi.cleanText(inner))
    end
    details.title = h1s[1]
    details.author = h1s[2]
    details.description = KBApi.cleanText(html:match('class="prose[^"]*">(.-)</div>'))
    details.download_path = html:match('href="(/download/[^"]+)"')
    if details.download_path then
        details.download_path = KBApi.decodeEntities(details.download_path)
    end
    details.cover = html:match('<img src="(https://res%.cloudinary%.com/[^"]*book_cover[^"]*)"')
    return details
end

function KBApi.parseDriveFolderId(url)
    return url and (url:match("/folders/([%w_%-]+)") or url:match("[?&]id=([%w_%-]+)"))
end

function KBApi.parseDriveFileId(url)
    return url and (url:match("/file/d/([%w_%-]+)") or url:match("[?&]id=([%w_%-]+)"))
end

-- Parse drive.google.com/embeddedfolderview output into
-- { {id=, name=, ext=, is_folder=, is_book=, is_archive=} ... }.
function KBApi.parseDriveFolder(html)
    local files = {}
    for id, body in html:gmatch('<div class="flip%-entry" id="entry%-([%w_%-]+)"(.-)flip%-entry%-last%-modified') do
        local name = body:match('class="flip%-entry%-title">(.-)</div>')
        if name then
            name = KBApi.decodeEntities(trim(name))
            local ext = (name:match("%.([%w]+)$") or ""):lower()
            local is_folder = body:find("/drive/folders/") ~= nil
            table.insert(files, {
                id = id,
                name = name,
                ext = ext,
                is_folder = is_folder,
                is_book = not is_folder and (KBApi.book_exts[ext] == true or KBApi.archive_exts[ext] == true),
                is_archive = not is_folder and KBApi.archive_exts[ext] == true,
            })
        end
    end
    return files
end

---------------------------------------------------------------------------
-- Network
---------------------------------------------------------------------------

-- Returns code, headers, status, body. opts.file_handle writes the body
-- to that file instead.
function KBApi:request(url, opts)
    opts = opts or {}
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local socket = require("socket")
    local ok_su, socketutil = pcall(require, "socketutil")

    if ok_su then
        if opts.file then
            -- Scanned PDFs can be 50+ MB, so allow far more than
            -- FILE_TOTAL_TIMEOUT (60 s) on slow Kindle Wi-Fi.
            socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, 900)
        else
            socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
        end
    end

    local chunks = {}
    local sink
    if opts.file_handle then
        sink = ok_su and socketutil.file_sink(opts.file_handle) or ltn12.sink.file(opts.file_handle)
    else
        sink = ok_su and socketutil.table_sink(chunks) or ltn12.sink.table(chunks)
    end
    local code, headers, status = socket.skip(1, http.request{
        url = KBApi.encodeUrl(url),
        method = "GET",
        headers = {
            ["User-Agent"] = self.user_agent,
            ["Accept-Language"] = "bn,en;q=0.8",
        },
        sink = sink,
        -- None of the endpoints we use redirect except /download/, where we
        -- want the Location header itself. Following https redirects is
        -- also unreliable across LuaSocket/LuaSec versions.
        redirect = false,
    })
    if ok_su then socketutil:reset_timeout() end

    return code, headers or {}, status, table.concat(chunks)
end

---------------------------------------------------------------------------
-- Disk cache
--
-- Page entries are files named after a hash of their key. The first line
-- holds the time written, the rest is the content. Covers are stored
-- separately as raw JPEGs named the same way (no timestamp line).
---------------------------------------------------------------------------

-- Two 32-bit string hashes side by side: plenty for a few thousand URLs,
-- and pure Lua so it runs the same everywhere.
function KBApi.hash(s)
    local h1, h2 = 5381, 0
    for i = 1, #s do
        local c = s:byte(i)
        h1 = (h1 * 33 + c) % 4294967296
        h2 = (h2 * 65599 + c) % 4294967296
    end
    return string.format("%08x%08x", h1, h2)
end

function KBApi:cachePath(key, ext)
    return self.cache_dir .. "/" .. KBApi.hash(key) .. (ext or ".cache")
end

-- Returns content, age_in_seconds, or nil.
function KBApi:cacheRead(key)
    if not self.cache_dir then return nil end
    local fh = io.open(self:cachePath(key), "rb")
    if not fh then return nil end
    local stamp = tonumber(fh:read("*l") or "")
    local body = fh:read("*a")
    fh:close()
    if not stamp or not body then return nil end
    return body, os.time() - stamp
end

function KBApi:cacheWrite(key, body)
    if not self.cache_dir then return end
    local path = self:cachePath(key)
    local tmp = path .. ".tmp" .. self.tmp_suffix
    local fh = io.open(tmp, "wb")
    if not fh then return end
    fh:write(tostring(os.time()), "\n", body)
    fh:close()
    os.rename(tmp, path)
end

function KBApi:offline()
    return self.is_online ~= nil and not self.is_online()
end

-- Return cached content younger than ttl, or call produce() and cache its
-- result. Falls back to stale content when produce fails or we're offline.
function KBApi:cached(key, ttl, produce)
    local body, age = self:cacheRead(key)
    if body and age <= ttl and not self.force_refresh then
        return body
    end
    if self:offline() then
        if body then return body end
        return nil, KBApi.OFFLINE
    end
    if self.no_network then return nil, KBApi.MISS end
    if self.before_network then self.before_network() end
    local ok, res, err = pcall(produce)
    if ok and res then
        self:cacheWrite(key, res)
        return res
    end
    if body then return body end
    return nil, ok and err or res
end

---------------------------------------------------------------------------
-- Site pages
---------------------------------------------------------------------------

-- GET a site page (through the cache) and return its HTML, or nil and an
-- error message.
function KBApi:fetchPage(path, ttl)
    local url = self:absolute(path)
    return self:cached(url, ttl or self.ttl.list, function()
        local code, _, status, body = self:request(url)
        if code ~= 200 then
            return nil, string.format("HTTP %s %s", tostring(code), tostring(status or ""))
        end
        return body
    end)
end

local function withPage(path, page)
    if not page or page <= 1 then return path end
    return path .. (path:find("?", 1, true) and "&" or "?") .. "page=" .. page
end

local function bookList(self, path, page)
    local html, err = self:fetchPage(withPage(path, page))
    if not html then return nil, err end
    return KBApi.parseBookList(html), KBApi.hasNextPage(html, page or 1)
end

function KBApi:getBooks(page)
    return bookList(self, "/books", page)
end

function KBApi:getCategoryBooks(slug, page)
    return bookList(self, "/category/" .. slug, page)
end

function KBApi:getWriterBooks(slug, page)
    return bookList(self, "/writer/" .. slug, page)
end

function KBApi:search(query, page)
    return bookList(self, "/index.php?search=" .. KBApi.encodeQuery(query), page)
end

function KBApi:getCategories()
    local html, err = self:fetchPage("/categories", self.ttl.index)
    if not html then return nil, err end
    return KBApi.parseCategories(html)
end

function KBApi:getWriters(page)
    local html, err = self:fetchPage(withPage("/writers", page))
    if not html then return nil, err end
    return KBApi.parseWriters(html), KBApi.hasNextPage(html, page or 1)
end

function KBApi:getBookDetails(slug)
    local html, err = self:fetchPage("/book/" .. slug, self.ttl.details)
    if not html then return nil, err end
    return KBApi.parseBookDetails(html)
end

---------------------------------------------------------------------------
-- Covers
---------------------------------------------------------------------------

-- Ask Cloudinary for a small JPEG instead of the full-size WebP:
-- .../image/upload/v123/x.webp -> .../image/upload/f_jpg,q_75,w_320/v123/x.webp
function KBApi:coverUrl(url)
    return (url:gsub("/image/upload/", "/image/upload/f_jpg,q_75,w_" .. self.cover_width .. "/", 1))
end

-- Return the path of a cached cover, downloading it unless cache_only.
-- Covers never expire. Returns nil when unavailable.
function KBApi:getCover(url, cache_only)
    if not url or not self.cache_dir then return nil end
    local path = self:cachePath(url, ".jpg")
    local fh = io.open(path, "rb")
    if fh then
        fh:close()
        return path
    end
    if cache_only or self:offline() then return nil end

    local tmp = path .. ".part" .. self.tmp_suffix
    fh = io.open(tmp, "wb")
    if not fh then return nil end
    local ok, code, headers = pcall(self.request, self, self:coverUrl(url), { file_handle = fh })
    local ctype = ok and headers and headers["content-type"] or ""
    if not ok or code ~= 200 or not ctype:find("^image/") then
        os.remove(tmp)
        return nil
    end
    os.rename(tmp, path)
    return path
end

---------------------------------------------------------------------------
-- Downloads
---------------------------------------------------------------------------

-- Read /download/<slug>'s Location header (one hop), then list the Drive
-- folder -- or offer a direct file link as the only file. Both the
-- redirect and the folder listing are cached.
function KBApi:getDownloadFiles(download_path)
    local dl_url = self:absolute(download_path)
    local location, err = self:cached("location:" .. dl_url, self.ttl.details, function()
        local code, headers, status = self:request(dl_url)
        local loc = headers.location or headers.Location
        if not loc then
            return nil, string.format("No download link (HTTP %s %s)", tostring(code), tostring(status or ""))
        end
        return loc
    end)
    if not location then return nil, err end

    -- A direct file link: offer it as the only file.
    local folder_id = location:find("/folders/") and KBApi.parseDriveFolderId(location)
    if not folder_id then
        local file_id = KBApi.parseDriveFileId(location)
        if file_id then
            return { { id = file_id, name = nil, ext = "", is_book = true } }
        end
        return nil, "Unrecognised download link: " .. location
    end

    local folder_url = "https://drive.google.com/embeddedfolderview?id=" .. folder_id
    local body, ferr = self:cached(folder_url, self.ttl.details, function()
        local code, _, status, html = self:request(folder_url)
        if code ~= 200 then
            return nil, string.format("Drive folder: HTTP %s %s", tostring(code), tostring(status or ""))
        end
        return html
    end)
    if not body then return nil, ferr end
    local files = KBApi.parseDriveFolder(body)
    if #files == 0 then
        return nil, "No downloadable files were found in the Drive folder."
    end
    return files
end

function KBApi.driveDownloadUrl(file_id)
    return "https://drive.usercontent.google.com/download?id=" .. file_id .. "&export=download&confirm=t"
end

-- Make a string safe as a file name on FAT32 (the Kindle's /mnt/us).
function KBApi.safeFilename(name)
    name = name:gsub('[/\\:%*%?"<>|%c]', "_")
    name = trim(name)
    if name == "" then name = "book" end
    return name
end

function KBApi.filenameFromDisposition(cd)
    if not cd then return nil end
    local enc = cd:match("filename%*=[Uu][Tt][Ff]%-8''([^;]+)")
    if enc then
        return (enc:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
    end
    return cd:match('filename="([^"]+)"') or cd:match("filename=([^;]+)")
end

-- Download a Drive file into directory `dir`. `name` may be nil, in which
-- case the name Drive sends is used. Returns the final path, or nil and an
-- error message.
function KBApi:downloadFile(file_id, dir, name)
    if self.before_network then self.before_network() end
    local tmp = dir .. "/.kindlebangla-" .. file_id .. ".part"
    local fh, ferr = io.open(tmp, "wb")
    if not fh then return nil, ferr end
    local code, headers, status = self:request(KBApi.driveDownloadUrl(file_id), {
        file_handle = fh, -- the sink closes it when done
        file = true,
    })
    local ctype = headers["content-type"] or ""
    if code ~= 200 then
        os.remove(tmp)
        return nil, string.format("HTTP %s %s", tostring(code), tostring(status or ""))
    end
    if ctype:find("text/html", 1, true) then
        -- Drive served a warning/quota page instead of the file.
        os.remove(tmp)
        return nil, "Google Drive did not send the file (it returned a web page instead). Try again later."
    end
    name = name or KBApi.filenameFromDisposition(headers["content-disposition"]) or (file_id .. ".pdf")
    local path = dir .. "/" .. KBApi.safeFilename(name)
    os.remove(path)
    local ok, rerr = os.rename(tmp, path)
    if not ok then
        os.remove(tmp)
        return nil, rerr
    end
    return path
end

function KBApi.isArchive(path)
    local ext = (path:match("%.([%w]+)$") or ""):lower()
    return KBApi.archive_exts[ext] == true
end

-- Unpack the most preferred book file from an archive into `dir`, using
-- KOReader's ffi/archiver (libarchive) binding.
-- Returns the extracted file's path, or nil and an error message.
function KBApi.extractBook(archive_path, dir)
    local ok, Archiver = pcall(require, "ffi/archiver")
    if not ok then return nil, "Couldn't load KOReader's archive reader." end
    local reader = Archiver.Reader:new()
    if not reader:open(archive_path) then
        return nil, "Can't open archive: " .. tostring(reader.err)
    end
    local by_ext = {}
    for entry in reader:iterate() do
        if entry.mode == "file" then
            local ext = (entry.path:match("%.([%w]+)$") or ""):lower()
            -- Skip macOS resource forks and the like.
            local base = entry.path:match("([^/]+)$") or entry.path
            if not by_ext[ext] and base:sub(1, 2) ~= "._" then
                by_ext[ext] = entry.path
            end
        end
    end
    local pick
    for _i, ext in ipairs(KBApi.book_preference) do
        if by_ext[ext] then pick = by_ext[ext] break end
    end
    if not pick then
        reader:close()
        return nil, "The archive has no file KOReader can open."
    end
    local base = KBApi.safeFilename(pick:match("([^/]+)$") or pick)
    local dest = dir .. "/" .. base
    local tmp = dir .. "/.kindlebangla-extract" .. KBApi.tmp_suffix .. ".part"
    os.remove(tmp)
    local done = reader:extractToPath(pick, tmp)
    local err = reader.err
    reader:close()
    if not done then
        os.remove(tmp)
        return nil, "Can't unpack " .. base .. ": " .. tostring(err)
    end
    os.rename(tmp, dest)
    return dest
end

return KBApi
