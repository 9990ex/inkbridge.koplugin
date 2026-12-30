-- 只使用虚拟网络和虚拟内核参数，测试过程不会写入主机网络设置。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local IPv6 = require("inkbridge_ipv6")
local count = 0
local function check(value, name) assert(value,name);count=count+1 end
local function row(prefix, flags, name)
    return prefix .. string.rep("0",27) .. "1 02 40 00 " .. (flags or "80") .. " " .. (name or "wlan0") .. "\n"
end
local function address(rows) return IPv6.select(rows,"wlan0") end
check(address(row("fd00")) == "fd00:0:0:0:0:0:0:1", "允许 ULA")
check(address(row("fd00") .. row("240e")) == "240e:0:0:0:0:0:0:1", "优先全球单播")
check(not address(row("240e",nil,"usb0") .. row("fe80") .. row("ff02") .. row("0000")), "不显示其他接口、链路本地、组播和回环")
for _,flag in ipairs({"40","08","20","04"}) do check(not address(row("240e",flag)),"地址未就绪或已弃用") end
check(IPv6.host("https://[2001:db8::2]:345/dav/")=="[2001:db8::2]:345", "保留端口")
check(IPv6.host("http://[::1]")=="[::1]", "保留方括号")
check(not IPv6.host("https://example.org/") and not IPv6.host("https://[::1]\r\nX:2/"),"不重写域名或无效地址")
local kindle, auth, failure = true, false
local params = {forwarding="0",accept_ra="0",autoconf="0",disable_ipv6="1"}
local writes, addresses, closed, unreadable = {}, "", 0, nil
local original = io.open
io.open = function(path, mode)
    assert(mode=="r")
    if path == unreadable then unreadable=nil; return end
    local text = path=="/proc/net/if_inet6" and addresses or params[path:match("([^/]+)$")]
    if text then return {read=function() return text end, close=function() end} end
end
package.loaded.device = {isKindle=function() return kindle end}
package.loaded["ui/network/manager"] = {}
package.loaded.socket = {udp6=function() return {close=function() closed=closed+1 end,
    setpeername=function(_,host) return host=="2001:db8::1" end, getsockname=function() return "2001:db8::8" end} end}
package.loaded["ffi/util"] = {writeToSysfs=function(value,path)
    local key=path:match("^/proc/sys/net/ipv6/conf/wlan0/(%w+_?%w*)$")
    assert(key and params[key]); writes[#writes+1]=key
    if failure==key then return false end
    if failure=="readback" and key=="disable_ipv6" and value=="0" then unreadable=path end
    params[key]=value;return true
end}
G_reader_settings={ readSetting=function(_,k) return k==IPv6.setting and auth end }
IPv6.configure();check(#writes==0,"默认只读")
local _,why,config=IPv6.status();check(config and why:find("关闭") and closed==1,"区分禁用与未分配")
auth=true;failure="disable_ipv6";IPv6.configure()
check(params.accept_ra=="0" and params.autoconf=="0" and params.disable_ipv6=="1", "写入失败撤回本次修改")
failure="readback"
local _,success=IPv6.configure()
check(success==false and params.accept_ra=="0" and params.autoconf=="0" and params.disable_ipv6=="1", "写入后无法回读也撤回")
failure=nil;params.accept_ra="2";writes={};IPv6.configure()
check(table.concat(writes,",")=="autoconf,disable_ipv6" and params.accept_ra=="2", "不降级已有 RA 设置")
IPv6.configure();check(#writes==2,"重复联网不重复写")
addresses=row("240e");check(IPv6.status()==address(addresses),"读本机当前地址")
addresses="";params.disable_ipv6="1";params.forwarding="1";IPv6.configure();check(#writes==2,"转发接口不改")
kindle=false;IPv6.configure();check(#writes==2 and IPv6.status()=="2001:db8::8","其他平台仅读取路由源地址")
local task, delay
package.loaded["ui/uimanager"]={
    scheduleIn=function(_,sec,fn) assert(not task);task,delay=fn,sec end,
    unschedule=function(_,fn) assert(task==fn);task=nil end,
}
local function tick(sec)
    check(task and delay==sec,"仅有一次延迟 "..sec)
    local fn=task;task=nil;fn()
end
IPv6.reconnect();check(not task,"非 Kindle 不复查")
kindle=true;params.forwarding=nil;writes={}
IPv6.reconnect();local stale=task;IPv6.reconnect();stale()
check(task and task~=stale and #writes==0,"接口未建好，重复事件合并且旧回调失效")
params.forwarding="0";tick(2)
check(params.disable_ipv6=="0" and #writes==1,"接口晚到后补启用")
tick(4);tick(8);tick(16)
check(not task and #writes==1,"无路由通告到期停止，不重复写")
addresses=row("240e");IPv6.reconnect();addresses="";params.disable_ipv6="1";tick(2)
check(params.disable_ipv6=="0" and #writes==2,"唤醒初始旧地址后接口被重建")
addresses=row("240e");tick(4);check(not task,"地址有效即停")
IPv6.reconnect();stale=task;IPv6.cancel();addresses="";params.disable_ipv6="1";stale()
check(not task and #writes==2,"取消后的旧回调不写入")
params.forwarding=nil;IPv6.reconnect();params.forwarding="0";auth=false;tick(2)
check(not task and #writes==2,"回调再次核对授权")
auth=true;failure="disable_ipv6";IPv6.reconnect();check(not task,"失败不重试写入")
writes={};failure=nil;package.loaded.socket.udp6=function() return nil,"Address family not supported by protocol" end
IPv6.reconnect();check(not task,"缺少内核支持时不重试")
check(IPv6.configure()=="系统内核不支持 IPv6" and #writes==0, "KPW3 不尝试写入")
io.open=original
print("合计：" .. count .. " 通过，0 失败")
