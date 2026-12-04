param([switch]$LoadOnly)

# Fixes file names that were stored as UTF-8 but decoded with an old code page,
# e.g. "Pok├⌐mon" (CP437) or "PokÃ©mon" (Windows-1252) -> "Pokemon" with an accent.
# Kept ASCII-only so Windows PowerShell 5.1 reads it correctly without a BOM.

$script:Utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$script:Encodings = @{
    437  = [Text.Encoding]::GetEncoding(437)
    1252 = [Text.Encoding]::GetEncoding(1252)
}
$script:InvalidChars = [IO.Path]::GetInvalidFileNameChars()
$script:LogDir = Join-Path $PSScriptRoot 'undo-logs'

# Names can be garbled more than once (UTF-8 -> CP437 -> UTF-8 -> CP437 ...),
# so keep peeling layers until nothing changes.
function Convert-MojibakeName {
    param([string]$Name, [int[]]$CodePages = @(437, 1252))
    $current = $Name
    $used = @()
    for ($layer = 0; $layer -lt 10; $layer++) {
        $r = Convert-MojibakeLayer $current $CodePages
        if (-not $r) { break }
        $current = $r.Name
        $used += $r.CodePage
    }
    if (-not $used) { return $null }
    return [pscustomobject]@{ Name = $current; CodePage = ($used -join '+'); Layers = $used.Count }
}

function Convert-MojibakeLayer {
    param([string]$Name, [int[]]$CodePages)
    foreach ($cp in $CodePages) {
        $enc = $script:Encodings[$cp]
        $bytes = $enc.GetBytes($Name)
        # If the name doesn't survive a round trip, this code page can't have produced it
        if ($enc.GetString($bytes) -cne $Name) { continue }
        try { $fixed = $script:Utf8Strict.GetString($bytes) } catch { continue }
        if ($fixed -ceq $Name) { continue }
        if ($fixed.IndexOfAny($script:InvalidChars) -ge 0) { continue }
        return [pscustomobject]@{ Name = $fixed; CodePage = $cp }
    }
    return $null
}

function Test-PathExists([string]$Path) {
    [IO.File]::Exists($Path) -or [IO.Directory]::Exists($Path)
}

function Get-MojibakeItems {
    param([string]$Root, [bool]$Recurse, [bool]$IncludeDirs, [int[]]$CodePages)
    $gci = @{ LiteralPath = $Root; Force = $true; ErrorAction = 'SilentlyContinue' }
    if ($Recurse) { $gci.Recurse = $true }
    foreach ($item in Get-ChildItem @gci) {
        if ($item.PSIsContainer -and -not $IncludeDirs) { continue }
        $r = Convert-MojibakeName $item.Name $CodePages
        if (-not $r) { continue }
        [pscustomobject]@{
            Path     = $item.FullName
            Dir      = [IO.Path]::GetDirectoryName($item.FullName)
            OldName  = $item.Name
            NewName  = $r.Name
            CodePage = $r.CodePage
            IsDir    = [bool]$item.PSIsContainer
            Checked  = $true
            Target   = $null
            Status   = ''
        }
    }
}

