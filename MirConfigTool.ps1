Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[System.Windows.Forms.Application]::EnableVisualStyles()

$script:CurrentPlan = @()
$script:KnownRegions = @{}
$script:IsApplying = $false

function Show-Message {
    param(
        [string]$Text,
        [string]$Icon = "Information"
    )

    $iconValue = [System.Windows.Forms.MessageBoxIcon]::Information
    try {
        $iconValue = [System.Enum]::Parse([System.Windows.Forms.MessageBoxIcon], $Icon, $true)
    } catch {
        $iconValue = [System.Windows.Forms.MessageBoxIcon]::Information
    }

    [System.Windows.Forms.MessageBox]::Show(
        $Text,
        "传奇配置迁移工具",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        $iconValue
    ) | Out-Null
}

function Write-ToolLog {
    param([string]$Text)

    $line = "[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $Text
    if ($script:txtLog) {
        $script:txtLog.AppendText($line + [Environment]::NewLine)
    }
}

function Get-RegionPrefix {
    param([string]$FileName)

    if ([string]::IsNullOrWhiteSpace($FileName)) {
        return $null
    }

    # 类似 "..set" 的点开头文件视为异常文件，默认跳过。
    if ($FileName.StartsWith(".")) {
        return $null
    }

    $bindSuffix = "-BindItemList.txt"
    if ($FileName.EndsWith($bindSuffix, [System.StringComparison]::OrdinalIgnoreCase)) {
        $prefix = $FileName.Substring(0, $FileName.Length - $bindSuffix.Length).Trim()
        if ($prefix.Length -gt 0) {
            return $prefix
        }
        return $null
    }

    $dotIndex = $FileName.IndexOf(".")
    if ($dotIndex -gt 0) {
        $prefix = $FileName.Substring(0, $dotIndex).Trim()
        if ($prefix.Length -gt 0) {
            return $prefix
        }
    }

    return $null
}

