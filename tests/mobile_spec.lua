-- 不监听端口，不操作系统防火墙。真实扫码、表单和目录验证另用隔离 KOReader 测试。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local total = 0
local function check(value, name)
    assert(value, name)
    total = total + 1
end
package.loaded.util = {
    fixUtf8 = function(s) return (s:gsub("\255", "")) end,
    urlEncode = function(s) return (s:gsub(" ", "%%20")) end,
}
local P = require("inkbridge_pairing")
local form = "address=https%3A%2F%2Fexample.org%3A444%2Fremote.php%2Fdav%2F&username=abc%2B01%40foo&url=%2F%E8%BF%9B%E5%BA%A6+v2%2F"
local server = assert(P.parse(form))
check(server.url == "/进度 v2", "中文、空格、末尾斜线")
check(server.username == "abc+01@foo", "邮箱加号保留")
check(server.address == "https://example.org:444/remote.php/dav/", "深层地址保留")
check(server.password == nil and server.type == "webdav", "手机仅提交草稿")
local base = "address=http://192.168.3.10:4000&username=abc&url=/"
check(P.parse(base).url == "/", "允许根目录")
check(P.parse("address=https://example.org/dav/me%40demo&username=a&url=/").address == "https://example.org/dav/me@demo", "目录中的邮箱地址")
check(P.parse("address=https://[::1]:80&username=a&url=/").name == "[::1]:80", "IPv6 服务器地址")
for _,bad in ipairs({"ftp://host", "https://", "https://a:b@host/", "https://host?a", "https://host%23a",
    "https://host:70000", "https://host:xyz", "https://host%00", "https://a%0A", "https://a%5Cb", "https://a%FF",
    "https://a%2", "https://a%", "https://a%E2%80%AEfoo", "https://" .. string.rep("a",1020)}) do
    check(not P.parse("address=" .. bad .. "&username=abc&url=/"), "拒绝无效地址")
end
for _,suffix in ipairs({"..", "%2E%2E", "x/./", "/x", "&username=abc", "&password=test", "&url=/x", "&", "%00", "%0D", string.rep("d", 514)}) do
    check(not P.parse(base .. suffix), "拒绝无效目录与额外字段")
end
check(not P.parse("address=http://x&username=&url=/"), "缺账号")
check(not P.parse("address=http://x&username=foo&url=x"), "相对路径")
check(not P.parse(string.rep("a",3585)), "表单上限")
local html = P.page({ address="https://secret@host/", username='a"<b>', url="/x&y", password="hidden-value" }, {config=true,nonce="test"})
check(html:find("<title>" .. require("_meta").inkbridge_title .. " · Web 后台</title>",1,true), "网页标题显示当前名称")
check(html:find("<header><b>" .. require("_meta").inkbridge_title .. "</b>",1,true), "网页页眉显示当前名称")
check(not html:find("secret",1,true) and not html:find("hidden-value",1,true), "不返回密码或内嵌认证")
check(html:find("a&quot;&lt;b&gt;",1,true) and html:find("/x&amp;y",1,true), "HTML 转义")
local function request(data) return P.request(data,"host:123","/key",html) end
local get = "GET /key HTTP/1.1\r\nHost: host:123\r\n\r\n"
local post = "POST /key HTTP/1.1\r\nHost: host:123\r\nOrigin: http://host:123\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: " .. #form .. "\r\n\r\n" .. form
check(request(get) == 200, "正确地址")
check(request(get:sub(1,-2)) == nil, "请求头分片")
check(request(post:sub(1,-2)) == nil, "正文分片")
check(request(get:gsub("key","old")) == 404, "过期地址")
check(request(get:gsub("host:123","other")) == 400, "Host 校验")
check(request(post:gsub("http://host", "http://other")) == 403, "来源校验")
check(request(post:gsub("Origin:", "Other:")) == 403, "无来源")
check(request(post:gsub("Content%-Length:", "Content-Length: 2\r\nContent-Length:")) == 400, "重复长度")
check(request(post:gsub("Content%-Length:", "Transfer-Encoding: chunked\r\nContent-Length:")) == 400, "禁用分块")
check(request(post:gsub("Length: %d+","Length: 10000")) == 400, "超限立即拒绝")
check(request(string.rep("a",8193)) == 400, "头部上限")
check(request(post .. "!") == 400, "不接受多余正文")
local code, _, body = request(post)
check(code == 200 and body == form, "完整表单交给阅读器")

