--[[
  Hunter Range Radar — радар дистанции для охотника (WoW Forever 1.60.1 / build 71346).
  Визуальные кольца: зелёный центр (мили), красное кольцо (мёртвая зона),
  синее кольцо (дальняя атака), красная периферия (слишком далеко).
]]

local addonName, ns = ...

local UPDATE_INTERVAL = 0.1 -- 10 раз в секунду
local FRAME_SIZE = 140

--[[
  Карта визуальных колец (доля радиуса от центра):
    0.00–0.28  melee     — зелёный
    0.28–0.38  deadzone  — красный (между мили и мин. дальним)
    0.38–0.82  ranged    — синий
    0.82–1.00  out       — красный (вне досягаемости)

  Оценка ярдов (классическая модель охотника; точных GetDistance* API нет):
    melee   ~0–5
    dead    ~5–8
    ranged  ~8–35/40 (зависит от оружия/заклинания)
    out     дальше максимума дальнего

  Детекция без выдуманных C_*-ярдов:
    1) IsSpellInRange / C_Spell.IsSpellInRange по мили и дальним спеллам
    2) запасной CheckInteractDistance(unit, 3) ≈ 10 ярдов
]]

-- Известные ID классики; на Forever кастомные ID могут отличаться — есть запас по имени.
local SPELL_MELEE_IDS = { 2973, 2974 }       -- Raptor Strike, Wing Clip
local SPELL_RANGED_IDS = { 75, 3044, 2643 }  -- Auto Shot, Arcane Shot, Multi-Shot
local SPELL_MELEE_NAMES = { "Raptor Strike", "Wing Clip", "Удар ящера", "Подрезать крылья" }
local SPELL_RANGED_NAMES = { "Auto Shot", "Arcane Shot", "Multi-Shot", "Автоматическая стрельба", "Чародейский выстрел", "Залп" }

local defaults = {
  point = "CENTER",
  relativePoint = "CENTER",
  x = 0,
  y = -180,
  scale = 1,
  visible = true,
  locked = false,
}

local db
local radarFrame
local diskHost
local marker
local statusText
local zoneTextures = {}
local updateAccumulator = 0
local lastBand = "none"

local BAND = {
  none = "none",
  melee = "melee",
  deadzone = "deadzone",
  ranged = "ranged",
  out = "out",
}

local BAND_LABEL = {
  none = "Нет цели",
  melee = "Мили",
  deadzone = "Мёртвая зона",
  ranged = "Дальняя",
  out = "Слишком далеко",
}

-- Положение маркера на радиусе (доля от края диска)
local BAND_MARKER_R = {
  none = 0,
  melee = 0.16,
  deadzone = 0.33,
  ranged = 0.60,
  out = 0.92,
}

local BAND_MARKER_COLOR = {
  none = { 0.5, 0.5, 0.5, 0.4 },
  melee = { 0.25, 0.95, 0.35, 1 },
  deadzone = { 1.0, 0.25, 0.2, 1 },
  ranged = { 0.25, 0.55, 1.0, 1 },
  out = { 1.0, 0.2, 0.15, 1 },
}

------------------------------------------------------------
-- Утилиты SavedVariables
------------------------------------------------------------

local function CopyDefaults(src, dst)
  for k, v in pairs(src) do
    if type(v) == "table" then
      if type(dst[k]) ~= "table" then
        dst[k] = {}
      end
      CopyDefaults(v, dst[k])
    elseif dst[k] == nil then
      dst[k] = v
    end
  end
end

local function InitDB()
  if type(HunterRangeRadarDB) ~= "table" then
    HunterRangeRadarDB = {}
  end
  CopyDefaults(defaults, HunterRangeRadarDB)
  db = HunterRangeRadarDB
end

------------------------------------------------------------
-- Проверка дистанции (без выдуманных API ярдов)
------------------------------------------------------------

