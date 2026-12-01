-- Yandex SpeechKit STT (распознавание речи) для YaJarvis.
--
-- YaJarvis передаёт плагину WAV 16 кГц/16 бит/моно в поле audio_b64.
-- SpeechKit Streaming Recognition работает по gRPC и недоступен из Lua (только HTTP),
-- поэтому используем СИНХРОННОЕ распознавание:
--   POST https://stt.api.cloud.yandex.net/speech/v1/stt:recognize
--     ?lang=<lang>&folderId=<folder>&format=lpcm&sampleRateHertz=16000
--   Authorization: Api-Key <api_key>
--   Content-Type: audio/x-pcm;bit=16;rate=16000
--   Body: сырые PCM-байты (без WAV-заголовка)
--
-- Конвертация WAV -> PCM: срезаем заголовок до начала данных (chunk "data").

local STT_ENDPOINT = "https://stt.api.cloud.yandex.net/speech/v1/stt:recognize"

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

-- base64-декодирование (игнорируем недопустимые символы, "=" -> padding).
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

-- base64-кодирование (с корректным padding).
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

-- Убираем WAV-заголовок и возвращаем сырые PCM-байты.
local function wav_to_pcm(wav)
  local data_pos = string.find(wav, "data", 1, true)
  if data_pos then
    -- После "data" идут 4 байта длины + сами сэмплы.
    return string.sub(wav, data_pos + 8)
  end
  if #wav > 44 then
    return string.sub(wav, 45)
  end
  return wav
end

return {
  init = function()
    local key = jarvis.settings.api_key or ""
    local folder = jarvis.settings.folder_id or ""
    jarvis.status((key ~= "" and folder ~= "") and "Готов" or "Укажите API-ключ и Folder ID")
  end,

  configure = function(settings)
    local key = settings.api_key or ""
    local folder = settings.folder_id or ""
    jarvis.status((key ~= "" and folder ~= "") and "Готов" or "Укажите API-ключ и Folder ID")
  end,

  transcribe = function(req)
    local key = jarvis.settings.api_key or ""
    local folder = jarvis.settings.folder_id or ""
    if key == "" or folder == "" then
      error("Укажите API-ключ и Folder ID SpeechKit в настройках плагина")
    end

    local lang = req.language or jarvis.settings.language or "ru-RU"

    local wav = base64_decode(req.audio_b64 or "")
    if #wav == 0 then
      error("SpeechKit STT: пустое аудио")
    end
    local pcm = wav_to_pcm(wav)

    local url = STT_ENDPOINT
      .. "?lang=" .. jarvis.urlencode(lang)
      .. "&folderId=" .. jarvis.urlencode(folder)
      .. "&format=lpcm"
      .. "&sampleRateHertz=16000"

    local resp = jarvis.fetch(url, {
      method = "POST",
      headers = {
        ["Authorization"] = "Api-Key " .. key,
        ["Content-Type"] = "audio/x-pcm;bit=16;rate=16000",
      },
      body_base64 = base64_encode(pcm),
    })

    if not resp.ok then
      error("SpeechKit STT HTTP " .. tostring(resp.status) .. ": " .. string.sub(resp.body or "", 1, 200))
    end

    local data = jarvis.json.decode(resp.body)
    if type(data.error_message) == "string" and data.error_message ~= "" then
      error("SpeechKit STT: " .. data.error_message)
    end
    -- { result: "..." }
    return { text = data.result or "" }
  end,
}