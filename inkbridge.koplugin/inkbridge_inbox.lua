-- 手机先发送书名和大小。阅读器同意后才签发一次性上传凭据，文件内容仅由子进程接收。
local Inbox = { MAX = 32 * 1024 * 1024 }
local ffi = require("ffi")
local native = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local time = require("ui/time")
local now = time.boottime_or_monotonic

function Inbox.section(nonce)
    return [[<h1>发送到本地书库</h1><p>一次一本 TXT 或 EPUB，最大 32 MiB。接收前请在阅读器核对书名和大小。</p>
<label id="pick">选择书籍<input type="file" id="book" accept=".txt,.epub" hidden></label><p id="info"></p>
<button id="send" disabled>发送到阅读器</button><progress hidden id="meter" max="1"></progress>
<p role="status" id="message"></p><small>传输时请保持此页打开。同名书不会被覆盖。</small>
<script nonce="]] .. nonce .. [[">
const el=id=>document.getElementById(id),input=el('book'),btn=el('send'),msg=el('message'),bar=el('meter');
input.onchange=()=>{const f=input.files[0];btn.disabled=true;msg.textContent='';el('info').textContent='';if(!f)return;
el('info').textContent=f.name+' · '+f.size.toLocaleString()+' 字节';
if(!/\.(txt|epub)$/i.test(f.name)||!f.size||f.size>33554432){msg.textContent='请选择符合要求的非空书籍。';return}btn.disabled=false};
function post(key,body,upload){return new Promise((resolve,reject)=>{
const xhr=new XMLHttpRequest();xhr.open('POST',location.pathname);xhr.timeout=upload?300000:70000;
xhr.setRequestHeader('Content-Type','application/octet-stream');xhr.setRequestHeader('X-InkBridge',key);
if(upload)xhr.upload.onprogress=e=>{if(e.lengthComputable){bar.value=e.loaded/e.total;if(e.loaded===e.total)msg.textContent='正在等待阅读器保存…'}};
xhr.onload=()=>xhr.status===200?resolve(xhr.responseText):reject(xhr.responseText);
xhr.onerror=xhr.onabort=xhr.ontimeout=()=>reject('未收到回执，请先在阅读器核对结果。');xhr.send(body)})}
btn.onclick=async()=>{const f=input.files[0];btn.disabled=input.disabled=el('settings').disabled=true;bar.value=0;msg.textContent='请在阅读器上确认接收。';
try{const key=await post('offer',f.size+'\n'+f.name,false);if(!/^[a-f0-9]{32}$/.test(key))throw '接收请求已失效。';
msg.textContent='正在传输…';bar.hidden=false;msg.textContent=await post(key,f,true)}
catch(err){msg.textContent=String(err)}finally{bar.hidden=true;input.value='';input.disabled=el('settings').disabled=false}};
</script>]]
end

function Inbox.parse(body)
    if #body > 200 then return end
    local size, name = body:match("^(%d+)\n(.+)$")
    size = tonumber(size)
    if not size or size < 1 or size > Inbox.MAX or #name > 180 or name:find("^[%. ]")
        or name:find('[%z\1-\31\127<>:"/\\|?*]') or name:find("..",1,true)
        or name:find("\226\128[\170-\174]") or name:find("\226\129[\166-\169]")
        or require("util").fixUtf8(name, "") ~= name then return end
    local ext = name:lower():match("^.+%.([a-z]+)$")
    if ext == "txt" or ext == "epub" then return { name=name, size=size, ext=ext } end
end

function Inbox.request(book, peer, headers, len, body)
    if headers["content-type"] ~= "application/octet-stream" or not len or len < #body then return 400 end
    local key = headers["x-inkbridge"]
    if book.offer then
        if peer ~= book.peer or key ~= book.key then return 403 end
        if len ~= book.offer.size then return 400 end
        return "upload", body
    end
    if key ~= "offer" or len > 200 then return 400 end
    if #body == len then return "offer", body end
end

local function check(book, offer)
    if native.realpath(book.root) ~= book.root or lfs.symlinkattributes(book.root,"mode") ~= "directory" then
        return "本地书库目录不可用。"
    end
    if lfs.symlinkattributes(book.root .. "/" .. offer.name) then return "已有同名文件，请改名后重新选择。" end
    local stat = ffi.new("struct statvfs")
    -- 老 Kindle 文件系统可能需要独占复制，暂存和成品都要有空间。
    if ffi.C.statvfs(book.root, stat) ~= 0 or tonumber(stat.f_bavail) * tonumber(stat.f_bsize) < offer.size * 2 + 16*1024*1024 then
        return "书库空间不足或无法确认剩余空间。"
    end
