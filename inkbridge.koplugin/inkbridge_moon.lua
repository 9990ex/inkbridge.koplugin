-- inkbridge_moon.lua —— 与静读天下(Moon+ Reader)进度文件互转的**纯数据层**。
--
-- 静读天下进度格式示例（写入端标识为示例值）：
--
--     1234567890123*600@0#811:49.1%
--     └──────┬─────┘ └┬┘ └┬┘ └┬┘  └─┬─┘
--      写入端标识    章节  未  章内   显示用
--                    序号  知  偏移   百分比
--
--   *  EPUB 导航阅读单元序号(0 基)，可包含多个 spine 项，不能直接套用 DocFragment。
--   #  阅读单元内的显示偏移。中文 EPUB 段间分隔也占位置，不能直接当作紧凑正文下标。
--   :% 界面显示的整本书百分比。实测:只改它**不会**改变落点,不参与定位。
--   @  本轮 EPUB 样本均为 0；写回时原样保留。
--   首字段区分写入设备，照抄会使同一台手机忽略来自 KOReader 的记录。
--
-- 本模块只做纯计算(解析、生成、字符偏移换算),不碰网络与界面,便于单元测试。
-- 云端文件名规则:`<静读天下书库里的文件名>.po`,目录 `Apps/Books/.Moon+/Cache/`。

local Moon = {}

-- ── UTF-8 按字符处理 ───────────────────────────────────────────────────────
-- 静读天下的偏移是**字符**数,而 Lua 的 # 和 sub 按字节。含中文时两者差别巨大
-- (1 个汉字 = 3 字节),所以这里必须自己按字符数。

function Moon.utf8_len(s)
    local n, i = 0, 1
    local len = #s
    while i <= len do
        local b = s:byte(i)
        if b < 0x80 then i = i + 1
        elseif b < 0xE0 then i = i + 2
        elseif b < 0xF0 then i = i + 3
        else i = i + 4 end
        n = n + 1
    end
    return n
end

-- 取从第 start 个字符开始的 count 个字符(start 从 1 计,可为负表示越界容错)
function Moon.utf8_sub(s, start, count)
    local i, pos = 1, 1
    local len = #s
    local from, to
    while i <= len + 1 do
        if pos == start then from = i end
        if pos == start + count then to = i - 1; break end
        if i > len then break end
        local b = s:byte(i)
        if b < 0x80 then i = i + 1
        elseif b < 0xE0 then i = i + 2
        elseif b < 0xF0 then i = i + 3
        else i = i + 4 end
        pos = pos + 1
    end
    if not from then return "" end
    if not to then to = len end
    return s:sub(from, to)
end

-- ── 解析与生成 ─────────────────────────────────────────────────────────────

-- 解析一行 .po;失败返回 nil, 原因
-- 返回 { book_ref = 字符串, star = 章节序号(0基), at = @ 字段,
--        hash = 章内字符偏移, pct = 百分比(数字) }
function Moon.parse(line)
    if type(line) ~= "string" then return nil, "不是字符串" end
    line = line:gsub("[\r\n]+$", "")
    if line == "" then return nil, "空内容" end

    local book_ref, rest = line:match("^(%d+)%*(.+)$")
    if not book_ref then return nil, "缺少首个常量或 * 分隔符" end
    local star_s, after_star = rest:match("^(%d+)@(.*)$")
    if not star_s then return nil, "缺少 @ 分隔符" end
    local at_s, after_at = after_star:match("^(%d+)#(.*)$")
    if not at_s then return nil, "缺少 # 分隔符" end
    local hash_s, pct_s = after_at:match("^(%d+):(.*)$")
    if not hash_s then return nil, "缺少 : 分隔符" end
    local pct = tonumber((pct_s:gsub("%%$", "")))
    if not pct then return nil, "百分比无法解析" end

    return {
        book_ref = book_ref,
        star     = tonumber(star_s),
        at       = tonumber(at_s),
        hash     = tonumber(hash_s),
        pct      = pct,
    }
end

-- 按原格式拼回一行；book_ref 是上传设备来源标识，at 沿用原值。
function Moon.format(book_ref, star, hash, pct, at)
    at = at or 0
    local pct_s
    if math.abs(pct - math.floor(pct + 0.5)) < 0.05 then
        pct_s = string.format("%d", math.floor(pct + 0.5))
    else
        pct_s = string.format("%.1f", pct)
    end
    return string.format("%s*%d@%d#%d:%s%%", book_ref, star, at, hash, pct_s)