-- Возвращает true / false / nil (nil = спелл недоступен / неизвестен клиенту)
local function SpellInRange(spell, unit)
  if not spell or not unit then
    return nil
  end

  if C_Spell and type(C_Spell.IsSpellInRange) == "function" then
    local ok, result = pcall(C_Spell.IsSpellInRange, spell, unit)
    if ok and result ~= nil then
      return result and true or false
    end
  end

  if type(IsSpellInRange) == "function" then
    local ok, result = pcall(IsSpellInRange, spell, unit)
    if ok and result ~= nil then
      -- Классический вариант часто возвращает 1/0
      if result == 1 or result == true then
        return true
      end
      if result == 0 or result == false then
        return false
      end
    end
  end

  return nil
end

local function AnySpellInRange(ids, names, unit)
  for _, id in ipairs(ids) do
    local r = SpellInRange(id, unit)
    if r == true then
      return true
    end
    if r == false then
      -- спелл известен, но вне досягаемости — продолжаем искать другой
    end
  end
  for _, name in ipairs(names) do
    local r = SpellInRange(name, unit)
    if r == true then
      return true
    end
  end
  return false
end

local function AnySpellKnownOutOfRange(ids, names, unit)
  -- true, если хотя бы один спелл известен и явно вне range
  for _, id in ipairs(ids) do
    local r = SpellInRange(id, unit)
    if r == false then
      return true
    end
  end
  for _, name in ipairs(names) do
    local r = SpellInRange(name, unit)
    if r == false then
      return true
    end
  end
  return false
end

local function InteractClose(unit)
  -- Индекс 3 ≈ 9.9–10 ярдов (дуэль) в классической схеме CheckInteractDistance
  if type(CheckInteractDistance) ~= "function" then
    return nil
  end
  local ok, result = pcall(CheckInteractDistance, unit, 3)
  if not ok then
    return nil
  end
  return result and true or false
end

--[[
  Логика полос:
    melee in range            → MELEE
    ranged in range           → RANGED
    близко (~10y) и не мили   → DEADZONE (типичные 5–8)
    иначе                     → OUT
]]
local function GetRangeBand(unit)
  if not unit or not UnitExists(unit) then
    return BAND.none
  end
  if UnitIsDead(unit) or UnitIsDeadOrGhost("player") then
    return BAND.none
  end

  local melee = AnySpellInRange(SPELL_MELEE_IDS, SPELL_MELEE_NAMES, unit)
  if melee then
    return BAND.melee
  end

  local ranged = AnySpellInRange(SPELL_RANGED_IDS, SPELL_RANGED_NAMES, unit)
  if ranged then
    return BAND.ranged
  end

  local close = InteractClose(unit)
  if close == true then
    -- Внутри ~10 ярдов, мили недоступно → мёртвая зона (или союзник без мили-спеллов)
    return BAND.deadzone
  end

  -- Если дальние спеллы известны и out of range, а interact далеко — too far
  if AnySpellKnownOutOfRange(SPELL_RANGED_IDS, SPELL_RANGED_NAMES, unit) then
    return BAND.out
  end

  if close == false then
    return BAND.out
  end

  -- Нет уверенных данных (спеллы не выучены / API недоступен)
  return BAND.none
end

------------------------------------------------------------
-- UI
------------------------------------------------------------

local function CreateDisk(parent, size, r, g, b, a, strataLevel)
  local tex = parent:CreateTexture(nil, "BACKGROUND", nil, strataLevel or 0)
  tex:SetSize(size, size)
  tex:SetPoint("CENTER")
  tex:SetColorTexture(r, g, b, a)
  -- Круглая маска портрета; если маски нет на клиенте — останется квадрат (см. notes)
  if tex.SetMask then
    pcall(tex.SetMask, tex, "Interface\\CharacterFrame\\TempPortraitAlphaMask")
  end
  return tex
end

local function ApplyPosition()
  if not radarFrame or not db then
    return
  end
  radarFrame:ClearAllPoints()
  radarFrame:SetPoint(db.point, UIParent, db.relativePoint, db.x, db.y)
  radarFrame:SetScale(db.scale or 1)
  if db.visible then
    radarFrame:Show()
  else
    radarFrame:Hide()
  end
  if db.locked then
    radarFrame:EnableMouse(false)
  else
    radarFrame:EnableMouse(true)
  end
end

local function SavePosition()
  if not radarFrame or not db then
    return
  end
  local point, _, relativePoint, x, y = radarFrame:GetPoint(1)
  db.point = point or "CENTER"
  db.relativePoint = relativePoint or "CENTER"
  db.x = x or 0
  db.y = y or 0
