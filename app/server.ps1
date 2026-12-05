# Servidor del chat portable. Sin dependencias: solo PowerShell (viene con Windows).
# Sirve la interfaz, guarda el historial en ..\chats y arranca KoboldCpp con el modelo elegido.
$ErrorActionPreference = 'Stop'
Remove-TypeData System.Array -ErrorAction SilentlyContinue   # PS 5.1: si no, los arrays salen como {"value":[...],"Count":n}

# --- Ajustes (calibrar segun el PC) ---
$Port        = 8080
$ContextSize = 16384  # memoria de la conversacion (~40 paginas); mas alto = mas VRAM/RAM y mas lento

# Rutas: todo cuelga de la raiz del pendrive (la carpeta que contiene app\), sea cual sea su letra
$Root   = Split-Path $PSScriptRoot -Parent
$Kobold = Join-Path $Root 'koboldcpp.exe'
$Models = Join-Path $Root 'modelos'
$Chats  = Join-Path $Root 'chats'
$Perfiles = Join-Path $Root 'perfiles'
$Proyectos = Join-Path $Root 'proyectos'
$Plantillas = Join-Path $Root 'plantillas'
New-Item -ItemType Directory -Force $Chats, $Perfiles, $Proyectos, $Plantillas | Out-Null
# UTF-8 sin BOM para todo lo que se lee y se guarda
$Utf8 = New-Object Text.UTF8Encoding $false
# Estado del motor: proceso, modelo cargado (id), ruta del archivo, si tiene vision y modelo online/CLI elegido
$script:proc = $null; $script:model = $null; $script:modelPath = $null; $script:vision = $false; $script:online = $null
Add-Type -AssemblyName System.IO.Compression

# Cierra el motor de ESTE pendrive (solo el koboldcpp.exe de esta ruta) y olvida el modelo cargado
function Stop-Kobold {
  Get-Process koboldcpp -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Kobold } | Stop-Process -Force
  $script:proc = $null; $script:model = $null; $script:modelPath = $null; $script:vision = $false; $script:adopted = $false
}

# --- Proyectos: acceso a archivos SOLO dentro de la carpeta del proyecto ---
$MediaExt = '\.(png|jpe?g|gif|bmp|webp|ico|tga|psd|svg|ogg|m4a|mp3|wav|flac|mid|midi|mp4|webm|avi|mov|mkv|ttf|otf|woff2?|eot|zip|rar|7z|exe|dll|so|dylib|pdb|ctex|stex|res|scn|sli|rpgsave|rpgmvp|rpgmvo|rpgmvm|png_|ogg_|m4a_)$'
$SkipDirs = '^(\.git|\.svn|\.hg|node_modules|\.godot|\.import|bin|obj|__pycache__|\.vs|\.vscode|\.idea|venv|\.venv|dist|build|Library|Temp|Logs|\.usbrain)$'
$MaxRead = 8000    # caracteres por lectura (~2.300 tokens): la memoria del chat es limitada

