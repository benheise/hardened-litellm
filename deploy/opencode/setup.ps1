<#
.SYNOPSIS
Point OpenCode (Desktop or terminal, version 1 or 2) on this Windows computer
at the LiteLLM stack on the Pi. macOS and Linux: setup.sh.

.DESCRIPTION
  powershell -ExecutionPolicy Bypass -File deploy\opencode\setup.ps1 [-Url URL] [-KeepProviders]

Asks for a key that "install.sh --opencode" made on the Pi, checks it, and
writes two files in .config\opencode in your user folder: litellm-key, and the
Pi's models in opencode.json. An opencode.json that is there is saved first,
and its other settings are kept. Run it again after a change on the Pi.

The key decides what OpenCode can use. With LITELLM_KEY that is every model.
With LITELLM_KEY_PRIVATE it is the private ones only, and LiteLLM refuses the
rest, whatever OpenCode does. Run this again with the other key to switch.

.PARAMETER Url
Where this computer reaches LiteLLM, such as http://192.168.1.2:4000;
install.sh on the Pi shows it. Default http://127.0.0.1:4000, the near end of an
SSH tunnel (README, "OpenCode").

.PARAMETER KeepProviders
Leave OpenCode's other providers on. By default only the Pi's are, so that code
can't go to another one by mistake.
#>
param([string]$Url = 'http://127.0.0.1:4000', [switch]$KeepProviders)
$ErrorActionPreference = 'Stop'
function Stop-Setup($text) { [Console]::Error.WriteLine("STOPPED: $text"); exit 1 }
function Set-Field($object, $name, $value) { $object | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
function Get-Names($object) { @($object.PSObject.Properties | ForEach-Object { $_.Name }) }
# Without a byte order mark, which Windows PowerShell would add.
function Write-Text($path, $text) { [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false)) }

$Url = $Url.TrimEnd('/') -replace '/v1$', ''
if ($Url -notmatch '^https?://') { Stop-Setup '-Url takes an http or https address.' }
if ($Url -notmatch '^(https://|http://(127\.0\.0\.1|localhost)(:|$))') {
    Write-Host "Note: $Url is plain HTTP, so your code and the key cross the network unencrypted."
}
$template = Join-Path $PSScriptRoot 'opencode.json'
if (-not (Test-Path $template)) { Stop-Setup "$template is missing. Run this script from the complete folder." }
# Where OpenCode looks: its home folder is USERPROFILE.
$userFolder = $HOME
if ($env:USERPROFILE) { $userFolder = $env:USERPROFILE }
$dir = Join-Path (Join-Path $userFolder '.config') 'opencode'
$keyFile = Join-Path $dir 'litellm-key'
$file = Join-Path $dir 'opencode.json'
if (Test-Path (Join-Path $dir 'opencode.jsonc')) {
    if (Test-Path $file) { Stop-Setup "there is both an opencode.json and an opencode.jsonc in $dir. OpenCode 2 reads only one of them; join them and run this again." }
    $file = Join-Path $dir 'opencode.jsonc'
}

$have = ''
if (Test-Path $keyFile) { $have = ' (Enter keeps the one you have)' }
if ([Console]::IsInputRedirected) { $key = [Console]::In.ReadLine() }
else {
    $typed = Read-Host -AsSecureString "Key for OpenCode, from the Pi, not shown$have"
    $key = (New-Object Net.NetworkCredential '', $typed).Password
}
$key = "$key" -replace '\s', ''
if (-not $key -and (Test-Path $keyFile)) { $key = [IO.File]::ReadAllText($keyFile).Trim() }
if (-not $key) { Stop-Setup 'no key given; nothing was changed. On the Pi: sudo cat /opt/stacks/litellm/secrets/opencode/LITELLM_KEY' }

try { $answer = Invoke-RestMethod -Uri "$Url/v1/models" -Headers @{ Authorization = "Bearer $key" } -TimeoutSec 20 }
catch {
    $status = 0
    if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
    if ($status -eq 401 -or $status -eq 403) { Stop-Setup 'LiteLLM does not accept this key. Nothing was changed.' }
    if ($status) { Stop-Setup "$Url answered with status $status, not as LiteLLM does. Nothing was changed." }
    Stop-Setup "cannot reach LiteLLM at $Url. Nothing was changed. On your network, give the Pi's address: setup.ps1 -Url http://192.168.1.2:4000. With an SSH tunnel, open it first: ssh -N -L 4000:127.0.0.1:4000 you@your-pi"
}
$ids = @($answer.data | ForEach-Object { $_.id })

