<#
.SYNOPSIS
  Trae las actividades de Strava vía API y actualiza activities.json (y, opcionalmente,
  los datos embebidos en index.html / graficos.html).

.DESCRIPTION
  Reproduce el flujo usado para construir este dashboard:
    1. Intercambia un refresh token (o un código de autorización la primera vez) por un access token.
    2. Pagina GET /athlete/activities hasta traer todas las actividades.
    3. Mapea los campos de Strava a un esquema compacto (id,d,n,t,es,dm,vm,va,eg,ha,hm,cd,wt).
    4. Extrae las rutas (summary_polyline) para el mapa de calor, quitando los tramos
       cercanos a los puntos de salida/llegada.
    5. Escribe activities.json y routes.json y, si se pide, sustituye los bloques de datos
       embebidos en los HTML del dashboard.

  Requiere una app registrada en https://www.strava.com/settings/api
  (Authorization Callback Domain = "localhost").

.PARAMETER ClientId
  Client ID de tu app de Strava.

.PARAMETER ClientSecret
  Client Secret de tu app de Strava. Nunca lo guardes en este repositorio.

.PARAMETER RefreshToken
  Refresh token de una autorización previa. Si lo tienes, no hace falta -AuthCode.

.PARAMETER AuthCode
  Código de autorización de un solo uso (parámetro "code" de la URL de redirección),
  solo necesario la primera vez. Genera la URL de autorización con:
    https://www.strava.com/oauth/authorize?client_id=TU_CLIENT_ID&redirect_uri=http%3A%2F%2Flocalhost&response_type=code&scope=activity:read_all&approval_prompt=auto

.PARAMETER UpdateDashboards
  Si se indica, además de escribir activities.json, sustituye los datos embebidos
  en index.html y graficos.html (deben estar en la misma carpeta).

.PARAMETER PrivacyMeters
  Tamaño (m) de la rejilla con la que se ocultan salidas y llegadas en el mapa de calor.
  Cada una borra un cuadrado de 2x2 celdas, de modo que siempre queda oculto al menos
  PrivacyMeters/2 a su alrededor. Por defecto 500. Con 0 se publica la ruta completa.

.PARAMETER IncludePrivateRoutes
  Incluye también en el mapa de calor las rutas de actividades visibles "solo para ti"
  en Strava. Por defecto se omiten.

.EXAMPLE
  # Primera vez (con el código de la URL de autorización):
  ./fetch_strava_activities.ps1 -ClientId 12345 -ClientSecret xxxx -AuthCode abc123 -UpdateDashboards

.EXAMPLE
  # Actualizaciones posteriores (ya tienes refresh token):
  ./fetch_strava_activities.ps1 -ClientId 12345 -ClientSecret xxxx -RefreshToken yyyy -UpdateDashboards
#>

param(
  [Parameter(Mandatory=$true)][string]$ClientId,
  [Parameter(Mandatory=$true)][string]$ClientSecret,
  [string]$RefreshToken,
  [string]$AuthCode,
  [string]$RedirectUri = "http://localhost",
  [switch]$UpdateDashboards,
  [ValidateRange(0,5000)][int]$PrivacyMeters = 500,
  [switch]$IncludePrivateRoutes
)

$ErrorActionPreference = "Stop"

if (-not $RefreshToken -and -not $AuthCode) {
  $encodedRedirect = [uri]::EscapeDataString($RedirectUri)
  Write-Host "No se ha dado -RefreshToken ni -AuthCode. Abre esta URL, autoriza, y pasa el 'code' de la redirección como -AuthCode:"
  Write-Host "https://www.strava.com/oauth/authorize?client_id=$ClientId&redirect_uri=$encodedRedirect&response_type=code&scope=activity:read_all&approval_prompt=auto"
  exit 1
}

# --- 1. Obtener access token ---
if ($RefreshToken) {
  $tokenResp = Invoke-RestMethod -Method Post -Uri "https://www.strava.com/oauth/token" -Body @{
    client_id     = $ClientId
    client_secret = $ClientSecret
    refresh_token = $RefreshToken
    grant_type    = "refresh_token"
  }
} else {
  $tokenResp = Invoke-RestMethod -Method Post -Uri "https://www.strava.com/oauth/token" -Body @{
    client_id     = $ClientId
    client_secret = $ClientSecret
    code          = $AuthCode
    grant_type    = "authorization_code"
  }
  Write-Host "Guarda este refresh_token para futuras ejecuciones (no lo subas a git):"
  Write-Host $tokenResp.refresh_token
}

$accessToken = $tokenResp.access_token
Write-Host "Autenticado como $($tokenResp.athlete.firstname) $($tokenResp.athlete.lastname) (id $($tokenResp.athlete.id))"

# --- 2. Paginar /athlete/activities ---
$headers = @{ Authorization = "Bearer $accessToken" }
$all = @()
$page = 1
do {
  $batch = Invoke-RestMethod -Uri "https://www.strava.com/api/v3/athlete/activities?per_page=200&page=$page" -Headers $headers
  $all += $batch
  Write-Host "Página $page -> $($batch.Count) actividades"
  $page++
} while ($batch.Count -gt 0)