# Operaciones de archivos de un proyecto pedidas por la pagina: tree, read, search, write, writebin, exists
function Invoke-Fs($j) {
  if ("$($j.project)" -notmatch '^[a-z0-9]+$') { return @{ error = 'Proyecto no valido' } }
  $pf = Join-Path $Proyectos "$($j.project).json"
  if (-not (Test-Path $pf)) { return @{ error = 'El proyecto no existe' } }
  $p = [IO.File]::ReadAllText($pf, $Utf8) | ConvertFrom-Json
  $root = [IO.Path]::GetFullPath($p.path).TrimEnd('\')
  if (-not (Test-Path -LiteralPath $root -PathType Container)) { return @{ error = "La carpeta del proyecto no existe en este PC: $root" } }

  # Ruta pedida -> ruta real, y comprobacion de que no se sale de la carpeta (..\, C:\, etc.)
  $rel = "$($j.path)" -replace '/', '\' -replace '^\\+', ''
  try { $full = if ($rel) { [IO.Path]::GetFullPath((Join-Path $root $rel)) } else { $root } } catch { return @{ error = "Ruta no valida: '$($j.path)'. Usa rutas relativas a la carpeta del proyecto, p. ej. src/main.gd" } }
  if ($full -ne $root -and -not $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) {
    return @{ error = "Acceso denegado: '$($j.path)' esta fuera de la carpeta del proyecto" }
  }
  $relOut = if ($full.Length -gt $root.Length) { $full.Substring($root.Length + 1) -replace '\\', '/' } else { '' }

  switch ($j.op) {
    # Arbol de archivos (max. 400); imagenes, sonidos y demas se resumen por carpeta
    'tree' {
      $files = New-Object Collections.Generic.List[string]
      $media = @{}   # carpeta de primer nivel -> numero de archivos multimedia omitidos
      $stack = New-Object Collections.Stack; $stack.Push($full)
      while ($stack.Count -and $files.Count -lt 400) {
        $d = $stack.Pop()
        $items = @(Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue | Sort-Object Name)
        # nombres base de los multimedia de esta carpeta: sus "acompanantes" (beast01.ogg -> beast01.txt) tambien se omiten
        $mediaBase = @{}; foreach ($x in $items) { if (-not $x.PSIsContainer -and $x.Name -match $MediaExt) { $mediaBase[$x.BaseName] = 1 } }
        foreach ($x in $items) {
          if ($x.PSIsContainer) { if ($x.Name -notmatch $SkipDirs) { $stack.Push($x.FullName) }; continue }
          $rel = $x.FullName.Substring($root.Length + 1) -replace '\\', '/'
          if ($x.Name -match $MediaExt -or $mediaBase[$x.BaseName]) { $top = ($rel -split '/')[0]; $media[$top] = 1 + $media[$top]; continue }   # la IA no puede leerlos
          $files.Add(('{0} ({1:N0} KB)' -f $rel, [Math]::Ceiling($x.Length / 1KB)))
        }
      }
      $sorted = @($files | Sort-Object)
      $omitted = @($media.Keys | Sort-Object | ForEach-Object { "$_/: $($media[$_]) archivos multimedia (imagenes, sonido, video, fuentes) omitidos" })
      return @{ files = $sorted; truncated = ($files.Count -ge 400); omitted = $omitted }
    }
    # Lee un archivo de texto con numeros de linea, por trozos (desde/hasta) si es largo
    'read' {
      if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return @{ error = "No existe el archivo '$relOut'" } }
      $bytes = [IO.File]::ReadAllBytes($full)
      if ($bytes.Length -and [Array]::IndexOf($bytes[0..([Math]::Min(8191, $bytes.Length - 1))], [byte]0) -ge 0) { return @{ error = "'$relOut' es un archivo binario (imagen, sonido...), no se puede leer como texto" } }
      $lines = $Utf8.GetString($bytes) -split "`r?`n"
      $from = [Math]::Max(1, [int]("0$($j.desde)")); $to = if ($j.hasta) { [Math]::Min($lines.Count, [int]$j.hasta) } else { $lines.Count }
      $sb = New-Object Text.StringBuilder; $last = $from - 1
      for ($i = $from; $i -le $to; $i++) {
        $line = '{0,4}| {1}' -f $i, $lines[$i - 1]
        if ($sb.Length + $line.Length -gt $MaxRead) { break }
        [void]$sb.AppendLine($line); $last = $i
      }
      $note = if ($last -lt $to) { "`n[... archivo largo: mostradas las lineas $from-$last de $($lines.Count). Pide 'desde'/'hasta' para leer el resto]" } else { '' }
      return @{ path = $relOut; lines = $lines.Count; text = $sb.ToString() + $note; raw = $(if ($j.raw) { $Utf8.GetString($bytes) }) }
    }
    # Busca un texto en todos los archivos del proyecto (max. 40 resultados)
    'search' {
      $q = "$($j.text)"; if (-not $q) { return @{ error = 'Falta el texto a buscar' } }
      $hits = New-Object Collections.Generic.List[string]
      $stack = New-Object Collections.Stack; $stack.Push($root)
      while ($stack.Count -and $hits.Count -lt 40) {
        foreach ($x in (Get-ChildItem -LiteralPath $stack.Pop() -Force -ErrorAction SilentlyContinue)) {
          if ($x.PSIsContainer) { if ($x.Name -notmatch $SkipDirs) { $stack.Push($x.FullName) }; continue }
          if ($x.Length -gt 2MB) { continue }
          foreach ($h in (Select-String -LiteralPath $x.FullName -SimpleMatch -Pattern $q -ErrorAction SilentlyContinue | Select-Object -First 5)) {
            $hits.Add(('{0}:{1}: {2}' -f ($x.FullName.Substring($root.Length + 1) -replace '\\', '/'), $h.LineNumber, $h.Line.Trim()))
          }
        }
      }
      return @{ hits = @($hits) }
    }
    # Crea o reescribe un archivo de texto, con copia de seguridad previa
    'write' {
      if (-not $relOut) { return @{ error = 'Falta la ruta del archivo' } }
      # Unica excepcion en proyectos de solo lectura: el archivo de notas USBRAIN.md (en la raiz del proyecto)
      if (-not $p.write -and $relOut -ne 'USBRAIN.md') { return @{ error = 'Este proyecto es de solo lectura' } }
      $existed = Test-Path -LiteralPath $full -PathType Leaf
      if ($existed) {   # copia de seguridad en el pendrive antes de tocar nada
        $bk = Join-Path $Proyectos ("$($j.project)\copias\" + (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss') + "\$($relOut -replace '/', '\')")
        New-Item -ItemType Directory -Force (Split-Path $bk) | Out-Null; Copy-Item -LiteralPath $full $bk
      }
      New-Item -ItemType Directory -Force (Split-Path $full) | Out-Null
      [IO.File]::WriteAllText($full, "$($j.content)", $Utf8)
      return @{ ok = $true; path = $relOut; created = (-not $existed) }
    }
    'writebin' {   # imagenes generadas: solo png/jpg/webp, con permiso de escritura y copia si ya existia
      if (-not $p.write) { return @{ error = 'Este proyecto es de solo lectura' } }
      if ($relOut -notmatch '\.(png|jpe?g|webp)$') { return @{ error = 'Solo se pueden guardar imagenes .png, .jpg o .webp' } }
      $existed = Test-Path -LiteralPath $full -PathType Leaf
      if ($existed) {
        $bk = Join-Path $Proyectos ("$($j.project)\copias\" + (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss') + "\$($relOut -replace '/', '\')")
        New-Item -ItemType Directory -Force (Split-Path $bk) | Out-Null; Copy-Item -LiteralPath $full $bk
      }
      New-Item -ItemType Directory -Force (Split-Path $full) | Out-Null
      [IO.File]::WriteAllBytes($full, [Convert]::FromBase64String(("$($j.data)" -replace '^data:[^,]*,', '')))
      return @{ ok = $true; path = $relOut; created = (-not $existed) }
    }
    # Existe el archivo?
    'exists' { return @{ exists = (Test-Path -LiteralPath $full -PathType Leaf); path = $relOut } }
    default { return @{ error = "Operacion desconocida: $($j.op)" } }
  }
}

# Envia la respuesta HTTP con el codigo, el cuerpo y el tipo indicados, y la cierra
function Send($ctx, $code, $body, $type = 'application/json') {
  $b = $Utf8.GetBytes($body)
  $ctx.Response.StatusCode = $code
  $ctx.Response.ContentType = "$type; charset=utf-8"
  $ctx.Response.OutputStream.Write($b, 0, $b.Length)
  $ctx.Response.Close()
}

# Estado del motor: off (sin cargar), loading (cargando), ready (responde) o error (se ha cerrado)
function Get-State {
  if (-not $script:proc) { return 'off' }
  if ($script:proc.HasExited) { if ($script:adopted) { Stop-Kobold; return 'off' }; return 'error' }   # el CLI cerro su motor: no es un fallo
  try { Invoke-RestMethod 'http://localhost:5001/api/v1/model' -TimeoutSec 1 | Out-Null; 'ready' } catch { 'loading' }
}
# Adopta un motor de este pendrive arrancado por otro (p. ej. el CLI usbrain) para poder usarlo desde la app.
# Solo cuando ya responde; si quien lo arranco lo cierra, Get-State lo vera como 'error' y se puede cargar otro.
function Find-Kobold {
  $p = Get-Process koboldcpp -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Kobold } | Sort-Object StartTime -Descending | Select-Object -First 1
  if (-not $p) { return }
  try { $n = "$((Invoke-RestMethod 'http://localhost:5001/api/v1/model' -TimeoutSec 1).result)" -replace '^koboldcpp/', '' } catch { return }
  $mdl = Get-Models | Where-Object { ($_.name -replace '\.gguf$', '') -eq $n } | Select-Object -First 1
  if (-not $mdl) { return }   # modelo que no esta en la lista: no se adopta (la app no sabria mostrarlo)
  $script:proc = $p; $script:model = $mdl.id; $script:modelPath = $mdl.path; $script:adopted = $true
  try { $script:ctx = [int](Invoke-RestMethod 'http://localhost:5001/api/extra/true_max_context_length' -TimeoutSec 1).value } catch {}
  try { $v = Invoke-RestMethod 'http://localhost:5001/api/extra/version' -TimeoutSec 1; $script:vision = [bool]$v.vision; $script:whisper = [bool]$v.transcribe } catch {}
}
# Progreso de carga = bytes que el motor lleva leidos (contador de Windows por proceso) / tamano del modelo.
# ponytail: estimacion; se topa en 99 hasta que el motor responde (aun tiene que preparar la grafica).
function Get-LoadPct {
  if (-not $script:modelPath) { return $null }
  $size = (Get-Item -LiteralPath $script:modelPath -ErrorAction SilentlyContinue).Length
  $read = (Get-CimInstance Win32_Process -Filter "Name='koboldcpp.exe'" -ErrorAction SilentlyContinue | Measure-Object ReadTransferCount -Maximum).Maximum
  if (-not $size -or -not $read) { return 0 }
  [Math]::Min(99, [int](100 * $read / $size))
}

# --- Modelos: los del pendrive + carpetas del PC + servicios online (config.json en el pendrive) ---
$ConfigFile = Join-Path $Root 'config.json'
# Lee config.json; si no existe o esta roto, una configuracion vacia
function Get-Config {
  if (Test-Path $ConfigFile) { try { return [IO.File]::ReadAllText($ConfigFile, $Utf8) | ConvertFrom-Json } catch {} }
  [pscustomobject]@{ modelDirs = @() }
}
# Guarda config.json entero
function Save-Config($cfg) { [IO.File]::WriteAllText($ConfigFile, (ConvertTo-Json -Depth 6 $cfg), $Utf8) }
# Cambia una sola clave de config.json y lo guarda
function Set-ConfigValue($name, $value) { $c = Get-Config; $c | Add-Member -Force -NotePropertyName $name -NotePropertyValue $value; Save-Config $c }

# Servicios online compatibles con el formato de OpenAI (Groq, Gemini, OpenRouter, Cerebras, Mistral...)
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12   # PowerShell 5.1: sin esto falla el HTTPS moderno
# Servicios online guardados en config.json
function Get-Providers { @((Get-Config).providers | Where-Object { $_ }) }
# Modelos que no son de chat (voz, imagen, embeddings...): no se ofrecen
$NonChat = 'embed|tts|whisper|transcri|guard|imagen|veo|aqa|moderation|rerank|audio|image-generation|native-audio|-live'
# Pregunta a un servicio online que modelos de chat tiene (en OpenRouter, solo los gratuitos)
function Get-ProviderModels($base, $key) {
  $r = Invoke-RestMethod "$base/models" -Headers @{ Authorization = "Bearer $key" } -TimeoutSec 20
  $ids = @($r.data | ForEach-Object { "$($_.id)" -replace '^models/', '' } | Where-Object { $_ -and $_ -notmatch $NonChat })
  if ($base -match 'openrouter') { $ids = @($ids | Where-Object { $_ -like '*:free' }) }   # en OpenRouter, solo los gratuitos
  @($ids | Sort-Object -Unique)
}
# Pasarela en segundo plano (otro hilo): reenvia la peticion al servicio y copia la respuesta a la pagina segun llega
# Hilos en segundo plano en marcha (pasarelas, descargas, CLI); se limpian los terminados
$script:proxies = @()
$ProxyScript = {
  param($ctx, $url, $key, $body)
  try {
    $req = [Net.HttpWebRequest]::Create($url)
    $req.Method = 'POST'; $req.ContentType = 'application/json'; $req.Timeout = 300000; $req.ReadWriteTimeout = 300000
    $req.Headers.Add('Authorization', "Bearer $key"); $req.Headers.Add('X-Title', 'USBrain')
    $b = [Text.Encoding]::UTF8.GetBytes($body); $req.ContentLength = $b.Length
    $rs = $req.GetRequestStream(); $rs.Write($b, 0, $b.Length); $rs.Close()
    try { $resp = $req.GetResponse() } catch [Net.WebException] { $resp = $_.Exception.Response; if (-not $resp) { throw } }   # errores 4xx/5xx: se reenvian tal cual
    $ctx.Response.StatusCode = [int]$resp.StatusCode
    $ctx.Response.ContentType = $resp.ContentType
    $ctx.Response.SendChunked = $true
    $in = $resp.GetResponseStream(); $buf = New-Object byte[] 8192
    while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) { $ctx.Response.OutputStream.Write($buf, 0, $n); $ctx.Response.OutputStream.Flush() }
    $resp.Close()
  } catch {
    try { $ctx.Response.StatusCode = 502; $m = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress @{ error = "No se ha podido conectar con el servicio: $($_.Exception.Message)" })); $ctx.Response.OutputStream.Write($m, 0, $m.Length) } catch {}
  } finally { try { $ctx.Response.Close() } catch {} }
}
function Get-WebError($e) {   # mensaje legible de un fallo al llamar a un servicio
  $code = try { [int]$e.Exception.Response.StatusCode } catch { 0 }
  switch ($code) {
    401 { 'La clave no es valida (401). Revisa que la has copiado entera.' }
    403 { 'El servicio no permite el acceso con esta clave (403).' }
    429 { 'Has llegado al limite gratuito del servicio (429). Espera un rato o usa otro modelo.' }
    0   { "No se ha podido conectar con el servicio: $($e.Exception.Message)" }
    default { "El servicio ha respondido con un error ($code)." }
  }
}
# ponytail: la lista se guarda 30 s para no recorrer las carpetas en cada consulta de estado (cada 2 s)
$script:modelCache = $null; $script:modelCacheAt = [datetime]::MinValue
# Lista de modelos: pendrive, carpetas del PC, servicios online y asistentes de terminal
function Get-Models([switch]$Fresh) {
  if (-not $Fresh -and $script:modelCache -and ((Get-Date) - $script:modelCacheAt).TotalSeconds -lt 30) { return $script:modelCache }
  $list = New-Object Collections.Generic.List[object]
  # Anade un .gguf a la lista (los mmproj y mtp son complementos, no modelos)
  $add = { param($f, $src)
    if ($f.Name -match '^(mmproj|mtp)') { return }
    $list.Add([pscustomobject]@{ id = $(if ($src -eq 'usb') { $f.Name } else { $f.FullName }); name = $f.Name; source = $src
      dir = $f.DirectoryName; gb = [Math]::Round($f.Length / 1GB, 1); path = $f.FullName }) }
  Get-ChildItem $Models -Filter *.gguf -ErrorAction SilentlyContinue | ForEach-Object { & $add $_ 'usb' }
  foreach ($d in @((Get-Config).modelDirs)) {
    if (-not $d -or -not (Test-Path -LiteralPath $d -PathType Container)) { continue }   # en otro PC puede no existir: se ignora
    Get-ChildItem -LiteralPath $d -Recurse -Depth 5 -Filter *.gguf -ErrorAction SilentlyContinue |
      Where-Object { -not $_.FullName.StartsWith($Root, [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { & $add $_ 'pc' }
  }
  foreach ($p in Get-Providers) {
    foreach ($mid in @($p.models)) { $list.Add([pscustomobject]@{ id = "online:$($p.id):$mid"; name = $mid; source = 'online'; dir = $p.name; gb = $null; path = $null; provider = $p.id }) }
  }
  foreach ($c in $script:clis) {
    foreach ($mm in $c.models) { $list.Add([pscustomobject]@{ id = "cli:$($c.id):$($mm[0])"; name = $mm[1]; source = 'cli'; dir = $c.name; gb = $null; path = $null; provider = $c.id; alias = $mm[0] }) }
  }
  $order = @{ usb = 0; pc = 1; online = 2; cli = 3 }   # primero los del pendrive, luego PC, online y asistentes de terminal
  $script:modelCache = @($list | Sort-Object @{ e = { $order[$_.source] } }, dir, name); $script:modelCacheAt = Get-Date
  $script:modelCache
}
# Carpetas habituales de otros programas, para proponerlas
function Get-SuggestedDirs {
  $c = @("$env:USERPROFILE\.lmstudio\models", "$env:USERPROFILE\.cache\lm-studio\models", "$env:LOCALAPPDATA\nomic.ai\GPT4All",
         "$env:APPDATA\Jan\data\models", "$env:USERPROFILE\jan\models", "$env:USERPROFILE\Downloads", "$env:USERPROFILE\Documents\models", 'C:\models', 'D:\models')
  foreach ($d in $c) {
    if (-not (Test-Path -LiteralPath $d -PathType Container)) { continue }
    $n = @(Get-ChildItem -LiteralPath $d -Recurse -Depth 4 -Filter *.gguf -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^(mmproj|mtp)' }).Count
    if ($n) { [pscustomobject]@{ path = $d; count = $n } }
  }
}


# --- Asistentes de terminal (CLI) instalados en este PC: usan la cuenta/suscripcion del usuario ---
# Para anadir otro (Antigravity, Copilot, OpenCode...) basta otra entrada aqui y su traduccion en $CliScript.
$CliDefs = @(
  @{ id = 'claude'; name = 'Claude Code'; cmd = 'claude'; models = @(@('fable', 'Claude Fable'), @('opus', 'Claude Opus'), @('sonnet', 'Claude Sonnet'), @('haiku', 'Claude Haiku')) }
)
$script:clis = @($CliDefs | Where-Object { Get-Command "$($_.cmd).cmd" -ErrorAction SilentlyContinue })
$CliTmp = Join-Path $env:TEMP 'usbrain'
New-Item -ItemType Directory -Force $CliTmp, (Join-Path $CliTmp 'chat') | Out-Null

# Lanza el CLI en segundo plano y traduce su salida (stream-json) al formato del chat (como OpenAI, palabra a palabra)
$CliScript = {
  param($ctx, $cmdArgs, $cwd)
  $out = $ctx.Response.OutputStream
  $send = { param($o) $b = [Text.Encoding]::UTF8.GetBytes('data: ' + (ConvertTo-Json -Compress -Depth 6 $o) + "`n`n"); $out.Write($b, 0, $b.Length); $out.Flush() }
  $p = $null
  try {
    $ctx.Response.ContentType = 'text/event-stream; charset=utf-8'; $ctx.Response.SendChunked = $true
    $psi = New-Object Diagnostics.ProcessStartInfo 'cmd.exe', $cmdArgs
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = $cwd
    $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    $tools = @{}; $errs = New-Object Collections.Generic.List[string]; $gotResult = $false
    $rel = { param($f) $f = "$f"; if ($f.StartsWith($cwd, [StringComparison]::OrdinalIgnoreCase)) { $f.Substring($cwd.Length).TrimStart('\', '/') -replace '\\', '/' } else { $f } }
    while ($null -ne ($line = $p.StandardOutput.ReadLine())) {
      if (-not $line.StartsWith('{')) { if ($line.Trim()) { $errs.Add($line) }; continue }
      try { $j = $line | ConvertFrom-Json } catch { continue }
      switch ($j.type) {
        'stream_event' {
          $d = $j.event.delta
          if ($d.type -eq 'text_delta') { & $send @{ choices = @(@{ delta = @{ content = $d.text } }) } }
          elseif ($d.type -eq 'thinking_delta') { & $send @{ choices = @(@{ delta = @{ reasoning_content = $d.thinking } }) } }
        }
        'assistant' {
          foreach ($bl in $j.message.content) {
            if ($bl.type -ne 'tool_use') { continue }
            $i = $bl.input; $tools[$bl.id] = $bl.name
            $kind, $target = switch -Regex ($bl.name) {   # la pagina lo convierte en icono + texto en castellano
              '^Read$'               { 'read', (& $rel $i.file_path) }
              '^Write$'              { 'write', (& $rel $i.file_path) }
              '^(Edit|MultiEdit)$'   { 'edit', (& $rel $i.file_path) }
              '^(Glob|LS)$'          { 'find', "$($i.pattern)$($i.path)" }
              '^Grep$'               { 'grep', "$($i.pattern)" }
              '^(Bash|PowerShell)$'  { 'cmd', "$($i.command)" }
              '^Web'                 { 'web', "$($i.query)$($i.url)" }
              default                { 'other', "$($bl.name)" }
            }
            & $send @{ usbrain_act = @{ kind = $kind; target = $target } }
          }
        }
        'user' {   # resultado de una accion: solo se avisa si ha fallado o no estaba permitida
          foreach ($bl in $j.message.content) {
            if ($bl.type -eq 'tool_result' -and $bl.is_error) {
              $why = ("$($bl.content)" -replace '\s+', ' '); $why = $why.Substring(0, [Math]::Min(120, $why.Length))
              & $send @{ usbrain_act = @{ kind = 'denied'; target = "$($tools[$bl.tool_use_id])"; why = $why } }
            }
          }
        }
        'result' {
          $gotResult = $true
          & $send @{ usbrain_result = @{ ok = (-not $j.is_error); subtype = "$($j.subtype)"; text = $(if ($j.is_error) { "$($j.result)" } else { '' }) } }
        }
      }
    }
    if (-not $gotResult) { & $send @{ usbrain_error = $(if ($errs.Count) { ($errs | Select-Object -Last 6) -join ' ' } else { 'El asistente se ha cerrado sin responder.' }) } }
    $b = [Text.Encoding]::UTF8.GetBytes("data: [DONE]`n`n"); $out.Write($b, 0, $b.Length)
  } catch {
    # Lo normal aqui: el usuario ha pulsado "Parar" (la pagina corta la conexion)
  } finally {
    if ($p -and -not $p.HasExited) { & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null }   # cmd + node + lo que haya lanzado
    try { $ctx.Response.Close() } catch {}
  }
}


# --- Imagenes con Pollinations (solo imagenes). Sin clave: 1 imagen cada 45 s y posible marca de agua.
# La pide el servidor (como programa); desde la pagina Pollinations exige un captcha.
$ImageScript = {
  param($ctx, $url, $key)
  $reply = { param($code, $o) $b = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress $o)); $ctx.Response.StatusCode = $code; $ctx.Response.ContentType = 'application/json; charset=utf-8'; $ctx.Response.OutputStream.Write($b, 0, $b.Length) }
  try {
    $req = [Net.HttpWebRequest]::Create($url); $req.Timeout = 180000; $req.ReadWriteTimeout = 180000; $req.UserAgent = 'USBrain'
    if ($key) { $req.Headers.Add('Authorization', "Bearer $key") }
    try { $resp = $req.GetResponse() } catch [Net.WebException] { $resp = $_.Exception.Response; if (-not $resp) { throw } }
    $ms = New-Object IO.MemoryStream; $resp.GetResponseStream().CopyTo($ms); $resp.Close()
    $code = [int]$resp.StatusCode; $type = "$($resp.ContentType)"
    if ($code -eq 200 -and $type -like 'image/*') {
      & $reply 200 @{ data = "data:$($type.Split(';')[0]);base64," + [Convert]::ToBase64String($ms.ToArray()) }
    } else {
      $txt = [Text.Encoding]::UTF8.GetString($ms.ToArray())
      $msg = try { ($txt | ConvertFrom-Json).error.message } catch { '' }
      $retry = if ($msg -match 'Retry after (\d+)') { [int]$Matches[1] } elseif ($resp.Headers['Retry-After'] -match '^\d+$') { [int]$resp.Headers['Retry-After'] } else { 0 }
      # Limite o saturacion (402/429/503 o el texto lo dice): la pagina lo reintenta sola tras los segundos indicados
      $lim = ($code -in 402, 429, 503) -or ($msg -match 'limit|busy|overload|capacity')
      & $reply 400 @{ error = $(if ($msg) { $msg } else { "Pollinations ha respondido con un error ($code)." }); limit = $lim; retry = $retry; code = $code }
    }
  } catch {
    try { & $reply 502 @{ error = "No se ha podido conectar con Pollinations: $($_.Exception.Message)" } } catch {}
  } finally { try { $ctx.Response.Close() } catch {} }
}


# --- Buscador de modelos (Hugging Face) y descargas en segundo plano ---
# Descargas en curso o terminadas
$script:dl = [hashtable]::Synchronized(@{})   # descargas: id -> estado (lo actualiza el hilo de cada descarga)
$script:hw = $null
function Get-Hardware {   # memoria real de la grafica: Win32_VideoController no pasa de 4 GB, el registro si
  if ($script:hw) { return $script:hw }
  $vram = [long]0
  Get-ChildItem 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue | ForEach-Object {
    $v = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).'HardwareInformation.qwMemorySize'
    if ($v -is [byte[]]) { $v = [BitConverter]::ToInt64($v, 0) }
    if ($v -and [long]$v -gt $vram) { $vram = [long]$v }
  }
  if (-not $vram) { $vram = [long](Get-CimInstance Win32_VideoController | Measure-Object AdapterRAM -Maximum).Maximum }
  $script:hw = @{ vram = $vram; ram = [long](Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory }
  $script:hw
}
# Espacio libre de la unidad donde esta una ruta
function Get-FreeBytes($path) { try { ([IO.DriveInfo]([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($path)))).AvailableFreeSpace } catch { 0 } }
function Get-Destinations {   # donde se puede guardar un modelo: el pendrive y las carpetas del PC elegidas con el boton de carpeta
  $d = @([pscustomobject]@{ id = 'usb'; name = 'Pendrive'; path = $Models; free = (Get-FreeBytes $Models) })
  $i = 0
  foreach ($p in @((Get-Config).modelDirs)) {
    if ($p -and (Test-Path -LiteralPath $p -PathType Container)) { $d += [pscustomobject]@{ id = "pc$i"; name = $p; path = $p; free = (Get-FreeBytes $p) } }
    $i++
  }
  $d
}
# Descarga en segundo plano a un .part; comprueba la huella y lo renombra al terminar
$DlScript = {
  param($job, $url, $target)
  $part = "$target.part"
  try {
    $req = [Net.HttpWebRequest]::Create($url); $req.UserAgent = 'USBrain'; $req.Timeout = 60000; $req.ReadWriteTimeout = 120000
    $resp = $req.GetResponse(); $in = $resp.GetResponseStream()
    $fs = [IO.File]::Create($part); $buf = New-Object byte[] (1MB)
    try {
      while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
        if ($job.cancel) { throw 'cancelada' }
        $fs.Write($buf, 0, $n); $job.done += $n
      }
    } finally { $fs.Close(); $resp.Close() }
    if ($job.sha) {   # huella SHA-256: confirma que el archivo ha llegado entero y sin danos
      $job.state = 'verify'
      $h = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash.ToLower()
      if ($h -ne $job.sha) { throw 'la huella SHA-256 no coincide: el archivo ha llegado danado. Vuelve a descargarlo.' }
    }
    Move-Item -LiteralPath $part $target -Force
    $job.state = 'ok'
  } catch {
    Remove-Item -LiteralPath $part -ErrorAction SilentlyContinue
    if ($job.cancel) { $job.state = 'cancel' } else { $job.state = 'error'; $job.error = "$($_.Exception.Message)" -replace '^Excepcion.*?: "', '' -replace '"$', '' }
  }
}

# --- Buscar en el historial: sin distinguir mayusculas ni tildes ---
# Quita las tildes (para buscar sin distinguir "cancion" de "cancion" con tilde)
function Remove-Accents([string]$t) {
  $n = $t.Normalize([Text.NormalizationForm]::FormD)
  -join ($n.ToCharArray() | Where-Object { [Globalization.CharUnicodeInfo]::GetUnicodeCategory($_) -ne 'NonSpacingMark' })
}
# Busca un texto en todos los chats; devuelve hasta 40 chats con hasta 3 fragmentos cada uno
function Search-Chats([string]$q) {
  $nq = (Remove-Accents $q).ToLowerInvariant()
  $out = @()
  foreach ($f in (Get-ChildItem $Chats -Filter *.json | Sort-Object LastWriteTime -Descending)) {
    $c = try { [IO.File]::ReadAllText($f.FullName, $Utf8) | ConvertFrom-Json } catch { continue }
    $hits = @()
    $titleHit = (Remove-Accents "$($c.title)").ToLowerInvariant().Contains($nq)
    $i = -1
    foreach ($m in @($c.messages)) {
      $i++
      if ($m.role -notin 'user', 'assistant', 'summary' -and -not ($m.role -eq 'image')) { continue }
      $txt = if ($m.role -eq 'image') { "$($m.prompt)" } else { "$($m.content)" }
      $pos = (Remove-Accents $txt).ToLowerInvariant().IndexOf($nq)   # misma longitud: quitar tildes no cambia las posiciones
      if ($pos -lt 0) { continue }
      $a = [Math]::Max(0, $pos - 50); $len = [Math]::Min($txt.Length - $a, $q.Length + 130)
      $hits += [pscustomobject]@{ idx = $i; role = "$($m.role)"; snippet = $(if ($a -gt 0) { '...' } else { '' }) + ($txt.Substring($a, $len) -replace '\s+', ' ') }
      if ($hits.Count -ge 3) { break }
    }
    if ($titleHit -or $hits.Count) { $out += [pscustomobject]@{ id = "$($c.id)"; title = "$($c.title)"; updated = $c.updated; hits = $hits } }
    if ($out.Count -ge 40) { break }
  }
  $out
}

# --- Exportar un chat a Word (.docx): es un zip con XML; se construye con lo que trae Windows ---
# Crea un .docx (en base64) con el titulo y los mensajes indicados
function New-Docx($title, $items) {
  $x = { param($t) [Security.SecurityElement]::Escape("$t") }
  $p = { param($text, $style, $bold, $color)
    $runs = ("$text" -split "`r?`n" | ForEach-Object { '<w:r>' + $(if ($bold -or $color) { '<w:rPr>' + $(if ($bold) { '<w:b/>' }) + $(if ($color) { "<w:color w:val=`"$color`"/>" }) + '</w:rPr>' }) + "<w:t xml:space=`"preserve`">$(& $x $_)</w:t></w:r>" }) -join '<w:r><w:br/></w:r>'
    '<w:p>' + $(if ($style) { "<w:pPr><w:pStyle w:val=`"$style`"/></w:pPr>" }) + $runs + '</w:p>' }
  $body = New-Object Text.StringBuilder
  [void]$body.Append((& $p $title 'Title' $false $null))
  [void]$body.Append((& $p ("Exportado desde USBrain el " + (Get-Date -Format 'dd/MM/yyyy HH:mm')) $null $false '888888'))
  foreach ($it in @($items)) {
    $who = switch ($it.who) { 'user' { 'Tu' } 'assistant' { 'IA' } 'image' { 'Imagen creada' } 'summary' { 'Resumen (chat compactado)' } default { "$($it.who)" } }
    if ($it.who -eq 'user') { $who = 'T' + [char]0x00FA }   # "Tu" con tilde, sin escribir la tilde en este archivo (ASCII)
    [void]$body.Append((& $p $who 'Heading2' $false $null))
    if ($it.extra) { [void]$body.Append((& $p $it.extra $null $false '888888')) }
    foreach ($para in ("$($it.text)" -split "`r?`n`r?`n")) { if ($para.Trim()) { [void]$body.Append((& $p $para $null $false $null)) } }
  }
  $doc = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>' + $body + '<w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1134" w:right="1134" w:bottom="1134" w:left="1134" w:header="0" w:footer="0" w:gutter="0"/></w:sectPr></w:body></w:document>'
  $styles = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:cs="Calibri"/><w:sz w:val="22"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after="120"/></w:pPr></w:pPrDefault></w:docDefaults><w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/></w:style><w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:rPr><w:b/><w:sz w:val="40"/><w:color w:val="1B6E99"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/><w:basedOn w:val="Normal"/><w:pPr><w:keepNext/><w:spacing w:before="240" w:after="60"/></w:pPr><w:rPr><w:b/><w:sz w:val="24"/><w:color w:val="1B6E99"/></w:rPr></w:style></w:styles>'
  $ms = New-Object IO.MemoryStream
  $zip = New-Object IO.Compression.ZipArchive($ms, [IO.Compression.ZipArchiveMode]::Create, $true)
  $add = { param($name, $text) $w = New-Object IO.StreamWriter($zip.CreateEntry($name).Open(), $Utf8); $w.Write($text); $w.Close() }
  & $add '[Content_Types].xml' '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/></Types>'
  & $add '_rels/.rels' '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>'
  & $add 'word/_rels/document.xml.rels' '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>'
  & $add 'word/document.xml' $doc
  & $add 'word/styles.xml' $styles
  $zip.Dispose()
  [Convert]::ToBase64String($ms.ToArray())
}


# --- Version, ajustes guardados en el pendrive y actualizacion del motor ---
# Version de la app y ajustes por defecto
$AppVersion = '1.0.0'
$DefaultSettings = [ordered]@{ ctx = 16384; gpu = -1; rememberModel = $true; autoLoad = $false; lastModel = ''; rememberProfile = $true; lastProfile = ''; think = $false
  voice = 'Laura'; rate = 1.05; font = 'normal' }
function Get-Settings {   # los guardados + los valores por defecto de lo que falte
  $s = [ordered]@{}; foreach ($k in $DefaultSettings.Keys) { $s[$k] = $DefaultSettings[$k] }
  $c = (Get-Config).settings
  if ($c) { foreach ($p in $c.PSObject.Properties) { if ($s.Contains($p.Name)) { $s[$p.Name] = $p.Value } } }
  $s
}
function Save-Settings($j) {   # solo claves conocidas y valores validos
  $s = Get-Settings
  foreach ($p in $j.PSObject.Properties) {
    $v = $p.Value
    switch ($p.Name) {
      'ctx'   { if ([int]$v -in 4096, 8192, 16384, 32768) { $s.ctx = [int]$v } }
      'gpu'   { if ([int]$v -in -1, 0, 99) { $s.gpu = [int]$v } }
      'rate'  { $r = [double]$v; if ($r -ge 0.5 -and $r -le 2) { $s.rate = $r } }
      'font'  { if ("$v" -in 'small', 'normal', 'large') { $s.font = "$v" } }
      { $_ -in 'rememberModel', 'autoLoad', 'rememberProfile', 'think' } { $s[$p.Name] = [bool]$v }
      { $_ -in 'lastModel', 'lastProfile', 'voice' } { $s[$p.Name] = "$v".Substring(0, [Math]::Min(400, "$v".Length)) }
    }
  }
  Set-ConfigValue 'settings' ([pscustomobject]$s)
  $s
}
function Get-KoboldVersion {   # se guarda en config.json; si el motor esta en marcha, se pregunta y se actualiza
  try { $v = (Invoke-RestMethod 'http://localhost:5001/api/extra/version' -TimeoutSec 1).version; if ($v -and $v -ne (Get-Config).koboldVersion) { Set-ConfigValue 'koboldVersion' "$v" }; return "$v" } catch {}
  "$((Get-Config).koboldVersion)"
}
# --- CLI en el PATH del usuario (por PC). Se limpian entradas viejas de USBrain con otra letra de unidad ---
$CliBin = Join-Path $PSScriptRoot 'bin'
# Entradas del PATH (de usuario o de sistema)
function Get-PathParts($scope) { @("$([Environment]::GetEnvironmentVariable('Path', $scope))" -split ';' | Where-Object { $_.Trim() }) }
# Esta app\bin en el PATH?
function Test-CliPath($scope = 'User') { [bool](Get-PathParts $scope | Where-Object { $_.TrimEnd('\') -eq $CliBin }) }
# Pone o quita app\bin del PATH, quitando de paso entradas antiguas de USBrain con otra letra de unidad que ya no existen
function Set-CliPath([bool]$on, $scope = 'User') {
  $keep = @(Get-PathParts $scope | Where-Object { $_.TrimEnd('\') -ne $CliBin -and -not ($_ -match '^[A-Za-z]:\\app\\bin\\?$' -and -not (Test-Path -LiteralPath $_)) })
  if ($on) { $keep += $CliBin }
  [Environment]::SetEnvironmentVariable('Path', ($keep -join ';'), $scope)   # avisa a Windows: las terminales nuevas ya lo ven
}
# --- Copia de seguridad: chats, perfiles, plantillas, proyectos y config.json (sin modelos) ---
$BackupItems = 'chats', 'perfiles', 'plantillas', 'proyectos', 'config.json'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
# Crea un .zip con chats, perfiles, plantillas, proyectos y config.json
function Backup-Data($dest) {
  if (Test-Path $dest) { Remove-Item $dest -Force }
  $zip = [IO.Compression.ZipFile]::Open($dest, 'Create')
  try {
    foreach ($it in $BackupItems) {
      $p = Join-Path $Root $it; if (-not (Test-Path $p)) { continue }
      foreach ($f in @(Get-Item $p) + @(Get-ChildItem $p -Recurse -File -ErrorAction SilentlyContinue)) {
        if ($f.PSIsContainer) { continue }
        $rel = $f.FullName.Substring($Root.TrimEnd('\').Length + 1).Replace('\', '/')
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, $rel)
      }
    }
  } finally { $zip.Dispose() }
}
function Restore-Data($src) {   # comprueba el zip, guarda antes lo actual en copias\ y sobrescribe
  try { $zip = [IO.Compression.ZipFile]::OpenRead($src) } catch { return @{ error = 'No se puede abrir el archivo: no es un .zip valido.' } }
  try {
    $files = @($zip.Entries | Where-Object { -not $_.FullName.EndsWith('/') -and -not $_.FullName.EndsWith('\') })
    $bad = @($files | Where-Object { $n = $_.FullName.Replace('\', '/'); $n -match '(^|/)\.\.(/|$)' -or $n -match '^/|:' -or $n.Split('/')[0] -notin $BackupItems })
    if (-not $files.Count -or $bad.Count) { return @{ error = 'Este archivo no es una copia de USBrain.' } }
    $kv = (Get-Config).koboldVersion
    $dir = Join-Path $Root 'copias'; New-Item -ItemType Directory -Force $dir | Out-Null
    $safety = Join-Path $dir ('antes-de-restaurar-' + (Get-Date -Format 'yyyy-MM-dd-HHmmss') + '.zip')
    Backup-Data $safety
    foreach ($e in $files) {
      $out = Join-Path $Root ($e.FullName.Replace('/', '\'))
      New-Item -ItemType Directory -Force (Split-Path $out -Parent) | Out-Null
      [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $out, $true)
    }
  } finally { $zip.Dispose() }
  if ($kv) { Set-ConfigValue 'koboldVersion' $kv }   # el motor es el del pendrive, no el de la copia
  @{ restored = $files.Count; safety = $safety }
}
$script:koboldUpd = $null   # descarga de una version nueva del motor (se cambia el .exe al terminar)

# Servidor HTTP
$l = New-Object Net.HttpListener
$l.Prefixes.Add("http://localhost:$Port/")   # solo localhost: nadie de la red puede entrar
$l.Start()
Stop-Kobold   # por si quedo uno abierto de una sesion anterior
Write-Host "Servidor en http://localhost:$Port (lo abre 'USBrain.exe')"

# ponytail: un solo hilo; el chat va directo a KoboldCpp (puerto 5001), asi este servidor nunca se bloquea
# Se apaga solo cuando la ventana se cierra: la pagina manda /api/bye al cerrarse (gracia de 5 s por si es una
# recarga) y pregunta /api/status cada 2 s; sin noticias en 150 s (Edge frena las ventanas minimizadas) tambien se apaga.
$last = Get-Date; $byeAt = $null; $seen = $false; $done = $false
try {
  while ($l.IsListening -and -not $done) {
    $ar = $l.BeginGetContext($null, $null)
    while (-not $ar.AsyncWaitHandle.WaitOne(1000)) {
      if (($byeAt -and ((Get-Date) - $byeAt).TotalSeconds -gt 5) -or ($seen -and ((Get-Date) - $last).TotalSeconds -gt 150)) {
        Write-Host 'Ventana cerrada: apagando'; $done = $true; break
      }
    }
    if ($done) { break }
    # Llega una peticion: se anota que la pagina sigue viva
    $ctx = $l.EndGetContext($ar); $req = $ctx.Request
    $last = Get-Date; $byeAt = $null
    $path = $req.Url.AbsolutePath; $m = $req.HttpMethod
    try {
      # Cuerpo de la peticion (JSON en las POST y PUT)
      $body = if ($req.HasEntityBody) { (New-Object IO.StreamReader($req.InputStream, $Utf8)).ReadToEnd() } else { '' }

      # Interfaz
      if ($path -eq '/') {
        Send $ctx 200 ([IO.File]::ReadAllText("$PSScriptRoot\index.html", $Utf8)) 'text/html'
      }
      elseif ($path -match '^/vendor/(pdf\.min|pdf\.worker\.min)\.mjs$') {   # pdf.js (Mozilla), para leer PDF sin internet
        $b = [IO.File]::ReadAllBytes("$PSScriptRoot\vendor\$($Matches[1]).mjs")
        $ctx.Response.ContentType = 'text/javascript; charset=utf-8'; $ctx.Response.OutputStream.Write($b, 0, $b.Length); $ctx.Response.Close()
      }
      # Manual de usuario
      elseif ($path -eq '/manual.html') {
        Send $ctx 200 ([IO.File]::ReadAllText("$PSScriptRoot\manual.html", $Utf8)) 'text/html'
      }
      # Imagenes del logo
      elseif ($path -match '^/(logo|wordmark)\.png$') {
        $b = [IO.File]::ReadAllBytes("$PSScriptRoot\$($Matches[1]).png")
        $ctx.Response.ContentType = 'image/png'; $ctx.Response.OutputStream.Write($b, 0, $b.Length); $ctx.Response.Close()
      }
      # La ventana se cierra (o se recarga): si en 5 s no vuelve, se apaga el servidor
      elseif ($path -eq '/api/bye') {
        $byeAt = Get-Date; Send $ctx 200 '{"ok":true}'
      }
      # Estado: modelos disponibles, cual esta cargado y como va (la pagina pregunta cada 2 s)
      elseif ($path -eq '/api/status') {
        $seen = $true
        $list = @(Get-Models | Select-Object id, name, source, gb, dir)
        if (-not $script:proc) { Find-Kobold }   # motor arrancado por el CLI: se usa tal cual
        $st = Get-State
        if ($script:online) {   # modelo online elegido: siempre listo; el local (si lo hay) sigue cargado aparte
          Send $ctx 200 (ConvertTo-Json -Compress -Depth 4 @{ models = $list; loaded = $script:online.id; state = 'ready'; ctx = 32768; vision = ($script:online.source -eq 'online'); cli = ($script:online.source -eq 'cli'); online = $script:online.dir; localLoaded = $script:model; localState = $st })
        } else {
          Send $ctx 200 (ConvertTo-Json -Compress -Depth 4 @{ models = $list; loaded = $script:model; state = $st; ctx = $(if ($script:ctx) { $script:ctx } else { $ContextSize }); version = $AppVersion; vision = $script:vision; transcribe = ($st -eq 'ready' -and $script:whisper); pct = $(if ($st -eq 'loading') { Get-LoadPct }) })
        }
      }
      # Cargar un modelo: arranca KoboldCpp con el (o elige uno online/CLI, que no necesitan motor)
      elseif ($path -eq '/api/load' -and $m -eq 'POST') {
        # Solo se cargan modelos de la lista (pendrive o carpetas elegidas): nunca una ruta cualquiera enviada por la pagina
        $id = "$((ConvertFrom-Json $body).model)"
        $mdl = Get-Models -Fresh | Where-Object id -eq $id | Select-Object -First 1
        if (-not $mdl) { Send $ctx 400 '{"error":"Ese modelo ya no esta disponible. Puede que la carpeta haya cambiado."}'; continue }
        if ($mdl.source -in 'online', 'cli') { $script:online = $mdl; Send $ctx 200 '{"ok":true}'; continue }
        $script:online = $null
        $file = $mdl.path; $name = $mdl.name
        Stop-Kobold
        $set = Get-Settings; $script:ctx = [int]$set.ctx
        $kargs = @('--model', "`"$file`"", '--usevulkan', '--gpulayers', [int]$set.gpu, '--contextsize', [int]$set.ctx, '--port', '5001', '--quiet', '--nommap')
        # --nommap: el modelo entero va a la RAM; si no, se lee del pendrive mientras se usa y una escritura en el pendrive puede tumbar el motor
        # Vision: un "mmproj-<modelo>*.gguf" junto al modelo (p. ej. mmproj-gemma-4-E4B-it-Q8_0.gguf) se carga con el.
        # En carpetas del PC (LM Studio guarda cada modelo en su carpeta) vale cualquier mmproj de esa misma carpeta.
        $base = $name -replace '-(UD-)?(I?Q\d\w*|BF16|F16|F32)\.gguf$', ''
        $mm = Get-ChildItem -LiteralPath $mdl.dir -Filter "mmproj-$base*.gguf" -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $mm -and $mdl.source -eq 'pc') { $mm = Get-ChildItem -LiteralPath $mdl.dir -Filter 'mmproj*.gguf' -ErrorAction SilentlyContinue | Select-Object -First 1 }
        if ($mm) { $kargs += '--mmproj', "`"$($mm.FullName)`"" }
        # Dictado: si esta el modelo Whisper en modelos\whisper, se carga con el modelo local (transcribe sin internet)
        $wh = Get-ChildItem (Join-Path $Models 'whisper') -Filter '*.bin' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($wh) { $kargs += '--transcribemodel', "`"$($wh.FullName)`"" }
        $script:proc = Start-Process $Kobold -PassThru -WindowStyle Hidden -WorkingDirectory $Root -ArgumentList $kargs   # oculta: sus avisos ("Please connect to...") solo confundian; los errores los muestra USBrain
        $script:model = $mdl.id; $script:modelPath = $file; $script:vision = [bool]$mm; $script:whisper = [bool]$wh
        Send $ctx 200 '{"ok":true}'
      }
      elseif ($path -eq '/api/online') {   # lista de servicios (la clave nunca sale entera)
        $plist = @(Get-Providers | ForEach-Object { [pscustomobject]@{ id = $_.id; name = $_.name; base = $_.base; count = @($_.models).Count
          keyHint = $(if ($_.key) { '...' + $_.key.Substring([Math]::Max(0, $_.key.Length - 4)) } else { '' }) } })
        Send $ctx 200 (ConvertTo-Json -Compress -Depth 4 -InputObject $plist)
      }
      elseif ($path -match '^/api/online/([a-z0-9]+)$' -and $m -in 'PUT', 'DELETE') {
        $provId = $Matches[1]   # (no llamarla $pid: es una variable reservada de PowerShell)
        $plist = @(Get-Providers); $old = $plist | Where-Object id -eq $provId | Select-Object -First 1
        $rest = @($plist | Where-Object id -ne $provId)
        if ($m -eq 'DELETE') {
          Set-ConfigValue 'providers' $rest
          if ($script:online -and $script:online.provider -eq $provId) { $script:online = $null }
          [void](Get-Models -Fresh); Send $ctx 200 '{"ok":true}'; continue
        }
        $j = ConvertFrom-Json $body
        $key = if ("$($j.key)".Trim()) { "$($j.key)".Trim() } elseif ($old) { $old.key } else { '' }
        $base = "$($j.base)".Trim().TrimEnd('/')
        if ($base -notmatch '^https?://') { Send $ctx 400 '{"error":"La direccion del servicio no es valida (debe empezar por https://)."}'; continue }
        if (-not "$($j.name)".Trim()) { Send $ctx 400 '{"error":"Ponle un nombre al servicio."}'; continue }
        try { $ids = @(Get-ProviderModels $base $key) } catch { Send $ctx 400 (ConvertTo-Json -Compress @{ error = (Get-WebError $_) }); continue }
        if (-not $ids.Count) { Send $ctx 400 '{"error":"El servicio responde, pero no ofrece modelos de chat (gratuitos) con esta clave."}'; continue }
        Set-ConfigValue 'providers' @($rest + [pscustomobject]@{ id = $provId; name = "$($j.name)".Trim(); base = $base; key = $key; models = $ids })
        [void](Get-Models -Fresh)
        Send $ctx 200 (ConvertTo-Json -Compress @{ ok = $true; count = $ids.Count })
      }
      # Chat con un servicio online
      elseif ($path -eq '/api/online/chat' -and $m -eq 'POST') {
        # Pasarela: la pagina no ve la clave; el servidor anade modelo y clave y reenvia la respuesta tal cual (palabra a palabra).
        # Va en segundo plano para que el servidor siga atendiendo mientras llega la respuesta.
        $om = $script:online
        if ($req.QueryString['id']) { $om = Get-Models | Where-Object { $_.id -eq "$($req.QueryString['id'])" -and $_.source -eq 'online' } | Select-Object -First 1 }   # comparar: un segundo modelo
        $prov = if ($om) { Get-Providers | Where-Object id -eq $om.provider | Select-Object -First 1 }
        if (-not $prov) { Send $ctx 400 '{"error":"No hay ningun modelo online elegido."}'; continue }
        $fwd = '{"model":' + (ConvertTo-Json $om.name) + ',' + $body.TrimStart().Substring(1)
        $ps = [powershell]::Create().AddScript($ProxyScript).AddArgument($ctx).AddArgument("$($prov.base)/chat/completions").AddArgument($prov.key).AddArgument($fwd)
        [void]$ps.BeginInvoke()
        $script:proxies = @($script:proxies | Where-Object { -not $_.InvocationStateInfo.State.ToString().EndsWith('ed') }) + $ps   # ponytail: limpieza sencilla
      }
      # Chat con un asistente de terminal (Claude Code): se lanza en segundo plano y se traduce su salida
      elseif ($path -eq '/api/cli/chat' -and $m -eq 'POST') {
        $j = ConvertFrom-Json $body
        $cm = if ($j.model) { Get-Models | Where-Object { $_.id -eq "$($j.model)" -and $_.source -eq 'cli' } | Select-Object -First 1 } else { $script:online }   # comparar: un segundo modelo
        if (-not $cm -or $cm.source -ne 'cli') { Send $ctx 400 '{"error":"No hay ningun asistente de terminal elegido."}'; continue }
        $sid = "$($j.session)"; if ($sid -notmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') { Send $ctx 400 '{"error":"Sesion no valida."}'; continue }
        $effort = if ("$($j.effort)" -in 'low', 'medium', 'high', 'xhigh', 'max') { "$($j.effort)" } else { 'medium' }
        $cwd = Join-Path $CliTmp 'chat'; $extra = ' --tools ""'   # chat normal: sin herramientas, en una carpeta vacia
        if ($j.project) {
          if ("$($j.project)" -notmatch '^[a-z0-9]+$') { Send $ctx 400 '{"error":"Proyecto no valido."}'; continue }
          $pf = Join-Path $Proyectos "$($j.project).json"
          $pj = if (Test-Path $pf) { [IO.File]::ReadAllText($pf, $Utf8) | ConvertFrom-Json }
          if (-not $pj -or -not (Test-Path -LiteralPath $pj.path -PathType Container)) { Send $ctx 400 '{"error":"La carpeta del proyecto no existe en este PC."}'; continue }
          $cwd = [IO.Path]::GetFullPath($pj.path).TrimEnd('\')
          # Modo: solo lectura (plan) salvo que el usuario pida editar Y el proyecto lo permita
          $extra = ' --permission-mode ' + $(if ($j.mode -eq 'edit' -and $pj.write) { 'acceptEdits' } else { 'plan' })
        }
        $pfile = Join-Path $CliTmp "$sid-prompt.txt"; [IO.File]::WriteAllText($pfile, "$($j.prompt)", $Utf8)
        $sfile = Join-Path $CliTmp "$sid-system.txt"; [IO.File]::WriteAllText($sfile, "$($j.system)", $Utf8)
        $sess = if ($j.resume) { "--resume $sid" } else { "--session-id $sid" }
        $c = $script:clis | Where-Object id -eq $cm.provider | Select-Object -First 1
        $line = "$($c.cmd) -p --output-format stream-json --include-partial-messages --verbose --model $($cm.alias) --effort $effort$extra $sess --append-system-prompt-file `"$sfile`" < `"$pfile`" 2>&1"
        $ps = [powershell]::Create().AddScript($CliScript).AddArgument($ctx).AddArgument("/d /s /c `"$line`"").AddArgument($cwd)
        [void]$ps.BeginInvoke()
        $script:proxies = @($script:proxies | Where-Object { -not $_.InvocationStateInfo.State.ToString().EndsWith('ed') }) + $ps
      }
      # Crear una imagen con Pollinations (en segundo plano)
      elseif ($path -eq '/api/image' -and $m -eq 'POST') {
        $j = ConvertFrom-Json $body
        $prompt = "$($j.prompt)".Trim(); if (-not $prompt) { Send $ctx 400 '{"error":"Describe la imagen que quieres."}'; continue }
        $w = [Math]::Max(256, [Math]::Min(2048, [int]("0$($j.width)"))); $hh = [Math]::Max(256, [Math]::Min(2048, [int]("0$($j.height)")))
        $seed = [int]("0$($j.seed)"); $key = "$((Get-Config).pollinationsKey)"
        $q = "width=$w&height=$hh&seed=$seed&nologo=true"
        $url = if ($key) { "https://gen.pollinations.ai/image/$([uri]::EscapeDataString($prompt))?$q" } else { "https://image.pollinations.ai/prompt/$([uri]::EscapeDataString($prompt))?$q" }
        $ps = [powershell]::Create().AddScript($ImageScript).AddArgument($ctx).AddArgument($url).AddArgument($key)
        [void]$ps.BeginInvoke()
        $script:proxies = @($script:proxies | Where-Object { -not $_.InvocationStateInfo.State.ToString().EndsWith('ed') }) + $ps
      }
      elseif ($path -eq '/api/image/key') {   # clave opcional de Pollinations (quita limite y marca de agua)
        if ($m -eq 'PUT') { Set-ConfigValue 'pollinationsKey' "$((ConvertFrom-Json $body).key)".Trim() }
        $k = "$((Get-Config).pollinationsKey)"
        Send $ctx 200 (ConvertTo-Json -Compress @{ hasKey = [bool]$k; hint = $(if ($k) { '...' + $k.Substring([Math]::Max(0, $k.Length - 4)) } else { '' }) })
      }
      # Datos para recomendar modelos: memoria de la grafica, RAM y destinos con su espacio libre
      elseif ($path -eq '/api/hf/info') {
        $hw = Get-Hardware
        Send $ctx 200 (ConvertTo-Json -Compress -Depth 4 @{ vram = $hw.vram; ram = $hw.ram; dest = @(Get-Destinations | Select-Object id, name, free) })
      }
      # Buscar modelos GGUF en Hugging Face, ordenados por descargas
      elseif ($path -eq '/api/hf/search') {
        $q = "$($req.QueryString['q'])".Trim()
        $url = 'https://huggingface.co/api/models?filter=gguf&sort=downloads&direction=-1&limit=40&expand[]=downloads&expand[]=likes&expand[]=lastModified&expand[]=gguf&expand[]=pipeline_tag' + $(if ($q) { '&search=' + [uri]::EscapeDataString($q) })
        try { $r = Invoke-RestMethod $url -TimeoutSec 20 -UserAgent 'USBrain' }
        catch { Send $ctx 502 (ConvertTo-Json -Compress @{ error = 'No se ha podido consultar Hugging Face. Revisa la conexion a internet.' }); continue }
        $list = @($r | ForEach-Object { [pscustomobject]@{ id = $_.id; downloads = $_.downloads; likes = $_.likes; updated = "$($_.lastModified)"; params = $_.gguf.total; arch = "$($_.gguf.architecture)"; task = "$($_.pipeline_tag)" } })
        Send $ctx 200 (ConvertTo-Json -Compress -Depth 4 -InputObject $list)
      }
      # Archivos .gguf de un modelo de Hugging Face (con tamano y huella)
      elseif ($path -eq '/api/hf/files') {
        $repo = "$($req.QueryString['repo'])"
        if ($repo -notmatch '^[\w.\-]+/[\w.\-]+$') { Send $ctx 400 '{"error":"Modelo no valido."}'; continue }
        try { $t = Invoke-RestMethod "https://huggingface.co/api/models/$repo/tree/main?recursive=true" -TimeoutSec 20 -UserAgent 'USBrain' }
        catch { Send $ctx 502 (ConvertTo-Json -Compress @{ error = 'No se ha podido consultar Hugging Face.' }); continue }
        $files = @($t | Where-Object { $_.type -eq 'file' -and $_.path -like '*.gguf' -and $_.path -notmatch '(^|/)mtp-' } | ForEach-Object {
          [pscustomobject]@{ path = $_.path; size = $_.size; sha = "$($_.lfs.oid)"; mmproj = ($_.path -match 'mmproj'); split = ($_.path -match '-\d{5}-of-\d{5}\.gguf$') } } | Sort-Object size)
        Send $ctx 200 (ConvertTo-Json -Compress -Depth 4 -InputObject $files)
      }
      # Empezar a descargar un archivo de Hugging Face al pendrive o a una carpeta del PC
      elseif ($path -eq '/api/hf/download' -and $m -eq 'POST') {
        $j = ConvertFrom-Json $body
        $repo = "$($j.repo)"; $fpath = "$($j.path)"
        if ($repo -notmatch '^[\w.\-]+/[\w.\-]+$' -or $fpath -notmatch '^[\w.\-/]+\.gguf$' -or $fpath -match '\.\.') { Send $ctx 400 '{"error":"Archivo no valido."}'; continue }
        $dest = Get-Destinations | Where-Object id -eq "$($j.dest)" | Select-Object -First 1
        if (-not $dest) { Send $ctx 400 '{"error":"Destino no valido."}'; continue }
        $folder = if ($dest.id -eq 'usb') { $Models } else { Join-Path $dest.path ($repo -replace '/', '\') }   # en el PC, ordenado por autor\modelo
        $target = Join-Path $folder (Split-Path $fpath -Leaf)
        if ($dest.id -eq 'usb' -and "$($j.rename)" -match '^mmproj-[\w.\-]+\.gguf$') { $target = Join-Path $folder "$($j.rename)" }   # vision: nombre que USBrain empareja con su modelo
        $size = [long]$j.size
        if (Test-Path -LiteralPath $target) { Send $ctx 400 '{"error":"Ese archivo ya esta descargado en ese sitio."}'; continue }
        if ($dest.free -lt $size + 200MB) { Send $ctx 400 (ConvertTo-Json -Compress @{ error = ('No cabe: hacen falta {0:N1} GB y hay {1:N1} GB libres.' -f ($size / 1GB), ($dest.free / 1GB)) }); continue }
        New-Item -ItemType Directory -Force $folder | Out-Null
        $id = [guid]::NewGuid().ToString('N').Substring(0, 10)
        $job = [hashtable]::Synchronized(@{ id = $id; repo = $repo; file = (Split-Path $fpath -Leaf); dest = $dest.name; total = $size; done = [long]0
          state = 'down'; error = ''; cancel = $false; seen = $false; sha = $(if ("$($j.sha)" -match '^[0-9a-f]{64}$') { "$($j.sha)" } else { '' }) })
        $script:dl[$id] = $job
        $url = "https://huggingface.co/$repo/resolve/main/$fpath"
        $ps = [powershell]::Create().AddScript($DlScript).AddArgument($job).AddArgument($url).AddArgument($target)
        [void]$ps.BeginInvoke()
        $script:proxies = @($script:proxies | Where-Object { -not $_.InvocationStateInfo.State.ToString().EndsWith('ed') }) + $ps
        Send $ctx 200 (ConvertTo-Json -Compress @{ ok = $true; id = $id })
      }
      # Estado de las descargas; si se ha terminado de bajar un motor nuevo y no hay modelo cargado, se cambia el .exe
      elseif ($path -eq '/api/hf/downloads') {
        $list = @($script:dl.Values | ForEach-Object {
          if ($_.state -eq 'ok' -and -not $_.seen) { $_.seen = $true; $script:modelCacheAt = [datetime]::MinValue }   # que aparezca ya en el selector
          if ($_.version -and $_.state -eq 'ok' -and -not $_.swapped -and -not ($script:proc -and -not $script:proc.HasExited)) {
            Move-Item -LiteralPath $Kobold (Join-Path $Root 'koboldcpp.old.exe') -Force; Move-Item -LiteralPath (Join-Path $Root 'koboldcpp.new.exe') $Kobold -Force
            $_.swapped = $true; Set-ConfigValue 'koboldVersion' $_.version   # motor actualizado; koboldcpp.old.exe queda por si hay que volver atras
          }
          [pscustomobject]@{ id = $_.id; repo = $_.repo; file = $_.file; dest = $_.dest; total = $_.total; done = $_.done; state = $_.state; error = $_.error } })
        Send $ctx 200 (ConvertTo-Json -Compress -Depth 4 -InputObject $list)
      }
      # Cancelar una descarga o quitarla de la lista
      elseif ($path -eq '/api/hf/cancel' -and $m -eq 'POST') {
        $job = $script:dl["$((ConvertFrom-Json $body).id)"]
        if ($job) { if ($job.state -in 'down', 'verify') { $job.cancel = $true } else { $script:dl.Remove($job.id) } }   # activa: cancelar; terminada: quitar de la lista
        Send $ctx 200 '{"ok":true}'
      }
      # Borrar un modelo del disco (no si esta cargado)
      elseif ($path -eq '/api/models/delete' -and $m -eq 'POST') {
        $id = "$((ConvertFrom-Json $body).id)"
        $mdl = Get-Models -Fresh | Where-Object { $_.id -eq $id -and $_.source -in 'usb', 'pc' } | Select-Object -First 1
        if (-not $mdl) { Send $ctx 400 '{"error":"Ese modelo no se puede borrar desde aqui."}'; continue }
        if ($script:model -eq $mdl.id) { Send $ctx 400 '{"error":"Ese modelo esta cargado: pulsa Cerrar modelo antes de borrarlo."}'; continue }
        Remove-Item -LiteralPath $mdl.path -Force
        [void](Get-Models -Fresh)
        Send $ctx 200 '{"ok":true}'
      }
      # Ajustes: GET los devuelve, PUT los guarda
      elseif ($path -eq '/api/settings') {
        if ($m -eq 'PUT') { $set = Save-Settings (ConvertFrom-Json $body) } else { $set = Get-Settings }
        Send $ctx 200 (ConvertTo-Json -Compress ([pscustomobject]$set))
      }
      # Activar o desactivar el comando usbrain en las terminales
      elseif ($path -eq '/api/clipath') {
        # El comando "usbrain" en cualquier terminal de ESTE PC: app\bin en el PATH del usuario (no se guarda en el pendrive)
        if ($m -eq 'PUT') { Set-CliPath ([bool](ConvertFrom-Json $body).on) }
        Send $ctx 200 (ConvertTo-Json -Compress @{ on = (Test-CliPath); exists = (Test-Path (Join-Path $CliBin 'usbrain.exe')) })
      }
      # Datos para la ventana "Acerca de"
      elseif ($path -eq '/api/about') {
        $wh = Get-ChildItem (Join-Path $Models 'whisper') -Filter '*.bin' -ErrorAction SilentlyContinue | Select-Object -First 1
        Send $ctx 200 (ConvertTo-Json -Compress @{ version = $AppVersion; kobold = (Get-KoboldVersion); whisper = $(if ($wh) { $wh.Name }); free = (Get-FreeBytes $Root)
          models = @(Get-Models | Where-Object source -eq 'usb' | ForEach-Object { $_.name }) })
      }
      # Ultima version de KoboldCpp publicada en GitHub (version sin CUDA)
      elseif ($path -eq '/api/kobold/latest') {
        try { $rel = Invoke-RestMethod 'https://api.github.com/repos/LostRuins/koboldcpp/releases/latest' -TimeoutSec 20 -UserAgent 'USBrain' }
        catch { Send $ctx 502 '{"error":"No se ha podido consultar GitHub. Revisa la conexion a internet."}'; continue }
        $a = $rel.assets | Where-Object name -eq 'koboldcpp-nocuda.exe' | Select-Object -First 1
        Send $ctx 200 (ConvertTo-Json -Compress @{ latest = "$($rel.tag_name)".TrimStart('v'); current = (Get-KoboldVersion); size = $a.size; date = "$($rel.published_at)" })
      }
      # Descargar la ultima version del motor; se cambia cuando no hay modelo cargado
      elseif ($path -eq '/api/kobold/update' -and $m -eq 'POST') {
        if ($script:proc -and -not $script:proc.HasExited) { Send $ctx 400 '{"error":"Cierra el modelo antes de actualizar el motor."}'; continue }
        if ($script:koboldUpd -and $script:koboldUpd.state -in 'down', 'verify') { Send $ctx 400 '{"error":"Ya se esta descargando."}'; continue }
        try { $rel = Invoke-RestMethod 'https://api.github.com/repos/LostRuins/koboldcpp/releases/latest' -TimeoutSec 20 -UserAgent 'USBrain' }
        catch { Send $ctx 502 '{"error":"No se ha podido consultar GitHub."}'; continue }
        $a = $rel.assets | Where-Object name -eq 'koboldcpp-nocuda.exe' | Select-Object -First 1
        if (-not $a) { Send $ctx 502 '{"error":"No se encuentra el archivo del motor en la ultima version."}'; continue }
        if ((Get-FreeBytes $Root) -lt $a.size + 50MB) { Send $ctx 400 '{"error":"No hay espacio en el pendrive para descargar el motor."}'; continue }
        $id = 'motor' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        $job = [hashtable]::Synchronized(@{ id = $id; repo = 'LostRuins/koboldcpp'; file = "koboldcpp $($rel.tag_name)"; dest = 'Pendrive'; total = [long]$a.size; done = [long]0
          state = 'down'; error = ''; cancel = $false; seen = $false; sha = ("$($a.digest)" -replace '^sha256:', ''); version = "$($rel.tag_name)".TrimStart('v') })
        $script:dl[$id] = $job; $script:koboldUpd = $job
        $ps = [powershell]::Create().AddScript($DlScript).AddArgument($job).AddArgument($a.browser_download_url).AddArgument((Join-Path $Root 'koboldcpp.new.exe'))
        [void]$ps.BeginInvoke()
        $script:proxies = @($script:proxies | Where-Object { -not $_.InvocationStateInfo.State.ToString().EndsWith('ed') }) + $ps
        Send $ctx 200 '{"ok":true}'
      }
      # Carpetas de modelos del PC: GET las devuelve con sugerencias, PUT las guarda
      elseif ($path -eq '/api/config') {
        if ($m -eq 'PUT') {
          $dirs = @((ConvertFrom-Json $body).modelDirs | Where-Object { $_ -is [string] -and $_.Trim() } | ForEach-Object { $_.Trim() } | Select-Object -Unique)
          Set-ConfigValue 'modelDirs' $dirs
          [void](Get-Models -Fresh)
        }
        $cfg = Get-Config
        $mlist = @(Get-Models)   # ojo: no llamarla $models (PowerShell no distingue mayusculas y pisaria $Models)
        $dirs = @(@($cfg.modelDirs) | Where-Object { $_ } | ForEach-Object { $d = $_
          [pscustomobject]@{ path = $d; exists = (Test-Path -LiteralPath $d -PathType Container); count = @($mlist | Where-Object { $_.source -eq 'pc' -and $_.path.StartsWith($d, [StringComparison]::OrdinalIgnoreCase) }).Count } })
        $sugg = @(Get-SuggestedDirs | Where-Object { $_.path -notin @($cfg.modelDirs) })
        Send $ctx 200 (ConvertTo-Json -Compress -Depth 4 @{ dirs = $dirs; suggested = $sugg })
      }
      # Sacar el texto de un .docx adjuntado
      elseif ($path -eq '/api/extract' -and $m -eq 'POST') {
        # Texto de un .docx (es un zip; el texto esta en word/document.xml). Llega en base64 desde la pagina.
        $j = ConvertFrom-Json $body
        $zip = New-Object IO.Compression.ZipArchive (New-Object IO.MemoryStream (, [Convert]::FromBase64String($j.data)))
        $entry = $zip.GetEntry('word/document.xml')
        if (-not $entry) { Send $ctx 400 '{"error":"No parece un documento de Word (.docx)"}'; continue }
        $xml = (New-Object IO.StreamReader($entry.Open(), $Utf8)).ReadToEnd()
        $xml = $xml -replace '</w:p>', "`n" -replace '<w:tab/>', "`t" -replace '<w:br/>', "`n" -replace '<[^>]+>', ''
        $text = [Net.WebUtility]::HtmlDecode($xml).Trim()
        Send $ctx 200 (ConvertTo-Json -Compress @{ text = $text })
      }
      # Cerrar el modelo
      elseif ($path -eq '/api/unload' -and $m -eq 'POST') {
        if ($script:online) { $script:online = $null } else { Stop-Kobold }
        Send $ctx 200 '{"ok":true}'
      }
      # Exportar un chat a Word
      elseif ($path -eq '/api/export/docx' -and $m -eq 'POST') {
        $j = ConvertFrom-Json $body
        Send $ctx 200 (ConvertTo-Json -Compress @{ data = (New-Docx "$($j.title)" $j.items) })
      }
      # Buscar en el historial de chats
      elseif ($path -eq '/api/chats/search') {
        $q = "$($req.QueryString['q'])".Trim()
        if ($q.Length -lt 2) { Send $ctx 200 '[]'; continue }
        Send $ctx 200 (ConvertTo-Json -Compress -Depth 5 -InputObject @(Search-Chats $q))
      }
      # Lista de chats (id, titulo y fecha), del mas reciente al mas antiguo
      elseif ($path -eq '/api/chats') {
        # ponytail: lee todos los archivos en cada listado; vale hasta miles de chats
        $list = @(Get-ChildItem $Chats -Filter *.json | ForEach-Object {
          $c = [IO.File]::ReadAllText($_.FullName, $Utf8) | ConvertFrom-Json
          [pscustomobject]@{ id = $c.id; title = $c.title; updated = $c.updated }
        } | Sort-Object updated -Descending)
        Send $ctx 200 (ConvertTo-Json -Compress -InputObject $list)
      }
      elseif ($path -match '^/api/(perfiles|proyectos|plantillas)$') {   # pocos y pequenos: se devuelven enteros
        $list = @(Get-ChildItem (Join-Path $Root $Matches[1]) -Filter *.json | ForEach-Object {
          $o = [IO.File]::ReadAllText($_.FullName, $Utf8) | ConvertFrom-Json
          if ($o.path) { $o | Add-Member -NotePropertyName exists -NotePropertyValue (Test-Path -LiteralPath $o.path -PathType Container) }
          $o } | Sort-Object name)
        Send $ctx 200 (ConvertTo-Json -Compress -Depth 5 -InputObject $list)
      }
      # Guardar una copia de seguridad
      elseif ($path -eq '/api/backup' -and $m -eq 'POST') {
        # Copia de seguridad: un .zip con tus datos (sin modelos) donde elijas
        Add-Type -AssemblyName System.Windows.Forms
        $owner = New-Object Windows.Forms.Form -Property @{ TopMost = $true; ShowInTaskbar = $false; Opacity = 0 }
        $owner.Show(); $owner.Activate()
        $dlg = New-Object Windows.Forms.SaveFileDialog -Property @{ Title = 'Guardar copia de seguridad de USBrain'; Filter = 'Copia de USBrain (*.zip)|*.zip'
          FileName = 'USBrain-copia-' + (Get-Date -Format 'yyyy-MM-dd') + '.zip'; InitialDirectory = [Environment]::GetFolderPath('MyDocuments') }
        $dest = if ($dlg.ShowDialog($owner) -eq 'OK') { $dlg.FileName } else { $null }
        $owner.Close()
        if (-not $dest) { Send $ctx 200 '{"cancelled":true}'; continue }
        Backup-Data $dest
        Send $ctx 200 (ConvertTo-Json -Compress @{ path = $dest; size = (Get-Item $dest).Length })
      }
      # Restaurar una copia de seguridad (antes se guarda lo actual en copias\)
      elseif ($path -eq '/api/restore' -and $m -eq 'POST') {
        if ($script:proc -and -not $script:proc.HasExited) { Send $ctx 409 '{"error":"Cierra el modelo antes de restaurar una copia."}'; continue }
        Add-Type -AssemblyName System.Windows.Forms
        $owner = New-Object Windows.Forms.Form -Property @{ TopMost = $true; ShowInTaskbar = $false; Opacity = 0 }
        $owner.Show(); $owner.Activate()
        $dlg = New-Object Windows.Forms.OpenFileDialog -Property @{ Title = 'Elige la copia de USBrain que quieres restaurar'; Filter = 'Copia de USBrain (*.zip)|*.zip'
          InitialDirectory = [Environment]::GetFolderPath('MyDocuments') }
        $src = if ($dlg.ShowDialog($owner) -eq 'OK') { $dlg.FileName } else { $null }
        $owner.Close()
        if (-not $src) { Send $ctx 200 '{"cancelled":true}'; continue }
        $r = Restore-Data $src
        if ($r.error) { Send $ctx 400 (ConvertTo-Json -Compress $r) } else { Send $ctx 200 (ConvertTo-Json -Compress $r) }
      }
      elseif ($path -eq '/api/pickfolder' -and $m -eq 'POST') {
        # Selector de carpetas de Windows, siempre encima de la ventana del chat
        Add-Type -AssemblyName System.Windows.Forms
        $owner = New-Object Windows.Forms.Form -Property @{ TopMost = $true; ShowInTaskbar = $false; Opacity = 0 }
        $owner.Show(); $owner.Activate()
        $dlg = New-Object Windows.Forms.FolderBrowserDialog -Property @{ Description = 'Elige la carpeta del proyecto'; ShowNewFolderButton = $true }
        $picked = if ($dlg.ShowDialog($owner) -eq 'OK') { $dlg.SelectedPath } else { $null }
        $owner.Close()
        Send $ctx 200 (ConvertTo-Json -Compress @{ path = $picked })
      }
      # Archivos de un proyecto (ver Invoke-Fs)
      elseif ($path -eq '/api/fs' -and $m -eq 'POST') {
        $j = ConvertFrom-Json $body
        $r = Invoke-Fs $j
        if ($r.error) { Send $ctx 400 (ConvertTo-Json -Compress @{ error = $r.error }) } else { Send $ctx 200 (ConvertTo-Json -Compress -Depth 4 $r) }
      }
      # Un chat, perfil, proyecto o plantilla: leer, guardar o borrar
      elseif ($path -match '^/api/(chats|perfiles|proyectos|plantillas)/([a-z0-9]+)$') {
        $file = Join-Path (Join-Path $Root $Matches[1]) "$($Matches[2]).json"   # id solo [a-z0-9]: sin rutas raras
        switch ($m) {
          'GET'    { if (Test-Path $file) { Send $ctx 200 ([IO.File]::ReadAllText($file, $Utf8)) } else { Send $ctx 404 '{"error":"no existe"}' } }
          'PUT'    { ConvertFrom-Json $body | Out-Null; [IO.File]::WriteAllText($file, $body, $Utf8); Send $ctx 200 '{"ok":true}' }
          'DELETE' { Remove-Item $file -ErrorAction SilentlyContinue; Send $ctx 200 '{"ok":true}' }
        }
      }
      # Apagar el servidor
      elseif ($path -eq '/api/quit') {
        Send $ctx 200 '{"ok":true}'; break
      }
      # Cualquier otra ruta: no existe
      else { Send $ctx 404 '{"error":"no encontrado"}' }
    # Cualquier error dentro de una peticion se devuelve a la pagina sin tumbar el servidor
    } catch {
      Write-Host "Error: $_"
      try { Send $ctx 500 (ConvertTo-Json -Compress @{ error = "$_" }) } catch {}
    }
  }
# Al apagar el servidor se cierra tambien el motor
} finally { Stop-Kobold; $l.Stop() }
