-- 3asq: the list from the list pages (20 a page, by views, the page after the last one is a 404) and the
-- chapters from the POST of the manga page (/ajax/chapters/?t=<page>, 50 a page, newest first).

local base = source.baseUrl
local itemrx = re.compile([=[(?s)<div class="post-title font-title">\s*<h3 class="h5">.*?<a href="(https://3asq\.online/manga/[^"/]+/)">([^<]*)</a>]=])
local chapterrx = re.compile([=[(?s)<li class="wp-manga-chapter[^"]*">\s*<a href="([^"]+)">(.*?)</a>]=])
local lastrx = re.compile([=[data-page="(\d+)"]=])

function fetchMangaList(update)
    local titles, urls, known = {}, {}, {}
    local page, parallel = 1, 3
    local done = false
    while not done do
        local requests = {}
        for i = 0, parallel - 1 do
            local url = base .. "/manga/" .. (page + i > 1 and "page/" .. (page + i) .. "/" or "") .. "?m_orderby=views"
            requests[#requests + 1] = http.start(url, {timeout = 30000})
        end
        for _, request in ipairs(requests) do
            local ok, response = pcall(request.wait, request)
            if update.cancelled() then
                raise("cancelled", "Download cancelled")
            end
            if not ok then
                if response.status ~= 404 then
                    error(response, 0)
                end
                done = true
            elseif not done then
                local found = 0
                for url, title in itemrx:gmatch(response.body) do
                    found = found + 1
                    if not known[url] then
                        known[url] = true
                        titles[#titles + 1] = common.title(title)
                        urls[#urls + 1] = url
                    end
                end
                if found == 0 then
                    done = true
                end
            end
        end
        page = page + parallel
        update.progress(math.min(99, page * 4))
        if page > 200 then
            break
        end
    end
    if #titles == 0 then
        raise("parse", "Couldn't parse manga list.")
    end
    return {titles = titles, urls = urls, absoluteUrls = true}
end

local function chapterPage(mangaUrl, page)
    local response = http.get(mangaUrl .. "ajax/chapters/?t=" .. page,
                              {method = "POST", body = "", timeout = 20000,
                               headers = {["X-Requested-With"] = "XMLHttpRequest"}})
    return response.body
end

function fetchMangaInfo(url)
    if url:sub(-1) ~= "/" then
        url = url .. "/"
    end
    local info = common.fetchMangaInfo(url)

    -- newest first, page by page
    local chapters, known = {}, {}
    local body = chapterPage(url, 1)
    local last = 1
    for n in lastrx:gmatch(body) do
        last = math.max(last, tonumber(n))
    end
    local page = 1
    while true do
        for chapterUrl, title in chapterrx:gmatch(body) do
            if not known[chapterUrl] then
                known[chapterUrl] = true
                chapters[#chapters + 1] = {url = chapterUrl, title = common.text(title)}
            end
        end
        page = page + 1
        if page > last or page > 100 then
            break
        end
        body = chapterPage(url, page)
    end
    -- the app's order: oldest first
    info.chapters = common.reverse(chapters)
    return info
end