end

local function approved(book, body, active)
    if not native.writeToFD(book.output, "?" .. body .. "\0") then return false end
    local signal = ffi.new("struct pollfd[1]")
    signal[0].fd, signal[0].events = book.gate, ffi.C.POLLIN
    local deadline = now() + time.s(60)
    while active() and now() < deadline do
        local result = ffi.C.poll(signal, 1, 200)
        if result ~= 0 then
            local byte = ffi.new("char[1]")
            return result > 0 and ffi.C.read(book.gate, byte, 1) == 1 and byte[0] == 1 and active()
        end
    end
    return false
end

local function stream(client, offer, first, file, active, output)
    local left, prefix, chunk = offer.size, "", first
    local stalled = now() + time.s(15)
    local report = now() + time.s(1)
    client:settimeout(0.25, "t")
    while left > 0 do
        if not active() or now() >= stalled then return false end
        local why, partial
        if not chunk then chunk, why, partial = client:receive(math.min(32768, left)) end
        chunk = chunk or partial or ""
        if #chunk > 0 then
            if #chunk > left or (offer.ext == "txt" and chunk:find("\0",1,true)) then return false end
            if #prefix < 58 then prefix = prefix .. chunk:sub(1,58-#prefix) end
            if not file:write(chunk) then return false end
            local tick = now()
            left, stalled = left - #chunk, tick + time.s(15)
            -- 每秒至多一条中间采样，写出缓冲区成功后再通知阅读器。
            if left > 0 and tick >= report then
                if not file:flush() or not native.writeToFD(output, ">" .. (offer.size - left) .. "\0") then return false end
                report = tick + time.s(1)
            end
        end
        if why and why ~= "timeout" and left > 0 then return false end
        chunk = nil
    end
    if offer.ext == "epub" then
        return prefix:sub(1,4) == "PK\3\4" and prefix:sub(31) == "mimetypeapplication/epub+zip"
    end
    return prefix:sub(1,4) ~= "PK\3\4"
end

local function save(book, client, first, active)
    local offer = book.offer
    local err = check(book, offer)
    if err then return err end
    local dir = book.root .. "/.inkbridge-inbox-" .. book.nonce
    if not lfs.mkdir(dir) then return "无法创建书库暂存目录。" end
    local path, file = dir .. "/book.part"
    local safe, saved = pcall(function()
        file = assert(io.open(path, "wb"))
        local complete = stream(client, offer, first, file, active, book.output)
        local closed = file:close()
        file = nil
        if not complete or not closed or not active() or native.realpath(dir) ~= dir
            or lfs.symlinkattributes(path, "mode") ~= "file" or lfs.attributes(path,"size") ~= offer.size then return false end
        -- 老 Kindle 可能还需独占复制；实际发布成功前不报完成。
        if not native.writeToFD(book.output, ">" .. offer.size .. "\0") then return false end
        return require("inkbridge_fileio").publish_new(path, book.root .. "/" .. offer.name, active)
    end)
    if file then pcall(file.close, file) end
    if native.realpath(dir) == dir then
        os.remove(path)
        if not lfs.rmdir(dir) then return "请核对书库中的文件及未清理的暂存目录。" end
    end
    if not safe or not saved then return "传输或保存失败，请检查文件格式、重名和剩余空间。" end
end

function Inbox.handle(book, peer, action, body, client, active)
    if action == "offer" then
        local offer = Inbox.parse(body)
        -- 确认前的错误只在网页提示，允许改名后重选。
        if not offer then return 400, "文件名、格式或大小不符合要求。" end
        local err = check(book, offer)
        if err then return 400, err end
        if not approved(book, body, active) then
            return 400, "接收已取消或超时。", "#接收已取消或超时。"
        end
        book.offer, book.peer, book.key = offer, peer, book.token()
        -- 即使后台一直有效，手机在获得授权后离开也不能让阅读器永久停在接收框。
        book.transfer_until = now() + time.s(15)
        return 200, book.key
    end
    book.transfer_until = now() + time.s(300)
    local err = save(book, client, body, active)
    if err then return 400, err, "#" .. err end
    -- 每本书只授权一次；继续使用原端口、总时限和连接数上限。
    book.offer, book.peer, book.key, book.transfer_until = nil, nil, nil, nil
    assert(native.writeToFD(book.output, "=\0"))
    return 200, "已保存到阅读器的本地书库。"
end

return Inbox
