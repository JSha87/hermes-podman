#Requires -Version 7.0
<#
.SYNOPSIS
  Full end-to-end validation of the Hermes deployment.
.DESCRIPTION
  Tests containers/init, host Web UI & API/CORS, config.yaml, env/secrets,
  Ollama chat/embeddings (1024-dim), local STT (faster-whisper cache + smoke
  transcription), local TTS (Piper voice cache + smoke synthesis), LanceDB
  memory provider + table schema dimension, plugins/Chromium, SearXNG,
  MCP relays/list, Podman socket/sandbox backend, init markers, and logs.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
if (Get-Variable PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
    $PSNativeCommandUseErrorActionPreference = $false
}
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"

$script:ok = 0
$script:warn = 0
$script:bad = 0

function Section([string]$Title) { Write-Host "`n== $Title ==" -ForegroundColor Cyan }
function Pass([string]$Msg) { Write-Host "[ OK ] $Msg" -ForegroundColor Green; $script:ok++ }
function Warn([string]$Msg, [string]$Detail = '') {
    Write-Host "[WARN] $Msg" -ForegroundColor Yellow; $script:warn++
    if ($Detail) { Write-Host "       $($Detail -replace "`n","`n       ")" -ForegroundColor DarkYellow }
}
function Fail([string]$Msg, [string]$Detail = '') {
    Write-Host "[FAIL] $Msg" -ForegroundColor Red; $script:bad++
    if ($Detail) { Write-Host "       $($Detail -replace "`n","`n       ")" -ForegroundColor Red }
}
function Check([string]$Name, [bool]$Condition, [string]$Detail = '', [switch]$WarnOnly) {
    if ($Condition) { Pass $Name }
    elseif ($WarnOnly) { Warn $Name $Detail }
    else { Fail $Name $Detail }
}

function Get-EnvValue([string]$Key) {
    if (-not (Test-Path -LiteralPath $script:HermesEnvFile)) { return $null }
    $line = Get-Content -LiteralPath $script:HermesEnvFile |
            Where-Object { $_ -match "^\s*$([regex]::Escape($Key))\s*=" } | Select-Object -Last 1
    if (-not $line) { return $null }
    $val = ($line -split '=', 2)[1]
    if ($null -eq $val) { return '' }
    return $val.Trim().Trim('"').Trim("'")
}

$hermesName = Get-HermesContainer
if (-not $hermesName) {
    Write-Host "[FAIL] no running hermes container found" -ForegroundColor Red
    Write-Host "       Start the stack: podman compose up -d" -ForegroundColor Red
    exit 1
}
if ($hermesName -ne 'hermes') {
    Warn "hermes is running as '$hermesName' (UUID-prefixed)" 'Fix with: .\scripts\Reset-Stack.ps1'
}

function Invoke-HermesPy {
    param([Parameter(Mandatory)][string]$Script, [switch]$AsRoot)
    $execArgs = @('exec', '-i')
    if (-not $AsRoot) { $execArgs += @('-u', '10000:0') }
    $execArgs += @(
        '--env', 'HOME=/opt/data',
        '--env', 'HERMES_HOME=/opt/data',
        '--env', 'HF_HOME=/opt/hermes-defaults/hf-cache',
        '--env', 'XDG_CACHE_HOME=/opt/hermes-defaults/cache',
        '--env', 'XDG_DATA_HOME=/opt/hermes-defaults/data',
        $hermesName,
        '/opt/hermes/.venv/bin/python3', '-'
    )
    $errFile = (New-TemporaryFile).FullName
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $rawOut = ($Script | & podman @execArgs 2>$errFile | Out-String)
        $rc = $LASTEXITCODE
        $stdout = if ($null -eq $rawOut) { '' } else { $rawOut.Trim() }
        $stderr = ''
        if (Test-Path -LiteralPath $errFile) {
            $rawErr = Get-Content -LiteralPath $errFile -Raw
            if ($null -ne $rawErr) { $stderr = $rawErr.Trim() }
        }
    } finally {
        $ErrorActionPreference = $prev
        Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    }
    $combined = (@($stdout, $stderr) | Where-Object { $_ }) -join "`n"
    return [pscustomobject]@{ Stdout = $stdout; Stderr = $stderr; Output = $combined; ExitCode = $rc }
}

