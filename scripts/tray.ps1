param(
    [string]$ProjectRoot,
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$SelfTest,
    [switch]$NoAutoStart,
    [switch]$ShowDashboard
)

$ErrorActionPreference = 'Stop'

if (-not $ProjectRoot) {
    $ProjectRoot = Split-Path -Parent $PSScriptRoot
}
$ProjectRoot = (Resolve-Path $ProjectRoot).Path

$dataDir = Join-Path $ProjectRoot 'data'
$logDir = Join-Path $dataDir 'logs'
$lockFile = Join-Path $dataDir 'bridge.lock'
$statusFile = Join-Path $dataDir 'status.json'
$bridgeLog = Join-Path $logDir 'bridge.log'
$trayLog = Join-Path $logDir 'tray.log'
$vbsPath = Join-Path $PSScriptRoot 'tray.vbs'
$startupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'ConnectAgentToTelegram.lnk'

New-Item -ItemType Directory -Force -Path $logDir | Out-Null

function Write-TrayLog([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 's'), $Message
    Add-Content -Path $trayLog -Value $line -Encoding UTF8
}

function Resolve-NodePath {
    $candidates = @()
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }
    $candidates += (Join-Path $env:ProgramFiles 'nodejs\node.exe')

    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path $candidate)) { return $candidate }
    }
    throw 'No encuentro node.exe. Instala Node.js o anadelo al PATH.'
}

function Get-BridgePid {
    if (-not (Test-Path $lockFile)) { return $null }
    try {
        $info = Get-Content -Path $lockFile -Raw | ConvertFrom-Json
    } catch {
        return $null
    }
    if (-not $info.pid) { return $null }
    $process = Get-Process -Id $info.pid -ErrorAction SilentlyContinue
    if ($process) { return [int]$info.pid }
    return $null
}

function Start-Bridge {
    if (Get-BridgePid) { return }
    $node = Resolve-NodePath

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $node
    $psi.Arguments = '--import tsx src/index.ts'
    $psi.WorkingDirectory = $ProjectRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    [System.Diagnostics.Process]::Start($psi) | Out-Null

    Write-TrayLog 'Puente arrancado'
}

function Stop-Bridge {
    $targetPid = Get-BridgePid
    if (-not $targetPid) {
        Remove-Item -Path $lockFile -ErrorAction SilentlyContinue
        return
    }

    & taskkill.exe /PID $targetPid /T /F 2>&1 | Out-Null
    for ($i = 0; $i -lt 24; $i++) {
        if (-not (Get-BridgePid)) { break }
        Start-Sleep -Milliseconds 250
    }
    Remove-Item -Path $lockFile -ErrorAction SilentlyContinue
    Write-TrayLog 'Puente detenido'
}

function Get-StatusText {
    $bridgePid = Get-BridgePid
    if ($bridgePid) { return "En ejecucion (PID $bridgePid)" }
    return 'Detenido'
}

