-- GigaChat (Сбер) LLM-провайдер для YaJarvis.
--
-- Sber отдаёт OpenAI-совместимый endpoint, но требует OAuth 2.0 client-credentials:
-- 1) POST https://ngw.devices.sberbank.ru/api/v2/oauth  (form: scope, client_id, client_secret)
--    -> { access_token }
-- 2) POST https://gigachat.devices.sberbank.ru/api/v1/chat/completions
--    Authorization: Bearer <access_token>
--
-- Токен живёт ~30 минут и кэшируется. При 401/403 обёртка получает новый токен и
-- повторяет запрос один раз.

local TOKEN_ENDPOINT = "https://ngw.devices.sberbank.ru/api/v2/oauth"
local CHAT_ENDPOINT  = "https://gigachat.devices.sberbank.ru/api/v1/chat/completions"

-- Один общий кэш токена на процесс плагина (30 мин).
local cached = { token = nil, expires_at = 0 }

local function now_ms()
  return jarvis.now() -- миллисекунды
end

-- Кодирование строки в base64 (URL-safe вариант нужен для заголовка RqUID только как пример;
-- здесь используем обычный base64 для параметров не требуется).
local function b64(s)
  local function enc(b)
    local t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local p, out = {}, ""
    for i = 1, #b, 3 do
      local a = string.byte(b, i)
      local c = string.byte(b, i + 1)
      local d = string.byte(b, i + 2)
      out = out .. string.sub(t, (a >> 2) + 1, (a >> 2) + 1)
      out = out .. string.sub(t, ((a & 0x03) << 4) + ((c >> 4) & 0x0f) + 1, ((a & 0x03) << 4) + ((c >> 4) & 0x0f) + 1)
      out = out .. string.sub(t, ((c & 0x0f) << 2) + ((d >> 6) & 0x03) + 1, ((c & 0x0f) << 2) + ((d >> 6) & 0x03) + 1)
      out = out .. string.sub(t, (d & 0x3f) + 1, (d & 0x3f) + 1)
    end
    local mod = #b % 3
    if mod == 1 then
      out = out:sub(1, -3) .. "=="
    elseif mod == 2 then
      out = out:sub(1, -2) .. "="
    end
    return out
  end
  -- Lua 5.4: Bitwise-операторы уже доступны, enc работает напрямую.
  return enc(s)
end

-- Получение (и кэширование) OAuth-токена.
local function acquire_token()
  local client_id = jarvis.settings.client_id or ""
  local client_secret = jarvis.settings.client_secret or ""
  local scope = jarvis.settings.scope or "GIGACHAT_API_PERS"
  if client_id == "" or client_secret == "" then
    error("Укажите Client ID и Client Secret GigaChat в настройках плагина")
  end

  -- Свежий кэш ещё валиден
  if cached.token and cached.expires_at > now_ms() + 30000 then
    return cached.token
  end

  local payload = "scope=" .. jarvis.urlencode(scope)
    .. "&client_id=" .. jarvis.urlencode(client_id)
    .. "&client_secret=" .. jarvis.urlencode(client_secret)

  local resp = jarvis.fetch(TOKEN_ENDPOINT, {
    method = "POST",
    headers = {
      ["Content-Type"] = "application/x-www-form-urlencoded",
      ["Accept"] = "application/json",
      ["RqUID"] = "yajarvis-gigachat", -- обязателен Sber, произвольная GUID-строка
      ["Authorization"] = "Basic " .. b64(client_id .. ":" .. client_secret),
    },
    body = payload,
  })

  if not resp.ok then
    error("GigaChat OAuth HTTP " .. tostring(resp.status) .. ": " .. string.sub(resp.body or "", 1, 200))
  end

  local data = jarvis.json.decode(resp.body)
  if not data.access_token then
    error("GigaChat OAuth: нет access_token: " .. string.sub(resp.body or "", 1, 200))
  end

  -- Sber отдаёт expires_at (unix, секунды) или expires_in (секунды до истечения).
  -- Кэшируем в миллисекундах, т.к. jarvis.now() возвращает мс.
  local expires_at_s = tonumber(data.expires_at)
  local expires_in_s = tonumber(data.expires_in)
  if expires_at_s and expires_at_s > 0 then
    cached.expires_at = expires_at_s * 1000
  elseif expires_in_s and expires_in_s > 0 then
    cached.expires_at = now_ms() + expires_in_s * 1000
  else
    cached.expires_at = now_ms() + 1500 * 1000 -- запас: 25 минут по умолчанию
  end
  cached.token = data.access_token
  return cached.token
end

-- Один запрос к chat/completions с повторным получением токена при 401/403.
local function chat_once(token, payload)
  return jarvis.fetch(CHAT_ENDPOINT, {
    method = "POST",
    headers = {
      ["Authorization"] = "Bearer " .. token,
      ["Content-Type"] = "application/json",
      ["Accept"] = "application/json",
    },
    body = jarvis.json.encode(payload),
  })
end

local function parse_choices(data)
  local choice = data.choices and data.choices[1]
  if not choice then
    return nil
  end
  local message = choice.message or {}
  return message
end

return {
  init = function()
    local has_id = (jarvis.settings.client_id or "") ~= ""
    local has_secret = (jarvis.settings.client_secret or "") ~= ""
    jarvis.status(has_id and has_secret and "Готов" or "Укажите Client ID/Secret GigaChat")
  end,

  configure = function(settings)
    local has_id = (settings.client_id or "") ~= ""
    local has_secret = (settings.client_secret or "") ~= ""
    -- при смене ключей сбрасываем кэш токена
    cached.token, cached.expires_at = nil, 0
    jarvis.status(has_id and has_secret and "Готов" or "Укажите Client ID/Secret GigaChat")
  end,

  chat = function(request)
    local token = acquire_token()

    local model = request.model
    if not model or model == "" then
      model = jarvis.settings.model or "GigaChat-Pro"
    end

    -- messages уже приходит в формате [{role, content}], который понимает GigaChat.
    local payload = {
      model = model,
      messages = request.messages,
      temperature = 0.7,
      max_tokens = 2048,
    }
    if request.tools and #request.tools > 0 then
      payload.tools = request.tools
    end

    local resp = chat_once(token, payload)

    -- 401/403: ключ/токен протух -> получаем новый токен и повторяем один раз.
    if (resp.status == 401 or resp.status == 403) and cached.token then
      cached.token, cached.expires_at = nil, 0
      token = acquire_token()
      resp = chat_once(token, payload)
    end

    if not resp.ok then
      error("GigaChat HTTP " .. tostring(resp.status) .. ": " .. string.sub(resp.body or "", 1, 300))
    end

    local data = jarvis.json.decode(resp.body)
    if data.error and data.error.message then
      error("GigaChat: " .. tostring(data.error.message))
    end

    local message = parse_choices(data)
    if not message then
      error("GigaChat вернул пустой ответ")
    end

    -- Инструменты (function calling)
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
    if type(content) ~= "string" or content == "" then
      error("GigaChat вернул пустое сообщение")
    end
    return content
  end,
}