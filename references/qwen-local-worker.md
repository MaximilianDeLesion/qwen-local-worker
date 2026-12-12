# Настройка и эксплуатация локального воркера (OpenCode + локальный LLM)

> Универсальное руководство для переноса скилла между машинами с разным железом и разными локальными серверами (`llama.cpp`, `Ollama`, `LM Studio`, любой OpenAI-compatible API).

---

## 1. Персональный конфиг `~/.config/qwen-worker/config.json`

Скилл **не хранит** внутри себя пути к моделям, параметры конкретного GPU или батники запуска. Всё железо-зависимое вынесено в внешний файл:
- по умолчанию: `%USERPROFILE%\.config\qwen-worker\config.json`
- можно переопределить переменной окружения `QWEN_WORKER_CONFIG`.

### Защита настроенной машины
- Если `config.json` **уже существует**, команда `qwen-worker.ps1 -Mode init` (без `-Force`) **не изменяет его** и не пересчитывает ваши калиброванные параметры.
- Если `config.json` **отсутствует** (новая машина), `-Mode init` сам проверяет доступные порты (`:8080` для `llama.cpp`, `:11434` для `Ollama`, `:1234` для `LM Studio`), считывает VRAM через `nvidia-smi` и RAM, выставляет порог предупреждения `vramWarnMiB` (~90% VRAM) и сохраняет минимальный рабочий конфиг.

---

## 2. Примеры `config.json` под разные бэкенды

### Вариант А: `llama.cpp` (`llama-server`) на `:8080` (с профилями `.bat`)
```json
{
  "locked": true,
  "backend": "llamacpp",
  "baseUrl": "http://127.0.0.1:8080",
  "apiModel": "Qwen4-35B-A3B-UD-Q4_K_XL",
  "vramWarnMiB": 11200,
  "minPreferredCtx": 65536,
  "defaultProfile": "lean",
  "disableHandoffMaxCtx": 32768,
  "sampling": { "temperature": 0.6, "top_p": 0.95, "presence_penalty": 0, "max_tokens": 512 },
  "opencode": {
    "defaultAgent": "qwen-worker",
    "writerAgent": "qwen-writer",
    "modelByMaxCtx": [
      { "maxCtx": 32768, "model": "local/shared" },
      { "maxCtx": 65536, "model": "local/fast" },
      { "maxCtx": 9999999, "model": "local/Qwen4-35B-A3B-UD-Q4_K_XL" }
    ],
    "useVariantSuffix": true
  },
  "profiles": {
    "lean":   { "bat": "C:\\path\\to\\lean.bat", "expectedCtx": 65536 },
    "shared": { "bat": "C:\\path\\to\\shared.bat", "expectedCtx": 32768 }
  }
}
```

### Вариант Б: `Ollama` на `:11434`
```json
{
  "locked": false,
  "backend": "ollama",
  "baseUrl": "http://127.0.0.1:11434",
  "apiModel": "qwen3:14b",
  "disableHandoffMaxCtx": 32768,
  "opencode": {
    "defaultAgent": "qwen-worker",
    "writerAgent": "qwen-writer",
    "defaultModel": "ollama/qwen3:14b",
    "useVariantSuffix": false
  }
}
```

### Вариант В: `LM Studio` на `:1234`
```json
{
  "locked": false,
  "backend": "lmstudio",
  "baseUrl": "http://127.0.0.1:1234",
  "apiModel": "qwen2.5-coder-14b-instruct",
  "disableHandoffMaxCtx": 32768,
  "opencode": {
    "defaultAgent": "qwen-worker",
    "defaultModel": "lmstudio/qwen2.5-coder-14b-instruct",
    "useVariantSuffix": false
  }
}
```

---

## 3. Типовые ограничения и траблшутинг (для любого ПК)

1. **VRAM spillover (резкое падение скорости до 0.1–1.5 tok/s, GPU 100%, таймаут):**
   - Возникает, когда модель + KV-кэш + открытые GPU-программы (IDE, браузеры, живые обои) превышают физическую VRAM и вытесняются в Shared GPU Memory через PCIe.
   - **Решение:** отключить мультимодальный проектор (`--mmproj`), уменьшить размер контекста/кэша (например, перейти на более лёгкий профиль или квант меньшего размера) и не перегружать видеопамять фоновыми приложениями.
2. **Узкое место — RAM:**
   - Крупные MoE/GGUF модели держат значительную часть весов в системной памяти. Не запускайте одновременно с локальным воркером тяжёлые сборки (Gradle/Android Studio), эмуляторы или рендер видео.
3. **Обязательный флаг `--standalone` в `opencode run`:**
   - Фоновый сервис OpenCode при запуске CLI из автоматических скриптов может зависать, не отправляя запрос на LLM-сервер. В `qwen-worker.ps1` всегда используется `--standalone`.
4. **Цикл автокомпактизации при контексте `<= 32K`:**
   - С учётом буфера компактизации OpenCode, плагинов вроде `opencode-handoff` и схем подключённых MCP-серверов сжатие может срабатывать уже около ~17K токенов.
   - При контексте `<= disableHandoffMaxCtx` (или с флагом `-NoHandoff`) скрипт автоматически выставляет `OPENCODE_CONFIG_CONTENT='{"plugins":[],"compaction":{"auto":false,"background":false}}'`.
5. **Запуск локального сервера из агентской оболочки:**
   - На Windows дочерние процессы, запущенные обычным `Start-Process` из команды агента, могут завершаться вместе с Job Object этой команды. При переключении профилей `qwen-worker.ps1` запускает `.bat` и трей-менеджер через `WMI Win32_Process.Create`.
6. **Сэмплинг и русский текст:**
   - Для coding-режима с включённым thinking/reasoning лучше задавать `presence_penalty: 0` (высокий `presence_penalty` в коде мешает повторяющимся идентификаторам).
   - Локальные квантованные модели периодически вставляют случайные латинские или иероглифические токены в русскую прозу — **любой русский текст от локальной модели обязательно вычитывать**.
