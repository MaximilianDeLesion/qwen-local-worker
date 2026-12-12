---
name: qwen-local-worker
description: >-
  Подключает локальный воркер Qwen (OpenCode CLI --standalone + llama.cpp /
  Ollama / LM Studio через персональный конфиг ~/.config/qwen-worker/config.json)
  к оркестратору Project-Ork или для автономного выполнения изолированных
  задач. Использовать, когда пользователь явно просит задействовать локальный
  Qwen на ПК (бесплатная кодогенерация, юнит-тесты, бойлерплейт, черновики).
license: MIT
---

# Qwen Local Worker (Portable Local LLM Add-on)

Этот скилл подключает бесплатный локальный LLM-воркер (**Qwen** через `opencode run --standalone`) как аддон к `Project-Ork` или для отдельных изолированных задач.

Скилл переносим между машинами: все параметры железа, порты, пути и профили сервера читаются из внешнего локального конфига **`%USERPROFILE%\.config\qwen-worker\config.json`** (или `$env:QWEN_WORKER_CONFIG`).

Справка по схеме конфига, бэкендам и траблшутингу: [references/qwen-local-worker.md](./references/qwen-local-worker.md)  
Скрипт-обёртка: [scripts/qwen-worker.ps1](./scripts/qwen-worker.ps1)

---

## Шаг 0 — Проверка конфига (защита настроенной машины)

1. Если `%USERPROFILE%\.config\qwen-worker\config.json` **уже существует** — используй его **как есть**. Не пересчитывай, не перезаписывай и не понижай уже откалиброванные параметры пользователя.
2. Если `config.json` **нет** (новый ПК) — выполни авто-детект сервера (`llama.cpp`, `Ollama`, `LM Studio`) и VRAM/RAM:
   ```powershell
   pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" -Mode init
   ```
   *(Существующий конфиг `-Mode init` без `-Force` не трогает.)*

---

## 1. Когда отдавать задачи локальному Qwen

- **Подходит (`qwen-worker`):** изолированные карточки с понятным контрактом и тестами — типовой код, юнит-тесты, парсеры, утилиты, бойлерплейт, мелкие фиксы.
- **Подходит (`qwen-writer`):** черновики документации и текстов.
- **Не подходит:** сложная многомодульная архитектура, работа со свежими фактами/вебом, тяжёлая отладка после 2 неудачных попыток (эскалировать Оркестратору или облачной модели).

---

## 2. Жёсткие правила эксплуатации

1. **Контекст и защита от цикла компактизации:** при наличии в `config.json` `minPreferredCtx` / `defaultProfile` скрипт сам держит предпочтительный профиль (например, 64K). Если приходится работать на компактном контексте (`<= 32K`), запускай с **`-Allow32k`** — скрипт отключит `opencode-handoff` и автокомпактизацию через `OPENCODE_CONFIG_CONTENT`.
2. **Последовательная очередь на локальном GPU:** не запускайте несколько тяжёлых локальных вызовов параллельно (на `llama.cpp` `-np 1` скрипт сам ждёт освобождения `/slots`).
3. **Не перегружать RAM/VRAM:** при работе локальной модели избегайте одновременного запуска тяжёлых сборок (Gradle), эмуляторов и рендера видео.
4. **Изоляция в связке с `Project-Ork`:** воркер работает строго в выданном `git worktree`, сам крутит цикл Red → Green и коммитит только в ветку `task/<id>` (не трогая `main` и без `git push`).
5. **Вычитка русского текста:** у локальных моделей в русской прозе иногда проскакивают посторонние слова/иероглифы — **любой русский текст от локального воркера Оркестратор обязан вычитать перед сдачей**.

---

## 3. Команды запуска

Проверка сервера, VRAM и скорости (`tok/s`):
```powershell
pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" -Mode ping
```

Запуск воркера в выделенном `git worktree`:
```powershell
pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" `
  -Mode agent -WorkDir "..\<repo>-wt\task-01" `
  -Prompt "Выполни задачу task-01 из PLAN.md строго в этом worktree. Запускай тесты сам до 100% pass и закоммить результат."
```

Переключение профиля (если в `config.json` настроены `profiles`) и работа на `<=32K`:
```powershell
pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" -Mode switch -Profile <profile>
pwsh -File "$env:USERPROFILE\.gemini\config\skills\qwen-local-worker\scripts\qwen-worker.ps1" -Mode agent -Allow32k -WorkDir "..\<repo>-wt\task-01" -Prompt "..."
```