-- 用桩记录 Kindle 上的临时规则：第二条放行失败时撤回第一条；异常退出仍清理。
local execute, commands = os.execute, {}
local function simulate(fail)
    commands = {}
    os.execute = function(cmd)
        commands[#commands+1] = cmd
        return cmd:find(fail,1,true) and 1 or 0
    end
    local closed = false
    local result = P.run({close=function() closed=true end}, -1, "192.168.3.6", 45678, "/key", html, true)
    os.execute = execute
    check(closed, "失败释放监听")
    return result
end
check(simulate("-A OUTPUT") == "E" and #commands==3, "部分放行失败")
check(commands[3] == commands[1]:gsub("%-A ","-D "), "原样撤回")
check(commands[1]:find("192.168.3.0/24",1,true) and commands[1]:find("45678",1,true), "网段及端口约束")
check(simulate("never") == "E" and #commands == 4, "子进程异常回收两条规则")
check(simulate("-D INPUT") == "!" and #commands==5, "清理失败仅再试一次并告警")

package.loaded["ui/uimanager"] = {}
local clock = 42
package.loaded["ui/time"] = { boottime_or_monotonic=function() return clock end, s=function(n) return n end }
for minutes, label in pairs({[5]="5 分钟",[15]="15 分钟",[30]="30 分钟",[60]="1 小时",[0]="一直有效"}) do
    local expiry = P.deadline(minutes)
    check(expiry == (minutes==0 and math.huge or clock+60*minutes), "后台时限：" .. label)
    local page = P.page({}, {config=true,nonce="test",minutes=minutes})
    check(page:find("本次有效期："..label,1,true), "网页标明有效期：" .. label)
end
check(P.deadline(1)==clock+300 and P.deadline(nil)==clock+300, "未选择或无效时长回退为五分钟")
local previous = P.deadline(15)
clock=clock+120
check(P.deadline(15)==previous+120, "换码从当前时间重新计算")
package.loaded["ffi/util"] = {}
package.loaded.device = {}
package.loaded.inkbridge_material = {}
package.loaded.ltn12 = {source={string=function(s) return s end}}
local resets, calls = 0, 0
package.loaded.socketutil = {set_timeout=function() end,reset_timeout=function() resets=resets+1 end}
local M = require("inkbridge_mobile")
local function test(status, xml)
    calls=calls+1
    package.loaded["socket.http"] = {request=function(r)
        assert(r.method=="PROPFIND" and r.redirect==false and r.headers.Depth=="0")
        assert(r.url=="https://example.org:444/remote.php/dav/进度%20v2/")
        if not status then error("network error") end
        if not r.sink(xml) then return nil end
        return 1,status
    end}
    return M.test(server)
end
local xml = '<d:multistatus xmlns:d="DAV:"><d:collection/></d:multistatus>'
check(test(207,xml), "验证集合成功")
check(not test(200,xml), "普通响应不保存")
check(not test(207,"<html>login</html>"), "无集合不保存")
check(not test(401,xml), "认证失败")
check(not test(404,xml), "目录不存在")
check(not test(207,xml..string.rep("a",65536)), "超限拒绝")
check(not test(), "连接异常")
check(resets==calls, "异常也恢复超时")
package.loaded["libs/libkoreader-lfs"] = {}
local Inbox = require("inkbridge_inbox")
check(Inbox.parse("33554432\n中文.EPUB").size==Inbox.MAX, "传书上限")
for _,bad in ipairs({"0\na.txt","33554433\na.txt","1\n../a.epub","1\na\\b.txt","1\n.hidden.txt","1\na.lua",
        "1\nabc.epub.sh","1\n/a.txt","1\nabc\0.txt","1\nabc\n.txt","1\n\226\128\174a.txt","1\n"..string.rep("x",180)..".txt"}) do
    check(not Inbox.parse(bad), "拒绝非法书籍")
end
local book = { key = "secret", root="/books", nonce="only-test", config=true }
local combined = P.page(server,book)
check(combined:find('id="book"',1,true) and combined:find('name="address"',1,true),"同页提供传书与配置")
check(combined:find('nonce="only-test"',1,true) and not combined:find('secret',1,true),"不预发上传凭据")
check(not html:find('id="book"',1,true),"无书库仍允许配置")
local function configure() return P.request(post,"host:123","/key",combined,book,"a") end
check(configure()==200,"同一地址接收配置表单")
book.config=false
check(configure()==403 and not P.page(server,book):find('name="username"',1,true),"云存储不可用时禁止读取和提交配置")
book.config=true
local data = "9\nbook.txt"
local function upload(key,peer,len,body)
    return P.request("POST /key HTTP/1.1\r\nHost: host:123\r\nOrigin: http://host:123\r\nContent-Type: application/octet-stream\r\nX-InkBridge: " .. key .. "\r\nContent-Length: " .. len .."\r\n\r\n"..body,"host:123","/key",nil,book,peer)
end
check(upload("secret","a",9,"hello")==400,"确认前拒绝传输")
check(upload("offer","a",#data,"9")==nil,"等待完整文件名")
check(upload("offer","a",#data,data)=="offer","只申请接收")
book.offer,book.peer=Inbox.parse(data),"a"
check(configure()==403,"传书确认后禁止切换为提交配置")
check(upload("secret","a",9,"hello")=="upload","收到授权才移交子进程")
check(upload("secret","b",9,"hello")==403,"禁止换客户端")
check(upload("wrong","a",9,"hello")==403,"拒绝错误凭据")
check(upload("secret","a",10,"hello")==400,"拒绝长度变更")
check(upload("secret","a",9,"0123456789")==400,"拒绝超出声明的正文")
check(not Inbox.section("token"):find("username",1,true),"传书区域不包含账号配置")
print("合计：" .. total .. " 通过，0 失败")