Write-Host "Total actividades: $($all.Count)"

# --- 3. Mapear al esquema compacto del dashboard ---
$typeMap = @{
  "Run"="Carrera"; "TrailRun"="Carrera"; "VirtualRun"="Carrera";
  "Ride"="Bicicleta"; "MountainBikeRide"="Bicicleta"; "GravelRide"="Bicicleta"; "EBikeRide"="Bicicleta"; "VirtualRide"="Bicicleta"; "EMountainBikeRide"="Bicicleta"; "Velomobile"="Bicicleta"; "Handcycle"="Bicicleta";
  "Hike"="Senderismo";
  "Walk"="Caminata";
  "AlpineSki"="Esquí alpino"; "BackcountrySki"="Esquí alpino"; "NordicSki"="Esquí alpino"; "Snowboard"="Esquí alpino";
  "Workout"="Entrenamiento"; "WeightTraining"="Entrenamiento"; "Yoga"="Entrenamiento"; "Crossfit"="Entrenamiento"; "StairStepper"="Entrenamiento"; "Elliptical"="Entrenamiento"; "HighIntensityIntervalTraining"="Entrenamiento"; "Pilates"="Entrenamiento"
}
function Map-Type($sportType, $type) {
  $key = if ($sportType) { $sportType } else { $type }
  if ($typeMap.ContainsKey($key)) { return $typeMap[$key] }
  return $key
}

$mapped = foreach ($a in $all) {
  # PowerShell 7 (p.ej. GitHub Actions) puede deserializar start_date como [datetime] en vez de
  # dejarlo como string; PowerShell 5.1 (Windows local) no lo hace. Si se deja que -replace haga
  # la conversión implícita a string, el resultado sale formateado según la cultura del sistema
  # (p.ej. "01/01/2015" en vez de "2015-01-01"), corrompiendo la fecha para el resto de la app.
  # Se fuerza aquí un formato ISO 8601 estable sin importar el tipo ni la cultura del entorno.
  $rawDate = $a.start_date
  $d = if ($rawDate -is [datetime]) {
    $rawDate.ToString("yyyy-MM-ddTHH:mm:ss", [System.Globalization.CultureInfo]::InvariantCulture)
  } else {
    [string]$rawDate -replace 'Z$',''
  }
  [PSCustomObject]@{
    id = $a.id
    d  = $d
    n  = $a.name
    t  = Map-Type $a.sport_type $a.type
    es = if ($a.elapsed_time) { [double]$a.elapsed_time } else { 0 }
    dm = if ($a.distance) { [double]$a.distance } else { 0 }
    vm = if ($a.max_speed) { [double]$a.max_speed } else { 0 }
    va = if ($a.average_speed) { [double]$a.average_speed } else { 0 }
    eg = if ($a.total_elevation_gain) { [double]$a.total_elevation_gain } else { 0 }
    ha = if ($a.average_heartrate) { [double]$a.average_heartrate } else { 0 }
    hm = if ($a.max_heartrate) { [double]$a.max_heartrate } else { 0 }
    cd = if ($a.average_cadence) { [double]$a.average_cadence } else { 0 }
    wt = if ($a.average_watts) { [double]$a.average_watts } else { 0 }
  }
}
$mapped = $mapped | Sort-Object d

$outPath = Join-Path $PSScriptRoot "activities.json"
$json = $mapped | ConvertTo-Json -Depth 3 -Compress
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($outPath, $json, $utf8NoBom)
Write-Host "Escrito $outPath ($($mapped.Count) actividades)"

# --- 4. Rutas para el mapa de calor (summary_polyline, ya incluida en el listado) ---
$inv = [System.Globalization.CultureInfo]::InvariantCulture

# Polilínea codificada -> lista plana de enteros lat,lng,lat,lng... en 1e-5 grados
function ConvertFrom-Polyline([string]$s) {
  $out = New-Object System.Collections.Generic.List[int]
  $i = 0; $lat = 0; $lng = 0; $isLat = $true
  while ($i -lt $s.Length) {
    $shift = 0; $res = 0
    do {
      $b = [int]$s[$i] - 63; $i++
      $res = $res -bor (($b -band 31) -shl $shift); $shift += 5
    } while ($b -ge 32)
    $delta = if ($res -band 1) { -bnot ($res -shr 1) } else { $res -shr 1 }
    if ($isLat) { $lat += $delta; $out.Add($lat) } else { $lng += $delta; $out.Add($lng) }
    $isLat = -not $isLat
  }
  return ,$out
}
function ConvertTo-Polyline($pts) {
  $sb = New-Object System.Text.StringBuilder
  $prev = @(0, 0)
  for ($i = 0; $i -lt $pts.Count; $i++) {
    $v = $pts[$i] - $prev[$i % 2]; $prev[$i % 2] = $pts[$i]
    $v = if ($v -lt 0) { -bnot ($v -shl 1) } else { $v -shl 1 }
    while ($v -ge 32) { [void]$sb.Append([char](($v -band 31) + 95)); $v = $v -shr 5 }
    [void]$sb.Append([char]($v + 63))
  }
  return $sb.ToString()
}

