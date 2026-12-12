<#
.SYNOPSIS
    Универсальная переносимая обёртка для локального воркера (OpenCode CLI + llama.cpp / Ollama / LM Studio).
.DESCRIPTION
    Все машинно-специфичные пути, профили и лимиты читаются из локального конфига
    (~/.config/qwen-worker/config.json или $env:QWEN_WORKER_CONFIG).
    Режимы:
      - init   : авто-детект локального сервера/железа и создание конфига (если его ещё нет; существующий защищён от перезаписи).
      - ping   : проверка доступности сервера, VRAM, n_ctx и скорости генерации (tok/s).
      - agent  : запуск opencode run --standalone с автовыбором модели из конфига и защитой от компактизации на <=32K.
      - switch : переключение профиля запуска сервера (если profiles настроены в config.json).
#>
[CmdletBinding()]
param(
    [ValidateSet("init", "ping", "agent", "switch")]
    [string]$Mode = "agent",

    [string]$ConfigPath = $(if ($env:QWEN_WORKER_CONFIG) { $env:QWEN_WORKER_CONFIG } else { Join-Path $env:USERPROFILE ".config\qwen-worker\config.json" }),

    [string]$WorkDir = (Get-Location).Path,

    [string]$Prompt = "",

    [string]$PromptFile = "",

    [string]$Agent = "",

    [string]$Model = "",

    [string]$Profile = "",

    [switch]$Allow32k,

    [switch]$NoHandoff,

    [switch]$Force,

    [int]$SlotWaitSec = 60,

    [int]$TimeoutSec = 300
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

function Get-GpuVramInfo {
    try {
        $csv = nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits 2>$null
        if ($csv) {
            $firstLine = ($csv -split "`n")[0].Trim()
            $parts = ($firstLine -split ",") | ForEach-Object { [int]($_.Trim()) }
            return @{ UsedMiB = $parts[0]; TotalMiB = $parts[1] }
        }
    } catch {}
    return $null
}

function Get-SystemRamGB {
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os) {
            return [math]::Round(($os.TotalVisibleMemorySize / 1MB), 1)
        }
    } catch {}
    return $null
}

function Test-LlamaHealth([string]$BaseUrl) {
    try {
        $h = Invoke-RestMethod -Uri "$BaseUrl/health" -TimeoutSec 3
        return ($h.status -eq "ok")
    } catch {
        return $false
    }
}

function Get-OpenAiModels([string]$BaseUrl) {
    try {
        return Invoke-RestMethod -Uri "$BaseUrl/v1/models" -TimeoutSec 5
    } catch {
        return $null
    }
}

function Test-ServerReady([object]$Cfg) {
    $baseUrl = $Cfg.baseUrl.TrimEnd("/")
    if ($Cfg.backend -eq "llamacpp") {
        return (Test-LlamaHealth -BaseUrl $baseUrl)
    }
    $m = Get-OpenAiModels -BaseUrl $baseUrl
    if ($m -and $m.data) { return $true }
    if ($Cfg.backend -eq "ollama") {
        try {
            $tags = Invoke-RestMethod -Uri "$baseUrl/api/tags" -TimeoutSec 3
            return ($null -ne $tags.models)
        } catch {}
    }
    return $false
}

function Get-ActiveContextSize([object]$Cfg) {
    $baseUrl = $Cfg.baseUrl.TrimEnd("/")
    $m = Get-OpenAiModels -BaseUrl $baseUrl
    if ($m -and $m.data -and $m.data.Count -gt 0) {
        $first = $m.data[0]
        if ($first.meta -and $first.meta.n_ctx) {
            return [int]$first.meta.n_ctx
        }
        if ($first.context_length) {
            return [int]$first.context_length
        }
    }
    return 0
}

