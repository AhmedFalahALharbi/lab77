-- MangaTime: the list is the sitemap of the series (all of them on its first page, the most popular first), the
-- infos, chapters and pages come from the tRPC api of the site: GET /trpc/<procedure>?input=<{"json": {...}}>.
-- The manga urls are the ones of the site (/<type>/<slug>), the chapter urls as well (/<type>/<slug>/chapter/<n>).

local baseUrl = source.baseUrl
local str, list = common.str, common.list

-- --- the api

-- the json of a flat table of strings and numbers (the scripts have no json.encode)
local function jsonString(s)
    s = s:gsub('[%c"\\]', function(c)
        local escapes = {['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t"}
        return escapes[c] or ("\\u%04x"):format(c:byte())
    end)
    return '"' .. s .. '"'
end

local function jsonObject(object, keys)
    local parts = {}
    for _, key in ipairs(keys) do
        local value = object[key]
        local encoded
        if type(value) == "string" then
            encoded = jsonString(value)
        elseif type(value) == "boolean" then
            encoded = tostring(value)
        elseif type(value) == "table" then
            -- a number as its text (e.g. a chapter number like 10.5)
            encoded = value.number
        else
            encoded = tostring(value)
        end
        parts[#parts + 1] = jsonString(key) .. ":" .. encoded
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

local function urlEncode(s)
    return (s:gsub("[^%w%-%._~]", function(c)
        return ("%%%02X"):format(c:byte())
    end))
end

-- The result of the procedure, its input: the object and the order of its keys.
local function trpc(procedure, input, keys, timeout, what)
    local url = baseUrl .. "/trpc/" .. procedure .. "?input=" .. urlEncode('{"json":' .. jsonObject(input, keys) .. "}")
    local ok, response = pcall(http.get, url, {timeout = timeout})
    if not ok then
        if response.status == 404 then
            raise("notfound", "The " .. what .. " isn't on MangaTime anymore.", 404)
        end
        error(response, 0)
    end
    local data = common.json(response.body)
    local result = type(data) == "table" and type(data.result) == "table" and type(data.result.data) == "table" and
                       data.result.data.json
    if type(result) ~= "table" then
        raise("parse", "Couldn't parse " .. what .. ".")
    end
    return result
end

-- --- the list

local entryrx = re.compile(
    [=[(?s)<url>\s*<loc>https://mangatime\.org/([^<]+)</loc>.*?(?:<image:title>([^<]*)</image:title>.*?)?</url>]=])

local function titleFromSlug(slug)
    return common.capitalize((slug:gsub("-", " ")))
end

function fetchMangaList(update)
    local response = http.get(baseUrl .. "/sitemap-series.xml?page=1", {timeout = 60000})
    update.progress(50)
    local titles, urls, seen = {}, {}, {}
    for path, title in entryrx:gmatch(response.body) do
        if path:find("^[^/]+/[^/]+$") and not seen[path] then
            seen[path] = true
            title = title and common.title(title) or ""
            titles[#titles + 1] = title ~= "" and title or titleFromSlug(path:match("/(.*)"))
            urls[#urls + 1] = "/" .. path
        end
        if #urls % 500 == 0 then
            update.progress(50 + #urls // 100)
        end
    end
    if #urls == 0 then
        raise("parse", "Couldn't parse the manga list.")
    end
    -- in the order of the sitemap: the most popular first
    return {titles = titles, urls = urls}
end

-- --- the info

local mangarx = re.compile([=[^(?:https?://[^/]+)?/([^/?#]+)/([^/?#]+)]=])
local statuses = {ongoing = "مستمر", completed = "مكتمل", hiatus = "متوقف", cancelled = "ملغي", dropped = "ملغي"}

local function chapterNumber(chapter)
    local number = chapter.number
    if math.type(number) == "float" and number == math.floor(number) then
        return tostring(math.tointeger(number))
    end
    return str(chapter, "number")
end

function fetchMangaInfo(url, known)
    local kind, slug = mangarx:match(url)
    if not slug then
        raise("notfound", "Not a manga of MangaTime: " .. url)
    end
    local series = trpc("content.getSeriesBySlug", {slug = slug}, {"slug"}, 10000, "manga")
    local id = str(series, "id")
    if id == "" then
        raise("parse", "Couldn't parse manga infos.")
    end
    kind = str(series, "type") ~= "" and str(series, "type") or kind

    local genres = {}
    for _, genre in ipairs(list(series, "genres")) do
        genres[#genres + 1] = str(genre, "name")
    end
    local status = str(series, "status")
    local summary = text.trim(str(series, "description")):gsub("\r", ""):gsub("\n", "<br>")
    local cover = str(series, "coverUrl")

    local result = trpc("content.getChapters", {seriesId = id, limit = -1, includeUnavailable = true},
                        {"seriesId", "limit", "includeUnavailable"}, 15000, "chapter list")
    local chapters, seen = {}, {}
    for _, chapter in ipairs(list(result, "chapters")) do
        local number = chapterNumber(chapter)
        if number ~= "" and not seen[number] and chapter.isBlocked ~= true and chapter.isUnlocked ~= false then
            seen[number] = true
            local title = text.trim(str(chapter, "title"))
            local name = "الفصل " .. number
            -- "Chapter - 1" and the like say nothing more than the number
            local plain = title:lower():gsub("^chapter[%s%-:]*", ""):gsub("^الفصل%s*", "")
            if title ~= "" and plain ~= number then
                name = name .. ": " .. title
            end
            chapters[#chapters + 1] = {
                title = name,
                url = baseUrl .. "/" .. kind .. "/" .. slug .. "/chapter/" .. number,
                sort = tonumber(number) or 0,
            }
        end
    end
    -- the oldest first
    common.stableSort(chapters, function(a, b) return a.sort < b.sort end)
    for _, chapter in ipairs(chapters) do
        chapter.sort = nil
    end

    return {
        author = str(series, "author"),
        artist = str(series, "artist"),
        releaseYear = math.type(series.year) == "integer" and tostring(series.year) or "",
        status = statuses[status] or common.capitalize(status),
        genres = common.join(genres),
        summary = summary,
        cover = cover ~= "" and common.url(baseUrl .. "/", cover) or "",
        chapters = chapters,
    }
end

-- --- the pages

local chapterrx = re.compile([=[/[^/?#]+/([^/?#]+)/chapter/(\d+(?:\.\d+)?)]=])

function fetchPageList(chapterUrl)
    local slug, number = chapterrx:match(chapterUrl)
    if not slug then
        raise("notfound", "Not a chapter of MangaTime: " .. chapterUrl)
    end
    local chapter = trpc("content.getChapterPagesWeb", {seriesSlug = slug, chapterNumber = {number = number}},
                         {"seriesSlug", "chapterNumber"}, 10000, "chapter")
    local pages = {}
    for _, page in ipairs(list(chapter, "pages")) do
        if type(page) == "string" and page ~= "" then
            pages[#pages + 1] = common.url(baseUrl .. "/", page)
        end
    end
    if #pages == 0 then
        raise("notfound", "The chapter has no pages (it may need an account).")
    end
    return pages
end