end

local function SetMarkerBand(band)
  if not marker then
    return
  end
  lastBand = band
  local radius = (FRAME_SIZE / 2) - 6
  local r = BAND_MARKER_R[band] or 0
  local color = BAND_MARKER_COLOR[band] or BAND_MARKER_COLOR.none

  -- Маркер смещён вверх от центра диска (шкала дистанции от центра к краю)
  local host = diskHost or marker:GetParent()
  marker:ClearAllPoints()
  marker:SetPoint("CENTER", host, "CENTER", 0, radius * r)
  marker:SetVertexColor(color[1], color[2], color[3], color[4])

  if statusText then
    statusText:SetText(BAND_LABEL[band] or "")
    statusText:SetTextColor(color[1], color[2], color[3])
  end

  if band == BAND.none then
    marker:SetAlpha(0.35)
  else
    marker:SetAlpha(1)
  end
end

local function RefreshRange()
  local band = GetRangeBand("target")
  SetMarkerBand(band)
end

local function CreateRadar()
  if radarFrame then
    return
  end

  local f = CreateFrame("Frame", "HunterRangeRadarFrame", UIParent, "BackdropTemplate")
  f:SetSize(FRAME_SIZE + 24, FRAME_SIZE + 40)
  f:SetFrameStrata("MEDIUM")
  f:SetMovable(true)
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", function(self)
    if db and not db.locked and not InCombatLockdown() then
      self:StartMoving()
    elseif db and not db.locked then
      -- В бою всё ещё можно двигать обычный (незащищённый) фрейм
      self:StartMoving()
    end
  end)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    SavePosition()
  end)

  f:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8X8",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    edgeSize = 12,
    insets = { left = 3, right = 3, top = 3, bottom = 3 },
  })
  f:SetBackdropColor(0.05, 0.06, 0.08, 0.72)
  f:SetBackdropBorderColor(0.35, 0.4, 0.45, 0.9)

  -- Esc скрывает окно
  tinsert(UISpecialFrames, "HunterRangeRadarFrame")

  local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  title:SetPoint("TOP", 0, -8)
  title:SetText("Hunter Range")

  diskHost = CreateFrame("Frame", nil, f)
  diskHost:SetSize(FRAME_SIZE, FRAME_SIZE)
  diskHost:SetPoint("CENTER", 0, -4)

  -- Слои от внешнего к внутреннему (порядок draw)
  -- out (красный край)
  zoneTextures.out = CreateDisk(diskHost, FRAME_SIZE, 0.75, 0.12, 0.1, 0.85, 0)
  -- ranged (синий)
  zoneTextures.ranged = CreateDisk(diskHost, FRAME_SIZE * 0.82, 0.15, 0.35, 0.85, 0.9, 1)
  -- deadzone (красное кольцо ≈ тонкий слой между ranged и melee)
  zoneTextures.dead = CreateDisk(diskHost, FRAME_SIZE * 0.38, 0.85, 0.15, 0.12, 0.95, 2)
  -- melee (зелёный центр)
  zoneTextures.melee = CreateDisk(diskHost, FRAME_SIZE * 0.28, 0.15, 0.7, 0.25, 0.95, 3)

  marker = diskHost:CreateTexture(nil, "OVERLAY")
  marker:SetSize(14, 14)
  marker:SetTexture("Interface\\Buttons\\WHITE8X8")
  if marker.SetMask then
    pcall(marker.SetMask, marker, "Interface\\CharacterFrame\\TempPortraitAlphaMask")
  end
  marker:SetPoint("CENTER", diskHost, "CENTER", 0, 0)

  -- Обводка маркера
  local markerRing = diskHost:CreateTexture(nil, "OVERLAY")
  markerRing:SetSize(18, 18)
  markerRing:SetTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
  markerRing:SetPoint("CENTER", marker, "CENTER")
  markerRing:SetBlendMode("ADD")
  markerRing:SetAlpha(0.55)
  ns.markerRing = markerRing

  statusText = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  statusText:SetPoint("BOTTOM", 0, 8)
  statusText:SetText(BAND_LABEL.none)

  f:SetScript("OnUpdate", function(_, elapsed)
    updateAccumulator = updateAccumulator + elapsed
    if updateAccumulator < UPDATE_INTERVAL then
      return
    end
    updateAccumulator = 0
    RefreshRange()
  end)

  f:SetScript("OnShow", function()
    updateAccumulator = UPDATE_INTERVAL
    RefreshRange()
  end)

  radarFrame = f
  ns.frame = f
  ApplyPosition()
  SetMarkerBand(BAND.none)