# Works out the final name for each item and flags clashes.
# $ClashMode: 'Skip' leaves clashing items alone, 'Suffix' appends " (2)", " (3)"...
function Update-Targets {
    param($Items, [string]$ClashMode)
    $taken = @{}
    foreach ($i in $Items) {
        $i.Target = $null
        if (-not $i.Checked) { $i.Status = 'Not selected'; continue }

        $wanted = $i.NewName
        $exists = Test-PathExists ([IO.Path]::Combine($i.Dir, $wanted))
        $dupe = $taken.ContainsKey("$($i.Dir)|$($wanted.ToLowerInvariant())")

        if (-not $exists -and -not $dupe) {
            $i.Target = $wanted
            $i.Status = 'OK'
        }
        elseif ($ClashMode -eq 'Skip') {
            $i.Status = if ($exists) { 'Clash: name already exists, will skip' } else { 'Clash: duplicate in this batch, will skip' }
        }
        else {
            if ($i.IsDir) { $base = $wanted; $ext = '' }
            else { $base = [IO.Path]::GetFileNameWithoutExtension($wanted); $ext = [IO.Path]::GetExtension($wanted) }
            $n = 2
            do {
                $candidate = "$base ($n)$ext"
                $n++
            } while ((Test-PathExists ([IO.Path]::Combine($i.Dir, $candidate))) -or
                     $taken.ContainsKey("$($i.Dir)|$($candidate.ToLowerInvariant())"))
            $i.Target = $candidate
            $i.Status = if ($exists) { 'Clash: name exists, numbered' } else { 'Clash: duplicate, numbered' }
        }

        if ($i.Target) { $taken["$($i.Dir)|$($i.Target.ToLowerInvariant())"] = $true }
    }
}

