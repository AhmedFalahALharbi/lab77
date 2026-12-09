-- The api of MangaDar (wordpress, json). The manga urls are the ones of the site (/manga/<slug>/), the chapter urls
-- the ones of the api (/chapter/<id>). The pages are signed links of the site (?mdrs=1&c=<chapter>&i=<index>&exp=
-- <unix time>&sig=...) that redirect to the images: they expire after some hours and are loaded again then.

local api = source.baseUrl
local str, list = common.str, common.list

local function getJson(url, timeout, what)
    local response = http.get(url, {timeout = timeout})
    local data = common.json(response.body)
    if type(data) ~= "table" then
        raise("parse", "Couldn't parse " .. what .. ".")
    end
    return data
end

-- --- the list

function fetchMangaList(update)
    local state = update.state
    local perPage = 50
    state.pages = state.pages or {}

    local first = state.pages[1] and state.total or nil
    if not first then
        local data = getJson(api .. "/manga?page=1&per_page=" .. perPage, 20000, "manga list")
        state.pages[1] = data.items
        state.total = math.type(data.total_pages) == "integer" and data.total_pages or 1
    end

    local pages, urls = {}, {}
    for page = 2, state.total do
        if not state.pages[page] then
            pages[#pages + 1] = page
            urls[#urls + 1] = api .. "/manga?page=" .. page .. "&per_page=" .. perPage
        end
    end
    common.downloadAll(urls, update, function(k, response)
        local data = common.json(response.body)
        if type(data) ~= "table" or type(data.items) ~= "table" then
            return false, "Couldn't parse manga list."
        end
        state.pages[pages[k]] = data.items
        update.progress(math.min(99, 100 * common.count(state.pages) // state.total))
        return true
    end, {parallel = 3, timeout = 20000, retries = 3})

    local titles, mangaUrls, popularity, seen = {}, {}, {}, {}
    for page = 1, state.total do
        for _, manga in ipairs(state.pages[page] or {}) do
            local slug = str(manga, "slug")
            if slug ~= "" and not seen[slug] then
                seen[slug] = true
                titles[#titles + 1] = common.title(str(manga, "title"))
                mangaUrls[#mangaUrls + 1] = "https://mangadar.com/manga/" .. slug .. "/"
                popularity[#popularity + 1] = math.type(manga.views) == "integer" and manga.views or 0
            end
        end
    end
    if #titles == 0 then
        raise("parse", "Couldn't parse manga list.")
    end
    return {titles = titles, urls = mangaUrls, absoluteUrls = true, popularity = popularity}
end

-- --- the info

local slugrx = re.compile([=[/manga/([^/?#]+)]=])

-- "Made In Abyss الفصل 65": the title of the manga before the chapter is left out
local function chapterTitle(chapter, mangaTitle)
    local title = text.trim(str(chapter, "title"))
    if mangaTitle ~= "" and title:sub(1, #mangaTitle) == mangaTitle then
        title = text.trim(title:sub(#mangaTitle + 1))
    end
    if title == "" then
        title = "الفصل " .. str(chapter, "number")
    end
    local volume = str(chapter, "volume")
    return volume ~= "" and "Vol " .. volume .. " " .. title or title
end

local function fetchChapters(mangaId, mangaTitle)
    local chapters, ids = {}, {}
    local page, totalPages = 1, 1
    while page <= totalPages do
        local data = getJson(api .. "/manga/" .. mangaId .. "/chapters?page=" .. page .. "&per_page=200", 15000,
                             "chapter list")
        if type(data.items) ~= "table" then
            raise("parse", "Couldn't parse chapter list.")
        end
        totalPages = math.type(data.total_pages) == "integer" and data.total_pages or 1
        for _, chapter in ipairs(data.items) do
            local id = str(chapter, "id")
            -- the locked chapters need an account (or a password)
            if id ~= "" and not ids[id] and chapter.locked ~= true and chapter.password_protected ~= true then
                ids[id] = true
                chapters[#chapters + 1] = {title = chapterTitle(chapter, mangaTitle), url = api .. "/chapter/" .. id}
            end
        end
        if #data.items == 0 then
            break
        end
        page = page + 1
    end
    -- newest first
    return common.reverse(chapters)
end

function fetchMangaInfo(url, known)
    local slug = slugrx:match(url)
    if not slug then
        raise("notfound", "Not a manga of MangaDar: " .. url)
    end
    local ok, response = pcall(http.get, api .. "/manga/slug/" .. slug, {timeout = 10000})
    if not ok then
        if response.status == 404 then
            raise("notfound", "The manga isn't on MangaDar anymore.", 404)
        end
        error(response, 0)
    end
    local manga = common.json(response.body)
    local id = str(manga, "id")
    if id == "" then
        raise("parse", "Couldn't parse manga infos.")
    end

    local genres = {}
    for _, genre in ipairs(list(manga, "genres")) do
        genres[#genres + 1] = str(genre, "name")
    end
    local summary = text.trim(str(manga, "synopsis")):gsub("\r", "")
    if not summary:find("<") then
        summary = summary:gsub("\n", "<br>")
    end
    local cover = str(manga, "cover_hd")
    if cover == "" then
        cover = str(manga, "cover")
    end

    return {
        author = str(manga, "author"),
        artist = str(manga, "artist"),
        releaseYear = str(manga, "release_year"):gsub("^0$", ""),
        status = str(manga.status, "name"),
        genres = common.join(genres),
        summary = summary,
        cover = cover,
        chapters = fetchChapters(id, text.trim(str(manga, "title"))),
    }
end

-- --- the pages

-- the image is loaded again when less than this is left of its link (s)
local usableMargin = 600
local pagerx = re.compile([=[[?&]c=(\d+)&i=(\d+)&]=])

local function expiry(url)
    local exp = url:match("[?&]exp=(%d+)")
    return exp and tonumber(exp)
end

local function chapterPages(chapterId)
    local ok, response = pcall(http.get, api .. "/chapter/" .. chapterId .. "?_fields=chapter.pages,chapter.locked",
                               {timeout = 10000})
    if not ok then
        if response.status == 404 then
            raise("notfound", "The chapter isn't on MangaDar anymore.", 404)
        elseif response.status == 401 or response.status == 403 then
            raise("notfound", "The chapter is locked on MangaDar.", response.status)
        end
        error(response, 0)
    end
    local chapter = type(common.json(response.body)) == "table" and common.json(response.body).chapter
    if type(chapter) ~= "table" then
        raise("parse", "Couldn't parse page list.")
    end
    if chapter.locked == true then
        raise("notfound", "The chapter is locked on MangaDar.")
    end
    local images = {}
    for _, url in ipairs(list(chapter, "pages")) do
        if type(url) == "string" and url ~= "" then
            local image = {url = url}
            local exp = expiry(url)
            if exp then
                image.expires = exp - usableMargin
            end
            images[#images + 1] = image
        end
    end
    if #images == 0 then
        raise("parse", "The chapter has no pages.")
    end
    return images
end

function fetchPageList(chapterUrl)
    local chapterId = chapterUrl:match("/chapter/(%d+)")
    if not chapterId then
        raise("notfound", "Not a chapter of MangaDar: " .. chapterUrl)
    end
    return chapterPages(chapterId)
end

-- the page lists that were loaded again, by chapter: {time, images}
local refreshed = {}

-- The expired pages are replaced by the ones of a fresh page list of their chapter (at most one per chapter and
-- minute, so that a wrong clock of the device doesn't cause a request per page).
function resolveImage(page)
    local chapterId, index = pagerx:match(page.url)
    local exp = expiry(page.url)
    if not chapterId or not exp or exp - usableMargin > time() then
        return page
    end
    local entry = refreshed[chapterId]
    local now = time()
    if not entry or (now - entry.time >= 60 and (expiry(entry.images[1].url) or 0) - usableMargin <= now) then
        if common.count(refreshed) > 16 then
            refreshed = {}
        end
        entry = {time = now, images = chapterPages(chapterId)}
        refreshed[chapterId] = entry
    end
    local image = entry.images[tonumber(index) + 1]
    if not image then
        raise("failed", "Couldn't refresh the expired page url.")
    end
    return image
end
