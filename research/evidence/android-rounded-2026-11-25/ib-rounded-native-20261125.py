import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

source = Path("/mnt/d/WORKTREE/opencode/月读/墨桥/旧开发/墨桥")
runtime = Path("/mnt/d/WORKTREE/opencode/月读/Koreader/release-v2026.07.1/lib/koreader")
base = Path("/home/nvidia/ib-rounded-native-20261125-v2")
base.mkdir(exist_ok=True)
baseline = subprocess.check_output(
    [
        "git",
        "show",
        "3a99aff8622f0d056d98ba8a7e5ba4627a245aec:inkbridge.koplugin/inkbridge_material.lua",
    ],
    cwd=source,
)
bootstrap = r"""
require('setupkoenv')
require('ffi/util')
local getenv=os.getenv
if getenv('IB_PLATFORM')=='android' then
 os.getenv=function(key) if key=='IS_ANDROID' then return '1' end; return getenv(key) end
end
local B=require('ffi/blitbuffer')
os.getenv=getenv
B.COLOR_WHITE=B.ColorRGB32(217,217,217,255)
B.COLOR_BLACK=B.ColorRGB32(12,27,57,255)
dofile('reader.lua')
"""
probe = r"""
local UI=require('ui/uimanager')
local Probe=require('ui/widget/container/widgetcontainer'):extend{name='roundedprobe'}
function Probe:init()
 if self.ui.document then return end
 local root=os.getenv('KO_HOME')
 local result={platform=os.getenv('IB_PLATFORM'),version=os.getenv('IB_VERSION')}
 local function finish(ok,err)
  if not ok then result.error=tostring(err) end
  local f=assert(io.open(root..'/evidence.json','wb'))
  f:write(require('rapidjson').encode(result)); f:close(); UI:quit()
 end
 UI:scheduleIn(1,function()
  local ok,err=pcall(function()
   local B,Device=require('ffi/blitbuffer'),require('device')
   local Home=require('inkbridge_home')
   local Material=require('inkbridge_material')
   if result.version=='before' then Material=assert(loadfile(root..'/baseline-material.lua'))() end
   package.loaded.inkbridge_material=Material
   require('readhistory'):addItem(root..'/test.epub',1795579200,true)
   local date=os.date
   os.date=function(format,time) return date(format,time or 1795579200) end
   local frames={}
   local card,button=Material.card,Material.button
   Material.card=function(...)
    local frame=card(...); frames[#frames+1]=frame; return frame
   end
   Material.button=function(...)
    local widget=button(...); frames[#frames+1]=widget.frame; return widget
   end
   local isAndroid=Device.isAndroid
   Device.isAndroid=function() return result.platform=='android' end
   while #UI._window_stack>1 do UI:close(UI._window_stack[#UI._window_stack].widget) end
   Home.show(assert(self.ui.inkbridge,'missing plugin'))
   Device.isAndroid=isAndroid
   Material.card,Material.button=card,button
   assert(Home.instance,'missing home')
   UI:scheduleIn(0.5,function()
    local captured,message=pcall(function()
     local bb=Device.screen.bb
     result.width,result.height=bb:getWidth(),bb:getHeight()
     result.inverse,result.cbb=bb:getInverse(),B:getUseCBB()
     result.samples={}; result.mismatches=0
     for _,frame in ipairs(frames) do
      if frame.dimen and frame.radius and frame.radius>0 and frame.background then
       local d=frame.dimen
       local r=math.min(frame.radius+(frame.bordersize or 0),math.floor(d.w/2),math.floor(d.h/2))
       local inset=math.max(2,math.floor(r*0.4))
       local expected=frame.background:getColor8().a
       local points={{d.x+inset,d.y+inset},{d.x+d.w-inset-1,d.y+inset},
        {d.x+inset,d.y+d.h-inset-1},{d.x+d.w-inset-1,d.y+d.h-inset-1}}
       for _,p in ipairs(points) do
        local x,y=math.floor(p[1]),math.floor(p[2])
        local value=bb:getPixelP(x,y)[0]:getColor8().a
        local matches=math.abs(value-expected)<=1
        result.samples[#result.samples+1]={x=x,y=y,value=value,expected=expected,ok=matches}
        if not matches then result.mismatches=result.mismatches+1 end
       end
      end
     end
     local raw=assert(io.open(root..'/home.raw','wb')); raw:write(B.tostring(bb)); raw:close()
     local image=bb:copy(); image:setInverse(0)
     if result.platform=='android' and result.inverse==1 then image:invertRect(0,0,image:getWidth(),image:getHeight()) end
     image:writePNG(root..'/home.png'); image:free()
     os.date=date
    end)
    finish(captured,message)
   end)
  end)
  if not ok then finish(false,err) end
 end)
end
return Probe
"""
group = sys.argv[1]
cases = (
    [
        ("wide-android-night", 605, 921, "android", True, True),
        ("narrow-android-night", 420, 720, "android", True, True),
    ]
    if group == "primary"
    else [
        ("narrow-day", 420, 720, "android", False, True),
        ("narrow-lua-night", 420, 720, "android", True, False),
        ("narrow-desktop-night", 420, 720, "desktop", True, True),
    ]
)
for label, width, height, platform, night, cbb in cases:
    for version in ["before", "after"]:
        root = base / f"{label}-{version}"
        assert not root.exists(), root
        root.mkdir()
        shutil.copytree(
            source / "inkbridge.koplugin", root / "plugins/inkbridge.koplugin"
        )
        plugin = root / "plugins/roundedprobe.koplugin"
        plugin.mkdir()
        (plugin / "main.lua").write_text(probe, encoding="utf-8")
        (plugin / "_meta.lua").write_text(
            'return {name="roundedprobe",fullname="圆角验证",description="隔离测试"}',
            encoding="utf-8",
        )
        (root / "bootstrap.lua").write_text(bootstrap, encoding="utf-8")
        (root / "baseline-material.lua").write_bytes(baseline)
        shutil.copy2("/home/nvidia/ib-sync-preview-lab/A/test.epub", root / "test.epub")
        settings = (
            'return {language="zh_CN",last_migration_date=20260731,start_with="filemanager",night_mode='
            + str(night).lower()
            + ",dev_no_c_blitter="
            + str(not cbb).lower()
            + ',inkbridge_home_auto=false,inkbridge_auto_check=false,inkbridge_moon_auto_push=false,extra_plugin_paths={"'
            + str(root / "plugins")
            + '"},plugins_disabled={book=true}}'
        )
        (root / "settings.reader.lua").write_text(settings, encoding="utf-8")
        env = dict(
            os.environ,
            KO_MULTIUSER="1",
            KO_HOME=str(root),
            DISPLAY=":0",
            SDL_VIDEODRIVER="x11",
            SDL_RENDER_DRIVER="software",
            LIBGL_ALWAYS_SOFTWARE="1",
            EMULATE_READER_W=str(width),
            EMULATE_READER_H=str(height),
            IB_PLATFORM=platform,
            IB_VERSION=version,
        )
        with (root / "runtime.log").open("wb") as log:
            done = subprocess.run(
                ["./luajit", str(root / "bootstrap.lua"), str(root)],
                cwd=runtime,
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=log,
                stderr=subprocess.STDOUT,
                timeout=30,
            )
        result = json.loads((root / "evidence.json").read_text(encoding="utf-8"))
        summary = {key: value for key, value in result.items() if key != "samples"}
        summary["sample_count"] = len(result.get("samples", []))
        print(label, version, json.dumps(summary, ensure_ascii=False), flush=True)
        assert done.returncode == 0 and "error" not in result, summary
        assert result["inverse"] == int(night) and result["cbb"] == cbb, summary
        if platform == "android" and night and cbb:
            assert (
                result["mismatches"] > 0
                if version == "before"
                else result["mismatches"] == 0
            ), summary
    if not (platform == "android" and night and cbb):
        assert (base / f"{label}-before/home.raw").read_bytes() == (
            base / f"{label}-after/home.raw"
        ).read_bytes(), label
print("PASS", group)