# The template, without the models that this key may not use.
$new = [IO.File]::ReadAllText($template) | ConvertFrom-Json
$all = @(Get-Names $new.provider)
foreach ($p in $all) {
    $provider = $new.provider.$p
    $provider.options.baseURL = $provider.options.baseURL -replace '^BASE_URL', $Url
    foreach ($m in (Get-Names $provider.models)) { if ($ids -notcontains $m) { $provider.models.PSObject.Properties.Remove($m) } }
    if ((Get-Names $provider.models).Count -eq 0) { $new.provider.PSObject.Properties.Remove($p) }
}
$on = @(Get-Names $new.provider)
if ($on.Count -eq 0) { Stop-Setup 'this key gives no model that this script knows. On the Pi, run: sudo bash deploy/pi-updater/install.sh --opencode' }
$model = $new.model
if ($on -notcontains 'pi-everyday') { $model = $on[0] + '/' + @(Get-Names $new.provider.($on[0]).models)[0] }

$result = New-Object PSObject
if ((Test-Path $file) -and (Get-Item $file).Length -gt 0) {
    $result = $null
    try { $result = [IO.File]::ReadAllText($file) | ConvertFrom-Json } catch { $result = $null }
    if ($result -isnot [Management.Automation.PSCustomObject]) { Stop-Setup "$file has comments or an error, so this script can't change it safely. Nothing was changed. Remove the comments, or move the file away, and run this again." }
    if ($result.PSObject.Properties['providers']) { Stop-Setup "$file uses OpenCode 2's own format (`"providers`"), which can't be mixed with the one written here. Move the file away and run this again, or add the Pi by hand from $template." }
}
Set-Field $result '$schema' $new.'$schema'
Set-Field $result 'share' $new.share
if (-not $result.PSObject.Properties['provider']) { Set-Field $result 'provider' (New-Object PSObject) }
foreach ($p in $all) { $result.provider.PSObject.Properties.Remove($p) }
foreach ($p in $on) { Set-Field $result.provider $p $new.provider.$p }
# A small model of another provider would get the start of each chat, for its title.
$result.PSObject.Properties.Remove('small_model')
$isPi = '^pi-(everyday|private|anthropic|openai)'
if ($KeepProviders) {
    if (-not $result.PSObject.Properties['model'] -or $result.model -match $isPi) { Set-Field $result 'model' $model }
    $others = @($result.enabled_providers | Where-Object { $_ -and $_ -notmatch $isPi })
    if ($others.Count -eq 0) { $result.PSObject.Properties.Remove('enabled_providers') }
    else { Set-Field $result 'enabled_providers' @($others + $on) }
}
else {
    Set-Field $result 'enabled_providers' @($on)
    Set-Field $result 'model' $model
}
if ($result.PSObject.Properties['disabled_providers']) { Set-Field $result 'disabled_providers' @($result.disabled_providers | Where-Object { $on -notcontains $_ }) }

New-Item -ItemType Directory -Force $dir | Out-Null
if ((Test-Path $file) -and (Get-Item $file).Length -gt 0) {
    $saved = $file + '.before-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item $file $saved
    Write-Host "Your settings so far are saved in $saved"
}
Write-Text $keyFile $key
Write-Text $file (($result | ConvertTo-Json -Depth 50) + "`n")

Write-Host "OpenCode now has these models from ${Url}:"
foreach ($p in $on) { foreach ($m in (Get-Names $new.provider.$p.models)) { Write-Host ('  ' + $new.provider.$p.name + '  ' + $new.provider.$p.models.$m.name) } }
if (-not $KeepProviders) { Write-Host "Its other providers are off (enabled_providers in $file)." }
foreach ($name in 'agent', 'command', 'mode', 'plugin', 'mcp', 'experimental') {
    if ($result.PSObject.Properties[$name]) {
        Write-Host 'Note: your settings have agents, commands, plugins or MCP servers of their own. These can name another model or send code elsewhere; look them through.'
        break
    }
}
Write-Host 'Quit OpenCode completely and open it again.'
