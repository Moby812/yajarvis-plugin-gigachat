-- Yandex SpeechKit TTS (синтез речи) для YaJarvis. Голос Алисы (alena).
--
-- Используем СИНХРОННЫЙ синтез (gRPC-стриминг недоступен из Lua):
--   POST https://tts.api.cloud.yandex.net/speech/v1/tts:synthesize
--     ?text=<text>&lang=ru-RU&folderId=<folder>
--     &voice=alena&emotion=neutral&speed=1.0&format=lpcm&sampleRateHertz=48000
--   Authorization: Api-Key <api_key>
--
-- Возвращает LPCM 48 кГц/16 бит. YaJarvis принимает rate 16000/24000/48000,
-- поэтому отдаём 48000 напрямую.

local TTS_ENDPOINT = "https://tts.api.cloud.yandex.net/speech/v1/tts:synthesize"

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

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

  speak = function(req)
    local key = jarvis.settings.api_key or ""
    local folder = jarvis.settings.folder_id or ""
    if key == "" or folder == "" then
      error("Укажите API-ключ и Folder ID SpeechKit в настройках плагина")
    end

    local text = req.text or ""
    if text == "" then
      error("SpeechKit TTS: пустой текст")
    end

    local voice = req.voice
    if not voice or voice == "" then
      voice = jarvis.settings.voice or "alena"
    end
    local emotion = jarvis.settings.emotion or "neutral"
    local speed = tonumber(jarvis.settings.speed or 1.0) or 1.0

    local url = TTS_ENDPOINT
      .. "?text=" .. jarvis.urlencode(text)
      .. "&lang=ru-RU"
      .. "&folderId=" .. jarvis.urlencode(folder)
      .. "&voice=" .. jarvis.urlencode(voice)
      .. "&emotion=" .. jarvis.urlencode(emotion)
      .. "&speed=" .. tostring(speed)
      .. "&format=lpcm"
      .. "&sampleRateHertz=48000"

    local resp = jarvis.fetch(url, {
      method = "POST",
      headers = {
        ["Authorization"] = "Api-Key " .. key,
      },
      response_encoding = "base64",
    })

    if not resp.ok then
      error("SpeechKit TTS HTTP " .. tostring(resp.status) .. ": " .. string.sub(resp.body or "", 1, 200))
    end

    local audio_b64 = resp.body_base64 or ""
    if audio_b64 == "" then
      error("SpeechKit TTS: пустой ответ")
    end

    -- YaJarvis принимает rate 16000/24000/48000. Отдаём 48000 (как запросили у SpeechKit).
    return { audio = audio_b64, rate = 48000 }
  end,
}