end

-- ── 偏移换算 ───────────────────────────────────────────────────────────────

-- 由「该章各行文本(已去空白)」算出某段的起始字符偏移。
-- paragraphs 为数组,index 是**块**下标(1 基);char_offset 是段内字符偏移。
-- 这是紧凑正文坐标，和 .po 的显示偏移分开处理。
function Moon.offset_of(paragraphs, index, char_offset)
    local off = char_offset or 0
    for i = 1, index - 1 do
        off = off + Moon.utf8_len(paragraphs[i] or "")
    end
    return off
end

-- 反查:给定章内字符偏移,落在第几块、块内第几字
function Moon.locate(paragraphs, offset)
    local acc = 0
    for i = 1, #paragraphs do
        local n = Moon.utf8_len(paragraphs[i])
        if offset < acc + n then
            return i, offset - acc
        end
        acc = acc + n
    end
    local last = #paragraphs
    if last == 0 then return nil end
    return last, Moon.utf8_len(paragraphs[last])
end

-- 取该偏移处的一小段文字(用于在 KOReader 里全文搜索定位)。
-- 返回 nil 表示偏移超出本章(说明两端章节结构不一致,应放弃而不是乱跳)。
function Moon.snippet(section_text, offset, len)
    len = len or 20
    local total = Moon.utf8_len(section_text)
    if offset >= total then return nil end
    if offset + len > total then len = total - offset end
    if len <= 0 then return nil end
    return Moon.utf8_sub(section_text, offset + 1, len)
end

-- ── 与静读天下对接的路径与文本工具(纯函数,便于单元测试)───────────────────