function Get-BridgeStatus {
    if (-not (Test-Path $statusFile)) { return $null }
    try {
        return Get-Content -Path $statusFile -Raw | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Limit-Text([string]$Text, [int]$Max) {
    if (-not $Text) { return '' }
    $clean = ($Text -replace '\s+', ' ').Trim()
    if ($clean.Length -le $Max) { return $clean }
    # Los puntos suspensivos cuentan: recortar Max-3 y anadir '...' deja exactamente $Max.
    return $clean.Substring(0, $Max - 3) + '...'
}

# Describe que esta haciendo el puente ahora mismo, para el tooltip y el menu.
function Get-ActivityText {
    $status = Get-BridgeStatus
    if (-not $status) { return 'En espera de ordenes' }

    if ($status.state -eq 'transcribing') {
        return 'Transcribiendo audio'
    }

    $current = $status.current
    if (-not $current) {
        if ($status.queue -gt 0) { return ("{0} orden(es) en cola" -f $status.queue) }

        $workingSessions = @()
        if ($status.sessions) {
            $workingSessions = @($status.sessions | Where-Object { $_.state -eq 'working' })
        }
        if ($workingSessions.Count -gt 0) {
            $first = $workingSessions[0]
            $title = $first.title
            if (-not $title) { $title = $first.id }
            return "Otra sesion trabajando: $(Limit-Text $title 38)"
        }
        return 'En espera de ordenes'
    }

    $elapsed = Format-Elapsed $current.startedAt
    $suffix = ''
    if ($elapsed) { $suffix = " ($elapsed)" }

    switch ($current.state) {
        'replying' { return "Enviando respuesta$suffix" }
        default { return "Agente trabajando$suffix`: $(Limit-Text $current.prompt 45)" }
    }
}

function Format-Elapsed([double]$FromMs) {
    if (-not $FromMs -or $FromMs -le 0) { return '' }
    $seconds = [int]((([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) - $FromMs) / 1000)
    if ($seconds -lt 60) { return ('{0}s' -f $seconds) }
    return ('{0}m {1}s' -f [math]::Floor($seconds / 60), ($seconds % 60))
}

function Format-Duration([double]$Ms) {
    if (-not $Ms) { return '-' }
    $seconds = [int]($Ms / 1000)
    if ($seconds -lt 60) { return ('{0}s' -f $seconds) }
    return ('{0}m {1}s' -f [math]::Floor($seconds / 60), ($seconds % 60))
}

# Procesos del agente: los que publica el puente (con su orden) y los que corren fuera
# (terminal del IDE). La consulta CIM es lenta (~200 ms), asi que se cachea unos segundos.
$script:procCache = @()
$script:procCacheAt = 0

function Get-ExternalAgentProcesses($Matchers) {
    # Se usan los mismos criterios que el puente: ruta exacta para los binarios absolutos
    # y nombre para los que estan en el PATH. Asi Devin.exe (la app de escritorio) no
    # aparece nunca: se llama igual que el CLI y matarla rompe el IDE.
    $names = @()
    $paths = @()
    if ($Matchers) {
        if ($Matchers.names) { $names = @($Matchers.names | ForEach-Object { ([string]$_).ToLower() }) }
        if ($Matchers.paths) { $paths = @($Matchers.paths | ForEach-Object { ([string]$_).ToLower() }) }
    }
    if ($names.Count -eq 0 -and $paths.Count -eq 0) {
        $names = @('opencode', 'opencode.exe', 'codex', 'codex.exe', 'claude', 'claude.exe')
        $cli = Join-Path $env:LOCALAPPDATA 'devin\cli\bin\devin.exe'
        $paths = @($cli.ToLower())
    }

    try {
        $rows = Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            if (-not $_.Name) { return $false }
            $exe = ''
            if ($_.ExecutablePath) { $exe = $_.ExecutablePath.ToLower() }
            if ($exe -and $exe.Contains('\programs\devin\')) { return $false }
            ($names -contains $_.Name.ToLower()) -or ($exe -and ($paths -contains $exe))
        }
        foreach ($row in $rows) {
            $started = 0
            try { $started = ([DateTimeOffset]$row.CreationDate).ToUnixTimeMilliseconds() } catch { $started = 0 }
            [pscustomobject]@{
                pid       = [int]$row.ProcessId
                label     = ([string]$row.Name) -replace '\.exe$', ''
                prompt    = ''
                startedAt = $started
                source    = 'external'
            }
        }
    } catch {
        @()
    }
}

function Get-AgentProcesses($Status) {
    $tracked = @()
    if ($Status -and $Status.processes) { $tracked = @($Status.processes) }

    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if (($now - $script:procCacheAt) -gt 5000) {
        $script:procCache = @(Get-ExternalAgentProcesses $(if ($Status) { $Status.processMatchers } else { $null }))
        $script:procCacheAt = $now
    }

    $trackedPids = @($tracked | ForEach-Object { [int]$_.pid })
    $external = @($script:procCache | Where-Object { $trackedPids -notcontains [int]$_.pid })
    return @($tracked) + @($external)
}

function Stop-AgentProcess([int]$TargetPid) {
    & taskkill.exe /PID $TargetPid /T /F 2>&1 | Out-Null
    $script:procCacheAt = 0
    return ($LASTEXITCODE -eq 0)
}

# Detiene el proceso seleccionado en el panel (boton, menu contextual o doble clic).
function Stop-SelectedProcess {
    try {
        $listView = $script:dashList
        if (-not $listView) { return }
        $selected = $listView.SelectedItems
        if ($selected.Count -ne 1 -or -not $selected[0].Tag) { return }

        $targetPid = [int]$selected[0].Tag
        $detail = Limit-Text $selected[0].Text 120
        $question = "Detener el proceso $targetPid?`n`n$detail`n`nSe pierde el trabajo en curso de esa orden."
        $answer = [System.Windows.Forms.MessageBox]::Show(
            $question, 'ConnectAgentToTelegram', 'YesNo', 'Warning')
        if ($answer -ne 'Yes') { return }

        $ok = Stop-AgentProcess $targetPid
        if ($ok) {
            Write-TrayLog ("Proceso $targetPid detenido desde el panel")
        } else {
            Write-TrayLog ("No pude detener el proceso $targetPid")
        }
        $script:dashSelectedPid = $null
        if ($script:dashRefresh) { & $script:dashRefresh }
        Update-Ui
    } catch {
        Write-TrayLog ("Error deteniendo el proceso: " + $_)
    }
}

function Get-TaskStateLabel([string]$State) {
    switch ($State) {
        'queued' { return 'En cola' }
        'working' { return 'Trabajando' }
        'replying' { return 'Respondiendo' }
        'done' { return 'Completada' }
        'error' { return 'Error' }
        default { return $State }
    }
}

function Get-TaskStateColor([string]$State) {
    switch ($State) {
        'done' { return [System.Drawing.Color]::FromArgb(39, 174, 96) }
        'error' { return [System.Drawing.Color]::FromArgb(192, 57, 43) }
        'working' { return [System.Drawing.Color]::FromArgb(211, 84, 0) }
        'replying' { return [System.Drawing.Color]::FromArgb(41, 128, 185) }
        default { return [System.Drawing.Color]::FromArgb(127, 140, 141) }
    }
}

# Estado de una sesion de Devin tal y como lo publica el puente en status.json.
function Get-SessionStateLabel($Session) {
    if ($Session.state -eq 'working') { return 'Trabajando' }
    return 'En pausa'
}

function Get-SessionStateColor($Session) {
    if ($Session.state -eq 'working') { return [System.Drawing.Color]::FromArgb(211, 84, 0) }
    return [System.Drawing.Color]::FromArgb(127, 140, 141)
}

function New-DotIcon([System.Drawing.Color]$Color) {
    $bitmap = New-Object System.Drawing.Bitmap 16, 16
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $graphics.Clear([System.Drawing.Color]::Transparent)
    $brush = New-Object System.Drawing.SolidBrush $Color
    $graphics.FillEllipse($brush, 1, 1, 13, 13)
    $brush.Dispose()
    $graphics.Dispose()
    $handle = $bitmap.GetHicon()
    return [System.Drawing.Icon]::FromHandle($handle)
}

function Install-Autostart {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($startupLnk)
    $shortcut.TargetPath = 'wscript.exe'
    $shortcut.Arguments = '"' + $vbsPath + '"'
    $shortcut.WorkingDirectory = $ProjectRoot
    $shortcut.Description = 'Puente Telegram -> Devin'
    $shortcut.IconLocation = "$env:SystemRoot\System32\shell32.dll,13"
    $shortcut.Save()
    Write-TrayLog 'Autostart instalado'
}

function Uninstall-Autostart {
    if (Test-Path $startupLnk) { Remove-Item $startupLnk -Force }
    Write-TrayLog 'Autostart eliminado'
}

# --- Modos sin interfaz -------------------------------------------------------

if ($Install) {
    Install-Autostart
    Write-Host "Autostart instalado: $startupLnk"
    exit 0
}

if ($Uninstall) {
    Uninstall-Autostart
    Write-Host 'Autostart eliminado.'
    exit 0
}

if ($SelfTest) {
    $longText = 'ConnectAgentToTelegram: Devin trabajando (1m 45s): revisa el modulo de pedidos y arregla la validacion del telefono'
    $short = Limit-Text $longText 60
    if ($short.Length -gt 60) {
        Write-Host ("SelfTest FALLO: el tooltip mide {0} caracteres (maximo 60)" -f $short.Length)
        exit 1
    }
    Write-Host ("SelfTest: tooltip recortado a {0} caracteres" -f $short.Length)

    Write-Host 'SelfTest: arrancando puente...'
    Start-Bridge
    Start-Sleep -Seconds 8
    $first = Get-BridgePid
    Write-Host ("SelfTest: PID tras arrancar = {0}" -f ($(if ($first) { $first } else { 'ninguno' })))

    Write-Host 'SelfTest: deteniendo...'
    Stop-Bridge
    Start-Sleep -Seconds 2
    $after = Get-BridgePid

    if (-not $first) { Write-Host 'SelfTest FALLO: no arranco'; exit 1 }
    if ($after) { Write-Host 'SelfTest FALLO: sigue vivo'; exit 1 }

    Write-Host 'SelfTest OK'
    exit 0
}

# --- Bandeja -----------------------------------------------------------------

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$mutex = New-Object System.Threading.Mutex($false, 'ConnectAgentToTelegramTray')
if (-not $mutex.WaitOne(0)) {
    Write-TrayLog 'Ya hay una bandeja en ejecucion; se cierra esta instancia'
    exit 0
}

$script:iconRunning = New-DotIcon ([System.Drawing.Color]::FromArgb(46, 204, 113))
$script:iconStopped = New-DotIcon ([System.Drawing.Color]::FromArgb(231, 76, 60))
$script:iconStarting = New-DotIcon ([System.Drawing.Color]::FromArgb(241, 196, 15))

$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Icon = $script:iconStopped
$notify.Text = 'ConnectAgentToTelegram: detenido'
$notify.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip

$statusItem = New-Object System.Windows.Forms.ToolStripMenuItem
$statusItem.Text = 'Estado: detenido'
$statusItem.Enabled = $false
[void]$menu.Items.Add($statusItem)

$activityItem = New-Object System.Windows.Forms.ToolStripMenuItem
$activityItem.Text = 'Ahora: en espera'
$activityItem.Enabled = $false
[void]$menu.Items.Add($activityItem)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$startItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Iniciar puente'
$stopItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Detener puente'
$restartItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Reiniciar puente'

[void]$menu.Items.Add($startItem)
[void]$menu.Items.Add($stopItem)
[void]$menu.Items.Add($restartItem)

$dashboardItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Ver actividad y procesos (doble clic)'
[void]$menu.Items.Add($dashboardItem)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$logItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Abrir log'
$folderItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Abrir carpeta del proyecto'
[void]$menu.Items.Add($logItem)
[void]$menu.Items.Add($folderItem)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$autostartItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Arrancar con Windows'
$autostartItem.CheckOnClick = $false
[void]$menu.Items.Add($autostartItem)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$exitItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Salir'
[void]$menu.Items.Add($exitItem)

$notify.ContextMenuStrip = $menu

$script:lastState = ''

function Update-Ui {
    $bridgePid = Get-BridgePid
    $running = [bool]$bridgePid

    if ($running) {
        $state = "En ejecucion (PID $bridgePid)"
        $activity = Get-ActivityText
        $notify.Icon = $script:iconRunning
        # NotifyIcon.Text admite 63 caracteres como maximo y lanza excepcion si se pasa.
        $notify.Text = Limit-Text "ConnectAgentToTelegram: $activity" 60
    } else {
        $state = 'Detenido'
        $activity = 'Sin actividad'
        $notify.Icon = $script:iconStopped
        $notify.Text = 'ConnectAgentToTelegram: detenido'
    }

    $statusItem.Text = "Estado: $state"
    $activityItem.Text = "Ahora: $activity"
    $startItem.Enabled = -not $running
    $stopItem.Enabled = $running
    $restartItem.Enabled = $running
    $autostartItem.Checked = Test-Path $startupLnk

    if ($script:lastState -and $script:lastState -ne $running) {
        if ($running) {
            $notify.ShowBalloonTip(3000, 'Puente iniciado', 'El puente Telegram -> Devin esta escuchando.', 'Info')
        } else {
            $notify.ShowBalloonTip(5000, 'Puente detenido', 'Revisa el log si no lo has parado tu.', 'Warning')
        }
    }
    $script:lastState = $running
}

$startItem.add_Click({
    try {
        $notify.Icon = $script:iconStarting
        Start-Bridge
        Start-Sleep -Milliseconds 1200
        Update-Ui
    } catch {
        Write-TrayLog ("Error al arrancar: " + $_)
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'ConnectAgentToTelegram') | Out-Null
    }
})

$stopItem.add_Click({
    try { Stop-Bridge; Update-Ui } catch { Write-TrayLog ("Error al detener: " + $_) }
})

$restartItem.add_Click({
    try {
        Stop-Bridge
        Start-Sleep -Milliseconds 500
        Start-Bridge
        Start-Sleep -Milliseconds 1200
        Update-Ui
    } catch { Write-TrayLog ("Error al reiniciar: " + $_) }
})

$dashboardItem.add_Click({ Show-Dashboard })

$logItem.add_Click({
    if (Test-Path $bridgeLog) { Start-Process notepad.exe $bridgeLog } else { [System.Windows.Forms.MessageBox]::Show('Todavia no hay log.', 'ConnectAgentToTelegram') | Out-Null }
})

$folderItem.add_Click({ Start-Process explorer.exe $ProjectRoot })

$autostartItem.add_Click({
    try {
        if (Test-Path $startupLnk) { Uninstall-Autostart } else { Install-Autostart }
        Update-Ui
    } catch { Write-TrayLog ("Error con autostart: " + $_) }
})

$exitItem.add_Click({
    Stop-Bridge
    $notify.Visible = $false
    $notify.Dispose()
    [System.Windows.Forms.Application]::Exit()
})

$script:dash = $null

function Show-Dashboard {
    if ($script:dashForm -and -not $script:dashForm.IsDisposed) {
        $script:dashForm.Activate()
        return
    }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'ConnectAgentToTelegram - actividad y procesos'
    $form.ClientSize = New-Object System.Drawing.Size 780, 430
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object System.Drawing.Font 'Segoe UI', 9
    $form.MinimumSize = New-Object System.Drawing.Size 640, 320

    $header = New-Object System.Windows.Forms.Label
    $header.Location = New-Object System.Drawing.Point 10, 8
    $header.Size = New-Object System.Drawing.Size 760, 40
    $header.Anchor = 'Top,Left,Right'
    $form.Controls.Add($header)

    $list = New-Object System.Windows.Forms.ListView
    $list.Location = New-Object System.Drawing.Point 10, 52
    $list.Size = New-Object System.Drawing.Size 760, 320
    $list.Anchor = 'Top,Bottom,Left,Right'
    $list.View = 'Details'
    $list.FullRowSelect = $true
    $list.GridLines = $true
    $list.ShowGroups = $true
    [void]$list.Columns.Add('Orden', 420)
    [void]$list.Columns.Add('Estado', 110)
    [void]$list.Columns.Add('Tiempo', 90)
    [void]$list.Columns.Add('Sesion', 120)
    $groupActive = New-Object System.Windows.Forms.ListViewGroup 'Tareas en curso'
    $groupRecent = New-Object System.Windows.Forms.ListViewGroup 'Tareas recientes'
    $groupProcs = New-Object System.Windows.Forms.ListViewGroup 'Sesiones del agente (IDE y CLI)'
    $groupAgentProcs = New-Object System.Windows.Forms.ListViewGroup 'Procesos del agente en marcha'
    [void]$list.Groups.Add($groupActive)
    [void]$list.Groups.Add($groupRecent)
    [void]$list.Groups.Add($groupProcs)
    [void]$list.Groups.Add($groupAgentProcs)
    $form.Controls.Add($list)

    # Menu contextual de la lista: detener el proceso de la fila seleccionada.
    $procMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $procStopItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Detener este proceso'
    [void]$procMenu.Items.Add($procStopItem)
    $list.ContextMenuStrip = $procMenu
    $script:procStopItem = $procStopItem
    $procStopItem.add_Click({ Stop-SelectedProcess })
    $procMenu.add_Opening({
        try {
            $selected = $script:dashList.SelectedItems
            $script:procStopItem.Enabled = [bool]($selected.Count -eq 1 -and $selected[0].Tag)
        } catch { }
    })

    $buttons = New-Object System.Windows.Forms.FlowLayoutPanel
    $buttons.Location = New-Object System.Drawing.Point 10, 380
    $buttons.Size = New-Object System.Drawing.Size 760, 40
    $buttons.Anchor = 'Bottom,Left,Right'
    $form.Controls.Add($buttons)

    $refreshButton = New-Object System.Windows.Forms.Button
    $refreshButton.Text = 'Actualizar'
    $refreshButton.Width = 110
    $refreshButton.Height = 30
    [void]$buttons.Controls.Add($refreshButton)

    $restartButton = New-Object System.Windows.Forms.Button
    $restartButton.Text = 'Reiniciar puente'
    $restartButton.Width = 130
    $restartButton.Height = 30
    [void]$buttons.Controls.Add($restartButton)

    $stopButton = New-Object System.Windows.Forms.Button
    $stopButton.Text = 'Detener puente'
    $stopButton.Width = 125
    $stopButton.Height = 30
    [void]$buttons.Controls.Add($stopButton)

    $logButton = New-Object System.Windows.Forms.Button
    $logButton.Text = 'Abrir log'
    $logButton.Width = 100
    $logButton.Height = 30
    [void]$buttons.Controls.Add($logButton)

    $stopProcessButton = New-Object System.Windows.Forms.Button
    $stopProcessButton.Text = 'Detener proceso'
    $stopProcessButton.Width = 130
    $stopProcessButton.Height = 30
    $stopProcessButton.Enabled = $false
    [void]$buttons.Controls.Add($stopProcessButton)

    $closeButton = New-Object System.Windows.Forms.Button
    $closeButton.Text = 'Cerrar'
    $closeButton.Width = 90
    $closeButton.Height = 30
    [void]$buttons.Controls.Add($closeButton)

    $autostartCheck = New-Object System.Windows.Forms.CheckBox
    $autostartCheck.Text = 'Iniciar con Windows'
    $autostartCheck.Width = 160
    $autostartCheck.Height = 30
    $autostartCheck.Padding = New-Object System.Windows.Forms.Padding 12, 6, 0, 0
    [void]$buttons.Controls.Add($autostartCheck)

    # Los controles van a ambito de script: los scriptblocks de eventos y del timer
    # no capturan variables locales de esta funcion (PowerShell no cierra sobre el scope).
    $script:dashForm = $form
    $script:dashHeader = $header
    $script:dashList = $list
    $script:dashGroupActive = $groupActive
    $script:dashGroupRecent = $groupRecent
    $script:dashGroupProcs = $groupProcs
    $script:dashGroupAgentProcs = $groupAgentProcs
    $script:dashStopButton = $stopButton
    $script:dashStopProcessButton = $stopProcessButton
    $script:dashRestartButton = $restartButton
    $script:dashAutostart = $autostartCheck

    $script:dashRefresh = {
        try {
            $status = Get-BridgeStatus
            $bridgePid = Get-BridgePid
            $listView = $script:dashList
            $headerLabel = $script:dashHeader

            if ($bridgePid) {
                $headerLabel.Text = "Puente en ejecucion (PID $bridgePid). Actualizado: $(Get-Date -Format 'HH:mm:ss')"
            } else {
                $headerLabel.Text = "Puente detenido. Actualizado: $(Get-Date -Format 'HH:mm:ss')"
            }

            # La seleccion se recuerda por pid: el refresco reconstruye la lista cada 2 s y
            # al perderla el boton "Detener proceso" se quedaba deshabilitado siempre.
            if ($listView.SelectedItems.Count -eq 1 -and $listView.SelectedItems[0].Tag) {
                $script:dashSelectedPid = [int]$listView.SelectedItems[0].Tag
            }

            $listView.BeginUpdate()
            $listView.Items.Clear()
            $activeTasks = @()
            $recentTasks = @()
            $sessionList = @()
            if ($status) {
                if ($status.active) { $activeTasks = @($status.active) }
                if ($status.recent) { $recentTasks = @($status.recent) }
                if ($status.sessions) { $sessionList = @($status.sessions) }
            }

            if ($activeTasks.Count -eq 0) {
                $empty = New-Object System.Windows.Forms.ListViewItem 'Sin ordenes en curso'
                $empty.Group = $script:dashGroupActive
                $empty.ForeColor = [System.Drawing.Color]::Gray
                [void]$listView.Items.Add($empty)
            }

            foreach ($task in $activeTasks) {
                $item = New-Object System.Windows.Forms.ListViewItem((Limit-Text $task.prompt 160))
                $stateLabel = Get-TaskStateLabel $task.state
                [void]$item.SubItems.Add($stateLabel)
                $elapsed = Format-Elapsed $task.startedAt
                if (-not $elapsed) { $elapsed = '-' }
                [void]$item.SubItems.Add($elapsed)
                if ($task.sessionId) { [void]$item.SubItems.Add($task.sessionId) } else { [void]$item.SubItems.Add('-') }
                $item.Group = $script:dashGroupActive
                $item.ForeColor = Get-TaskStateColor $task.state
                [void]$listView.Items.Add($item)
            }

            if ($recentTasks.Count -eq 0) {
                $emptyRecent = New-Object System.Windows.Forms.ListViewItem 'Todavia no hay ordenes terminadas'
                $emptyRecent.Group = $script:dashGroupRecent
                $emptyRecent.ForeColor = [System.Drawing.Color]::Gray
                [void]$listView.Items.Add($emptyRecent)
            }

            foreach ($task in $recentTasks) {
                $label = Limit-Text $task.prompt 160
                if ($task.error) { $label = $label + ' -> ' + (Limit-Text $task.error 60) }
                $item = New-Object System.Windows.Forms.ListViewItem($label)
                $stateLabel = Get-TaskStateLabel $task.state
                [void]$item.SubItems.Add($stateLabel)
                [void]$item.SubItems.Add((Format-Duration $task.durationMs))
                if ($task.sessionId) { [void]$item.SubItems.Add($task.sessionId) } else { [void]$item.SubItems.Add('-') }
                $item.Group = $script:dashGroupRecent
                $item.ForeColor = Get-TaskStateColor $task.state
                [void]$listView.Items.Add($item)
            }

            $devinProcs = $sessionList
            if ($devinProcs.Count -eq 0) {
                $emptyProcs = New-Object System.Windows.Forms.ListViewItem 'No hay sesiones de Devin recientes'
                $emptyProcs.Group = $script:dashGroupProcs
                $emptyProcs.ForeColor = [System.Drawing.Color]::Gray
                [void]$listView.Items.Add($emptyProcs)
            }

            foreach ($session in $devinProcs) {
                $label = $session.title
                if (-not $label) { $label = $session.id }
                $item = New-Object System.Windows.Forms.ListViewItem((Limit-Text $label 160))
                [void]$item.SubItems.Add((Get-SessionStateLabel $session))
                $ago = Format-Elapsed $session.lastActivityAt
                if (-not $ago) { $ago = '-' }
                [void]$item.SubItems.Add("hace $ago")
                [void]$item.SubItems.Add($session.id)
                $item.Group = $script:dashGroupProcs
                $item.ForeColor = Get-SessionStateColor $session
                [void]$listView.Items.Add($item)
            }

            $agentProcs = @(Get-AgentProcesses $status)
            if ($agentProcs.Count -eq 0) {
                $emptyAgent = New-Object System.Windows.Forms.ListViewItem 'No hay procesos del agente en marcha'
                $emptyAgent.Group = $script:dashGroupAgentProcs
                $emptyAgent.ForeColor = [System.Drawing.Color]::Gray
                [void]$listView.Items.Add($emptyAgent)
            }

            foreach ($process in $agentProcs) {
                $detail = ''
                if ($process.prompt) { $detail = $process.prompt }
                elseif ($process.commandLine) { $detail = $process.commandLine }
                if (-not $detail) { $detail = $process.label }

                $item = New-Object System.Windows.Forms.ListViewItem((Limit-Text $detail 160))
                [void]$item.SubItems.Add(("PID {0} · {1}" -f $process.pid, $process.label))
                $elapsed = Format-Elapsed $process.startedAt
                if (-not $elapsed) { $elapsed = '-' }
                [void]$item.SubItems.Add($elapsed)
                if ($process.source -eq 'bridge') { [void]$item.SubItems.Add('puente') } else { [void]$item.SubItems.Add('externo') }
                $item.Group = $script:dashGroupAgentProcs
                # El pid viaja en el Tag: es lo que usa el boton para detener ese proceso.
                $item.Tag = [int]$process.pid
                [void]$listView.Items.Add($item)
            }

            # Restaurar la seleccion (si el proceso sigue vivo) y ajustar el boton.
            if ($script:dashSelectedPid) {
                $restored = $false
                foreach ($candidate in $listView.Items) {
                    if ($candidate.Tag -and ([int]$candidate.Tag) -eq $script:dashSelectedPid) {
                        $candidate.Selected = $true
                        $candidate.Focused = $true
                        try { $candidate.EnsureVisible() } catch { }
                        $restored = $true
                        break
                    }
                }
                if (-not $restored) { $script:dashSelectedPid = $null }
            }

            $listView.EndUpdate()
            $script:dashStopProcessButton.Enabled = [bool]($listView.SelectedItems.Count -eq 1 -and $listView.SelectedItems[0].Tag)
            $script:dashAutostart.Checked = Test-Path $startupLnk

            $running = [bool]$bridgePid
            $script:dashStopButton.Enabled = $running
            $script:dashRestartButton.Enabled = $running
        } catch {
            Write-TrayLog ("Error refrescando el panel: " + $_)
        }
    }

    $dashTimer = New-Object System.Windows.Forms.Timer
    $dashTimer.Interval = 2000
    $dashTimer.add_Tick($script:dashRefresh)
    $dashTimer.Start()
    $script:dashTimer = $dashTimer

    $refreshButton.add_Click($script:dashRefresh)
    $closeButton.add_Click({ $script:dashForm.Close() })
    $autostartCheck.add_Click({
        try {
            if (Test-Path $startupLnk) { Uninstall-Autostart } else { Install-Autostart }
            $script:dashAutostart.Checked = Test-Path $startupLnk
            Update-Ui
        } catch {
            Write-TrayLog ("Error con el inicio automatico: " + $_)
            $script:dashAutostart.Checked = Test-Path $startupLnk
        }
    })
    $logButton.add_Click({
        if (Test-Path $bridgeLog) { Start-Process notepad.exe $bridgeLog }
    })

    # Solo se puede detener una fila que tenga pid (las de procesos, no las de sesiones).
    $list.add_SelectedIndexChanged({
        try {
            $selected = $script:dashList.SelectedItems
            if ($selected.Count -eq 1 -and $selected[0].Tag) {
                $script:dashSelectedPid = [int]$selected[0].Tag
                $script:dashStopProcessButton.Enabled = $true
            } else {
                $script:dashSelectedPid = $null
                $script:dashStopProcessButton.Enabled = $false
            }
        } catch { }
    })

    # Boton derecho: se selecciona la fila bajo el cursor para poder detener ESA.
    $list.add_MouseDown({
        param($sender, $eventArgs)
        try {
            if ($eventArgs.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }
            $point = $script:dashList.PointToClient([System.Windows.Forms.Cursor]::Position)
            $hit = $script:dashList.GetItemAt($point.X, $point.Y)
            if (-not $hit) { return }
            $script:dashList.SelectedItems.Clear()
            $hit.Selected = $true
            $hit.Focused = $true
        } catch { }
    })

    $list.add_DoubleClick({
        try {
            $selected = $script:dashList.SelectedItems
            if ($selected.Count -eq 1 -and $selected[0].Tag) { Stop-SelectedProcess }
        } catch { }
    })

    $stopProcessButton.add_Click({ Stop-SelectedProcess })
    $stopButton.add_Click({
        try { Stop-Bridge; & $script:dashRefresh; Update-Ui } catch { Write-TrayLog ("Error al detener: " + $_) }
    })
    $restartButton.add_Click({
        try {
            Stop-Bridge
            Start-Sleep -Milliseconds 500
            Start-Bridge
            Start-Sleep -Milliseconds 1200
            & $script:dashRefresh
            Update-Ui
        } catch { Write-TrayLog ("Error al reiniciar: " + $_) }
    })

    $form.add_FormClosed({
        try {
            $script:dashTimer.Stop()
            $script:dashTimer.Dispose()
        } catch { }
        $script:dashForm = $null
        $script:dashTimer = $null
    })

    & $script:dashRefresh
    $form.Show()
}

$notify.add_DoubleClick({ Show-Dashboard })

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2000
$timer.add_Tick({
    # Una excepcion aqui abriria un modal de .NET y dejaria la bandeja inutilizable.
    try {
        Update-Ui
    } catch {
        Write-TrayLog ("Error actualizando la interfaz: " + $_)
        try { $notify.Text = 'ConnectAgentToTelegram: error de interfaz' } catch { }
    }
})
$timer.Start()

Update-Ui

if (-not $NoAutoStart) {
    try {
        Start-Bridge
        Start-Sleep -Milliseconds 1200
        Update-Ui
    } catch { Write-TrayLog ("Error en autostart del puente: " + $_) }
}

if ($ShowDashboard) {
    Show-Dashboard
}

[System.Windows.Forms.Application]::Run()
