--[[ koshim/init.lua — инжект KOReader-модулей для КОПИИ main.lua.

install() раскладывает package.preload так, чтобы все require() внутри
main.lua (файл не меняется — байт-в-байт из author_today.koplugin!)
находили koshim-реализации:

  ui/widget/container/widgetcontainer -> koshim/container.lua
  ui/widget/container/centercontainer -> koshim/container.lua
  gettext                             -> koshim/gettext.lua
  ffi/util                            -> shim (sleep + template)
  ui/uimanager                        -> koshim/uimanager.lua
  ui/widget/infomessage               -> koshim/infomessage.lua
  ui/widget/inputdialog               -> koshim/inputdialog.lua
  ui/widget/confirmbox                -> koshim/confirmbox.lua
  ui/widget/menu                      -> koshim/menu.lua
  ui/event                            -> koshim/event.lua
  dispatcher                          -> koshim/dispatcher.lua
  ui/trapper                          -> koshim/trapper.lua
  device                              -> koshim/device.lua
  ui/network/manager                  -> koshim/networkmgr.lua
  apps/reader/readerui                -> koshim/readerui.lua
                                        (ReaderUI:showReader(path) открывает
                                        книгу СИСТЕМНОЙ читалкой через
                                        host.open_book = inkview OpenBook;
                                        dlsym с откатом — на прошивке без
                                        символа error(), и main.lua под
                                        pcall показывает штатное «Не
                                        удалось открыть файл»)]]
local M = {}

function M.install()
    local UIM = require("koshim.uimanager")
    local container = require("koshim.container")
    local infomessage = require("koshim.infomessage")
    local trapper = require("koshim.trapper")

    package.preload["ui/widget/container/widgetcontainer"] =
        function() return container.widgetcontainer end
    package.preload["ui/widget/container/centercontainer"] =
        function() return container.centercontainer end
    package.preload["gettext"] = function() return require("koshim.gettext") end
    package.preload["ui/uimanager"] = function() return UIM end
    package.preload["ui/widget/infomessage"] = function() return infomessage end
    package.preload["ui/widget/inputdialog"] =
        function() return require("koshim.inputdialog") end
    package.preload["ui/widget/confirmbox"] =
        function() return require("koshim.confirmbox") end
    package.preload["ui/widget/menu"] = function() return require("koshim.menu") end
    package.preload["ui/event"] = function() return require("koshim.event") end
    package.preload["dispatcher"] = function() return require("koshim.dispatcher") end
    package.preload["ui/trapper"] = function() return trapper end
    package.preload["device"] = function() return require("koshim.device") end
    package.preload["ui/network/manager"] =
        function() return require("koshim.networkmgr") end
    package.preload["apps/reader/readerui"] =
        function() return require("koshim.readerui") end

    -- ссылки на менеджер (виджеты закрывают себя через _uim)
    infomessage._uim = UIM
    require("koshim.confirmbox")._uim = UIM
    require("koshim.inputdialog")._uim = UIM
    trapper:set_uim(UIM)
end

return M
