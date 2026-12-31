-- 保留双引号版本字面量，供打包工具及旧版安装器直接读取。
local meta = {
    version = "1.0.1",
    description = "在 KOReader 设备间同步阅读进度，管理书库，兼容静读天下。",
}
meta.inkbridge_title = "墨桥" .. meta.version
meta.fullname = meta.inkbridge_title .. "; inkbridge " .. meta.version
return meta