function Test-ConfigNameStartsWithRegion {
    param(
        [string]$FileName,
        [string]$Region
    )

    if ([string]::IsNullOrWhiteSpace($FileName) -or [string]::IsNullOrWhiteSpace($Region)) {
        return $false
    }

    if ($FileName.Length -le $Region.Length) {
        return $false
    }

    if (-not $FileName.StartsWith($Region, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }

    $nextChar = $FileName.Substring($Region.Length, 1)
    return ($nextChar -eq "." -or $nextChar -eq "-")
}

function Test-ValidTargetRegion {
    param([string]$Region)

    if ([string]::IsNullOrWhiteSpace($Region)) {
        return "新区服名称不能为空。"
    }

    foreach ($char in [System.IO.Path]::GetInvalidFileNameChars()) {
        if ($Region.IndexOf($char) -ge 0) {
            return "新区服名称包含 Windows 不允许的文件名字符：$char"
        }
    }

    return $null
}

function Get-ConfigEntries {
    param([string]$Directory)

    if (-not [System.IO.Directory]::Exists($Directory)) {
        throw "Config 目录不存在：$Directory"
    }

    $files = Get-ChildItem -LiteralPath $Directory -File -Force -ErrorAction Stop
    foreach ($file in $files) {
        $region = Get-RegionPrefix -FileName $file.Name
        [PSCustomObject]@{
            File       = $file
            Name       = $file.Name
            Region     = $region
            Recognized = -not [string]::IsNullOrWhiteSpace($region)
        }
    }
}

function Get-RegionSummary {
    param([string]$Directory)

    $entries = @(Get-ConfigEntries -Directory $Directory | Where-Object { $_.Recognized })
    $entries |
        Group-Object -Property Region |
        Sort-Object -Property Name |
        ForEach-Object {
            [PSCustomObject]@{
                Name  = $_.Name
                Count = $_.Count
            }
        }
}

function Set-KnownRegions {
    param([object[]]$Regions)

    $script:KnownRegions = @{}
    foreach ($region in $Regions) {
        $script:KnownRegions[$region.Name] = $true
    }
}

function Refresh-RegionList {
    param(
        [string]$Directory,
        [switch]$PreserveSelection
    )

    if (-not [System.IO.Directory]::Exists($Directory)) {
        Show-Message -Text "请先选择有效的 Config 目录。" -Icon "Warning"
        return
    }

    $oldSelection = $null
    if ($PreserveSelection -and $script:cmbSource.SelectedItem) {
        $oldSelection = [string]$script:cmbSource.SelectedItem
    }

    try {
        $entries = @(Get-ConfigEntries -Directory $Directory)
        $regions = @(Get-RegionSummary -Directory $Directory)
        Set-KnownRegions -Regions $regions

        $script:cmbSource.Items.Clear()
        foreach ($region in $regions) {
            [void]$script:cmbSource.Items.Add($region.Name)
        }

        if ($oldSelection -and $script:cmbSource.Items.Contains($oldSelection)) {
            $script:cmbSource.SelectedItem = $oldSelection
        } elseif ($script:cmbSource.Items.Count -gt 0) {
            $script:cmbSource.SelectedIndex = 0
        }

        $unrecognized = @($entries | Where-Object { -not $_.Recognized })
        $summary = if ($regions.Count -eq 0) {
            "未识别到区服前缀。"
        } else {
            ($regions | ForEach-Object { "{0} ({1})" -f $_.Name, $_.Count }) -join "    "
        }

        $script:lblSummary.Text = "已识别区服：$summary"

        if ($unrecognized.Count -gt 0) {
            Write-ToolLog ("已跳过异常文件：{0}" -f (($unrecognized | Select-Object -ExpandProperty Name) -join ", "))
        }

        Write-ToolLog ("扫描完成：识别到 {0} 个区服、{1} 个配置文件。" -f $regions.Count, @($entries | Where-Object { $_.Recognized }).Count)
    } catch {
        Show-Message -Text $_.Exception.Message -Icon "Error"
        Write-ToolLog ("扫描失败：{0}" -f $_.Exception.Message)
    }
}

function New-MigrationPlan {
    param(
        [string]$Directory,
        [string]$SourceRegion,
        [string]$TargetRegion,
        [string]$Operation,
        [bool]$Overwrite
    )

    $rows = New-Object System.Collections.ArrayList

    $targetRegion = if ($TargetRegion) { $TargetRegion.Trim() } else { "" }
    $invalidReason = Test-ValidTargetRegion -Region $targetRegion
    if ($invalidReason) {
        throw $invalidReason
    }

    if ([string]::IsNullOrWhiteSpace($SourceRegion)) {
        throw "请先选择旧区服。"
    }

    if ($SourceRegion -eq $targetRegion) {
        throw "旧区服和新区服名称相同，无需迁移。"
    }

    $files = @(Get-ChildItem -LiteralPath $Directory -File -Force -ErrorAction Stop |
        Where-Object { Test-ConfigNameStartsWithRegion -FileName $_.Name -Region $SourceRegion })

    if ($files.Count -eq 0) {
        throw "没有找到旧区服的配置文件：$SourceRegion"
    }

    $seenTargets = @{}

    foreach ($file in $files) {
        $suffix = $file.Name.Substring($SourceRegion.Length)
        $targetName = $targetRegion + $suffix
        $targetPath = Join-Path $Directory $targetName
        $targetExists = [System.IO.File]::Exists($targetPath)
        $canRun = $true

        if ($seenTargets.ContainsKey($targetName)) {
            $status = "目标文件名重复，已跳过"
            $canRun = $false
        } elseif ($targetExists -and -not $Overwrite) {
            $status = "新区文件已存在，已跳过"
            $canRun = $false
        } elseif ($targetExists -and $Overwrite) {
            if ($Operation -eq "Copy") {
                $status = "新区文件已存在，将备份后覆盖"
            } else {
                $status = "新区文件已存在，将备份后替换"
            }
        } else {
            if ($Operation -eq "Copy") {
                $status = "将复制"
            } else {
                $status = "将重命名"
            }
        }

        $seenTargets[$targetName] = $true

        [void]$rows.Add([PSCustomObject]@{
            SourceName   = $file.Name
            TargetName   = $targetName
            SourcePath   = $file.FullName
            TargetPath   = $targetPath
            Operation    = $Operation
            TargetExists = $targetExists
            CanRun       = $canRun
            Status       = $status
        })
    }

    return @($rows)
}

function Refresh-Preview {
    $directory = $script:txtFolder.Text.Trim()
    $sourceRegion = [string]$script:cmbSource.SelectedItem
    $targetRegion = $script:txtTarget.Text.Trim()
    $operation = if ($script:radCopy.Checked) { "Copy" } else { "Rename" }
    $overwrite = $script:chkOverwrite.Checked

    $script:lvPlan.Items.Clear()
    $script:CurrentPlan = @()

    try {
        $script:CurrentPlan = @(New-MigrationPlan -Directory $directory -SourceRegion $sourceRegion -TargetRegion $targetRegion -Operation $operation -Overwrite $overwrite)

        foreach ($row in $script:CurrentPlan) {
            $item = New-Object System.Windows.Forms.ListViewItem($row.SourceName)
            [void]$item.SubItems.Add($row.TargetName)
            [void]$item.SubItems.Add($row.Status)

            if (-not $row.CanRun) {
                $item.ForeColor = [System.Drawing.Color]::Gray
            } elseif ($row.TargetExists) {
                $item.ForeColor = [System.Drawing.Color]::DarkOrange
            } elseif ($row.Operation -eq "Rename") {
                $item.ForeColor = [System.Drawing.Color]::SteelBlue
            } else {
                $item.ForeColor = [System.Drawing.Color]::ForestGreen
            }

            [void]$script:lvPlan.Items.Add($item)
        }

        $willRun = @($script:CurrentPlan | Where-Object { $_.CanRun }).Count
        $script:lblPlan.Text = "预览：$willRun / $($script:CurrentPlan.Count) 个文件可执行"
        Write-ToolLog ("预览已刷新：{0} / {1} 个文件可执行。" -f $willRun, $script:CurrentPlan.Count)
    } catch {
        $script:lblPlan.Text = "预览：未生成"
        Show-Message -Text $_.Exception.Message -Icon "Warning"
        Write-ToolLog ("预览失败：{0}" -f $_.Exception.Message)
    }
}

function Backup-PlanFiles {
    param(
        [string]$Directory,
        [object[]]$Rows
    )

    $backupRoot = Join-Path $Directory "_配置迁移备份"
    $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $backupDir = Join-Path $backupRoot $stamp
    $sourceBackupDir = Join-Path $backupDir "旧文件备份"
    $targetBackupDir = Join-Path $backupDir "新区原文件备份"

    New-Item -ItemType Directory -Force -Path $sourceBackupDir | Out-Null
    New-Item -ItemType Directory -Force -Path $targetBackupDir | Out-Null

    foreach ($row in $Rows) {
        if ([System.IO.File]::Exists($row.SourcePath)) {
            Copy-Item -LiteralPath $row.SourcePath -Destination (Join-Path $sourceBackupDir $row.SourceName) -Force
        }

        if ([System.IO.File]::Exists($row.TargetPath)) {
            Copy-Item -LiteralPath $row.TargetPath -Destination (Join-Path $targetBackupDir $row.TargetName) -Force
        }
    }

    return $backupDir
}

function Invoke-ApplyPlan {
    param([bool]$AskForConfirmation = $true)

    if (-not $script:CurrentPlan -or $script:CurrentPlan.Count -eq 0) {
        Refresh-Preview
    }

    $rows = @($script:CurrentPlan | Where-Object { $_.CanRun })
    if ($rows.Count -eq 0) {
        Show-Message -Text "当前没有可执行的文件，请先检查预览列表。" -Icon "Warning"
        return
    }

    if ($AskForConfirmation) {
        $operation = $rows[0].Operation
        $operationText = if ($operation -eq "Copy") { "复制旧配置到新区" } else { "重命名旧文件" }
        $message = "现在应用这次迁移吗？`r`n`r`n操作：$operationText`r`n文件数量：$($rows.Count)`r`n`r`n执行前会自动创建备份。"
        $result = [System.Windows.Forms.MessageBox]::Show(
            $message,
            "传奇配置迁移工具",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($result -ne [System.Windows.Forms.DialogResult]::Yes) {
            return
        }
    }

    $script:IsApplying = $true
    try {
        $directory = $script:txtFolder.Text.Trim()
        $backupDir = Backup-PlanFiles -Directory $directory -Rows $rows
        $errors = New-Object System.Collections.ArrayList

        foreach ($row in $rows) {
            try {
                if ([System.IO.File]::Exists($row.TargetPath)) {
                    Remove-Item -LiteralPath $row.TargetPath -Force
                }

                if ($row.Operation -eq "Copy") {
                    Copy-Item -LiteralPath $row.SourcePath -Destination $row.TargetPath -Force
                } else {
                    Move-Item -LiteralPath $row.SourcePath -Destination $row.TargetPath -Force
                }
            } catch {
                [void]$errors.Add("{0} -> {1}: {2}" -f $row.SourceName, $row.TargetName, $_.Exception.Message)
            }
        }

        if ($errors.Count -gt 0) {
            Write-ToolLog ("执行完成，但有 {0} 个错误。备份目录：{1}" -f $errors.Count, $backupDir)
            Show-Message -Text ("部分文件处理失败：`r`n`r`n{0}`r`n`r`n备份目录：`r`n{1}" -f ($errors -join "`r`n"), $backupDir) -Icon "Warning"
        } else {
            Write-ToolLog ("执行成功。备份目录：{0}" -f $backupDir)
            Show-Message -Text ("完成。`r`n`r`n备份目录：`r`n{0}" -f $backupDir) -Icon "Information"
        }

        Refresh-RegionList -Directory $directory -PreserveSelection
        Refresh-Preview
    } finally {
        $script:IsApplying = $false
    }
}

function Check-NewRegions {
    if ($script:IsApplying -or -not $script:chkMonitor.Checked) {
        return
    }

    $directory = $script:txtFolder.Text.Trim()
    if (-not [System.IO.Directory]::Exists($directory)) {
        return
    }

    try {
        $regions = @(Get-RegionSummary -Directory $directory)
        foreach ($region in $regions) {
            if (-not $script:KnownRegions.ContainsKey($region.Name)) {
                $script:KnownRegions[$region.Name] = $true
                $sourceRegion = [string]$script:cmbSource.SelectedItem

                if ([string]::IsNullOrWhiteSpace($sourceRegion) -or $sourceRegion -eq $region.Name) {
                    Write-ToolLog ("检测到新区服，但当前没有可用旧区服：{0}" -f $region.Name)
                    continue
                }

                $message = "检测到新区服配置：`r`n{0}`r`n`r`n是否从下面的旧区服复制配置？`r`n{1}`r`n`r`n已存在的新区文件会先备份再覆盖。" -f $region.Name, $sourceRegion
                $answer = [System.Windows.Forms.MessageBox]::Show(
                    $message,
                    "传奇配置迁移工具",
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Question
                )

                if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
                    $script:txtTarget.Text = $region.Name
                    $script:radCopy.Checked = $true
                    $script:chkOverwrite.Checked = $true
                    Refresh-Preview
                    Invoke-ApplyPlan -AskForConfirmation $false
                } else {
                    Write-ToolLog ("已忽略新区服：{0}" -f $region.Name)
                }
            }
        }
    } catch {
        Write-ToolLog ("监听检查失败：{0}" -f $_.Exception.Message)
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "传奇配置迁移工具"
$form.StartPosition = "CenterScreen"
$form.Size = New-Object System.Drawing.Size(1080, 760)
$form.MinimumSize = New-Object System.Drawing.Size(960, 680)

$ColorBg = [System.Drawing.ColorTranslator]::FromHtml("#F5F7FB")
$ColorSurface = [System.Drawing.ColorTranslator]::FromHtml("#FFFFFF")
$ColorSurfaceSoft = [System.Drawing.ColorTranslator]::FromHtml("#F8FAFC")
$ColorBorder = [System.Drawing.ColorTranslator]::FromHtml("#D8E0EA")
$ColorText = [System.Drawing.ColorTranslator]::FromHtml("#111827")
$ColorMuted = [System.Drawing.ColorTranslator]::FromHtml("#64748B")
$ColorPrimary = [System.Drawing.ColorTranslator]::FromHtml("#0F766E")
$ColorPrimaryDark = [System.Drawing.ColorTranslator]::FromHtml("#115E59")
$ColorAccent = [System.Drawing.ColorTranslator]::FromHtml("#14B8A6")
$ColorWarning = [System.Drawing.ColorTranslator]::FromHtml("#B45309")

$font = New-Object System.Drawing.Font("Microsoft YaHei UI", 9.5)
$fontSmall = New-Object System.Drawing.Font("Microsoft YaHei UI", 8.5)
$fontStrong = New-Object System.Drawing.Font("Microsoft YaHei UI", 10, [System.Drawing.FontStyle]::Bold)
$fontTitle = New-Object System.Drawing.Font("Microsoft YaHei UI", 20, [System.Drawing.FontStyle]::Bold)
$fontSubtitle = New-Object System.Drawing.Font("Microsoft YaHei UI", 10)
$form.Font = $font
$form.BackColor = $ColorBg

function Set-FlatButtonStyle {
    param(
        [System.Windows.Forms.Button]$Button,
        [System.Drawing.Color]$BackColor,
        [System.Drawing.Color]$ForeColor,
        [System.Drawing.Color]$BorderColor
    )

    $Button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $Button.FlatAppearance.BorderSize = 1
    $Button.FlatAppearance.BorderColor = $BorderColor
    $Button.BackColor = $BackColor
    $Button.ForeColor = $ForeColor
    $Button.Cursor = [System.Windows.Forms.Cursors]::Hand
    $Button.UseVisualStyleBackColor = $false
    $Button.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 10, [System.Drawing.FontStyle]::Bold)
}

function Set-CardPanelStyle {
    param([System.Windows.Forms.Panel]$Panel)

    $Panel.BackColor = $ColorSurface
    $Panel.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
}

function New-SectionTitle {
    param(
        [string]$Text,
        [int]$X,
        [int]$Y
    )

    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.Location = New-Object System.Drawing.Point($X, $Y)
    $label.Size = New-Object System.Drawing.Size(260, 24)
    $label.ForeColor = $ColorPrimaryDark
    $label.Font = $fontStrong
    return $label
}

$headerPanel = New-Object System.Windows.Forms.Panel
$headerPanel.Location = New-Object System.Drawing.Point(0, 0)
$headerPanel.Size = New-Object System.Drawing.Size(1080, 96)
$headerPanel.Anchor = "Top,Left,Right"
$headerPanel.BackColor = $ColorPrimary
$headerPanel.Add_Paint({
    param($sender, $eventArgs)

    $rect = $sender.ClientRectangle
    if ($rect.Width -le 0 -or $rect.Height -le 0) {
        return
    }

    $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, $ColorPrimaryDark, $ColorAccent, 0)
    $eventArgs.Graphics.FillRectangle($brush, $rect)
    $brush.Dispose()
})
$form.Controls.Add($headerPanel)

$headerTitle = New-Object System.Windows.Forms.Label
$headerTitle.Text = "传奇配置迁移工具"
$headerTitle.Location = New-Object System.Drawing.Point(24, 18)
$headerTitle.Size = New-Object System.Drawing.Size(520, 34)
$headerTitle.ForeColor = [System.Drawing.Color]::White
$headerTitle.BackColor = [System.Drawing.Color]::Transparent
$headerTitle.Font = $fontTitle
$headerPanel.Controls.Add($headerTitle)

$headerSubtitle = New-Object System.Windows.Forms.Label
$headerSubtitle.Text = "合区 / 新区配置迁移"
$headerSubtitle.Location = New-Object System.Drawing.Point(27, 57)
$headerSubtitle.Size = New-Object System.Drawing.Size(520, 22)
$headerSubtitle.ForeColor = [System.Drawing.ColorTranslator]::FromHtml("#DFFCF6")
$headerSubtitle.BackColor = [System.Drawing.Color]::Transparent
$headerSubtitle.Font = $fontSubtitle
$headerPanel.Controls.Add($headerSubtitle)

$headerBadge = New-Object System.Windows.Forms.Label
$headerBadge.Text = "自动备份"
$headerBadge.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$headerBadge.Location = New-Object System.Drawing.Point(920, 28)
$headerBadge.Size = New-Object System.Drawing.Size(112, 36)
$headerBadge.Anchor = "Top,Right"
$headerBadge.BackColor = [System.Drawing.ColorTranslator]::FromHtml("#ECFEFF")
$headerBadge.ForeColor = $ColorPrimaryDark
$headerBadge.Font = $fontStrong
$headerPanel.Controls.Add($headerBadge)

$setupPanel = New-Object System.Windows.Forms.Panel
$setupPanel.Location = New-Object System.Drawing.Point(16, 112)
$setupPanel.Size = New-Object System.Drawing.Size(1032, 188)
$setupPanel.Anchor = "Top,Left,Right"
Set-CardPanelStyle -Panel $setupPanel
$form.Controls.Add($setupPanel)

$setupPanel.Controls.Add((New-SectionTitle -Text "1  选择配置目录" -X 20 -Y 14))

$lblFolder = New-Object System.Windows.Forms.Label
$lblFolder.Text = "配置目录"
$lblFolder.Location = New-Object System.Drawing.Point(22, 51)
$lblFolder.Size = New-Object System.Drawing.Size(70, 28)
$lblFolder.ForeColor = $ColorMuted
$setupPanel.Controls.Add($lblFolder)

$script:txtFolder = New-Object System.Windows.Forms.TextBox
$script:txtFolder.Location = New-Object System.Drawing.Point(96, 48)
$script:txtFolder.Size = New-Object System.Drawing.Size(700, 28)
$script:txtFolder.Anchor = "Top,Left,Right"
$script:txtFolder.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:txtFolder.BackColor = $ColorSurfaceSoft
$setupPanel.Controls.Add($script:txtFolder)

$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = "选择"
$btnBrowse.Location = New-Object System.Drawing.Point(812, 42)
$btnBrowse.Size = New-Object System.Drawing.Size(92, 40)
$btnBrowse.Anchor = "Top,Right"
Set-FlatButtonStyle -Button $btnBrowse -BackColor $ColorSurface -ForeColor $ColorPrimaryDark -BorderColor $ColorBorder
$setupPanel.Controls.Add($btnBrowse)

$btnScan = New-Object System.Windows.Forms.Button
$btnScan.Text = "扫描"
$btnScan.Location = New-Object System.Drawing.Point(916, 42)
$btnScan.Size = New-Object System.Drawing.Size(92, 40)
$btnScan.Anchor = "Top,Right"
Set-FlatButtonStyle -Button $btnScan -BackColor $ColorPrimary -ForeColor ([System.Drawing.Color]::White) -BorderColor $ColorPrimary
$setupPanel.Controls.Add($btnScan)

$script:lblSummary = New-Object System.Windows.Forms.Label
$script:lblSummary.Text = "已识别区服：请先选择 Config 目录并扫描"
$script:lblSummary.Location = New-Object System.Drawing.Point(22, 88)
$script:lblSummary.Size = New-Object System.Drawing.Size(986, 24)
$script:lblSummary.Anchor = "Top,Left,Right"
$script:lblSummary.ForeColor = $ColorMuted
$script:lblSummary.Font = $fontSmall
$setupPanel.Controls.Add($script:lblSummary)

$line = New-Object System.Windows.Forms.Panel
$line.Location = New-Object System.Drawing.Point(20, 116)
$line.Size = New-Object System.Drawing.Size(988, 1)
$line.Anchor = "Top,Left,Right"
$line.BackColor = $ColorBorder
$setupPanel.Controls.Add($line)

$setupPanel.Controls.Add((New-SectionTitle -Text "2  设置迁移方向" -X 20 -Y 128))

$lblSource = New-Object System.Windows.Forms.Label
$lblSource.Text = "旧区服"
$lblSource.Location = New-Object System.Drawing.Point(22, 159)
$lblSource.Size = New-Object System.Drawing.Size(68, 24)
$lblSource.ForeColor = $ColorMuted
$setupPanel.Controls.Add($lblSource)

$script:cmbSource = New-Object System.Windows.Forms.ComboBox
$script:cmbSource.DropDownStyle = "DropDownList"
$script:cmbSource.Location = New-Object System.Drawing.Point(96, 154)
$script:cmbSource.Size = New-Object System.Drawing.Size(320, 28)
$script:cmbSource.BackColor = $ColorSurfaceSoft
$setupPanel.Controls.Add($script:cmbSource)

$lblTarget = New-Object System.Windows.Forms.Label
$lblTarget.Text = "新区服"
$lblTarget.Location = New-Object System.Drawing.Point(438, 159)
$lblTarget.Size = New-Object System.Drawing.Size(68, 24)
$lblTarget.ForeColor = $ColorMuted
$setupPanel.Controls.Add($lblTarget)

$script:txtTarget = New-Object System.Windows.Forms.TextBox
$script:txtTarget.Location = New-Object System.Drawing.Point(510, 154)
$script:txtTarget.Size = New-Object System.Drawing.Size(498, 28)
$script:txtTarget.Anchor = "Top,Left,Right"
$script:txtTarget.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:txtTarget.BackColor = $ColorSurfaceSoft
$setupPanel.Controls.Add($script:txtTarget)

$optionsPanel = New-Object System.Windows.Forms.Panel
$optionsPanel.Location = New-Object System.Drawing.Point(16, 312)
$optionsPanel.Size = New-Object System.Drawing.Size(1032, 62)
$optionsPanel.Anchor = "Top,Left,Right"
Set-CardPanelStyle -Panel $optionsPanel
$form.Controls.Add($optionsPanel)

$script:radCopy = New-Object System.Windows.Forms.RadioButton
$script:radCopy.Text = "复制旧配置到新区"
$script:radCopy.Location = New-Object System.Drawing.Point(22, 19)
$script:radCopy.Size = New-Object System.Drawing.Size(190, 28)
$script:radCopy.Checked = $true
$script:radCopy.ForeColor = $ColorText
$script:radCopy.BackColor = $ColorSurface
$optionsPanel.Controls.Add($script:radCopy)

$script:radRename = New-Object System.Windows.Forms.RadioButton
$script:radRename.Text = "重命名旧文件"
$script:radRename.Location = New-Object System.Drawing.Point(226, 19)
$script:radRename.Size = New-Object System.Drawing.Size(150, 28)
$script:radRename.ForeColor = $ColorText
$script:radRename.BackColor = $ColorSurface
$optionsPanel.Controls.Add($script:radRename)

$script:chkOverwrite = New-Object System.Windows.Forms.CheckBox
$script:chkOverwrite.Text = "备份后覆盖新区文件"
$script:chkOverwrite.Location = New-Object System.Drawing.Point(400, 19)
$script:chkOverwrite.Size = New-Object System.Drawing.Size(210, 28)
$script:chkOverwrite.Checked = $true
$script:chkOverwrite.ForeColor = $ColorText
$script:chkOverwrite.BackColor = $ColorSurface
$optionsPanel.Controls.Add($script:chkOverwrite)

$script:chkMonitor = New-Object System.Windows.Forms.CheckBox
$script:chkMonitor.Text = "监听目录，发现新区后询问"
$script:chkMonitor.Location = New-Object System.Drawing.Point(620, 19)
$script:chkMonitor.Size = New-Object System.Drawing.Size(290, 28)
$script:chkMonitor.ForeColor = $ColorText
$script:chkMonitor.BackColor = $ColorSurface
$optionsPanel.Controls.Add($script:chkMonitor)

$previewPanel = New-Object System.Windows.Forms.Panel
$previewPanel.Location = New-Object System.Drawing.Point(16, 386)
$previewPanel.Size = New-Object System.Drawing.Size(1032, 250)
$previewPanel.Anchor = "Top,Bottom,Left,Right"
Set-CardPanelStyle -Panel $previewPanel
$form.Controls.Add($previewPanel)

$previewPanel.Controls.Add((New-SectionTitle -Text "3  预览并应用" -X 20 -Y 14))

$btnPreview = New-Object System.Windows.Forms.Button
$btnPreview.Text = "预览"
$btnPreview.Location = New-Object System.Drawing.Point(770, 12)
$btnPreview.Size = New-Object System.Drawing.Size(112, 42)
$btnPreview.Anchor = "Top,Right"
Set-FlatButtonStyle -Button $btnPreview -BackColor $ColorSurface -ForeColor $ColorPrimaryDark -BorderColor $ColorBorder
$previewPanel.Controls.Add($btnPreview)

$btnApply = New-Object System.Windows.Forms.Button
$btnApply.Text = "应用迁移"
$btnApply.Location = New-Object System.Drawing.Point(896, 12)
$btnApply.Size = New-Object System.Drawing.Size(112, 42)
$btnApply.Anchor = "Top,Right"
Set-FlatButtonStyle -Button $btnApply -BackColor $ColorPrimary -ForeColor ([System.Drawing.Color]::White) -BorderColor $ColorPrimary
$previewPanel.Controls.Add($btnApply)

$script:lblPlan = New-Object System.Windows.Forms.Label
$script:lblPlan.Text = "预览：未生成"
$script:lblPlan.Location = New-Object System.Drawing.Point(22, 48)
$script:lblPlan.Size = New-Object System.Drawing.Size(720, 24)
$script:lblPlan.Anchor = "Top,Left,Right"
$script:lblPlan.ForeColor = $ColorWarning
$script:lblPlan.Font = $fontSmall
$previewPanel.Controls.Add($script:lblPlan)

$script:lvPlan = New-Object System.Windows.Forms.ListView
$script:lvPlan.Location = New-Object System.Drawing.Point(20, 78)
$script:lvPlan.Size = New-Object System.Drawing.Size(988, 150)
$script:lvPlan.Anchor = "Top,Bottom,Left,Right"
$script:lvPlan.View = "Details"
$script:lvPlan.FullRowSelect = $true
$script:lvPlan.GridLines = $false
$script:lvPlan.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:lvPlan.BackColor = $ColorSurfaceSoft
$script:lvPlan.ForeColor = $ColorText
[void]$script:lvPlan.Columns.Add("旧文件", 360)
[void]$script:lvPlan.Columns.Add("新文件", 360)
[void]$script:lvPlan.Columns.Add("状态", 230)
$previewPanel.Controls.Add($script:lvPlan)

$logPanel = New-Object System.Windows.Forms.Panel
$logPanel.Location = New-Object System.Drawing.Point(16, 648)
$logPanel.Size = New-Object System.Drawing.Size(1032, 64)
$logPanel.Anchor = "Bottom,Left,Right"
Set-CardPanelStyle -Panel $logPanel
$form.Controls.Add($logPanel)

$script:txtLog = New-Object System.Windows.Forms.TextBox
$script:txtLog.Location = New-Object System.Drawing.Point(14, 12)
$script:txtLog.Size = New-Object System.Drawing.Size(1004, 40)
$script:txtLog.Anchor = "Top,Bottom,Left,Right"
$script:txtLog.Multiline = $true
$script:txtLog.ReadOnly = $true
$script:txtLog.ScrollBars = "Vertical"
$script:txtLog.BorderStyle = [System.Windows.Forms.BorderStyle]::None
$script:txtLog.BackColor = $ColorSurface
$script:txtLog.ForeColor = $ColorMuted
$script:txtLog.Font = $fontSmall
$logPanel.Controls.Add($script:txtLog)

$btnBrowse.Add_Click({
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = "请选择游戏的 Config 配置目录"
    $dialog.ShowNewFolderButton = $false

    if ([System.IO.Directory]::Exists($script:txtFolder.Text.Trim())) {
        $dialog.SelectedPath = $script:txtFolder.Text.Trim()
    }

    if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $script:txtFolder.Text = $dialog.SelectedPath
        Refresh-RegionList -Directory $dialog.SelectedPath
    }
})

$btnScan.Add_Click({
    Refresh-RegionList -Directory $script:txtFolder.Text.Trim()
})

$btnPreview.Add_Click({
    Refresh-Preview
})

$btnApply.Add_Click({
    Invoke-ApplyPlan -AskForConfirmation $true
})

$script:cmbSource.Add_SelectedIndexChanged({
    $script:CurrentPlan = @()
    $script:lvPlan.Items.Clear()
    $script:lblPlan.Text = "预览：未生成"
})

$script:txtTarget.Add_TextChanged({
    $script:CurrentPlan = @()
    $script:lvPlan.Items.Clear()
    $script:lblPlan.Text = "预览：未生成"
})

$script:chkMonitor.Add_CheckedChanged({
    if ($script:chkMonitor.Checked) {
        Refresh-RegionList -Directory $script:txtFolder.Text.Trim() -PreserveSelection
        Write-ToolLog "已开启目录监听。"
    } else {
        Write-ToolLog "已关闭目录监听。"
    }
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 3000
$timer.Add_Tick({ Check-NewRegions })
$timer.Start()

Write-ToolLog "已就绪。请选择游戏 Config 目录，扫描后先预览，再应用。"

[void][System.Windows.Forms.Application]::Run($form)