# Los cuadrados ocultos se centran en vértices de una rejilla fija, no en el punto de salida:
# si se centrasen en él, el centro del hueco en el mapa delataría el domicilio.
$latStep = $PrivacyMeters / 1.1132   # en 1e-5 grados
function Get-LngStep([int]$latIdx) {
  return $latStep / [Math]::Max(0.01, [Math]::Cos($latIdx * $latStep / 1e5 * [Math]::PI / 180))
}
function Get-Vertex([int]$lat, [int]$lng) {
  $r = [int][Math]::Round($lat / $latStep)
  return "$r,$([int][Math]::Round($lng / (Get-LngStep $r)))"
}
function Test-Hidden([int]$lat, [int]$lng, $zones) {
  $r0 = [int][Math]::Floor($lat / $latStep)
  foreach ($r in $r0, ($r0 + 1)) {
    $c0 = [int][Math]::Floor($lng / (Get-LngStep $r))
    if ($zones.Contains("$r,$c0") -or $zones.Contains("$r,$($c0 + 1)")) { return $true }
  }
  return $false
}

$decoded = [ordered]@{}
$ends = @{}
$starts = @{}
foreach ($a in $all) {
  if (-not $a.map -or -not $a.map.summary_polyline) { continue }
  $pts = ConvertFrom-Polyline $a.map.summary_polyline
  if ($pts.Count -lt 4) { continue }
  $id = ([long]$a.id).ToString($inv)
  if ($PrivacyMeters -gt 0) {
    $ends[$id] = @((Get-Vertex $pts[0] $pts[1]), (Get-Vertex $pts[$pts.Count - 2] $pts[$pts.Count - 1])) | Select-Object -Unique
    foreach ($k in $ends[$id]) { $starts[$k] = 1 + $starts[$k] }
  }
  # Las actividades privadas cuentan para detectar zonas habituales, pero no se publican
  if (-not $IncludePrivateRoutes -and ($a.private -or $a.visibility -eq "only_me")) { continue }
  $decoded[$id] = $pts
}
# Salida/llegada en 3 o más actividades = zona habitual (casa, trabajo...): se oculta en todas las rutas
$common = @($starts.Keys | Where-Object { $starts[$_] -ge 3 })

$routes = [ordered]@{}
foreach ($id in ($decoded.Keys | Sort-Object { [long]$_ })) {
  $pts = $decoded[$id]
  $zones = New-Object System.Collections.Generic.HashSet[string]
  if ($PrivacyMeters -gt 0) { foreach ($k in $common + @($ends[$id])) { [void]$zones.Add($k) } }
  $segments = New-Object System.Collections.Generic.List[string]
  $seg = New-Object System.Collections.Generic.List[int]
  for ($i = 0; $i -lt $pts.Count; $i += 2) {
    if ($zones.Count -and (Test-Hidden $pts[$i] $pts[$i + 1] $zones)) {
      if ($seg.Count -ge 4) { $segments.Add((ConvertTo-Polyline $seg)) }
      $seg.Clear()
    } else { $seg.Add($pts[$i]); $seg.Add($pts[$i + 1]) }
  }
  if ($seg.Count -ge 4) { $segments.Add((ConvertTo-Polyline $seg)) }
  if ($segments.Count) { $routes[$id] = $segments.ToArray() }
}
$routesPath = Join-Path $PSScriptRoot "routes.json"
[System.IO.File]::WriteAllText($routesPath, (ConvertTo-Json $routes -Depth 3 -Compress), $utf8NoBom)
Write-Host "Escrito $routesPath ($($routes.Count) rutas)"

# --- 5. (Opcional) actualizar los HTML del dashboard ---
if ($UpdateDashboards) {
  $targets = @(
    @{ File = "index.html";    Marker = "raw-data-b64"; Data = $outPath },
    @{ File = "graficos.html"; Marker = "raw-data-b64"; Data = $outPath },
    @{ File = "graficos.html"; Marker = "routes-b64";   Data = $routesPath }
  )
  foreach ($t in $targets) {
    $htmlPath = Join-Path $PSScriptRoot $t.File
    if (-not (Test-Path $htmlPath)) { Write-Host "Aviso: no encontrado $htmlPath, se omite"; continue }
    $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($t.Data))
    $html = Get-Content -Path $htmlPath -Raw -Encoding UTF8
    $pattern = '(?<=<script id="' + $t.Marker + '" type="text/plain">)[^<]+(?=</script>)'
    if ($html -notmatch $pattern) { Write-Host "Aviso: marcador $($t.Marker) no encontrado en $($t.File)"; continue }
    $newHtml = [regex]::Replace($html, $pattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $b64 })
    [System.IO.File]::WriteAllText($htmlPath, $newHtml, $utf8NoBom)
    Write-Host "Actualizado $($t.File) ($($t.Marker))"
  }
}
