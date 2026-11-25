require("setupkoenv")
require("ffi/util")
local android = arg[1] == "android"
local getenv = os.getenv
if android then
    os.getenv = function(key)
        if key == "IS_ANDROID" then return "1" end
        return getenv(key)
    end
end
local B = require("ffi/blitbuffer")
os.getenv = getenv
local json = require("rapidjson")
local rows = {}
for _, inverted in ipairs({ false, true }) do
    for _, rgb in ipairs({ false, true }) do
        local bb = B.new(240, 140, B.TYPE_BBRGB32)
        bb:setInverse(inverted and 1 or 0)
        local bg = rgb and B.ColorRGB32(225, 225, 225, 255) or B.Color8(225)
        local fill = rgb and B.ColorRGB32(50, 50, 50, 255) or B.Color8(50)
        local paint = rgb and bb.paintRoundedRectRGB32 or bb.paintRoundedRect
        bb:paintRectRGB32(0, 0, 240, 140, bg)
        paint(bb, 10, 10, 220, 120, fill, 24)
        local function raw(x, y) return bb:getPixelP(x, y)[0]:getColor8().a end
        rows[#rows + 1] = {
            android = android, inverse = inverted, rgb = rgb, cbb = B:getUseCBB(),
            center = raw(120, 70), corner = raw(18, 18), background = raw(0, 0),
        }
        local suffix = (android and "android" or "sdl") .. (inverted and "-night" or "-day") .. (rgb and "-rgb" or "-gray")
        local inv = bb:getInverse()
        bb:setInverse(0)
        if android and inv == 1 then bb:invertRect(0, 0, 240, 140) end
        bb:writePNG("/mnt/c/Users/burn/AppData/Local/Temp/opencode/ib-corner-" .. suffix .. ".png")
        bb:free()
    end
end
print(json.encode(rows))