function Wait-SlotFree([object]$Cfg, [int]$MaxWaitSec) {
    if ($Cfg.backend -ne "llamacpp") { return $true }
    $baseUrl = $Cfg.baseUrl.TrimEnd("/")
    $deadline = (Get-Date).AddSeconds($MaxWaitSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $slots = Invoke-RestMethod -Uri "$baseUrl/slots" -TimeoutSec 3
            $busy = $false
            foreach ($s in @($slots)) {
                if ($s.is_processing) { $busy = $true; break }
            }
            if (-not $busy) { return $true }
        } catch {
            return $false
        }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Resolve-OpenCodeModel([object]$Cfg, [int]$NCtx, [string]$AgentName) {
    $oc = $Cfg.opencode
    if (-not $oc) { return "" }

    $baseModel = ""
    if ($oc.modelByMaxCtx -and $NCtx -gt 0) {
        $sorted = @($oc.modelByMaxCtx) | Sort-Object { [int]$_.maxCtx }
        foreach ($entry in $sorted) {
            if ($NCtx -le [int]$entry.maxCtx) {
                $baseModel = $entry.model
                break
            }
        }
        if (-not $baseModel -and $sorted.Count -gt 0) {
            $baseModel = $sorted[-1].model
        }
    }
    if (-not $baseModel -and $oc.defaultModel) {
        $baseModel = $oc.defaultModel
    }
    if (-not $baseModel) { return "" }

    if ($oc.useVariantSuffix -and ($baseModel -notmatch "#")) {
        $writerName = if ($oc.writerAgent) { $oc.writerAgent } else { "qwen-writer" }
        $variant = if ($AgentName -eq $writerName) { "text" } else { "code" }
        return "$baseModel#$variant"
    }
    return $baseModel
}

function Switch-LocalProfile([object]$Cfg, [string]$TargetProfile) {
    if (-not $Cfg.profiles) {
        throw "В конфиге '$ConfigPath' не задана секция profiles — переключение .bat профилей недоступно."
    }
    $prop = $Cfg.profiles.PSObject.Properties[$TargetProfile]
    if (-not $prop) {
        $avail = ($Cfg.profiles.PSObject.Properties | ForEach-Object { $_.Name }) -join ", "
        throw "Профиль '$TargetProfile' не найден в конфиге. Доступны: $avail"
    }
    $profCfg = $prop.Value
    $batPath = [Environment]::ExpandEnvironmentVariables($profCfg.bat)
    if (-not (Test-Path $batPath)) {
        throw "Не найден скрипт профиля '$TargetProfile': $batPath"
    }

    Write-Host "[qwen-worker] Переключаю сервер на профиль '$TargetProfile' ($batPath)..."

    $trayCfg = $Cfg.tray
    $trayWasRunning = $false
    if ($trayCfg -and $trayCfg.processName) {
        $trayWasRunning = [bool](Get-Process -Name $trayCfg.processName -ErrorAction SilentlyContinue)
        Stop-Process -Name $trayCfg.processName -Force -ErrorAction SilentlyContinue
    }
    Stop-Process -Name "llama-server" -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2

    $batDir = Split-Path -Parent $batPath
    $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine = $batPath
        CurrentDirectory = $batDir
    }
    if ($res.ReturnValue -ne 0) {
        throw "WMI Win32_Process.Create завершился с кодом $($res.ReturnValue)"
    }

    $ready = $false
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Seconds 1
        if (Test-ServerReady -Cfg $Cfg) { $ready = $true; break }
    }
    if (-not $ready) {
        throw "Сервер не поднялся за 60 секунд после запуска '$TargetProfile'."
    }

    $newCtx = Get-ActiveContextSize -Cfg $Cfg
    $vram = Get-GpuVramInfo
    Write-Host "[qwen-worker] Готово: n_ctx=$newCtx (ожидалось $($profCfg.expectedCtx))"
    if ($vram) {
        Write-Host "[qwen-worker] VRAM: $($vram.UsedMiB) / $($vram.TotalMiB) MiB"
    }

    if ($trayWasRunning -and $trayCfg -and $trayCfg.exe) {
        $trayExe = [Environment]::ExpandEnvironmentVariables($trayCfg.exe)
        if (Test-Path $trayExe) {
            $trayDir = if ($trayCfg.dir) { [Environment]::ExpandEnvironmentVariables($trayCfg.dir) } else { Split-Path -Parent $trayExe }
            $trayArgs = if ($trayCfg.args) { " $($trayCfg.args)" } else { "" }
            $trayRes = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
                CommandLine = "`"$trayExe`"$trayArgs"
                CurrentDirectory = $trayDir
            }
            Write-Host "[qwen-worker] Трей-менеджер восстановлен (ReturnValue=$($trayRes.ReturnValue))."
        }
    }
}

# --- Режим init: авто-детект на новой машине, защита существующего конфига ---
if ($Mode -eq "init") {
    if ((Test-Path $ConfigPath) -and (-not $Force)) {
        Write-Host "[qwen-worker] Конфиг уже существует и защищён от перезаписи: $ConfigPath"
        Write-Host "[qwen-worker] Оптимальные локальные параметры сохранены. Для принудительной перегенерации передайте -Force."
        exit 0
    }

    Write-Host "[qwen-worker] Авто-детект локального LLM-сервера и железа..."
    $detectedBackend = $null
    $detectedBaseUrl = $null
    $detectedModel = ""
    $detectedCtx = 0

    if (Test-LlamaHealth -BaseUrl "http://127.0.0.1:8080") {
        $detectedBackend = "llamacpp"
        $detectedBaseUrl = "http://127.0.0.1:8080"
        $m = Get-OpenAiModels -BaseUrl $detectedBaseUrl
        if ($m -and $m.data -and $m.data.Count -gt 0) {
            $detectedModel = $m.data[0].id
            if ($m.data[0].meta -and $m.data[0].meta.n_ctx) { $detectedCtx = [int]$m.data[0].meta.n_ctx }
        }
    }
    if (-not $detectedBackend) {
        try {
            $tags = Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/tags" -TimeoutSec 3
            if ($tags -and $tags.models) {
                $detectedBackend = "ollama"
                $detectedBaseUrl = "http://127.0.0.1:11434"
                if ($tags.models.Count -gt 0) { $detectedModel = $tags.models[0].name }
            }
        } catch {}
    }
    if (-not $detectedBackend) {
        $lm = Get-OpenAiModels -BaseUrl "http://127.0.0.1:1234"
        if ($lm -and $lm.data) {
            $detectedBackend = "lmstudio"
            $detectedBaseUrl = "http://127.0.0.1:1234"
            if ($lm.data.Count -gt 0) { $detectedModel = $lm.data[0].id }
        }
    }

    if (-not $detectedBackend) {
        Write-Warning "Не найден запущенный локальный сервер на портах 8080 (llama.cpp), 11434 (Ollama) или 1234 (LM Studio). Создаю шаблон с настройками по умолчанию."
        $detectedBackend = "openai"
        $detectedBaseUrl = "http://127.0.0.1:8080"
    }

    $vram = Get-GpuVramInfo
    $ramGb = Get-SystemRamGB
    $vramWarn = if ($vram -and $vram.TotalMiB -gt 0) { [int]([math]::Round($vram.TotalMiB * 0.90)) } else { 0 }

    $ocDefaultModel = ""
    try {
        $ocModels = opencode models 2>$null
        if ($ocModels) {
            $localLine = $ocModels | Where-Object { $_ -match "^local/" } | Select-Object -First 1
            if ($localLine) { $ocDefaultModel = $localLine.Trim() }
        }
    } catch {}

    $newCfg = [ordered]@{
        locked = $false
        backend = $detectedBackend
        baseUrl = $detectedBaseUrl
        apiModel = $detectedModel
        vramWarnMiB = $vramWarn
        disableHandoffMaxCtx = 32768
        sampling = [ordered]@{
            temperature = 0.6
            top_p = 0.95
            presence_penalty = 0
            max_tokens = 512
        }
        opencode = [ordered]@{
            defaultAgent = "qwen-worker"
            writerAgent = "qwen-writer"
            defaultModel = $ocDefaultModel
            useVariantSuffix = $false
        }
    }

    $cfgDir = Split-Path -Parent $ConfigPath
    if (-not (Test-Path $cfgDir)) { New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null }
    $newCfg | ConvertTo-Json -Depth 6 | Set-Content -Path $ConfigPath -Encoding UTF8

    Write-Host "[qwen-worker] Конфиг сохранён: $ConfigPath"
    Write-Host "[qwen-worker] Детект: backend=$detectedBackend, url=$detectedBaseUrl, model='$detectedModel', n_ctx=$detectedCtx, RAM=${ramGb}GB, vramWarnMiB=$vramWarn"
    exit 0
}

# --- Загрузка существующего конфига ---
if (-not (Test-Path $ConfigPath)) {
    Write-Error "Не найден локальный конфиг '$ConfigPath'. Сначала выполните инициализацию: pwsh -File `"$PSCommandPath`" -Mode init"
    exit 2
}
$cfg = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

if ($Mode -eq "switch") {
    $targetProfile = if ($Profile) { $Profile } elseif ($cfg.defaultProfile) { [string]$cfg.defaultProfile } else { "" }
    if ([string]::IsNullOrWhiteSpace($targetProfile)) {
        throw "Укажите -Profile или задайте defaultProfile в '$ConfigPath'."
    }
    Switch-LocalProfile -Cfg $cfg -TargetProfile $targetProfile
    exit 0
}

# Pre-flight для ping и agent
if (-not (Test-ServerReady -Cfg $cfg)) {
    $hint = if ($cfg.defaultProfile -and $cfg.profiles) {
        " Запустите: pwsh -File `"$PSCommandPath`" -Mode switch -Profile $($cfg.defaultProfile)"
    } else {
        " Проверьте, что сервер '$($cfg.backend)' запущен на $($cfg.baseUrl)."
    }
    Write-Error "Локальный сервер ($($cfg.backend)) не отвечает на $($cfg.baseUrl).$hint"
    exit 2
}

$nCtx = Get-ActiveContextSize -Cfg $cfg
$minPrefCtx = if ($cfg.minPreferredCtx) { [int]$cfg.minPreferredCtx } else { 0 }
if (($Mode -eq "agent") -and ($minPrefCtx -gt 0) -and ($nCtx -gt 0) -and ($nCtx -lt $minPrefCtx) -and (-not $Allow32k) -and $cfg.defaultProfile -and $cfg.profiles) {
    Write-Warning "[qwen-worker] Активный n_ctx=$nCtx (< $minPrefCtx). Переключаю сервер на профиль '$($cfg.defaultProfile)' (передайте -Allow32k, чтобы остаться на текущем контексте без Hand Off)..."
    Switch-LocalProfile -Cfg $cfg -TargetProfile ([string]$cfg.defaultProfile)
    $nCtx = Get-ActiveContextSize -Cfg $cfg
}

$vram = Get-GpuVramInfo
if ($vram) {
    Write-Host "[qwen-worker] backend=$($cfg.backend), n_ctx=$nCtx, VRAM=$($vram.UsedMiB)/$($vram.TotalMiB) MiB"
    $warnLimit = if ($cfg.vramWarnMiB -and [int]$cfg.vramWarnMiB -gt 0) { [int]$cfg.vramWarnMiB } else { [int]([math]::Round($vram.TotalMiB * 0.91)) }
    if ($vram.UsedMiB -gt $warnLimit) {
        Write-Warning "VRAM почти заполнена ($($vram.UsedMiB)/$($vram.TotalMiB) MiB, порог $warnLimit MiB). Возможен своп в Shared GPU Memory — используйте более лёгкий профиль или модель."
    }
} else {
    Write-Host "[qwen-worker] backend=$($cfg.backend), n_ctx=$nCtx"
}

if (-not (Wait-SlotFree -Cfg $cfg -MaxWaitSec $SlotWaitSec)) {
    Write-Error "Слот локального сервера не освободился за $SlotWaitSec сек."
    exit 3
}

if ($Mode -eq "ping") {
    $baseUrl = $cfg.baseUrl.TrimEnd("/")
    $apiModel = [string]$cfg.apiModel
    if ([string]::IsNullOrWhiteSpace($apiModel)) {
        $m = Get-OpenAiModels -BaseUrl $baseUrl
        if ($m -and $m.data -and $m.data.Count -gt 0) { $apiModel = $m.data[0].id }
    }
    $samp = $cfg.sampling
    $bodyObj = @{
        model = $apiModel
        messages = @(
            @{ role = "user"; content = "Ответь одним словом: OK" }
        )
        max_tokens = $(if ($samp -and $samp.max_tokens) { [int]$samp.max_tokens } else { 512 })
        temperature = $(if ($samp -and $null -ne $samp.temperature) { [double]$samp.temperature } else { 0.6 })
        top_p = $(if ($samp -and $null -ne $samp.top_p) { [double]$samp.top_p } else { 0.95 })
        presence_penalty = $(if ($samp -and $null -ne $samp.presence_penalty) { [double]$samp.presence_penalty } else { 0 })
    }
    $body = $bodyObj | ConvertTo-Json -Depth 5

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resp = Invoke-RestMethod -Uri "$baseUrl/v1/chat/completions" `
        -Method Post `
        -ContentType "application/json; charset=utf-8" `
        -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
        -TimeoutSec 60
    $sw.Stop()

    $content = $resp.choices[0].message.content
    $tgInfo = ""
    if ($resp.timings -and $resp.timings.predicted_per_second) {
        $tg = [math]::Round([double]$resp.timings.predicted_per_second, 2)
        $tgInfo = " | tg=${tg} tok/s"
    }
    Write-Host "[qwen-worker] Ping OK за $($sw.ElapsedMilliseconds) ms${tgInfo} | ответ: $content"
    exit 0
}

# Режим agent
if ($PromptFile) {
    if (-not (Test-Path $PromptFile)) {
        throw "PromptFile не найден: $PromptFile"
    }
    $Prompt = Get-Content -Path $PromptFile -Raw -Encoding UTF8
}
if ([string]::IsNullOrWhiteSpace($Prompt)) {
    throw "Укажите -Prompt или -PromptFile для режима agent."
}
if (-not (Test-Path $WorkDir)) {
    throw "Рабочая директория не найдена: $WorkDir"
}

if ([string]::IsNullOrWhiteSpace($Agent)) {
    $Agent = if ($cfg.opencode -and $cfg.opencode.defaultAgent) { [string]$cfg.opencode.defaultAgent } else { "qwen-worker" }
}
if ([string]::IsNullOrWhiteSpace($Model)) {
    $Model = Resolve-OpenCodeModel -Cfg $cfg -NCtx $nCtx -AgentName $Agent
}

$opencodeCmd = (Get-Command opencode.cmd -ErrorAction SilentlyContinue).Source
if (-not $opencodeCmd) {
    $fallbackCmd = Join-Path $env:APPDATA "npm\opencode.cmd"
    if (Test-Path $fallbackCmd) { $opencodeCmd = $fallbackCmd }
}
if (-not $opencodeCmd -or -not (Test-Path $opencodeCmd)) {
    throw "Не найден opencode.cmd (проверен PATH и %APPDATA%\npm\opencode.cmd)."
}

$handoffLimit = if ($cfg.disableHandoffMaxCtx) { [int]$cfg.disableHandoffMaxCtx } else { 32768 }
$disableHandoff = (($nCtx -gt 0) -and ($nCtx -le $handoffLimit)) -or [bool]$NoHandoff
$opencodeConfigOverride = ""
if ($disableHandoff) {
    $opencodeConfigOverride = '{"plugins":[],"compaction":{"auto":false,"background":false}}'
    Write-Host "[qwen-worker] Режим компактного контекста/NoHandoff: отключаю opencode-handoff и auto-compaction через OPENCODE_CONFIG_CONTENT."
}

$modelArg = if ($Model) { @("--model", $Model) } else { @() }
Write-Host "[qwen-worker] Запуск OpenCode (--standalone): agent=$Agent, model=$(if ($Model) { $Model } else { '<default>' }), dir=$WorkDir"
Push-Location $WorkDir
try {
    $job = Start-Job -ScriptBlock {
        param($cmd, $dir, $ag, $mdlArg, $prm, $cfgOverride)
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $OutputEncoding = [System.Text.Encoding]::UTF8
        if (-not [string]::IsNullOrWhiteSpace($cfgOverride)) {
            $env:OPENCODE_CONFIG_CONTENT = $cfgOverride
        } else {
            Remove-Item Env:OPENCODE_CONFIG_CONTENT -ErrorAction SilentlyContinue
        }
        Set-Location $dir
        $runArgs = @("run", "--standalone", "--agent", $ag) + $mdlArg + @("--auto", "--archived", $prm)
        & $cmd @runArgs 2>&1
        return $LASTEXITCODE
    } -ArgumentList $opencodeCmd, $WorkDir, $Agent, $modelArg, $Prompt, $opencodeConfigOverride

    $finished = Wait-Job $job -Timeout $TimeoutSec
    if (-not $finished) {
        Stop-Job $job
        $partial = Receive-Job $job
        Remove-Job $job -Force
        if ($partial) { $partial | ForEach-Object { Write-Host $_ } }
        throw "opencode run превысил таймаут $TimeoutSec сек."
    }

    $output = Receive-Job $job
    Remove-Job $job -Force

    $exitCode = 0
    if ($output -and ($output[-1] -is [int])) {
        $exitCode = [int]$output[-1]
        if ($output.Count -gt 1) {
            $lines = $output[0..($output.Count - 2)]
        } else {
            $lines = @()
        }
    } else {
        $lines = $output
    }

    $lines | ForEach-Object { Write-Host $_ }
    exit $exitCode
} finally {
    Pop-Location
}
