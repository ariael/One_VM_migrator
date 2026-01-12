#Requires -Version 5.1
<#
V2V Migration Tool (Interactive Conflict Resolution)

Changes:
- Conflict Logic: If target folder is not empty, a custom dialog appears.
- Resolution Options:
  1. Auto-rename (Appends index _1, _2...)
  2. Manual rename
  3. Change Target Storage (CSV)
- Safety: Still ensures target folder is created/checked before VMM usage.
#>

Set-StrictMode -Version Latest

# -----------------------------
# 1. Logging & Init
# -----------------------------
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
$ResultCsv = Join-Path $ScriptDir "V2V-Migration-Results.csv"
$TraceLog = Join-Path $ScriptDir "V2V-Migration-Trace.log"

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR")][string]$Level = "INFO"
    )
    try {
        $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $line = "$timestamp [$Level] $Message"
        Add-Content -Path $TraceLog -Value $line -Encoding UTF8
    }
    catch {
        try { Write-Host ("LOGGING FAILURE: " + $Message) -ForegroundColor Red } catch {}
    }
}

function Remove-EmptyCsvFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        if (Test-Path -LiteralPath $Path) {
            $len = (Get-Item -LiteralPath $Path).Length
            if ($len -eq 0) {
                Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
            }
        }
    }
    catch { }
}

Write-Log "===== V2V Migration Tool Started (Interactive Resolution) ====="