-- 全书统计沿用原来的紧凑文本；只有当前阅读单元需要保留段内空格。
function Moon.plain_text(html, keep_spaces)
    local t = tostring(html):gsub("<[^>]*>", "")
    t = t:gsub("&nbsp;", "")
    t = t:gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">")
         :gsub("&quot;", '"'):gsub("&apos;", "'")
    t = t:gsub("&#(%d+);", function(d)
        local n = tonumber(d)
        if n and n < 128 then return string.char(n) end
        return ""      -- 非 ASCII 数字实体少见,忽略以免口径错乱
    end)
    if keep_spaces then return (t:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")) end
    return (t:gsub("%s+", ""))
end

-- 判断是不是正文类条目(`.xhtml` / `.html` / `.htm`,大小写不限)。
--
-- 这里曾经写成 `%.html?$` —— 那个模式**匹配不了 `.xhtml`**(它要求结尾正好是 ".htm"
-- 或 ".html",而 ".xhtml" 结尾是 "xhtml"),于是章节表被过滤成空,任何一本用 .xhtml
-- 的书都会报「章节序号超出本书范围」。教训:Lua 模式里表示扩展名要写成 `%.x?html?$`。
function Moon.is_html_href(href)
    if type(href) ~= "string" then return false end
    return href:lower():match("%.x?html?$") ~= nil
end

-- 规范化用户填写的目录:去首尾空白、统一斜杠、去掉尾部斜杠。
-- 允许以 "/" 开头,表示"从 WebDAV 服务器根算起"的绝对路径(见 build_url)。
function Moon.normalize_dir(value, default)
    local dir = tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if dir == "" then
        dir = tostring(default or ""):gsub("^%s+", ""):gsub("%s+$", "")
    end
    return (dir:gsub("\\", "/"):gsub("/+$", ""))
end

-- 本机书籍路径 → 静读天下的进度文件名(`…/示例书.epub` → `示例书.epub.po`)
function Moon.po_filename(book_file)
    if type(book_file) ~= "string" or book_file == "" then return nil end
    local name = book_file:gsub("\\", "/"):match("([^/]+)$")
    if not name or name == "" then return nil end
    return name .. ".po"
end

-- 逐段转义:只保留 URL 路径里安全的字符,其余按 UTF-8 字节转义。
-- 特意**不转义 "+"**:它在路径中合法,而静读天下的目录名正是 ".Moon+",
-- 且部分服务器对 %2B 的处理并不可靠。
function Moon.uri_escape(seg)
    return (tostring(seg):gsub("[^%w%-%._~+!$&'()*,;=:@/]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

-- 拼出该文件的完整 WebDAV URL。
--   address  服务器地址(如 https://dav.jianguoyun.com/dav)
--   root     当前 WebDAV 目标所在目录(server.url)
--   dir      静读天下目录:相对 root;以 "/" 开头则从服务器根算起
--   filename 文件名
-- 把"当前 WebDAV 目标目录"与"某个子目录"合成完整目录路径。
-- 以 "/" 开头表示从服务器根算起,否则相对 root。
-- build_url 也用它,保证"取时间用的目录"与"取文件用的 URL"永远一致。
function Moon.build_folder(root, dir)
    local folder = Moon.normalize_dir(dir, "")
    if folder:sub(1, 1) ~= "/" then
        local base = tostring(root or ""):gsub("^/+", ""):gsub("/+$", "")
        folder = "/" .. (base == "" and folder or (base .. "/" .. folder))
    end
    return (folder:gsub("//+", "/"))
end

function Moon.build_url(address, root, dir, filename)
    local addr = tostring(address or ""):gsub("/+$", "")
    return addr .. Moon.build_folder(root, dir) .. "/" .. Moon.uri_escape(filename)
end

-- ── 章节拆块与"可搜索片段" ────────────────────────────────────────────────

local BLOCK_TAGS = {
    p = true, div = true, li = true, blockquote = true,
    h1 = true, h2 = true, h3 = true, h4 = true, h5 = true, h6 = true,
}

-- Moon+ 10.7 中文 EPUB 实测：显示坐标按 UTF-16 单元，KOReader 文本节点按码点。
-- 仅扫描当前块，不建逐字索引。偏移落在代理对中间或越界时拒绝。
local function display_length(s, offset)
    local units, chars, i = 0, 0, 1
    while i <= #s do
        if offset and units >= offset then break end
        local b = s:byte(i)
        i = i + (b < 128 and 1 or b < 224 and 2 or b < 240 and 3 or 4)
        units = units + (b >= 240 and 2 or 1)
        chars = chars + 1
    end
    if offset and units ~= offset then return nil end
    return units, chars
end

-- Moon+ 10.7：显式段距影响相邻块之间的分隔，不改变正文的紧凑长度。
-- 只处理简单选择器，不把其他元素或其他类的样式套到全章。
local function has_margin(style)
    local s = ";" .. style:lower()
    return s:find(";%s*margin%s*:%s*[^;%s]") or s:find(";%s*margin%-top%s*:%s*[^;%s]")
        or s:find(";%s*margin%-bottom%s*:%s*[^;%s]")
        or s:find(";%s*margin%-left%s*:%s*[^;%s]") or s:find(";%s*margin%-right%s*:%s*[^;%s]")
end

local function without_comments(css)
    local parts, start = {}, 1
    while true do
        local at = css:find("/*", start, true)
        if not at then break end
        parts[#parts + 1] = css:sub(start, at - 1)
        local last = css:find("*/", at + 2, true)
        if not last then return table.concat(parts, " ") end
        start = last + 2
    end
    if start == 1 then return css end
    parts[#parts + 1] = css:sub(start)
    return table.concat(parts, " ")
end

local function paragraph_rules(css)
    local rules = {}
    if not css then return rules end
    css = without_comments(css)
    -- 只认顶层规则，跳过 @media 等嵌套内容。残缺的括号不回溯扫描。
    local start, depth, selectors = 1, 0
    for at, brace in css:gmatch("()([{}])") do
        if brace == "{" then
            selectors = depth == 0 and css:sub(start, at - 1) or nil
            depth = depth + 1
        else
            depth = math.max(0, depth - 1)
            if depth == 0 and selectors and not selectors:find("@", 1, true)
                    and has_margin(css:sub(start, at - 1)) then
                for raw in selectors:gmatch("[^,]+") do
                    local selector = raw:match("^%s*(%S+)%s*$")
                    local class = selector and selector:match("^p?%.([%w_%-]+)$")
                    if selector == "p" then rules[1] = true elseif class then rules[class] = true end
                end
            end
            selectors = nil
        end
        start = at + 1
    end
    return rules
end

local function paragraph_margin(rules, token)
    if rules[1] then return true end
    local style = token:match("%sstyle%s*=%s*[\"']([^\"']+)[\"']")
    if style and has_margin(without_comments(style)) then return true end
    local classes = token:match("%sclass%s*=%s*[\"']([^\"']+)[\"']")
    if classes then
        for class in classes:gmatch("%S+") do if rules[class] then return true end end
    end
end

-- 同一次分块顺带记录两种起点。整书统计、跨文件的合并单元不建立此表。
-- 限于可识别的中文标题和 p 段落；复杂块仍沿用原来的紧凑坐标。
local function add_display_block(layout, node, raw, text)
    local tag = node.tag
    if tag == "p" then
        -- 空段和隐藏段也占同级下标，最后一个下标就是这一组的段数。
        layout.p_counts[node.parent_path] = node.p_index
        layout.first_parent = layout.first_parent or node.parent_path
        if node.parent_path ~= layout.first_parent then layout.multiple_parents = true end
    end
    local compact = layout.compact
    layout.compact = compact + Moon.utf8_len(text)
    if node.hidden then return true end
    local image = raw:find("<%s*[iI][mM][gG]%f[^%w]")
    local br = raw:find("<%s*[Bb][Rr]%f[^%w]")
    if text == "" then
        if image then
            if #layout > 0 or layout.image then return false end
            layout.image = true
        elseif tag == "p" and br then
            layout.gap = layout.gap + 1
        end
        return true
    end
    if image or (tag ~= "p" and not tag:match("^h[1-3]$"))
            or (tag == "p" and br) or raw:find("&#", 1, true) then return false end
    if br then raw = raw:gsub("<%s*[Bb][Rr]%f[^%w][^>]*>", " ") end
    local value = raw:find("%s") and Moon.plain_text(raw, true) or text
    local indent = value:sub(1, 6) == "　　" and 2 or 0
    if indent > 0 then value = value:sub(7) end
    if value == "" then return false end
    if tag == "p" and value:find("[\228-\233]") then layout.chinese = true end
    -- 独立章首插图后跟标题与直接跟正文，分别占 2、3 个位置。
    -- 标题接带边距的段落、连续带边距的段落之间各占 1。普通段落前后都占 2。
    local single = node.margin and not layout.previous_plain_p
    local gap = #layout > 0 and (single and 1 or 2) or (layout.image and (tag == "p" and 3 or 2) or 0)
    layout.previous_plain_p = tag == "p" and not node.margin
    local first = layout.last + layout.gap + gap
    local len, chars = display_length(value)
    -- 只认 body 下第一个纯文本标题，且显示和紧凑坐标都从此开始。
    if #layout == 0 and first == 0 and compact == 0 and indent == 0
            and tag:match("^h[1-3]$") and node.path == tag .. "[1]/"
            and node.in_body and not br and raw == value and Moon.utf8_len(text) >= 6 then
        layout.heading = tag
    end
    layout[#layout + 1] = { first = first, limit = first + len, value = value,
        compact = compact + indent, indent = indent, chars = chars,
        p = node.p_index, parent_path = node.parent_path, multiline = br ~= nil }
    layout.gap, layout.last = 0, first + len
    return true
end

-- 将 .po 转回紧凑坐标，同时返回实际搜索块及起点。标题顺延只影响搜索，
-- 源坐标仍用来核对全书比例，写回时也复用此规则确认章首。
-- 页首恰好是空行时，取紧跟的正文；章尾不能顺延到下一章。
function Moon.display_position(layout, hash)
    if type(hash) ~= "number" or hash < 0 or hash ~= math.floor(hash) then return nil end
    for i, b in ipairs(layout) do
        if hash < b.limit then
            local _, off = display_length(b.value, math.max(0, hash - b.first))
            if not off then return nil end
            local prefix = Moon.utf8_sub(b.value, 1, off)
            local compact = b.compact + Moon.utf8_len(Moon.compact(prefix))
            if not b.p and (b.multiline or b.chars < 6) then
                -- 跨行标题不能拼成连续搜索词。只取紧接的第一段，即使它很短。
                for j = i + 1, #layout do
                    if layout[j].p then return compact, layout[j], 0 end
                end
                return compact, nil, nil
            end
            return compact, b, off
        end
    end
end

-- KOReader 的 text().N 针对完整文本节点，包括 EPUB 自带的全角缩进。
function Moon.display_offsets(layout, pos, node_text)
    -- crengine 对同级唯一的 p 省略 [1]。只在对应分区内确认唯一性。
    local p_index = pos.p_index
    if pos.unindexed_p then
        if not pos.parent_path or layout.p_counts[pos.parent_path] ~= 1 then
            return nil, "无法确认省略下标的段落"
        end
        p_index = 1
    end
    if p_index == 0 then
        if pos.heading and pos.heading == layout.heading and pos.text_offset == 0
                and layout[1] and node_text == layout[1].value then
            return 0, 0
        end
        return nil, "页首不在正文段落内", "nop"
    end
    if layout.multiple_parents and not pos.parent_path then return nil, "无法确认段落所在分区" end
    for i, b in ipairs(layout) do
        if b.p == p_index and (not pos.parent_path or b.parent_path == pos.parent_path) then
            if node_text and node_text ~= (b.indent > 0 and "　　" or "") .. b.value then
                return nil, "段落与当前文本节点不一致"
            end
            local off = math.max(0, pos.text_offset - b.indent)
            if off >= b.chars then return nil, "段内偏移已到达或超出段尾" end
            local prefix = Moon.utf8_sub(b.value, 1, off)
            -- 段前空行与首字显示同一处正文。只在段首返回空行区间的左端点。
            local gap_start, unit_start
            if off == 0 and b.first > 0 then
                gap_start = i > 1 and layout[i - 1].limit or 0
                local compact, target = Moon.display_position(layout, 0)
                if target == b then unit_start = compact end
            end
            return b.compact + Moon.utf8_len(Moon.compact(prefix)), b.first + display_length(prefix),
                nil, gap_start, unit_start
        end
    end
    return nil, "找不到可核对的正文段落"
end

-- 把一章 HTML 拆成「块级文本」数组。
-- 以轻量标签栈保留嵌套结构；容器内存在段落时逐段输出，不让 div 吞掉 p。
function Moon.blocks_tagged_from_html(html, with_display, css)
    html = tostring(html or "")
    local layout = with_display and { last = 0, compact = 0, gap = 0, p_counts = {} }
    local rules = with_display and paragraph_rules(css)
    local root = { children = {} }
    local stack, pos, len = { root }, 1, #html
    local function find_raw_close(name, from)
        local cursor = from
        while true do
            local closing = html:find("</", cursor, true)
            if not closing then return nil end
            local suffix_start = closing + 2
            local candidate = html:sub(suffix_start, suffix_start + #name - 1):lower()
            if candidate == name then
                local _, ending = html:find("^%s*>", suffix_start + #name)
                if ending then return ending end
            end
            cursor = closing + 2
        end
    end
    local function append(text)
        if text ~= "" then
            local children = stack[#stack].children
            children[#children + 1] = text
        end
    end

    while pos <= len do
        local start_tag, end_tag = html:find("<[^>]*>", pos)
        if not start_tag then append(html:sub(pos)); break end
        append(html:sub(pos, start_tag - 1))
        local token = html:sub(start_tag, end_tag)
        if token:sub(1, 4) == "<!--" then
            local comment_end = html:find("-->", start_tag + 4, true)
            if comment_end then pos = comment_end + 3 else break end
        else
            local closing = token:match("^<%s*/") ~= nil
            local self_closing = token:match("/%s*>") ~= nil
            local name = token:match("^<%s*/?%s*([%a][%w:_%-]*)")
            name = name and name:lower()
            local block_name = name == "body" and "div" or name
            if name == "script" or name == "style" then
                if not closing and not self_closing then
                    local close_end = find_raw_close(name, end_tag + 1)
                    if close_end then pos = close_end + 1 else break end
                else
                    pos = end_tag + 1
                end
            elseif name == "body" or (name and BLOCK_TAGS[name]) then
                if closing then
                    for i = #stack, 2, -1 do
                        if stack[i].tag == block_name then
                            for j = #stack, i, -1 do stack[j] = nil end
                            break
                        end
                    end
                else
                    -- 异常深层结构不猜坐标；空结果会被读写流程按无正文拒绝。
                    if #stack >= 258 then return {} end
                    local node = { tag = block_name, children = {} }
                    local parent = stack[#stack]
                    if layout then
                        if name == "body" then node.body = true end
                        if name:match("^h[1-3]$") then node.in_body = parent.body end
                        node.hidden = parent.hidden or token:lower():find("display%s*:%s*none")
                        -- crengine 的 p[N] 按同级计数。不同分区的同一段号甚至可能全文相同。
                        -- 仅在容器上拼一次路径；段落共用父路径，body 以下从空串开始。
                        if name ~= "body" then
                            local counts = parent.counts or {}
                            parent.counts = counts
                            counts[name] = (counts[name] or 0) + 1
                            if name == "p" then
                                node.margin = paragraph_margin(rules, token)
                                node.p_index, node.parent_path = counts[name], parent.path or ""
                            else
                                node.path = (parent.path or "") .. name .. "[" .. counts[name] .. "]/"
                            end
                        end
                    end
                    parent.children[#parent.children + 1] = node
                    if not self_closing then
                        stack[#stack + 1] = node
                    end
                end
                pos = end_tag + 1
            else
                append(token)
                pos = end_tag + 1
            end
        end
    end

    local blocks = {}
    local function emit(node, chunks)
        local raw = table.concat(chunks)
        local text = Moon.plain_text(raw)
        if layout and not add_display_block(layout, node, raw, text) then layout = nil end
        if text ~= "" then blocks[#blocks + 1] = { tag = node.tag, text = text } end
    end
    local function flatten(node)
        local has_block_child = false
        for _, child in ipairs(node.children) do
            if type(child) == "table" then has_block_child = true; break end
        end
        if not has_block_child then
            local chunks = {}
            for _, child in ipairs(node.children) do
                if type(child) == "string" then chunks[#chunks + 1] = child end
            end
            emit(node, chunks)
            return
        end
        if node.tag == "p" then layout = nil end
        local chunks = {}
        for _, child in ipairs(node.children) do
            if type(child) == "table" then
                emit(node, chunks)
                chunks = {}
                flatten(child)
            else
                chunks[#chunks + 1] = child
            end
        end
        emit(node, chunks)
    end
    for _, child in ipairs(root.children) do
        if type(child) == "table" then flatten(child) end
    end
    if layout and layout.chinese then blocks.layout = layout end
    return blocks
end

-- 只要文本的版本(读取方向用)。与 blocks_tagged_from_html 同源,保证两个方向口径一致。
function Moon.blocks_from_html(html)
    local out = {}
    for i, b in ipairs(Moon.blocks_tagged_from_html(html)) do out[i] = b.text end
    return out
end

-- 取出该章内偏移处的一小段文字,用于在 KOReader 里全文搜索定位。
--
-- **关键:片段必须落在同一个块内。** 之前是从"整章去空白后的连续文本"里切的,
-- 片段可能横跨两段;而渲染出来的正文在段与段之间是断开的,全文搜索必然搜不到 ——
-- 实测表现就是"搜索没命中、掉到百分比兜底、落点差很远"。
-- 若该位置离块尾太近(取不满 6 个字),就在块内往前借几个字;若目标正好在短块开头
-- (常见于 3 字卷名后紧跟章节标题),则从本章后续第一个够长的块取锚点。
-- 提供 block_tags 时只顺延到 p 正文段落,避免标题中的 br/span 被拼成不可搜索的词。
-- 仍不够则返回 nil
-- (宁可如实报"定位不到",也不要拿一个搜不到的片段去碰运气)。
function Moon.snippet_in_blocks(blocks, offset, want, block_tags)
    want = want or 20
    local idx, off = Moon.locate(blocks, offset)
    if not idx then return nil end
    local text = blocks[idx]
    local n = Moon.utf8_len(text)
    if off >= n then return nil end

    local start = off
    local take = math.min(want, n - start)
    if take < 6 and start > 0 then
        local borrow = math.min(6 - take, start)
        start = start - borrow
        take = take + borrow
    end
    if take < 6 and off == 0 then
        -- 坐标确实落在这个短块开头时,该块本身无法形成可靠搜索词。
        -- 顺延到同章后续块,避免卷名/分部名(如"旅行家")让整次导入直接失败。
        for i = idx + 1, #blocks do
            local next_text = blocks[i]
            if (not block_tags or block_tags[i] == "p") and Moon.utf8_len(next_text) >= 6 then
                return Moon.utf8_sub(next_text, 1, math.min(want, Moon.utf8_len(next_text)))
            end
        end
    end
    if take < 6 then return nil end
    return Moon.utf8_sub(text, start + 1, take), off > start and off - start or nil
end

-- ── 反向:KOReader xpointer → 静读天下的 (章节序号, 章内偏移) ──────────────

-- 只保留非空白字符。用于把 KOReader 报回来的文字与本章正文对齐自检。
function Moon.compact(s)
    return (tostring(s or ""):gsub("%s+", ""))
end

-- 解析 crengine 的 xpointer，取出写回所需的位置和段落路径。
--
--   完整形 `/body/DocFragment[1147]/body/p[8]/text().30`
--   缩写形 `DocFragment[1147] p[8] text().30`
--
--   section     = DocFragment 序号 − 1(供写回方向把 KOReader 位置编码成 Moon+ 坐标)
--   p_index     = **最后一个** p[N] 的下标(嵌套时最靠近 text() 的才是目标);
--                 0 时通过 unindexed_p 区分省略下标的段落和标题等其他位置
--   text_offset = 该文本节点内的字符偏移
--
-- 返回表 或 nil + 原因。
function Moon.parse_xpointer(xp)
    if type(xp) ~= "string" or xp == "" then return nil, "没有 xpointer" end
    local frag = xp:match("DocFragment%[(%d+)%]")
    if not frag then return nil, "xpointer 里没有 DocFragment" end

    local p_index = 0
    for k in xp:gmatch("%f[%a]p%[(%d+)%]") do p_index = tonumber(k) end

    -- 单个 div 等容器的 [1] 可省略，统一为带下标的相对路径，仅用于写回核对。
    local body = xp:match("DocFragment%[%d+%]/body(/.*)")
    local parent
    if body then
        body = body .. "/"
        parent = body:match("^(.*)/p%[%d+%]/") or body:match("^(.*)/p/")
        if parent and parent ~= "" then parent = (parent:sub(2) .. "/"):gsub("(%a+)/", "%1[1]/") end
    end
    local m = xp:match("text%(%)%.(%d+)")
    return {
        section     = tonumber(frag) - 1,
        heading     = xp:match("^/body/DocFragment%[%d+%]/body/(h[1-3])/text%(%)%.0$"),
        p_index     = p_index,
        parent_path = parent,
        unindexed_p = p_index == 0 and parent ~= nil,
        text_offset = tonumber(m or 0),
    }
end

-- (第几个 <p>, 段内偏移) → 章内字符偏移。
--
-- 累加口径与读取方向**完全一致**:按文档顺序累加所有块级文本(不只是 <p>),
-- 块内按字符数(不是字节)。这样写回去的 `#` 与读回来的 `#` 落在同一个字上。
--
-- 返回偏移 或 nil + 原因 —— 对不上时宁可报错,也不写一个错位置覆盖用户进度。
function Moon.offset_from_tagged(tagged, p_index, text_offset)
    if type(tagged) ~= "table" or #tagged == 0 then return nil, "本章没有正文块" end
    if type(p_index) ~= "number" or p_index <= 0 then
        -- 第三个返回值是给调用方分类用的："nop" 表示这次是"停在标题/图片上"这种
        -- **正常偶发**情况,自动写回时不该当成错误弹窗。
        return nil, "xpointer 没有指向任何 <p>（可能停在标题或图片上）", "nop"
    end
    text_offset = tonumber(text_offset) or 0

    local acc, seen = 0, 0
    for i = 1, #tagged do
        local b = tagged[i]
        if b.tag == "p" then
            seen = seen + 1
            if seen == p_index then
                local n = Moon.utf8_len(b.text)
                if text_offset > n then
                    return nil, string.format("段内偏移 %d 超出该段长度 %d（两端版本可能不同）",
                                              text_offset, n)
                end
                return acc + text_offset
            end
        end
        acc = acc + Moon.utf8_len(b.text)
    end
    return nil, string.format("本章只有 %d 个 <p>，xpointer 指的是第 %d 个", seen, p_index)
end

return Moon