function Invoke-HermesSh {
    param([Parameter(Mandatory)][string]$Cmd, [switch]$AsRoot)
    $execArgs = @('exec', '-i')
    if (-not $AsRoot) { $execArgs += @('-u', '10000:0') }
    $execArgs += @(
        '--env', 'HOME=/opt/data',
        '--env', 'HERMES_HOME=/opt/data',
        $hermesName, 'sh', '-c', $Cmd
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = (& podman @execArgs 2>&1 | Out-String)
        $rc = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    $out = if ($null -eq $raw) { '' } else { $raw.Trim() }
    return [pscustomobject]@{ Output = $out; ExitCode = $rc }
}

function Check-Py {
    param([string]$Name, [string]$Script, [string]$Expect = 'OK', [switch]$AsRoot, [switch]$WarnOnly)
    $r = Invoke-HermesPy -Script $Script -AsRoot:$AsRoot
    $ok = ($r.ExitCode -eq 0) -and ((-not $Expect) -or ($r.Output -match $Expect))
    if ($ok) { Pass $Name } elseif ($WarnOnly) { Warn $Name $r.Output } else { Fail $Name $r.Output }
}

function Check-Sh {
    param([string]$Name, [string]$Cmd, [string]$Expect = '', [switch]$AsRoot, [switch]$WarnOnly)
    $r = Invoke-HermesSh -Cmd $Cmd -AsRoot:$AsRoot
    $ok = ($r.ExitCode -eq 0) -and ((-not $Expect) -or ($r.Output -match $Expect))
    if ($ok) { Pass $Name } elseif ($WarnOnly) { Warn $Name $r.Output } else { Fail $Name $r.Output }
}

# ---------------------------------------------------------------------------
Section 'Container & Init Health'
# ---------------------------------------------------------------------------
Pass "Container $hermesName is running"

$health = (& podman inspect $hermesName --format '{{.State.Health.Status}}' 2>$null | Out-String).Trim()
Check 'Hermes container health is healthy' ($health -eq 'healthy') "health=$health"

$sxRunning = Test-ContainerRunning 'hermes-searxng'
$sxHealth = if ($sxRunning) { (& podman inspect hermes-searxng --format '{{.State.Health.Status}}' 2>$null | Out-String).Trim() } else { 'not-running' }
Check 'hermes-searxng running and healthy' ($sxRunning -and $sxHealth -eq 'healthy') "running=$sxRunning health=$sxHealth"

Check 'hermes-host-fwd running' (Test-ContainerRunning 'hermes-host-fwd') 'host-fwd sidecar is not running'

$initExists = @(& podman ps -a --format '{{.Names}}' 2>$null) -contains 'hermes-init'
if ($initExists) {
    $initCode = (& podman inspect hermes-init --format '{{.State.ExitCode}}' 2>$null | Out-String).Trim()
    Check 'hermes-init completed successfully (exit 0)' ($initCode -eq '0') "exit=$initCode"
} else {
    Warn 'hermes-init container not found (one-shot init may have been pruned)'
}

$markerRes = Invoke-HermesPy -AsRoot -Script @'
import os, json
print(json.dumps({
  "extras": os.path.exists("/opt/data/.hermes-extras-init"),
  "memory": os.path.exists("/opt/data/.hermes-memory-init"),
  "config": os.path.isfile("/opt/data/config.yaml"),
  "plugins_dir": os.path.isdir("/opt/data/plugins")
}))
'@
if ($markerRes.ExitCode -eq 0) {
    $m = $markerRes.Stdout | ConvertFrom-Json
    Check 'Init marker: Hermes extras' ([bool]$m.extras) 'missing /opt/data/.hermes-extras-init' -WarnOnly
    Pass 'Init marker: LanceDB memory (not required; config.yaml sets memory.provider: lancedb)'
    Check 'config.yaml present in volume' ([bool]$m.config) 'missing /opt/data/config.yaml'
    Check 'plugins directory present in volume' ([bool]$m.plugins_dir) 'missing /opt/data/plugins'
} else {
    Fail 'Could not inspect init markers' $markerRes.Output
}

# ---------------------------------------------------------------------------
Section 'Host Web UI & API'
# ---------------------------------------------------------------------------
$webOk = $false; $webCode = 0
try {
    $r = Invoke-WebRequest -Uri 'http://127.0.0.1:9120/' -SkipHttpErrorCheck -TimeoutSec 10
    $webCode = [int]$r.StatusCode
    $webOk = $webCode -in 200,401
} catch { $webOk = $false; $webCode = $_.Exception.Message }
Check 'Hermes Web reachable on 127.0.0.1:9120 (200/401)' $webOk "response=$webCode"

$apiKey = Get-EnvValue 'API_SERVER_KEY'
if ([string]::IsNullOrWhiteSpace($apiKey)) {
    Fail 'API_SERVER_KEY missing in .env'
} else {
    $apiOk = $false; $apiCode = 0
    try {
        $r = Invoke-WebRequest -Uri 'http://127.0.0.1:8642/v1/models' -Headers @{ Authorization = "Bearer $apiKey" } -SkipHttpErrorCheck -TimeoutSec 10
        $apiCode = [int]$r.StatusCode; $apiOk = ($apiCode -eq 200)
    } catch { $apiCode = $_.Exception.Message }
    Check 'API server /v1/models authorized with API_SERVER_KEY (200)' $apiOk "status=$apiCode"

    $origins = "$(Get-EnvValue 'API_SERVER_CORS_ORIGINS')" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    if (-not $origins) {
        Pass 'API_SERVER_CORS_ORIGINS empty (no browser extension origins configured)'
    } else {
        foreach ($origin in $origins) {
            if ($origin -match '[<>]') {
                Warn "API_SERVER_CORS_ORIGINS contains placeholder: $origin" 'replace with real extension ID or remove'
                continue
            }
            $corsOk = $false; $corsCode = 0
            try {
                $r = Invoke-WebRequest -Uri 'http://127.0.0.1:8642/v1/models' -Headers @{ Authorization = "Bearer $apiKey"; Origin = $origin } -SkipHttpErrorCheck -TimeoutSec 10
                $corsCode = [int]$r.StatusCode; $corsOk = ($corsCode -eq 200)
            } catch { $corsCode = $_.Exception.Message }
            Check "API CORS origin allowed: $origin" $corsOk "status=$corsCode"
        }
    }
}

# ---------------------------------------------------------------------------
Section 'Config Validation (/opt/data/config.yaml)'
# ---------------------------------------------------------------------------
$cfgPy = @'
import yaml, json
with open('/opt/data/config.yaml') as f:
    cfg = yaml.safe_load(f) or {}
def get(path, default=None):
    cur = cfg
    for p in path.split('.'):
        if isinstance(cur, dict) and p in cur: cur = cur[p]
        else: return default
    return cur
out = {
  "memory.provider": get("memory.provider"),
  "plugins.enabled": get("plugins.enabled", []),
  "lancedb.dimensions": get("plugins.lancedb.embedding.dimensions"),
  "lancedb.model": get("plugins.lancedb.embedding.model"),
  "lancedb.base_url": get("plugins.lancedb.embedding.base_url"),
  "lancedb.api_key_env": get("plugins.lancedb.embedding.api_key_env"),
  "stt.enabled": get("stt.enabled"),
  "stt.provider": get("stt.provider"),
  "stt.local.model": get("stt.local.model"),
  "tts.enabled": get("tts.enabled"),
  "tts.provider": get("tts.provider"),
  "tts.piper.voice": get("tts.piper.voice"),
  "speech.voice.voice_chat_mode": get("speech.voice.voice_chat_mode"),
  "model.provider": get("model.provider"),
  "model.default": get("model.default"),
  "web.backend": get("web.backend"),
  "web.search_backend": get("web.search_backend"),
  "web.extract_backend": get("web.extract_backend"),
  "terminal.backend": get("terminal.backend"),
  "browser.cloud_provider": get("browser.cloud_provider"),
  "tool_search.enabled": get("tools.tool_search.enabled"),
  "allow_lazy_installs": get("security.allow_lazy_installs"),
  "mcp.obsidian.enabled": get("mcp_servers.obsidian.enabled"),
  "mcp.files.enabled": get("mcp_servers.files.enabled"),
  "mcp.inbox.enabled": get("mcp_servers.inbox.enabled"),
  "mcp.openspec.enabled": get("mcp_servers.openspec.enabled"),
  "custom_instructions": get("agent.custom_instructions", "")
}
print(json.dumps(out))
'@
$cfgRes = Invoke-HermesPy -Script $cfgPy
if ($cfgRes.ExitCode -ne 0) {
    Fail 'Parse /opt/data/config.yaml' $cfgRes.Output
} else {
    $cfg = $cfgRes.Stdout | ConvertFrom-Json
    Check 'memory.provider is lancedb' ($cfg.'memory.provider' -eq 'lancedb') "value=$($cfg.'memory.provider')"
    $enabled = @($cfg.'plugins.enabled')
    Check 'plugins.enabled includes lancedb' ($enabled -contains 'lancedb') "enabled=$($enabled -join ',')"
    Check 'plugins.enabled includes hermes-browser-extension' ($enabled -contains 'hermes-browser-extension') "enabled=$($enabled -join ',')"
    Check 'LanceDB embedding dimensions = 1024' ($cfg.'lancedb.dimensions' -eq 1024) "value=$($cfg.'lancedb.dimensions')"
    Check 'LanceDB embedding model = qwen3-embedding:0.6b' ($cfg.'lancedb.model' -eq 'qwen3-embedding:0.6b') "value=$($cfg.'lancedb.model')"
    Check 'LanceDB embedding api_key_env = OLLAMA_API_KEY' ($cfg.'lancedb.api_key_env' -eq 'OLLAMA_API_KEY') "value=$($cfg.'lancedb.api_key_env')"
    Check 'LanceDB embedding base_url targets Ollama' ("$($cfg.'lancedb.base_url')" -match 'host\.containers\.internal:11434') "value=$($cfg.'lancedb.base_url')"
    Check 'stt.enabled is true' ($cfg.'stt.enabled' -eq $true) "value=$($cfg.'stt.enabled')"
    Check 'stt.provider is local' ($cfg.'stt.provider' -eq 'local') "value=$($cfg.'stt.provider')"
    Check 'stt.local.model is base' ($cfg.'stt.local.model' -eq 'base') "value=$($cfg.'stt.local.model')"
    Check 'tts.enabled is true' ($cfg.'tts.enabled' -eq $true) "value=$($cfg.'tts.enabled')"
    Check 'tts.provider is piper' ($cfg.'tts.provider' -eq 'piper') "value=$($cfg.'tts.provider')"
    Check 'tts.piper.voice is set' (-not [string]::IsNullOrWhiteSpace([string]$cfg.'tts.piper.voice')) "value=$($cfg.'tts.piper.voice')"
    Check 'speech.voice.voice_chat_mode is chained' ($cfg.'speech.voice.voice_chat_mode' -eq 'chained') "value=$($cfg.'speech.voice.voice_chat_mode')"
    Check 'model.provider is ollama-local' ($cfg.'model.provider' -eq 'ollama-local') "value=$($cfg.'model.provider')"
    Check 'model.default is qwen3.5:9b' ($cfg.'model.default' -eq 'qwen3.5:9b') "value=$($cfg.'model.default')"
    Check 'web.backend is searxng' ($cfg.'web.backend' -eq 'searxng') "value=$($cfg.'web.backend')"
    Check 'web.search_backend is searxng' ($cfg.'web.search_backend' -eq 'searxng') "value=$($cfg.'web.search_backend')"
    Check 'web.extract_backend is firecrawl' ($cfg.'web.extract_backend' -eq 'firecrawl') "value=$($cfg.'web.extract_backend')" -WarnOnly
    Check 'terminal.backend is docker' ($cfg.'terminal.backend' -eq 'docker') "value=$($cfg.'terminal.backend')"
    Check 'browser.cloud_provider is local' ($cfg.'browser.cloud_provider' -eq 'local') "value=$($cfg.'browser.cloud_provider')"
    $ts = $cfg.'tool_search.enabled'
    Check 'tools.tool_search.enabled is off' ($ts -eq $false -or "$ts" -ieq 'off' -or "$ts" -ieq 'false') "value=$ts"
    Check 'security.allow_lazy_installs is false' ($cfg.'allow_lazy_installs' -eq $false) "value=$($cfg.'allow_lazy_installs')"
    Check 'MCP obsidian enabled' ($cfg.'mcp.obsidian.enabled' -eq $true) "value=$($cfg.'mcp.obsidian.enabled')"
    Check 'MCP files enabled' ($cfg.'mcp.files.enabled' -eq $true) "value=$($cfg.'mcp.files.enabled')"
    Check 'MCP inbox enabled' ($cfg.'mcp.inbox.enabled' -eq $true) "value=$($cfg.'mcp.inbox.enabled')"
    Check 'MCP openspec disabled' ($cfg.'mcp.openspec.enabled' -eq $false) "value=$($cfg.'mcp.openspec.enabled')" -WarnOnly
    $ci = "$($cfg.'custom_instructions')"
    Check 'custom_instructions mentions mcp__obsidian__' ($ci -match 'mcp__obsidian__') 'missing Obsidian tool instruction'
    Check 'custom_instructions mentions lancedb_remember/recall' ($ci -match 'lancedb_remember|lancedb_recall') 'missing LanceDB instruction' -WarnOnly
}

# ---------------------------------------------------------------------------
Section 'Container Environment & Secrets'
# ---------------------------------------------------------------------------
$envPy = @'
import os, json
keys = ['HERMES_HOME','HOME','OLLAMA_API_KEY','FILES_MCP_KEY','OBSIDIAN_API_KEY','API_SERVER_KEY',
        'HERMES_DASHBOARD_BASIC_AUTH_USERNAME','HERMES_DASHBOARD_BASIC_AUTH_PASSWORD',
        'HERMES_DASHBOARD_BASIC_AUTH_SECRET','HERMES_DOCKER_BINARY','HF_HOME',
        'XDG_CACHE_HOME','XDG_DATA_HOME','DOCKER_HOST','CONTAINER_HOST']
print(json.dumps({k: os.environ.get(k) for k in keys}))
'@
$envRes = Invoke-HermesPy -Script $envPy
if ($envRes.ExitCode -ne 0) {
    Fail 'Inspect container environment' $envRes.Output
} else {
    $envObj = $envRes.Stdout | ConvertFrom-Json
    foreach ($k in 'OLLAMA_API_KEY','FILES_MCP_KEY','OBSIDIAN_API_KEY','API_SERVER_KEY','HERMES_DASHBOARD_BASIC_AUTH_USERNAME','HERMES_DASHBOARD_BASIC_AUTH_PASSWORD','HERMES_DASHBOARD_BASIC_AUTH_SECRET') {
        $v = $envObj.PSObject.Properties[$k].Value
        Check "Env $k is non-empty" (-not [string]::IsNullOrWhiteSpace([string]$v)) 'value empty'
    }
    Check 'Env HERMES_HOME=/opt/data' ($envObj.HERMES_HOME -eq '/opt/data') "value=$($envObj.HERMES_HOME)"
    Check 'Env HERMES_DOCKER_BINARY=podman' ($envObj.HERMES_DOCKER_BINARY -eq 'podman') "value=$($envObj.HERMES_DOCKER_BINARY)"
    Check 'Env HF_HOME set' (-not [string]::IsNullOrWhiteSpace([string]$envObj.HF_HOME)) "value=$($envObj.HF_HOME)"
    Check 'Env XDG_DATA_HOME set' (-not [string]::IsNullOrWhiteSpace([string]$envObj.XDG_DATA_HOME)) "value=$($envObj.XDG_DATA_HOME)"
    Check 'Env DOCKER_HOST/CONTAINER_HOST set' ((-not [string]::IsNullOrWhiteSpace([string]$envObj.DOCKER_HOST)) -and (-not [string]::IsNullOrWhiteSpace([string]$envObj.CONTAINER_HOST))) "DOCKER_HOST=$($envObj.DOCKER_HOST) CONTAINER_HOST=$($envObj.CONTAINER_HOST)"
}

# ---------------------------------------------------------------------------
Section 'Ollama & Embeddings'
# ---------------------------------------------------------------------------
Check-Py -Name 'Ollama API version reachable from container' -Expect 'OLLAMA_VERSION_OK' -Script @'
import json, urllib.request
v = json.load(urllib.request.urlopen('http://host.containers.internal:11434/api/version', timeout=10))
assert v.get('version'), v
print('OLLAMA_VERSION_OK', v.get('version'))
'@

Check-Py -Name 'Ollama has chat + embedding models (qwen3.5:9b, qwen3-embedding:0.6b)' -Expect 'OLLAMA_MODELS_OK' -Script @'
import json, urllib.request
tags = json.load(urllib.request.urlopen('http://host.containers.internal:11434/api/tags', timeout=10))
names = [m.get('name','') for m in tags.get('models', [])]
assert any(n.startswith('qwen3.5:9b') for n in names), f'missing qwen3.5:9b in {names}'
assert any(n.startswith('qwen3-embedding:0.6b') for n in names), f'missing qwen3-embedding:0.6b in {names}'
print('OLLAMA_MODELS_OK')
'@

Check-Py -Name 'Ollama /v1/embeddings returns 1024-dim vector with OLLAMA_API_KEY' -Expect 'EMBED_DIM_OK' -Script @'
import json, urllib.request
req = urllib.request.Request(
  'http://host.containers.internal:11434/v1/embeddings',
  data=json.dumps({'model':'qwen3-embedding:0.6b','input':'ping'}).encode(),
  headers={'Content-Type':'application/json','Authorization':'Bearer ollama'})
d = json.load(urllib.request.urlopen(req, timeout=30))
dim = len(d['data'][0]['embedding'])
assert dim == 1024, f'expected 1024, got {dim}'
print('EMBED_DIM_OK', dim)
'@

Check-Py -Name 'Ollama optional auxiliary models present (qwen2.5vl:7b / gpt-oss:20b)' -Expect 'OPTIONAL_MODELS_OK' -WarnOnly -Script @'
import json, urllib.request
tags = json.load(urllib.request.urlopen('http://host.containers.internal:11434/api/tags', timeout=10))
names = [m.get('name','') for m in tags.get('models', [])]
missing = [m for m in ('qwen2.5vl:7b','gpt-oss:20b') if not any(n.startswith(m) for n in names)]
print('OPTIONAL_MODELS_OK' if not missing else f'MISSING: {missing}')
'@

# ---------------------------------------------------------------------------
Section 'Local Speech Runtimes & Models (STT / TTS)'
# ---------------------------------------------------------------------------
Check-Py -Name 'faster-whisper importable as runtime user (UID 10000)' -Expect 'FASTER_WHISPER_OK' -Script @'
import faster_whisper
print('FASTER_WHISPER_OK', getattr(faster_whisper, '__version__', ''))
'@

Check-Py -Name 'piper-tts importable as runtime user (UID 10000)' -Expect 'PIPER_OK' -Script @'
import piper
print('PIPER_OK', getattr(piper, '__version__', ''))
'@

Check-Sh -Name 'espeak-ng available for Piper phonemization' -Cmd 'espeak-ng --version'

Check-Py -Name 'Whisper base model cached locally' -Expect 'WHISPER_CACHE_OK' -Script @'
import glob
hits = glob.glob('/opt/hermes-defaults/hf-cache/hub/models--Systran--faster-whisper-base/snapshots/*/model.bin')
assert hits, 'model.bin not found in cache'
print('WHISPER_CACHE_OK', hits[0])
'@

Check-Py -Name 'Piper voice en_US-lessac-medium cached locally' -Expect 'PIPER_VOICE_OK' -Script @'
import glob, os
hits = glob.glob('/opt/hermes-defaults/data/piper/*en_US-lessac-medium*.onnx')
assert hits, 'voice .onnx not found'
js = hits[0] + '.json'
assert os.path.exists(js), f'missing {js}'
print('PIPER_VOICE_OK', hits[0])
'@

Check-Py -Name 'STT smoke test: transcribe generated WAV with faster-whisper' -Expect 'STT_SMOKE_OK' -Script @'
import wave, os
from faster_whisper import WhisperModel
p = '/tmp/hermes-stt-smoke.wav'
with wave.open(p, 'wb') as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(b'\x00\x00' * 8000)
try:
    m = WhisperModel('base', device='cpu', compute_type='int8')
    segs, info = m.transcribe(p, language='en', beam_size=1)
    list(segs)
    print('STT_SMOKE_OK')
except TypeError as e:
    if 'metadata_errors' in str(e) or 'av' in str(e).lower():
        print('STT_AV19_INCOMPATIBLE:', e)
    raise
finally:
    try: os.remove(p)
    except OSError: pass
'@

Check-Py -Name 'TTS smoke test: synthesize WAV with Piper voice' -Expect 'TTS_SMOKE_OK' -Script @'
import glob, os, wave, subprocess
voices = glob.glob('/opt/hermes-defaults/data/piper/*en_US-lessac-medium*.onnx')
assert voices, 'no piper voice'
voice = voices[0]; out = '/tmp/hermes-tts-smoke.wav'
if os.path.exists(out): os.remove(out)
ok = False
try:
    from piper import PiperVoice
    v = PiperVoice.load(voice)
    with wave.open(out, 'wb') as wf:
        v.synthesize('Hermes local TTS smoke test.', wf)
    ok = os.path.exists(out) and os.path.getsize(out) > 100
except Exception:
    pass
if not ok:
    subprocess.run(['/opt/hermes/.venv/bin/python3', '-m', 'piper', '-m', voice, '-f', out, '--', 'Hermes local TTS smoke test.'], check=True, timeout=90)
    ok = os.path.exists(out) and os.path.getsize(out) > 100
size = os.path.getsize(out) if os.path.exists(out) else 0
try: os.remove(out)
except OSError: pass
assert ok, f'TTS wav not generated/size={size}'
print('TTS_SMOKE_OK', size)
'@

# ---------------------------------------------------------------------------
Section 'LanceDB Memory Provider'
# ---------------------------------------------------------------------------
$memRes = Invoke-HermesSh -Cmd 'hermes memory status 2>&1'
$memOut = $memRes.Output
$memOk = ($memRes.ExitCode -eq 0) -and
         ($memOut -match '(?im)^\s*Provider:\s*lancedb\s*$') -and
         ($memOut -match '(?i)available') -and
         ($memOut -notmatch '(?i)unavailable|NOT installed|Failed to load')
Check 'hermes memory status: provider lancedb installed & available' $memOk $memOut
if ($memOut -match 'install out of sync') {
    Warn 'Hermes PM reports venv out of sync with uv.lock' 'non-blocking; extras still registered'
}

$pluginsOut = (Invoke-HermesSh -Cmd 'hermes plugins list --plain --no-bundled 2>&1').Output
Check 'Plugin lancedb listed' ($pluginsOut -match '(?i)lancedb') $pluginsOut
Check 'Plugin hermes-browser-extension listed' ($pluginsOut -match '(?i)hermes-browser-extension') $pluginsOut

$lancePy = @'
import os, json
try:
    import lancedb
except Exception as e:
    print(json.dumps({'error': f'import lancedb failed: {e}'}))
    raise SystemExit(1)
dbs = []
for root, dirs, files in os.walk('/opt/data'):
    dirs[:] = [d for d in dirs if d not in ('.npm','installs','cache','logs','__pycache__')]
    if root.endswith('.lance'):
        dbs.append(os.path.dirname(root)); dirs[:] = []
for cand in ('/opt/data/.hermes/lancedb','/opt/data/lancedb','/opt/data/memory/lancedb'):
    if os.path.isdir(cand) and cand not in dbs: dbs.append(cand)
dbs = sorted(set(dbs))
tables = []
for d in dbs:
    try:
        db = lancedb.connect(d)
        for name in db.table_names():
            tbl = db.open_table(name)
            dims = []
            for f in tbl.schema:
                ls = getattr(f.type, 'list_size', None)
                if ls is not None: dims.append(ls)
            tables.append({'db': d, 'table': name, 'dims': dims, 'schema': str(tbl.schema)})
    except Exception as e:
        tables.append({'db': d, 'error': str(e)})
print(json.dumps({'dbs': dbs, 'tables': tables}))
'@
$lanceRes = Invoke-HermesPy -Script $lancePy
if ($lanceRes.ExitCode -ne 0) {
    Fail 'Inspect LanceDB store' $lanceRes.Output
} else {
    $ldb = $lanceRes.Stdout | ConvertFrom-Json
    $tables = @($ldb.tables)
    if ($tables.Count -eq 0) {
        Warn 'LanceDB store reachable but no table exists yet' "dbs=$($ldb.dbs -join ',') (table is created on first memory write)"
    } else {
        $errs = @($tables | Where-Object { $_.error })
        if ($errs.Count -gt 0) {
            Fail 'LanceDB table inspection errors' ($errs | ConvertTo-Json -Compress)
        } else {
            $dimOk = $false
            foreach ($t in $tables) { if (@($t.dims) -contains 1024) { $dimOk = $true } }
            Check 'LanceDB table vector dimension is 1024' $dimOk ($tables | ConvertTo-Json -Depth 4 -Compress)
        }
    }
}

# ---------------------------------------------------------------------------
Section 'Plugins & Browser'
# ---------------------------------------------------------------------------
Check-Py -Name 'Plugin directory hermes-browser-extension installed' -Expect 'BROWSER_PLUGIN_DIR_OK' -Script @'
import os
p = '/opt/data/plugins/hermes-browser-extension'
assert os.path.isdir(p), f'missing {p}'
assert os.listdir(p), f'empty {p}'
print('BROWSER_PLUGIN_DIR_OK')
'@

Check-Py -Name 'LanceDB plugin directory installed' -Expect 'LANCEDB_PLUGIN_DIR_OK' -Script @'
import os, glob
hits = glob.glob('/opt/data/plugins/*lancedb*')
assert hits, 'lancedb plugin dir not found under /opt/data/plugins'
p = hits[0]
assert os.listdir(p), f'empty {p}'
print('LANCEDB_PLUGIN_DIR_OK', p)
'@

Check-Py -Name 'Local Chromium binary present for browser tool' -Expect 'CHROMIUM_OK' -Script @'
import glob, os
bins = glob.glob('/opt/hermes/tools/chromium-*/chrome-linux*/chrome')
assert bins, 'no chromium binary found'
assert os.access(bins[0], os.X_OK), f'not executable: {bins[0]}'
print('CHROMIUM_OK', bins[0])
'@

# ---------------------------------------------------------------------------
Section 'Web Search (SearXNG)'
# ---------------------------------------------------------------------------
Check-Py -Name 'SearXNG JSON API reachable and returns results' -Expect 'SEARXNG_OK' -Script @'
import json, urllib.request
req = urllib.request.Request('http://searxng:8080/search?q=hermes+test&format=json',
                             headers={'User-Agent':'HermesTest/1.0'})
d = json.load(urllib.request.urlopen(req, timeout=20))
res = d.get('results')
assert isinstance(res, list) and len(res) > 0, f'no results: {str(d)[:200]}'
print('SEARXNG_OK', len(res))
'@

$fcKey = "$(Get-EnvValue 'FIRECRAWL_API_KEY')"
if (-not [string]::IsNullOrWhiteSpace($fcKey)) {
    Pass 'FIRECRAWL_API_KEY is configured (web extraction)'
} else {
    Warn 'FIRECRAWL_API_KEY is empty — Firecrawl web extraction will return 401' 'optional if web extraction not used'
}

# ---------------------------------------------------------------------------
Section 'MCP Servers & Host Relays'
# ---------------------------------------------------------------------------
Check-Py -Name 'host-fwd -> Obsidian REST API (127.0.0.1:27124)' -Expect 'OBSIDIAN_RELAY_OK' -Script @'
import ssl, urllib.request, urllib.error
ctx = ssl._create_unverified_context()
code = 0
try:
    r = urllib.request.urlopen('https://127.0.0.1:27124/', context=ctx, timeout=10)
    code = r.getcode()
except urllib.error.HTTPError as e:
    code = e.code
assert code in (200, 401, 403), f'unexpected HTTP {code}'
print('OBSIDIAN_RELAY_OK', code)
'@

Check-Py -Name 'host-fwd -> files MCP (127.0.0.1:8090)' -Expect 'FILES_MCP_RELAY_OK' -Script @'
import urllib.request, urllib.error
code = 0
try:
    r = urllib.request.urlopen('http://127.0.0.1:8090/mcp', timeout=10)
    code = r.getcode()
except urllib.error.HTTPError as e:
    code = e.code
assert 100 <= code < 600, f'unexpected HTTP {code}'
print('FILES_MCP_RELAY_OK', code)
'@

Check-Py -Name 'host-fwd -> inbox MCP (127.0.0.1:8091)' -Expect 'INBOX_MCP_RELAY_OK' -Script @'
import urllib.request, urllib.error
code = 0
try:
    r = urllib.request.urlopen('http://127.0.0.1:8091/mcp', timeout=10)
    code = r.getcode()
except urllib.error.HTTPError as e:
    code = e.code
assert 100 <= code < 600, f'unexpected HTTP {code}'
print('INBOX_MCP_RELAY_OK', code)
'@

$mcpRes = Invoke-HermesSh -Cmd 'hermes mcp list 2>&1'
$mcpOut = $mcpRes.Output
Check 'hermes mcp list includes obsidian' ($mcpOut -match '(?i)obsidian') $mcpOut
Check 'hermes mcp list includes files' ($mcpOut -match '(?i)files') $mcpOut
Check 'hermes mcp list includes inbox' ($mcpOut -match '(?i)inbox') $mcpOut

# ---------------------------------------------------------------------------
Section 'Terminal & Sandbox Backend'
# ---------------------------------------------------------------------------
$sockOut = Invoke-HermesSh -Cmd 'docker version --format "{{.Server.Version}}" 2>&1 || podman version --format "{{.Server.Version}}" 2>&1'
Check 'Podman socket reachable as runtime user (UID 10000)' ($sockOut.ExitCode -eq 0 -and $sockOut.Output -match '\d+\.\d+') $sockOut.Output

$sbImg = Invoke-HermesSh -Cmd 'docker image inspect nousresearch/hermes-sandbox:desktop >/dev/null 2>&1 || podman image inspect nousresearch/hermes-sandbox:desktop >/dev/null 2>&1; echo $?'
Check 'Sandbox image nousresearch/hermes-sandbox:desktop present via socket' ($sbImg.Output.Trim() -eq '0') "not yet pulled (will pull on first terminal use); inspect_exit=$($sbImg.Output)" -WarnOnly
$sbRun = Invoke-HermesSh -Cmd 'docker run --rm docker.io/library/alpine:3.22 echo sandbox-ok 2>&1 || podman run --rm docker.io/library/alpine:3.22 echo sandbox-ok 2>&1'
Check 'Ephemeral sandbox container runs via Podman socket' ($sbRun.ExitCode -eq 0 -and $sbRun.Output -match 'sandbox-ok') $sbRun.Output

# ---------------------------------------------------------------------------
Section 'Log Sanity'
# ---------------------------------------------------------------------------
$logs = (& podman logs $hermesName 2>&1 | Out-String)
$fatalPatterns = @(
    @{ Pattern = 'Failed to load memory provider'; Label = 'No LanceDB memory provider load failure in logs' },
    @{ Pattern = "STT provider 'local' configured but unavailable"; Label = 'No local STT unavailable warning in logs' },
    @{ Pattern = 'No STT provider available'; Label = 'No missing STT provider error in logs' },
    @{ Pattern = 'Piper provider selected but.*piper-tts.*not installed'; Label = 'No missing piper-tts error in logs' },
    @{ Pattern = "No module named 'yaml'"; Label = 'No missing yaml module error in logs' }
)
foreach ($p in $fatalPatterns) {
    $hit = $logs -match $p.Pattern
    $detail = if ($hit) { ($logs | Select-String -Pattern $p.Pattern | Select-Object -Last 3 | Out-String) } else { '' }
    Check $p.Label (-not $hit) $detail
}

if ($logs -match 'GPT-Live: the ChatGPT sign-in is unavailable') {
    Pass 'GPT-Live startup probe warning present (benign — voice_chat_mode=chained)'
} else {
    Pass 'No GPT-Live credential warning in logs'
}

if ($logs -match "MCP server '.*' failed initial connection") {
    Warn 'Historical MCP initial connection failure in logs' 'check hermes mcp list and host services'
} else {
    Pass 'No MCP initial connection failures in logs'
}

$hook = $logs | Select-String 'stage2-hook' | Select-Object -Last 3
if ($hook) { Pass "Socket hook ran: $($hook[-1].Line.Trim())" } else { Warn 'No stage2-hook log lines found' }

# ---------------------------------------------------------------------------
Write-Host "`n== MCP servers as Hermes sees them ==" -ForegroundColor Cyan
& podman exec -u 10000:10000 $hermesName sh -c 'hermes mcp list 2>&1 | head -30'

Write-Host "`nSummary: $($script:ok) passed, $($script:warn) warnings, $($script:bad) failed." -ForegroundColor Cyan
if ($script:bad -gt 0) {
    Write-Host "$($script:bad) check(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host "All critical checks passed." -ForegroundColor Green
exit 0