end

------------------------------------------------------------
-- Slash-команды
------------------------------------------------------------

local function PrintHelp()
  print("|cff33aaffHunter Range Radar|r — команды:")
  print("  |cffffffff/hrr|r или |cffffffff/hunterradar|r — показать/скрыть")
  print("  |cffffffff/hrr show|r — показать")
  print("  |cffffffff/hrr hide|r — скрыть")
  print("  |cffffffff/hrr lock|r — запретить перетаскивание")
  print("  |cffffffff/hrr unlock|r — разрешить перетаскивание")
  print("  |cffffffff/hrr reset|r — сбросить позицию и масштаб")
  print("  |cffffffff/hrr scale <0.5–2>|r — масштаб (напр. /hrr scale 1.2)")
  print("  |cffffffff/hrr help|r — эта справка")
end

local function SlashHandler(msg)
  msg = strtrim(msg or ""):lower()
  local cmd, rest = msg:match("^(%S+)%s*(.*)$")
  cmd = cmd or ""

  if not db then
    InitDB()
  end
  if not radarFrame then
    CreateRadar()
  end

  if cmd == "" or cmd == "toggle" then
    db.visible = not radarFrame:IsShown()
    ApplyPosition()
    print(db.visible and "|cff33aaffHRR:|r показан" or "|cff33aaffHRR:|r скрыт")
  elseif cmd == "show" then
    db.visible = true
    ApplyPosition()
  elseif cmd == "hide" then
    db.visible = false
    ApplyPosition()
  elseif cmd == "lock" then
    db.locked = true
    ApplyPosition()
    print("|cff33aaffHRR:|r позиция зафиксирована")
  elseif cmd == "unlock" then
    db.locked = false
    ApplyPosition()
    print("|cff33aaffHRR:|r можно перетаскивать")
  elseif cmd == "reset" then
    db.point = defaults.point
    db.relativePoint = defaults.relativePoint
    db.x = defaults.x
    db.y = defaults.y
    db.scale = defaults.scale
    db.visible = true
    db.locked = false
    ApplyPosition()
    print("|cff33aaffHRR:|r позиция сброшена")
  elseif cmd == "scale" then
    local n = tonumber(rest)
    if not n or n < 0.5 or n > 2 then
      print("|cff33aaffHRR:|r укажите масштаб от 0.5 до 2, напр. /hrr scale 1.25")
      return
    end
    db.scale = n
    ApplyPosition()
    print(format("|cff33aaffHRR:|r масштаб %.2f", n))
  elseif cmd == "help" or cmd == "?" then
    PrintHelp()
  else
    PrintHelp()
  end
end

SLASH_HUNTERRANGERADAR1 = "/hrr"
SLASH_HUNTERRANGERADAR2 = "/hunterradar"
SlashCmdList.HUNTERRANGERADAR = SlashHandler

------------------------------------------------------------
-- События
------------------------------------------------------------

local eventFrame = CreateFrame("Frame")
eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
eventFrame:RegisterEvent("PLAYER_TARGET_CHANGED")
eventFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")

eventFrame:SetScript("OnEvent", function(_, event, arg1)
  if event == "ADDON_LOADED" then
    if arg1 ~= addonName then
      return
    end
    InitDB()
    CreateRadar()
  elseif event == "PLAYER_ENTERING_WORLD" or event == "PLAYER_TARGET_CHANGED"
      or event == "PLAYER_REGEN_DISABLED" or event == "PLAYER_REGEN_ENABLED" then
    if radarFrame and radarFrame:IsShown() then
      RefreshRange()
    end
  end
end)

ns.GetRangeBand = GetRangeBand
ns.RefreshRange = RefreshRange
ns.BAND = BAND