# -----------------------------
# 2. SCVMM Module Load
# -----------------------------
try {
    $StandardPath = "C:\Program Files\Microsoft System Center\Virtual Machine Manager\bin\psModules\VirtualMachineManager\VirtualMachineManager.psd1"
    
    if (Test-Path -LiteralPath $StandardPath) {
        Import-Module $StandardPath -ErrorAction Stop
        Write-Log "SCVMM module loaded from path."
    }
    elseif (Get-Module -Name VirtualMachineManager -ListAvailable) {
        Import-Module VirtualMachineManager -ErrorAction Stop
        Write-Log "SCVMM module loaded via ListAvailable."
    }
    else {
        throw "Critical: SCVMM PowerShell module not found."
    }
}
catch {
    Write-Log ("Failed to load SCVMM module: " + $_.Exception.Message) "ERROR"
    throw
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# -----------------------------
# 3. Helpers
# -----------------------------
function Get-SafePropValue {
    param($Obj, [string]$PropName)
    try {
        $p = $Obj.PSObject.Properties[$PropName]
        if ($p) { return $p.Value }
        return $null
    }
    catch { return $null }
}

function Get-FirstNonEmptyString {
    param([AllowNull()][object[]]$Values)
    if (-not $Values) { return "" }
    foreach ($v in $Values) {
        if ($null -eq $v) { continue }
        $s = [string]$v
        if (-not [string]::IsNullOrWhiteSpace($s)) { return $s }
    }
    return ""
}

# --- Path Resolution ---
function Resolve-StorageBasePath {
    param([Parameter(Mandatory = $true)]$StorageVolume)

    $mountPoint = Get-SafePropValue -Obj $StorageVolume -PropName "MountPoint"
    $sharePath = Get-SafePropValue -Obj $StorageVolume -PropName "SharePath"
    $path = Get-SafePropValue -Obj $StorageVolume -PropName "Path"
    $cachedRoot = Get-SafePropValue -Obj $StorageVolume -PropName "_RootPath"

    $basePath = Get-FirstNonEmptyString -Values @($mountPoint, $sharePath, $path, $cachedRoot)

    # Fallback to Name
    if ([string]::IsNullOrWhiteSpace($basePath)) {
        $name = Get-SafePropValue -Obj $StorageVolume -PropName "Name"
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            if ($name -match '^[A-Za-z]:\\' -or $name -match '^\\\\') {
                $basePath = $name
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($basePath)) {
        $volName = Get-SafePropValue -Obj $StorageVolume -PropName "Name"
        throw "Selected storage volume '$volName' has no usable path properties."
    }
    return $basePath
}

function ConvertTo-ClusterStorageRoot {
    param([AllowNull()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return "" }
    $m = [regex]::Match($Path, '^(?<root>[A-Za-z]:\\ClusterStorage\\[^\\]+)')
    if ($m.Success) { return $m.Groups['root'].Value }
    return $Path.TrimEnd('\\')
}

function Get-StorageDisplayAndRootKey {
    param([Parameter(Mandatory = $true)]$Vol)

    $fsLabel = [string](Get-SafePropValue -Obj $Vol -PropName "FileSystemLabel")
    $mountPoint = [string](Get-SafePropValue -Obj $Vol -PropName "MountPoint")
    $name = [string](Get-SafePropValue -Obj $Vol -PropName "Name")
    
    $candidatePath = Get-FirstNonEmptyString -Values @($mountPoint, $name)
    
    $isValidCSV = $false
    if ($candidatePath -like "C:\ClusterStorage\*") {
        $isValidCSV = $true
    }

    $rootPath = ConvertTo-ClusterStorageRoot -Path $candidatePath
    $label = Get-FirstNonEmptyString -Values @($fsLabel, $name, $rootPath)
    if ([string]::IsNullOrWhiteSpace($label)) { $label = "Unnamed" }
    $display = "CSV - $label"

    return @{ Display = $display; RootKey = $rootPath.ToLowerInvariant(); RootPath = $rootPath; IsValid = $isValidCSV }
}

function Get-NextAvailableName {
    param($BaseName, $BasePath)
    $max = 200
    # Start checking from index 1 immediately if base exists, or check base first?
    # Logic: Check base. If taken, try _1, _2...
    
    $candidate = $BaseName
    
    # First check the base name itself
    $vmExists = $false; try { if (Get-SCVirtualMachine -Name $candidate -ErrorAction SilentlyContinue) { $vmExists = $true } } catch { $vmExists = $false }
    $folderExists = $false; try { if ((Test-Path -LiteralPath (Join-Path $BasePath $candidate)) -and ((Get-ChildItem (Join-Path $BasePath $candidate) -Force).Count -gt 0)) { $folderExists = $true } } catch { $folderExists = $false }
    
    if (-not $vmExists -and -not $folderExists) { return $candidate }

    # Iterate indexes
    for ($i = 1; $i -le $max; $i++) {
        $candidate = "{0}_{1}" -f $BaseName, $i
        
        $vmExists = $false; try { if (Get-SCVirtualMachine -Name $candidate -ErrorAction SilentlyContinue) { $vmExists = $true } } catch { $vmExists = $false }
        $folderExists = $false; try { if ((Test-Path -LiteralPath (Join-Path $BasePath $candidate)) -and ((Get-ChildItem (Join-Path $BasePath $candidate) -Force).Count -gt 0)) { $folderExists = $true } } catch { $folderExists = $false }

        if (-not $vmExists -and -not $folderExists) { return $candidate }
    }
    return $BaseName # Should not happen unless >200 duplicates
}

# -----------------------------
# 4. GUI Components & Styling
# -----------------------------
function Set-ModernTheme {
    param($Form)
    $bg = [System.Drawing.Color]::FromArgb(45, 45, 48) # Dark グレー
    $fg = [System.Drawing.Color]::FromArgb(240, 240, 240) # White-ish
    $accent = [System.Drawing.Color]::FromArgb(0, 122, 204) # VS Blue
    
    $Form.BackColor = $bg
    $Form.ForeColor = $fg
    $font = New-Object System.Drawing.Font("Segoe UI", 9)
    $Form.Font = $font

    foreach ($ctl in $Form.Controls) {
        $ctl.Font = $font
        if ($ctl -is [System.Windows.Forms.Button]) {
            $ctl.BackColor = $accent
            $ctl.ForeColor = [System.Drawing.Color]::White
            $ctl.FlatStyle = "Flat"
            $ctl.FlatAppearance.BorderSize = 0
            $ctl.Height += 5
        }
        elseif ($ctl -is [System.Windows.Forms.Label]) {
            $ctl.ForeColor = $fg
        }
        elseif ($ctl -is [System.Windows.Forms.ListBox] -or $ctl -is [System.Windows.Forms.TextBox] -or $ctl -is [System.Windows.Forms.NumericUpDown] -or $ctl -is [System.Windows.Forms.CheckedListBox]) {
            $ctl.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
            $ctl.ForeColor = $fg
            $ctl.BorderStyle = "FixedSingle"
        }
    }
}

function Select-FromList {
    param($Title, $Items, $DisplayProperty = "Name")
    if (-not $Items) { return $null }

    $Form = New-Object System.Windows.Forms.Form
    $Form.Text = $Title; $Form.Size = New-Object System.Drawing.Size(900, 600); $Form.StartPosition = "CenterScreen"
    $ListBox = New-Object System.Windows.Forms.ListBox; $ListBox.Dock = "Fill"; $ListBox.Font = New-Object System.Drawing.Font("Consolas", 10)
    
    $DisplayMap = New-Object System.Collections.Generic.List[object]
    foreach ($item in $Items) {
        $text = "Unknown"
        if ($item.GetType().Name -match "VMNetwork") {
            $desc = Get-SafePropValue -Obj $item -PropName "Description"
            $logNet = $null; try { $logNet = $item.LogicalNetwork.Name } catch {}
            $iso = $null; try { $iso = $item.IsolationType } catch {}
            
            $extras = @()
            if (-not [string]::IsNullOrWhiteSpace($logNet)) { $extras += "LogNet: $logNet" }
            if (-not [string]::IsNullOrWhiteSpace($iso) -and $iso -ne "None") { $extras += "Iso: $iso" }
            
            $extraStr = ""
            if ($extras.Count -gt 0) { $extraStr = " [{0}]" -f ($extras -join " | ") }

            if (-not [string]::IsNullOrWhiteSpace($desc)) { $text = "$($item.Name)$extraStr - $desc" } 
            else { $text = "$($item.Name)$extraStr" }
        }
        elseif ($DisplayProperty -and $null -ne $item) {
            try { $text = [string]$item.$DisplayProperty } catch { $text = [string]$item }
        }
        else { $text = [string]$item }
        [void]$ListBox.Items.Add($text); [void]$DisplayMap.Add($item)
    }

    $Btn = New-Object System.Windows.Forms.Button; $Btn.Text = "Select"; $Btn.Dock = "Bottom"; $Btn.Height = 45; $Btn.DialogResult = "None"
    $Btn.Add_Click({
            if ($ListBox.SelectedIndex -ge 0) { $Form.DialogResult = "OK"; $Form.Close() }
            else { [System.Windows.Forms.MessageBox]::Show("Please select an item.", "Selection Required") }
        })
    $Form.Controls.Add($ListBox); $Form.Controls.Add($Btn); $Form.AcceptButton = $Btn
    
    Set-ModernTheme -Form $Form

    if ($ListBox.Items.Count -gt 0) { $ListBox.SelectedIndex = 0 }

    $selected = $null
    if ($Form.ShowDialog() -eq "OK") {
        if ($ListBox.SelectedIndex -ge 0) { $selected = $DisplayMap[$ListBox.SelectedIndex] }
    }
    $Form.Dispose()
    return $selected
}

function Select-MultipleFromList {
    param($Title, $Items)
    if (-not $Items) { return @() }
    $Form = New-Object System.Windows.Forms.Form
    $Form.Text = $Title; $Form.Size = New-Object System.Drawing.Size(520, 420); $Form.StartPosition = "CenterScreen"
    $CheckedList = New-Object System.Windows.Forms.CheckedListBox; $CheckedList.Dock = "Fill"; $CheckedList.CheckOnClick = $true; $CheckedList.Font = New-Object System.Drawing.Font("Consolas", 9)
    $DisplayMap = New-Object System.Collections.Generic.List[object]
    foreach ($item in $Items) {
        [void]$CheckedList.Items.Add($item.Name, $true); [void]$DisplayMap.Add($item)
    }
    $Btn = New-Object System.Windows.Forms.Button; $Btn.Text = "Continue"; $Btn.Dock = "Bottom"; $Btn.Height = 45; $Btn.DialogResult = "None"
    $Btn.Add_Click({
            if ($CheckedList.CheckedIndices.Count -gt 0) { $Form.DialogResult = "OK"; $Form.Close() }
            else { [System.Windows.Forms.MessageBox]::Show("Please check at least one item.", "Selection Required") }
        })
    $Form.Controls.Add($CheckedList); $Form.Controls.Add($Btn)
    $Form.AcceptButton = $Btn
    
    Set-ModernTheme -Form $Form

    $selected = @()
    if ($Form.ShowDialog() -eq "OK") {
        foreach ($i in $CheckedList.CheckedIndices) { $selected += $DisplayMap[$i] }
    }
    $Form.Dispose()
    return $selected
}

function Get-VMConfig {
    param(
        $DefaultName,
        [int]$DefaultCPU = 4,
        [int]$DefaultRAM = 8192
    )
    $Form = New-Object System.Windows.Forms.Form; $Form.Text = "VM Config"; $Form.Size = New-Object System.Drawing.Size(500, 380); $Form.StartPosition = "CenterScreen"
    
    $L1 = New-Object System.Windows.Forms.Label; $L1.Text = "Name:"; $L1.Location = New-Object System.Drawing.Point(20, 20); $L1.AutoSize = $true
    $T1 = New-Object System.Windows.Forms.TextBox; $T1.Text = $DefaultName; $T1.Location = New-Object System.Drawing.Point(210, 18); $T1.Width = 250
    
    $L2 = New-Object System.Windows.Forms.Label; $L2.Text = "CPU:"; $L2.Location = New-Object System.Drawing.Point(20, 60); $L2.AutoSize = $true
    $N1 = New-Object System.Windows.Forms.NumericUpDown; $N1.Minimum = 1; $N1.Maximum = 256; $N1.Value = $DefaultCPU; $N1.Location = New-Object System.Drawing.Point(210, 58); $N1.Width = 90
    
    $L3 = New-Object System.Windows.Forms.Label; $L3.Text = "RAM (MB):"; $L3.Location = New-Object System.Drawing.Point(20, 100); $L3.AutoSize = $true
    $N2 = New-Object System.Windows.Forms.NumericUpDown; $N2.Minimum = 512; $N2.Maximum = 1048576; $N2.Increment = 256; $N2.Value = $DefaultRAM; $N2.Location = New-Object System.Drawing.Point(210, 98); $N2.Width = 140
    
    $LGen = New-Object System.Windows.Forms.Label; $LGen.Text = "Generation: Auto-detect (Source FW)"; $LGen.Location = New-Object System.Drawing.Point(20, 140); $LGen.AutoSize = $true; $LGen.ForeColor = "Gray"

    $ChkStart = New-Object System.Windows.Forms.CheckBox; $ChkStart.Text = "Start VM after migration"; $ChkStart.Location = New-Object System.Drawing.Point(210, 170); $ChkStart.AutoSize = $true
    $ChkDry = New-Object System.Windows.Forms.CheckBox; $ChkDry.Text = "Dry-run"; $ChkDry.Location = New-Object System.Drawing.Point(210, 200); $ChkDry.AutoSize = $true
    
    $Btn = New-Object System.Windows.Forms.Button; $Btn.Text = "CONTINUE"; $Btn.Location = New-Object System.Drawing.Point(210, 250); $Btn.Size = New-Object System.Drawing.Size(140, 45); $Btn.DialogResult = "OK"
    
    $Form.Controls.AddRange(@($L1, $T1, $L2, $N1, $L3, $N2, $LGen, $ChkStart, $ChkDry, $Btn)); $Form.AcceptButton = $Btn
    
    Set-ModernTheme -Form $Form
    $Btn.BackColor = [System.Drawing.Color]::FromArgb(0, 150, 136) # Teal accent

    if ($Form.ShowDialog() -eq "OK") {
        if ([string]::IsNullOrWhiteSpace($T1.Text)) { return $null }
        return @{ Name = $T1.Text; CPU = [int]$N1.Value; RAM = [int]$N2.Value; StartVM = [bool]$ChkStart.Checked; DryRun = [bool]$ChkDry.Checked }
    }
    return $null
}

# --- NEW: Conflict Resolution Dialog ---
function Resolve-PathConflict {
    param(
        [string]$ConflictPath,
        [string]$SuggestedName
    )

    $Form = New-Object System.Windows.Forms.Form
    $Form.Text = "Target Path Conflict"
    $Form.Size = New-Object System.Drawing.Size(550, 350)
    $Form.StartPosition = "CenterScreen"
    $Form.FormBorderStyle = "FixedDialog"
    $Form.MaximizeBox = $false

    $Lbl = New-Object System.Windows.Forms.Label
    $Lbl.Text = "WARNING: The target folder is NOT EMPTY:`n$ConflictPath`n`nPlease choose an action:"
    $Lbl.Location = New-Object System.Drawing.Point(20, 20)
    $Lbl.Size = New-Object System.Drawing.Size(500, 60)
    $Lbl.ForeColor = "Red"
    $Lbl.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)

    # Option 1: Suggestion
    $RadioSuggest = New-Object System.Windows.Forms.RadioButton
    $RadioSuggest.Text = "Use suggested name: $SuggestedName"
    $RadioSuggest.Location = New-Object System.Drawing.Point(30, 90)
    $RadioSuggest.Size = New-Object System.Drawing.Size(400, 30)
    $RadioSuggest.Checked = $true

    # Option 2: Manual
    $RadioManual = New-Object System.Windows.Forms.RadioButton
    $RadioManual.Text = "Rename manually:"
    $RadioManual.Location = New-Object System.Drawing.Point(30, 130)
    $RadioManual.Size = New-Object System.Drawing.Size(150, 30)

    $TxtManual = New-Object System.Windows.Forms.TextBox
    $TxtManual.Location = New-Object System.Drawing.Point(180, 130)
    $TxtManual.Size = New-Object System.Drawing.Size(250, 25)
    $TxtManual.Enabled = $false
    
    # Event to toggle textbox
    $RadioManual.Add_CheckedChanged({ $TxtManual.Enabled = $RadioManual.Checked })

    # Option 3: Change Storage
    $BtnStorage = New-Object System.Windows.Forms.Button
    $BtnStorage.Text = "Select Different Storage Volume (CSV)"
    $BtnStorage.Location = New-Object System.Drawing.Point(30, 180)
    $BtnStorage.Size = New-Object System.Drawing.Size(250, 30)
    $BtnStorage.Click += { $Form.Tag = "STORAGE"; $Form.DialogResult = "OK"; $Form.Close() }

    # Main Action Buttons
    $BtnOK = New-Object System.Windows.Forms.Button
    $BtnOK.Text = "Confirm Action"
    $BtnOK.Location = New-Object System.Drawing.Point(280, 250)
    $BtnOK.Size = New-Object System.Drawing.Size(120, 40)
    $BtnOK.DialogResult = "OK"

    $BtnCancel = New-Object System.Windows.Forms.Button
    $BtnCancel.Text = "Cancel Migration"
    $BtnCancel.Location = New-Object System.Drawing.Point(410, 250)
    $BtnCancel.Size = New-Object System.Drawing.Size(120, 40)
    $BtnCancel.DialogResult = "Cancel"

    $Form.Controls.AddRange(@($Lbl, $RadioSuggest, $RadioManual, $TxtManual, $BtnStorage, $BtnOK, $BtnCancel))
    $Form.AcceptButton = $BtnOK
    $Form.CancelButton = $BtnCancel

    Set-ModernTheme -Form $Form
    $Lbl.ForeColor = [System.Drawing.Color]::Tomato # Modern Red
    $BtnOK.BackColor = [System.Drawing.Color]::FromArgb(0, 150, 136)
    $BtnStorage.BackColor = [System.Drawing.Color]::FromArgb(100, 100, 100)

    if ($Form.ShowDialog() -eq "OK") {
        # Check if Storage button was clicked (via Tag)
        if ($Form.Tag -eq "STORAGE") {
            return @{ Action = "ChangeStorage" }
        }
        
        if ($RadioSuggest.Checked) {
            return @{ Action = "Rename"; Name = $SuggestedName }
        }
        elseif ($RadioManual.Checked) {
            if ([string]::IsNullOrWhiteSpace($TxtManual.Text)) {
                return @{ Action = "Invalid" }
            }
            return @{ Action = "Rename"; Name = $TxtManual.Text }
        }
    }

    return @{ Action = "Cancel" }
}

function Wait-SCVMMJob {
    param($Job, [int]$PollSeconds = 5)
    $lastSt = $null
    $lastPerc = $null
    $jobId = try { $Job.ID } catch { $null }
    if (-not $jobId) { return $Job }
    Write-Log "SCVMM Job Started. ID: $jobId" "INFO"
    while ($true) {
        $current = try { Get-SCJob -ID $jobId } catch { $Job }
        $st = $current.Status; $perc = $current.ProgressValue
        if ($st -ne $lastSt -or $perc -ne $lastPerc) {
            Write-Log "Job $jobId | Status: $st | Progress: $perc%" "INFO"
            $lastSt = $st; $lastPerc = $perc
        }
        if ($st -match "Completed|Failed|Canceled|Cancelled") { return $current }
        Start-Sleep -Seconds $PollSeconds
    }
}

# -----------------------------
# 6. MAIN LOGIC
# -----------------------------
function Main {
    try {
        $ErrorActionPreference = "Stop"

        # --- A. Common Selections ---
        $vCenter = Select-FromList -Title "Select vCenter" -Items (Get-SCVirtualizationManager)
        if (-not $vCenter) { throw "No vCenter selected." }

        $SourceVMs = Get-SCVirtualMachine | Where-Object { $_.VirtualizationPlatform -eq "VMwareESX" -and $_.VMHost.VirtualizationManager.Name -eq $vCenter.Name }
        $SourceVM = Select-FromList -Title "Select VMware VM" -Items $SourceVMs
        if (-not $SourceVM) { throw "No source VM selected." }

        $Cluster = Select-FromList -Title "Select Target Cluster" -Items (Get-SCVMHostCluster)
        if (-not $Cluster) { throw "No cluster selected." }

        $HostNode = Select-FromList -Title "Select Target Host Node" -Items ($Cluster.Nodes)
        if (-not $HostNode) { throw "No host selected." }

        # --- B. Loop for Storage/Path Validation ---
        $storageSelected = $false
        $StorageVolume = $null
        $Specs = $null
        $basePath = ""
        $validPathConfirmed = $false

        # Initial Storage Fetch (Scoped to Host)
        $allVolumes = @(Get-SCStorageVolume -VMHost $HostNode | Where-Object { $_.Capacity -gt 0 })
        $normalized = @()
        foreach ($v in $allVolumes) {
            $meta = Get-StorageDisplayAndRootKey -Vol $v
            if ($meta.IsValid -eq $false -or $meta.RootPath -notlike "C:\ClusterStorage\*") { continue }
            $v | Add-Member -NotePropertyName _RootKey -NotePropertyValue $meta.RootKey -Force
            $v | Add-Member -NotePropertyName _RootPath -NotePropertyValue $meta.RootPath -Force
            $v | Add-Member -NotePropertyName DisplayName -NotePropertyValue $meta.Display -Force
            $score = 0
            if (-not [string]::IsNullOrEmpty((Get-SafePropValue -Obj $v -PropName "MountPoint"))) { $score += 100 }
            if (-not [string]::IsNullOrEmpty((Get-SafePropValue -Obj $v -PropName "SharePath"))) { $score += 50 }
            if (-not [string]::IsNullOrEmpty($meta.RootPath)) { $score += 10 }
            $v | Add-Member -NotePropertyName _ObjQuality -NotePropertyValue $score -Force
            $normalized += $v
        }
        if ($normalized.Count -eq 0) { throw "No valid CSV volumes found." }
        $Volumes = $normalized | Group-Object -Property _RootKey | ForEach-Object { $_.Group | Sort-Object _ObjQuality -Descending | Select-Object -First 1 } | Sort-Object DisplayName

        # --- PATH CHECK LOOP ---
        do {
            # 1. Select Storage (If not yet selected or requested to change)
            if (-not $storageSelected) {
                $StorageVolume = Select-FromList -Title "Select Cluster Storage (CSV)" -Items $Volumes -DisplayProperty "DisplayName"
                if (-not $StorageVolume) { throw "No storage volume selected." }
                $basePath = Resolve-StorageBasePath -StorageVolume $StorageVolume
                $basePath = ConvertTo-ClusterStorageRoot -Path $basePath
                $storageSelected = $true
            }

            # 2. Configure VM (If not yet configured)
            if (-not $Specs) {
                $defCpu = 4; if ($SourceVM.CPUCount) { $defCpu = $SourceVM.CPUCount }
                $defRam = 8192; if ($SourceVM.Memory) { $defRam = $SourceVM.Memory }
                
                $Specs = Get-VMConfig -DefaultName ($SourceVM.Name + "_V2V") -DefaultCPU $defCpu -DefaultRAM $defRam
                if (-not $Specs) { throw "No VM config provided." }
            }

            # 3. Calculate Path
                    $VMPath = Join-Path -Path $basePath -ChildPath $Specs.Name
        
                #po výpočtu $VMPath si udělej UNC variantu na cílový host
                $drive = $VMPath.Substring(0,1)
                $remoteVMPath = "\\$($HostNode.Name)\$drive`$" + $VMPath.Substring(2)

                # 4. Check for Conflict (Folder exists AND is not empty) – kontroluj na hostu
                $isConflict = $false
                if (Test-Path -LiteralPath $remoteVMPath) {
                    $content = Get-ChildItem -LiteralPath $remoteVMPath -Force -ErrorAction SilentlyContinue
                    if ($content.Count -gt 0) { $isConflict = $true }
                }

            if ($isConflict) {
                # Determine suggestion
                $suggestion = Get-NextAvailableName -BaseName $Specs.Name -BasePath $basePath
                
                # Show Resolution Dialog
                $decision = Resolve-PathConflict -ConflictPath $VMPath -SuggestedName $suggestion
                
                switch ($decision.Action) {
                    "Rename" {
                        $Specs.Name = $decision.Name
                        # Loop triggers again to check new name
                    }
                    "ChangeStorage" {
                        $storageSelected = $false # Triggers re-selection
                    }
                    "Cancel" {
                        Write-Host "Migration cancelled by user." -ForegroundColor Yellow
                        return
                    }
                    "Invalid" {
                        [System.Windows.Forms.MessageBox]::Show("Invalid name entered.", "Error", "OK", "Error")
                    }
                }
            }
            else {
                # Path is clean (either doesn't exist or is empty)
                $validPathConfirmed = $true
            }

        } until ($validPathConfirmed)


        # --- C. Network ---
        $Network = Select-FromList -Title "Select VM Network" -Items (Get-SCVMNetwork)
        if (-not $Network) { throw "No network selected." }

        # --- D. Disks & NICs ---
        $SourceDisks = @($SourceVM.VirtualHardDisks)
        $SelectedDisks = $SourceDisks
        if ($SourceDisks.Count -gt 1) {
            if ([System.Windows.Forms.MessageBox]::Show("Select specific disks?", "Disks", [System.Windows.Forms.MessageBoxButtons]::YesNo) -eq "Yes") {
                $SelectedDisks = Select-MultipleFromList -Title "Select Disks" -Items $SourceDisks
            }
        }
        if (-not $SelectedDisks) { throw "No disks selected." }

        $SourceNics = @(Get-SCVirtualNetworkAdapter -VM $SourceVM)
        $SelectedNic = Select-FromList -Title "Select Source NIC" -Items $SourceNics
        if (-not $SelectedNic) { throw "No source NIC selected." }


        # --- E. Execution ---
        Write-Log "Target Path Confirmed: $VMPath" "INFO"

        Remove-EmptyCsvFile -Path $ResultCsv
        if ($Specs.DryRun) {
            Write-Log "DRY-RUN: Simulation only." "INFO"
            $Row = New-Object PSObject -Property @{ Timestamp = [datetime]::Now; DryRun = $true; NewName = $Specs.Name; Path = $VMPath; Result = "DryRun" }
            $Row | Export-Csv -Path $ResultCsv -Append -NoTypeInformation
            Write-Host "Dry-run successful. Path was: $VMPath" -ForegroundColor Green
            return
        }

        # Safe Directory Creation – vytvoř na hostu
            if (-not (Test-Path -LiteralPath $remoteVMPath)) {
                Write-Log "Creating target directory on host [$($HostNode.Name)]: $VMPath" "INFO"
                New-Item -Path $remoteVMPath -ItemType Directory -Force | Out-Null
            } else {
                Write-Log "Using existing empty directory on host [$($HostNode.Name)]: $VMPath" "INFO"
            }

        $V2VParams = @{
            VM       = $SourceVM
            VMHost   = $HostNode
            Name     = $Specs.Name
            Path     = $VMPath
            CPUCount = [int]$Specs.CPU
            MemoryMB = [int]$Specs.RAM
            StartVM  = [bool]$Specs.StartVM
        }

        Write-Log "Starting V2V Migration for $($Specs.Name)..." "INFO"
        
        $job = $null
        $null = New-SCV2V @V2VParams -RunAsynchronously -JobVariable job

        if (-not $job) { throw "Migration started but no Job object returned." }

        $finalJob = Wait-SCVMMJob -Job $job

        # --- F. Post-Processing ---
        $ResolvedNewVM = Get-SCVirtualMachine -Name $Specs.Name -ErrorAction SilentlyContinue | Select-Object -First 1
        
        $mac = "Unknown"
        if ($ResolvedNewVM) {
            $adapters = @(Get-SCVirtualNetworkAdapter -VM $ResolvedNewVM)
            $targetAdapter = $adapters | Where-Object { $_.Name -eq $SelectedNic.Name } | Select-Object -First 1
            if (-not $targetAdapter) { $targetAdapter = $adapters | Select-Object -First 1 }

            if ($targetAdapter) {
                Set-SCVirtualNetworkAdapter -VirtualNetworkAdapter $targetAdapter -VMNetwork $Network -IPv4AddressType Dynamic | Out-Null
                $mac = $targetAdapter.EthernetAddress
            }
        }

        $status = try { $finalJob.Status } catch { "Unknown" }
        $Row = New-Object PSObject -Property @{ Timestamp = [datetime]::Now; DryRun = $false; NewName = $Specs.Name; Status = $status; MAC = $mac }
        $Row | Export-Csv -Path $ResultCsv -Append -NoTypeInformation

        if ($status -eq "Failed") {
            Write-Host "MIGRATION FAILED." -ForegroundColor Red
            if ($finalJob.ErrorInfo) { Write-Host $finalJob.ErrorInfo -ForegroundColor Yellow }
        }
        else {
            Write-Host "MIGRATION SUCCESSFUL." -ForegroundColor Green
        }

    }
    catch {
        $msg = $_.Exception.Message
        Write-Log "CRITICAL ERROR: $msg" "ERROR"
        Write-Error $msg
    }
}

Main