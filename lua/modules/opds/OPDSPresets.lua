--[[OPDSPresets.lua — готовые OPDS-каталоги модуля «OPDS-каталоги».

Чистые данные + одна чистая функция add(): без зависимостей — работает
и на устройстве, и в смок-тесте на ПК. Список показывается в пункте
меню «Готовые каталоги…»; выбранный пресет копируется в пользовательский
список каталогов (settings/opds.lua) и дальше живёт как обычный каталог:
его можно изменить и удалить. Логинов и паролей у пресетов нет и быть
не должно — сюда попадают только открытые каталоги.

Правила отбора (проверка адресов 2026-12-29):
 - каталог юридически чистый: общественное достояние, свободные
   лицензии или авторизованная раздача. Пиратских библиотек здесь нет
   и добавлять не нужно: ссылки на них в репозитории — риск DMCA-
   блокировки репо и отказа в листинге каталога PocketBook;
 - адрес проверен живым запросом (HTTP 200 и настоящий фид OPDS —
   Atom или OPDS 2 JSON; формат клиент определяет сам);
 - список короткий: адреса каталогов устаревают (Feedbooks, ManyBooks
   и bookserver.archive.org уже закрылись), поэтому включаем только
   стабильно живые. Известный риск: Project Gutenberg анонсировал
   закат XML-OPDS в 2027 году — клиент сам определяет формат фида
   (OPDS 1 Atom / OPDS 2 JSON), после переезда Гутенберга достаточно
   перезадать адрес, если он изменится.
]]

local list = {
    {
        name = "Project Gutenberg",
        url = "https://www.gutenberg.org/ebooks/search.opds/",
        note = "70 000+ книг на десятках языков, есть русские классики",
    },
    {
        name = "Open Library",
        url = "https://openlibrary.org/opds/",
        note = "Internet Archive: миллионы книг на английском, "
            .. "общественное достояние и заимствование (OPDS 2, JSON)",
    },
    {
        name = "ImWerden",
        url = "https://imwerden.de/opds/",
        note = "Русская библиотека: 19 000+ публикаций, в основном PDF",
    },
    {
        name = "Unglue.it",
        url = "https://unglue.it/api/opds/epub/",
        note = "Научные книги под свободными лицензиями (CC)",
    },
    {
        name = "Wolne Lektury",
        url = "https://wolnelektury.pl/opds/",
        note = "Польские книги, общественное достояние",
    },
    {
        name = "textos.info",
        url = "https://textos.info/opds",
        note = "Испанские книги, общественное достояние",
    },
}

-- add(catalogs, preset) -> catalogs, added
-- Копия пресета в пользовательский список: только имя и адрес — без
-- логина и пароля (пресеты открытые). Повторное добавление того же
-- адреса дубль не создаёт.
local function add(catalogs, preset)
    for _, catalog in ipairs(catalogs or {}) do
        if tostring(catalog.url or "") == tostring(preset.url or "") then
            return catalogs, false
        end
    end
    catalogs = catalogs or {}
    catalogs[#catalogs + 1] = { name = preset.name, url = preset.url }
    return catalogs, true
end

return { list = list, add = add }
