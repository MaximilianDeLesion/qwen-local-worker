# qwen-local-worker — Локальный Qwen-воркер для Antigravity

**`qwen-local-worker`** — переносимый модульный скилл-аддон для Antigravity, который подключает локальную модель **Qwen** (через `OpenCode CLI --standalone` + `llama.cpp`, `Ollama`, `LM Studio` или любой OpenAI-compatible API) к оркестратору **[Project-Ork](https://github.com/MaximilianDeLesion/Project-Ork)** или для автономного выполнения изолированных задач.

> **Ноль облачных токенов на рутину:** типовые модули, юнит-тесты, парсеры, бойлерплейт и черновики текстов выполняются бесплатно на вашей локальной видеокарте.

---

## Как устроена переносимость и защита настроек

Внутри самого репозитория скилла **нет** путей к вашим дискам, моделей, параметров видеокарты или батников. Всё железо-зависимое хранится локально на вашем ПК вне скилла — в файле **`%USERPROFILE%\.config\qwen-worker\config.json`** (можно переопределить через `QWEN_WORKER_CONFIG`):

- **На новом ПК (где `config.json` ещё нет):** команда `-Mode init` сама опрашивает локальные порты (`8080` `llama.cpp`, `11434` `Ollama`, `1234` `LM Studio`), считывает VRAM (`nvidia-smi`) и RAM, выставляет безопасный порог `vramWarnMiB` (~90% VRAM) и создаёт стартовый `config.json` под ваше железо.
- **На уже настроенном ПК (где `config.json` уже есть):** скрипт и агент используют ваш конфиг **как есть**. Повторный запуск `-Mode init` без `-Force` **никогда не перезаписывает** и не пересчитывает откалиброванные параметры.

Примеры конфигураций для `llama.cpp`, `Ollama` и `LM Studio` приведены в [references/qwen-local-worker.md](./references/qwen-local-worker.md).

---

## Требования

1. Запущенный локальный LLM-сервер (`llama-server`, `Ollama`, `LM Studio` или другой OpenAI-compatible API).
2. Установленный **OpenCode CLI** (`opencode` в `PATH` или `%APPDATA%\npm\opencode.cmd`), настроенный на ваш локальный провайдер.
3. **PowerShell 7+ (`pwsh`)** для запуска обёртки `scripts/qwen-worker.ps1`.

---

## Установка в Antigravity

**Через [skills.sh](https://skills.sh) (рекомендуется, работает для Antigravity, Claude Code, Cursor, Codex и др.):**
```bash
npx skills add MaximilianDeLesion/qwen-local-worker
```

Или вручную:

**Windows (PowerShell):**
```powershell
git clone https://github.com/MaximilianDeLesion/qwen-local-worker.git "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker"
```

**macOS / Linux:**
```bash
git clone https://github.com/MaximilianDeLesion/qwen-local-worker.git ~/.gemini/config/skills/qwen-local-worker
```

---

## Пошаговый старт

### 1. Инициализация конфига (один раз на новой машине)
```powershell
pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" -Mode init
```

### 2. Проверка связи, VRAM и скорости (`tok/s`)
```powershell
pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" -Mode ping
```

### 3. Запуск воркера в изолированном `git worktree` (в связке с `Project-Ork`)
```powershell
pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" `
  -Mode agent `
  -WorkDir "..\my-project-wt\task-01" `
  -Prompt "Выполни задачу task-01 из PLAN.md строго в этом worktree. Запускай тесты сам до 100% pass и закоммить результат."
```

### 4. Переключение профилей и режим `<= 32K` (опционально)
Если в вашем `config.json` описана секция `profiles` (например, батники для `llama.cpp`), можно переключать профили и запускать компактный контекст:
```powershell
# Переключение профиля (с безопасным перезапуском через WMI)
pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" -Mode switch -Profile <profile>

# Работа на <= 32K с отключением opencode-handoff и auto-compaction
pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" `
  -Mode agent -Allow32k -WorkDir "..\my-project-wt\task-01" -Prompt "..."
```

---

## Встроенные правила эксплуатации

1. **Обязательный `--standalone`:** скрипт всегда запускает `opencode run --standalone`, чтобы CLI не зависал на фоновом сервисе OpenCode.
2. **Защита от цикла компактизации на `<= 32K`:** при контексте `<= disableHandoffMaxCtx` (или с `-Allow32k` / `-NoHandoff`) скрипт автоматически отключает `opencode-handoff` и автокомпактизацию через `OPENCODE_CONFIG_CONTENT`.
3. **Последовательная очередь на локальном GPU:** для `llama.cpp` с `-np 1` скрипт сам ждёт освобождения `/slots` (до 60 сек).
4. **Контроль RAM и VRAM:** не запускайте одновременно с крупными локальными моделями тяжёлые сборки (Gradle/Android Studio), эмуляторы или рендер видео.
5. **Вычитка русского текста:** у локальных моделей в русской прозе иногда проскакивают случайные латинские или иероглифические слова — любой русский текст от локального воркера Оркестратор вычитывает перед сдачей.

---

## Структура репозитория

```text
qwen-local-worker/
├── SKILL.md                           # Инструкция для агента (правила и команды)
├── README.md                          # Документация для людей
├── LICENSE                            # MIT
├── references/
│   └── qwen-local-worker.md           # Схема ~/.config/qwen-worker/config.json, бэкенды и траблшутинг
└── scripts/
    └── qwen-worker.ps1                # Универсальная обёртка: init / ping / agent / switch
```