function Save-UndoLog([string]$Path, [string]$Root, $Entries) {
    $obj = [pscustomobject]@{ Root = $Root; Created = (Get-Date).ToString('s'); Entries = $Entries.ToArray() }
    [IO.File]::WriteAllText($Path, ($obj | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-RenameBatch {
    param($Items, [string]$Root)
    # Deepest first, so renaming a folder never breaks the paths of things inside it
    $todo = @($Items | Where-Object { $_.Checked -and $_.Target } |
        Sort-Object { ($_.Path -split '\\').Count } -Descending)

    if (-not (Test-Path -LiteralPath $script:LogDir)) { New-Item -ItemType Directory -Path $script:LogDir | Out-Null }
    $logPath = Join-Path $script:LogDir ((Get-Date).ToString('yyyyMMdd-HHmmss') + '.json')
    $entries = New-Object System.Collections.ArrayList
    $failed = @()

    foreach ($i in $todo) {
        $newPath = [IO.Path]::Combine($i.Dir, $i.Target)
        # Log before renaming so the log matches disk even if we die mid-batch
        [void]$entries.Add([pscustomobject]@{ OldPath = $i.Path; NewPath = $newPath })
        Save-UndoLog $logPath $Root $entries
        try {
            if ([IO.Directory]::Exists($i.Path)) { [IO.Directory]::Move($i.Path, $newPath) }
            else { [IO.File]::Move($i.Path, $newPath) }
        }
        catch {
            $entries.RemoveAt($entries.Count - 1)
            Save-UndoLog $logPath $Root $entries
            $failed += "$($i.OldName): $($_.Exception.InnerException.Message)"
        }
    }

    if ($entries.Count -eq 0) { Remove-Item -LiteralPath $logPath -ErrorAction SilentlyContinue; $logPath = $null }
    [pscustomobject]@{ Renamed = $entries.Count; Failed = $failed; LogPath = $logPath }
}

function Get-LatestUndoLog {
    if (-not (Test-Path -LiteralPath $script:LogDir)) { return $null }
    Get-ChildItem -LiteralPath $script:LogDir -Filter '*.json' |
        Where-Object { $_.Name -notlike '*.undone.json' } |
        Sort-Object Name -Descending | Select-Object -First 1
}

function Read-UndoLog([string]$Path) {
    $log = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
    @($log.Entries)
}

function Invoke-Undo {
    param([string]$LogPath)
    $log = [IO.File]::ReadAllText($LogPath) | ConvertFrom-Json
    $entries = @($log.Entries)
    [array]::Reverse($entries)
    $failedEntries = New-Object System.Collections.ArrayList
    $failed = @()
    $restored = 0

    foreach ($e in $entries) {
        $name = [IO.Path]::GetFileName($e.NewPath)
        if (-not (Test-PathExists $e.NewPath)) { $failed += "$name`: no longer exists"; [void]$failedEntries.Insert(0, $e); continue }
        if (Test-PathExists $e.OldPath) { $failed += "$name`: original name is taken"; [void]$failedEntries.Insert(0, $e); continue }
        try {
            if ([IO.Directory]::Exists($e.NewPath)) { [IO.Directory]::Move($e.NewPath, $e.OldPath) }
            else { [IO.File]::Move($e.NewPath, $e.OldPath) }
            $restored++
        }
        catch {
            $failed += "$name`: $($_.Exception.InnerException.Message)"
            [void]$failedEntries.Insert(0, $e)
        }
    }

    if ($failedEntries.Count -eq 0) {
        $done = [IO.Path]::ChangeExtension($LogPath, '.undone.json')
        Move-Item -LiteralPath $LogPath -Destination $done -Force
    }
    else {
        # Keep only what couldn't be reverted, so the user can fix the cause and retry
        Save-UndoLog $LogPath $log.Root $failedEntries
    }
    [pscustomobject]@{ Restored = $restored; Failed = $failed }
}

if ($LoadOnly) { return }

# ---------------------------------------------------------------- UI

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

$script:Items = @()
$script:Root = $null
$script:Populating = $false

function Invoke-Safe([scriptblock]$Action) {
    try { & $Action }
    catch { [Windows.Forms.MessageBox]::Show($_.ToString(), 'Mojibake Fixer', 'OK', 'Error') | Out-Null }
}

$form = New-Object Windows.Forms.Form
$form.Text = 'Mojibake Fixer'
$form.Size = New-Object Drawing.Size(1100, 650)
$form.MinimumSize = New-Object Drawing.Size(800, 400)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object Drawing.Font('Segoe UI', 9)
$form.AllowDrop = $true

# Top: folder row + options row
$top = New-Object Windows.Forms.TableLayoutPanel
$top.Dock = 'Top'; $top.AutoSize = $true; $top.ColumnCount = 1; $top.Padding = '6,6,6,0'

$row1 = New-Object Windows.Forms.FlowLayoutPanel
$row1.AutoSize = $true; $row1.WrapContents = $false
$lblFolder = New-Object Windows.Forms.Label -Property @{ Text = 'Folder:'; AutoSize = $true; Margin = '3,7,3,0' }
$txtFolder = New-Object Windows.Forms.TextBox -Property @{ Width = 620 }
$btnBrowse = New-Object Windows.Forms.Button -Property @{ Text = 'Browse...'; AutoSize = $true }
$btnScan = New-Object Windows.Forms.Button -Property @{ Text = 'Scan'; AutoSize = $true }
$row1.Controls.AddRange(@($lblFolder, $txtFolder, $btnBrowse, $btnScan))

$row2 = New-Object Windows.Forms.FlowLayoutPanel
$row2.AutoSize = $true; $row2.WrapContents = $false
$chkRecurse = New-Object Windows.Forms.CheckBox -Property @{ Text = 'Include subfolders'; AutoSize = $true; Checked = $true; Margin = '3,6,12,0' }
$chkDirs = New-Object Windows.Forms.CheckBox -Property @{ Text = 'Rename folders too'; AutoSize = $true; Checked = $true; Margin = '3,6,12,0' }
$lblEnc = New-Object Windows.Forms.Label -Property @{ Text = 'Garbled as:'; AutoSize = $true; Margin = '3,7,3,0' }
$cmbEnc = New-Object Windows.Forms.ComboBox -Property @{ DropDownStyle = 'DropDownList'; Width = 200 }
[void]$cmbEnc.Items.Add('Auto-detect')
[void]$cmbEnc.Items.Add('CP437 (looks like ' + [char]0x251C + [char]0x2310 + ')')
[void]$cmbEnc.Items.Add('Windows-1252 (looks like ' + [char]0xC3 + [char]0xA9 + ')')
$cmbEnc.SelectedIndex = 0
$lblClash = New-Object Windows.Forms.Label -Property @{ Text = 'On name clash:'; AutoSize = $true; Margin = '15,7,3,0' }
$cmbClash = New-Object Windows.Forms.ComboBox -Property @{ DropDownStyle = 'DropDownList'; Width = 170 }
[void]$cmbClash.Items.Add('Skip it')
[void]$cmbClash.Items.Add('Add a number (2), (3)...')
$cmbClash.SelectedIndex = 0
$row2.Controls.AddRange(@($chkRecurse, $chkDirs, $lblEnc, $cmbEnc, $lblClash, $cmbClash))

$top.Controls.Add($row1)
$top.Controls.Add($row2)

# Middle: preview list
$list = New-Object Windows.Forms.ListView
$list.Dock = 'Fill'; $list.View = 'Details'; $list.CheckBoxes = $true
$list.FullRowSelect = $true; $list.GridLines = $true; $list.HideSelection = $false
[void]$list.Columns.Add('Current name', 300)
[void]$list.Columns.Add('New name', 300)
[void]$list.Columns.Add('Folder', 200)
[void]$list.Columns.Add('Status', 250)

# Bottom: actions + status line
$bottom = New-Object Windows.Forms.TableLayoutPanel
$bottom.Dock = 'Bottom'; $bottom.AutoSize = $true; $bottom.ColumnCount = 1; $bottom.Padding = '6,0,6,6'

$row3 = New-Object Windows.Forms.FlowLayoutPanel
$row3.AutoSize = $true; $row3.WrapContents = $false
$btnAll = New-Object Windows.Forms.Button -Property @{ Text = 'Select all'; AutoSize = $true }
$btnNone = New-Object Windows.Forms.Button -Property @{ Text = 'Select none'; AutoSize = $true }
$btnRename = New-Object Windows.Forms.Button -Property @{ Text = 'Rename selected...'; AutoSize = $true; Margin = '20,3,3,3'; Enabled = $false }
$btnUndo = New-Object Windows.Forms.Button -Property @{ Text = 'Undo last batch...'; AutoSize = $true; Margin = '20,3,3,3' }
$btnUndoLog = New-Object Windows.Forms.Button -Property @{ Text = 'Undo from log...'; AutoSize = $true }
$row3.Controls.AddRange(@($btnAll, $btnNone, $btnRename, $btnUndo, $btnUndoLog))

$lblStatus = New-Object Windows.Forms.Label -Property @{ AutoSize = $true; Margin = '3,4,3,0'; Text = 'Pick a folder and press Scan. You can also drop a folder onto this window.' }

$bottom.Controls.Add($row3)
$bottom.Controls.Add($lblStatus)

$form.Controls.Add($list)
$form.Controls.Add($top)
$form.Controls.Add($bottom)
$list.BringToFront()

$colorSkip = [Drawing.Color]::FromArgb(255, 222, 222)
$colorSuffix = [Drawing.Color]::FromArgb(255, 245, 205)

function Get-SelectedCodePages {
    switch ($cmbEnc.SelectedIndex) { 1 { , @(437) } 2 { , @(1252) } default { , @(437, 1252) } }
}

function Update-Rows {
    $mode = if ($cmbClash.SelectedIndex -eq 0) { 'Skip' } else { 'Suffix' }
    Update-Targets $script:Items $mode

    $list.BeginUpdate()
    foreach ($lvi in $list.Items) {
        $i = $lvi.Tag
        $lvi.SubItems[1].Text = if ($i.Target) { $i.Target } else { $i.NewName }
        $lvi.SubItems[3].Text = $i.Status
        $lvi.ForeColor = if ($i.Checked) { [Drawing.SystemColors]::WindowText } else { [Drawing.SystemColors]::GrayText }
        $lvi.BackColor = if (-not $i.Checked) { [Drawing.SystemColors]::Window }
                         elseif (-not $i.Target) { $colorSkip }
                         elseif ($i.Status -ne 'OK') { $colorSuffix }
                         else { [Drawing.SystemColors]::Window }
    }
    $list.EndUpdate()

    $total = @($script:Items).Count
    $willRename = @($script:Items | Where-Object { $_.Target }).Count
    $skipped = @($script:Items | Where-Object { $_.Checked -and -not $_.Target }).Count
    $numbered = @($script:Items | Where-Object { $_.Target -and $_.Status -ne 'OK' }).Count
    $lblStatus.Text = "$total garbled names found. $willRename will be renamed ($numbered numbered), $skipped skipped due to clashes."
    $btnRename.Enabled = $willRename -gt 0
}

function Show-Items {
    $script:Populating = $true
    $list.BeginUpdate()
    $list.Items.Clear()
    foreach ($i in $script:Items) {
        $lvi = New-Object Windows.Forms.ListViewItem($i.OldName)
        [void]$lvi.SubItems.Add('')
        $rel = $i.Dir.Substring($script:Root.TrimEnd('\').Length).TrimStart('\')
        [void]$lvi.SubItems.Add($(if ($rel) { $rel } else { '.' }))
        [void]$lvi.SubItems.Add('')
        $lvi.Checked = $i.Checked
        $lvi.Tag = $i
        $lvi.ToolTipText = $i.Path
        [void]$list.Items.Add($lvi)
    }
    $list.EndUpdate()
    $script:Populating = $false
    Update-Rows
}

function Invoke-Scan {
    $root = $txtFolder.Text.Trim().Trim('"')
    if (-not $root -or -not [IO.Directory]::Exists($root)) {
        [Windows.Forms.MessageBox]::Show('That folder does not exist.', 'Mojibake Fixer', 'OK', 'Warning') | Out-Null
        return
    }
    $form.Cursor = 'WaitCursor'
    try {
        $script:Root = (Get-Item -LiteralPath $root).FullName
        $script:Items = @(Get-MojibakeItems $script:Root $chkRecurse.Checked $chkDirs.Checked (Get-SelectedCodePages))
        Show-Items
        if ($script:Items.Count -eq 0) { $lblStatus.Text = 'No garbled names found.' }
    }
    finally { $form.Cursor = 'Default' }
}

function Invoke-UndoFlow([string]$LogPath) {
    $entries = Read-UndoLog $LogPath
    $msg = "Undo $($entries.Count) rename(s) from batch $([IO.Path]::GetFileNameWithoutExtension($LogPath))?"
    if ([Windows.Forms.MessageBox]::Show($msg, 'Confirm undo', 'YesNo', 'Question') -ne 'Yes') { return }

    $form.Cursor = 'WaitCursor'
    try { $res = Invoke-Undo $LogPath } finally { $form.Cursor = 'Default' }

    $text = "Restored $($res.Restored) name(s)."
    if ($res.Failed.Count) {
        $text += "`n`nCould not restore $($res.Failed.Count) (they were kept in the log so you can retry):`n" + (($res.Failed | Select-Object -First 20) -join "`n")
    }
    [Windows.Forms.MessageBox]::Show($text, 'Undo finished', 'OK', $(if ($res.Failed.Count) { 'Warning' } else { 'Information' })) | Out-Null
    if ($script:Root) { Invoke-Scan }
}

$btnBrowse.Add_Click({ Invoke-Safe {
    $dlg = New-Object Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Folder with garbled file names'
    if ($txtFolder.Text -and [IO.Directory]::Exists($txtFolder.Text)) { $dlg.SelectedPath = $txtFolder.Text }
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtFolder.Text = $dlg.SelectedPath; Invoke-Scan }
} })

$btnScan.Add_Click({ Invoke-Safe { Invoke-Scan } })
$txtFolder.Add_KeyDown({ if ($_.KeyCode -eq 'Enter') { $_.SuppressKeyPress = $true; Invoke-Safe { Invoke-Scan } } })

$form.Add_DragEnter({ if ($_.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) { $_.Effect = 'Copy' } })
$form.Add_DragDrop({ Invoke-Safe {
    $p = @($_.Data.GetData([Windows.Forms.DataFormats]::FileDrop))[0]
    if ([IO.File]::Exists($p)) { $p = [IO.Path]::GetDirectoryName($p) }
    $txtFolder.Text = $p
    Invoke-Scan
} })

$list.Add_ItemChecked({
    if ($script:Populating) { return }
    $_.Item.Tag.Checked = $_.Item.Checked
    Invoke-Safe { Update-Rows }
})

$setAll = {
    param([bool]$State)
    $script:Populating = $true
    foreach ($lvi in $list.Items) { $lvi.Checked = $State; $lvi.Tag.Checked = $State }
    $script:Populating = $false
    Update-Rows
}
$btnAll.Add_Click({ Invoke-Safe { & $setAll $true } })
$btnNone.Add_Click({ Invoke-Safe { & $setAll $false } })

$cmbClash.Add_SelectedIndexChanged({ Invoke-Safe { if ($script:Items.Count) { Update-Rows } } })
$cmbEnc.Add_SelectedIndexChanged({ Invoke-Safe { if ($script:Root) { Invoke-Scan } } })
$chkRecurse.Add_CheckedChanged({ Invoke-Safe { if ($script:Root) { Invoke-Scan } } })
$chkDirs.Add_CheckedChanged({ Invoke-Safe { if ($script:Root) { Invoke-Scan } } })

$btnRename.Add_Click({ Invoke-Safe {
    Update-Rows
    $willRename = @($script:Items | Where-Object { $_.Target }).Count
    $skipped = @($script:Items | Where-Object { $_.Checked -and -not $_.Target }).Count
    $numbered = @($script:Items | Where-Object { $_.Target -and $_.Status -ne 'OK' }).Count
    if ($willRename -eq 0) { return }

    $msg = "Rename $willRename item(s) in:`n$($script:Root)"
    if ($numbered) { $msg += "`n`n$numbered will get a number added because the name is taken." }
    if ($skipped) { $msg += "`n`n$skipped will be skipped because the name is taken." }
    $msg += "`n`nYou can undo this batch afterwards."
    if ([Windows.Forms.MessageBox]::Show($msg, 'Confirm rename', 'YesNo', 'Question') -ne 'Yes') { return }

    $form.Cursor = 'WaitCursor'
    try { $res = Invoke-RenameBatch $script:Items $script:Root } finally { $form.Cursor = 'Default' }

    $text = "Renamed $($res.Renamed) item(s)."
    if ($res.Failed.Count) {
        $text += "`n`n$($res.Failed.Count) failed:`n" + (($res.Failed | Select-Object -First 20) -join "`n")
    }
    [Windows.Forms.MessageBox]::Show($text, 'Rename finished', 'OK', $(if ($res.Failed.Count) { 'Warning' } else { 'Information' })) | Out-Null
    Invoke-Scan
} })

$btnUndo.Add_Click({ Invoke-Safe {
    $log = Get-LatestUndoLog
    if (-not $log) {
        [Windows.Forms.MessageBox]::Show('There is no batch to undo.', 'Mojibake Fixer', 'OK', 'Information') | Out-Null
        return
    }
    Invoke-UndoFlow $log.FullName
} })

$btnUndoLog.Add_Click({ Invoke-Safe {
    $dlg = New-Object Windows.Forms.OpenFileDialog
    $dlg.Filter = 'Undo logs (*.json)|*.json'
    if (Test-Path -LiteralPath $script:LogDir) { $dlg.InitialDirectory = $script:LogDir }
    if ($dlg.ShowDialog($form) -eq 'OK') { Invoke-UndoFlow $dlg.FileName }
} })

[void]$form.ShowDialog()
