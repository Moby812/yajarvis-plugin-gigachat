-- GigaChat (Сбер) — LLM-провайдер для YaJarvis.
--
-- provides: ["llm"]
--   chat(req) -> LLM: GigaChat, OAuth 2.0 client-credentials + OpenAI-совместимый chat/completions
--
-- Автопереключение: если лимит текущей модели исчерпан (HTTP 429 или ошибка лимита),
-- плагин пробует следующую модель из списка.

local GIGACHAT_TOKEN = "https://ngw.devices.sberbank.ru:9443/api/v2/oauth"
local GIGACHAT_CHAT  = "https://gigachat.devices.sberbank.ru/api/v1/chat/completions"

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

-- ============================================================
-- base64 утилиты
-- ============================================================

local function base64_encode(raw)
  local k = (3 - (#raw % 3)) % 3
  local s = raw .. string.rep("\0", k)
  local out = {}
  for i = 1, #s, 3 do
    local a = string.byte(s, i)
    local c = string.byte(s, i + 1)
    local d = string.byte(s, i + 2)
    local n = (a << 16) + (c << 8) + d
    out[#out + 1] = string.sub(B64, (n >> 18) + 1, (n >> 18) + 1)
    out[#out + 1] = string.sub(B64, ((n >> 12) & 63) + 1, ((n >> 12) & 63) + 1)
    out[#out + 1] = string.sub(B64, ((n >> 6) & 63) + 1, ((n >> 6) & 63) + 1)
    out[#out + 1] = string.sub(B64, (n & 63) + 1, (n & 63) + 1)
  end
  if k == 1 then out[#out] = "=="
  elseif k == 2 then out[#out] = "=" end
  return table.concat(out)
end

local function base64_decode(s)
  s = string.gsub(s, "[^" .. B64 .. "=]", "")
  local n = #s
  local out = {}
  local buf, bits = 0, 0
  for i = 1, n do
    local c = string.sub(s, i, i)
    if c ~= "=" then
      local v = (string.find(B64, c, 1, true) or 0) - 1
      buf = buf * 64 + v
      bits = bits + 6
      if bits >= 8 then
        bits = bits - 8
        out[#out + 1] = string.char((buf >> bits) & 0xff)
      end
    end
  end
  return table.concat(out)
end

-- ============================================================
-- GigaChat: OAuth 2.0 client-credentials + chat/completions
-- ============================================================

local gigachat = { token = nil, expires_at = 0 }

local function fetch_gigachat(url, options, context)
  local ok, response = pcall(jarvis.fetch, url, options)
  if not ok then
    error(context .. ": ошибка сетевого запроса: " .. tostring(response))
  end
  return response
end

local function new_request_id()
  return (string.gsub("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx", "[xy]", function(c)
    local r = math.random(0, 15)
    if c == "y" then r = (r % 4) + 8 end
    return string.format("%x", r)
  end))
end

local function acquire_gigachat_token()
  -- Authorization Key = base64(Client ID:Client Secret). Декодируем обратно в пару,
  -- чтобы получить client_id/client_secret для тела запроса.
  local auth_key = jarvis.settings.gigachat_auth_key or ""
  if auth_key == "" then
    error("Укажите GigaChat Authorization Key в настройках плагина")
  end
  local decoded = base64_decode(auth_key)
  local sep = string.find(decoded, ":", 1, true)
  local client_id = sep and string.sub(decoded, 1, sep - 1) or decoded
  local client_secret = sep and string.sub(decoded, sep + 1) or ""
  if client_id == "" or client_secret == "" then
    error("Authorization Key GigaChat не похож на base64(Client ID:Client Secret)")
  end
  local scope = jarvis.settings.gigachat_scope or "GIGACHAT_API_PERS"

  if gigachat.token and gigachat.expires_at > jarvis.now() + 30000 then
    return gigachat.token
  end

  local payload = "scope=" .. jarvis.urlencode(scope)

  local resp = fetch_gigachat(GIGACHAT_TOKEN, {
    method = "POST",
    headers = {
      ["Content-Type"] = "application/x-www-form-urlencoded",
      ["Accept"] = "application/json",
      ["RqUID"] = new_request_id(),
      ["Authorization"] = "Basic " .. auth_key,
    },
    body = payload,
  }, "GigaChat OAuth")

  if not resp.ok then
    error("GigaChat OAuth HTTP " .. tostring(resp.status) .. ": " .. string.sub(resp.body or "", 1, 200))
  end

  local data = jarvis.json.decode(resp.body)
  if not data.access_token then
    error("GigaChat OAuth: нет access_token: " .. string.sub(resp.body or "", 1, 200))
  end

  -- expires_at (unix, секунды) или expires_in (секунды до истечения). Кэшируем в мс.
  local expires_at_s = tonumber(data.expires_at)
  local expires_in_s = tonumber(data.expires_in)
  if expires_at_s and expires_at_s > 0 then
    gigachat.expires_at = expires_at_s * 1000
  elseif expires_in_s and expires_in_s > 0 then
    gigachat.expires_at = jarvis.now() + expires_in_s * 1000
  else
    gigachat.expires_at = jarvis.now() + 1500 * 1000 -- запас: 25 минут
  end
  gigachat.token = data.access_token
  return gigachat.token
end

local function gigachat_chat_once(token, payload)
  return fetch_gigachat(GIGACHAT_CHAT, {
    method = "POST",
    headers = {
      ["Authorization"] = "Bearer " .. token,
      ["Content-Type"] = "application/json",
      ["Accept"] = "application/json",
    },
    body = jarvis.json.encode(payload),
  }, "GigaChat chat")
end

-- Порядок авто-переключения при исчерпании лимита текущей модели.
local GIGACHAT_MODEL_FALLBACK = {
  "GigaChat-Pro",
  "GigaChat",
  "GigaChat-Max",
  "GigaChat-2",
  "GigaChat-2-Pro",
}

-- Признак ошибки лимита / недоступности модели, при котором пробуем следующую.
local function is_limit_error(resp)
  if resp.status == 429 then
    return true
  end
  if not resp.ok then
    local body = resp.body or ""
    return string.find(body, "429", 1, true) ~= nil
      or string.find(body, "limit", 1, true) ~= nil
      or string.find(body, "tokens", 1, true) ~= nil
      or string.find(body, "quota", 1, true) ~= nil
      or string.find(body, "модель", 1, true) ~= nil
  end
  return false
end

local function gigachat_chat(request)
  local token = acquire_gigachat_token()

  -- Выбранная в профиле модель (или из настроек плагина) — первая в очереди.
  local chosen = request.model
  if not chosen or chosen == "" then
    chosen = jarvis.settings.gigachat_model or "GigaChat-Pro"
  end

  -- Строим очередь: выбранная первой, затем остальные из списка (без повторов).
  local queue = { chosen }
  local seen = { [chosen] = true }
  for _, m in ipairs(GIGACHAT_MODEL_FALLBACK) do
    if not seen[m] then
      queue[#queue + 1] = m
      seen[m] = true
    end
  end

  local payload = {
    messages = request.messages,
    temperature = 0.7,
    max_tokens = 2048,
  }
  if request.tools and #request.tools > 0 then
    payload.tools = request.tools
  end

  local last_resp, last_err
  for _, model in ipairs(queue) do
    payload.model = model

    local resp = gigachat_chat_once(token, payload)
    -- 401/403: токен протух -> получаем новый и повторяем эту же модель один раз.
    if (resp.status == 401 or resp.status == 403) and gigachat.token then
      gigachat.token, gigachat.expires_at = nil, 0
      token = acquire_gigachat_token()
      resp = gigachat_chat_once(token, payload)
    end

    if resp.ok then
      local data = jarvis.json.decode(resp.body)
      local message = data.choices and data.choices[1] and data.choices[1].message
      if not message then
        last_err = "GigaChat вернул пустой ответ"
      else
        if message.tool_calls and #message.tool_calls > 0 then
          local calls = {}
          for i, call in ipairs(message.tool_calls) do
            local fn = call["function"] or {}
            calls[i] = {
              id = call.id or ("call_" .. tostring(i)),
              name = fn.name,
              arguments = type(fn.arguments) == "string" and fn.arguments or jarvis.json.encode(fn.arguments or {}),
            }
          end
          return {
            text = type(message.content) == "string" and message.content or "",
            tool_calls = calls,
          }
        end
        local content = message.content
        if type(content) == "string" and content ~= "" then
          return content
        end
        last_err = "GigaChat вернул пустое сообщение"
      end
    else
      last_resp = resp
      -- Продолжаем цикл только если это ошибка лимита; иначе выходим сразу.
      if not is_limit_error(resp) then
        break
      end
    end
  end

  if last_resp then
    error("GigaChat HTTP " .. tostring(last_resp.status) .. ": " .. string.sub(last_resp.body or "", 1, 300))
  end
  error(last_err or "GigaChat: не удалось получить ответ ни от одной модели")
end

-- ============================================================
-- Экспорт для YaJarvis
-- ============================================================

return {
  init = function()
    local ok = (jarvis.settings.gigachat_auth_key or "") ~= ""
    jarvis.status(ok and "Готов" or "Укажите GigaChat Authorization Key")
  end,

  configure = function(settings)
    gigachat.token, gigachat.expires_at = nil, 0 -- сброс кэша токена при смене ключей
    local ok = (settings.gigachat_auth_key or "") ~= ""
    jarvis.status(ok and "Готов" or "Укажите GigaChat Authorization Key")
  end,

  chat = gigachat_chat,
}