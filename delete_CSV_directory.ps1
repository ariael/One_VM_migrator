# ------------------------------------------------------------------------------
# FINAL CSV CLEANER (Syntax Fixed)
# ------------------------------------------------------------------------------
# Purpose:  1. Lists Unique CSVs from VMM.
#           2. Tests Remote PowerShell connectivity.
#           3. Scans and Deletes orphans via Invoke-Command.
# ------------------------------------------------------------------------------

# --- 1. CONFIGURATION ---
$VMMServerName = "localhost"

# System folders to ignore
$SystemExclusions = @(
    '$Recycle.Bin',
    'System Volume Information',
    'VMMGE',
    'GuardedHost'
)

# --- 2. INITIALIZATION ---

Write-Host ">>> Initializing VMM Module..." -ForegroundColor Cyan
try {
    Import-Module VirtualMachineManager -ErrorAction Stop
}
catch {
    Write-Error "Failed to load VirtualMachineManager module."
    Exit
}
$VMMContext = Get-SCVMMServer -ComputerName $VMMServerName

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# --- 2.1 GUI Subsystem ---
function Set-ModernTheme {
    param($Form)
    $bg = [System.Drawing.Color]::FromArgb(45, 45, 48)
    $fg = [System.Drawing.Color]::FromArgb(240, 240, 240)
    $accent = [System.Drawing.Color]::FromArgb(0, 122, 204)
    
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

function Select-MultipleFromList {
    param($Title, $Items, $DisplayProperty = "Name")
    if (-not $Items) { return @() }
    $Form = New-Object System.Windows.Forms.Form
    $Form.Text = $Title; $Form.Size = New-Object System.Drawing.Size(650, 480); $Form.StartPosition = "CenterScreen"
    $CheckedList = New-Object System.Windows.Forms.CheckedListBox; $CheckedList.Dock = "Fill"; $CheckedList.CheckOnClick = $true
    
    $DisplayMap = New-Object System.Collections.Generic.List[object]
    foreach ($item in $Items) {
        $text = "Unknown"
        if ($DisplayProperty -and $null -ne $item) {
            try { $text = [string]$item.$DisplayProperty } catch { $text = [string]$item }
        }
        else { $text = [string]$item }
        
        [void]$CheckedList.Items.Add($text, $true); [void]$DisplayMap.Add($item)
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

# --- 3. CSV SELECTION (DEDUPLICATED) ---

Write-Host ">>> Retrieving Cluster Shared Volumes from VMM..." -ForegroundColor Cyan
$AllVolumes = Get-SCStorageVolume -VMMServer $VMMContext

# Filter for CSV paths only
$CsvRaw = $AllVolumes | Where-Object { $_.MountPoints -like "C:\ClusterStorage\*" }

# List to hold unique entries
$UniqueCsvList = @()

# Group by Path to remove duplicates
$Groups = $CsvRaw | Group-Object -Property @{Expression = { $_.MountPoints[0] } }

foreach ($g in $Groups) {
    # Pick the first object to get a representative Host Name
    $Rep = $g.Group | Select-Object -First 1
    
    $ScannerNode = $Rep.VMHost.Name
    $Path = $g.Name 

    $UniqueCsvList += [PSCustomObject]@{
        Name        = $Rep.Name
        Path        = $Path
        ScannerNode = $ScannerNode
    }
}

# --- SHOW MENU ---
$SelectedCSVs = Select-MultipleFromList -Title "SELECT Volumes to Clean" -Items $UniqueCsvList -DisplayProperty "Path"

if (-not $SelectedCSVs) {
    Write-Warning "No CSV selected. Exiting."
    Exit
}

Write-Host ">>> Selected $($SelectedCSVs.Count) volumes for processing." -ForegroundColor Green


# --- 4. BUILD WHITELIST (Active VM Paths) ---
Write-Host ">>> Building Whitelist of active VM paths..." -ForegroundColor Cyan
$ActiveVMs = Get-SCVirtualMachine -VMMServer $VMMContext
$ProtectedPaths = New-Object System.Collections.Generic.List[string]

foreach ($VM in $ActiveVMs) {
    if ($VM.Location) { $ProtectedPaths.Add($VM.Location.TrimEnd('\')) }
    if ($VM.CheckpointLocation) { $ProtectedPaths.Add($VM.CheckpointLocation.TrimEnd('\')) }
    
    $Disks = Get-SCVirtualHardDisk -VM $VM
    foreach ($Disk in $Disks) {
        if ($Disk.Location) {
            $ParentDir = Split-Path -Path $Disk.Location -Parent
            $ProtectedPaths.Add($ParentDir.TrimEnd('\'))
        }
    }
}
Write-Host " -> Whitelist loaded ($($ProtectedPaths.Count) paths)." -ForegroundColor Gray


# --- 5. SCANNING PHASE (Remote PowerShell) ---

$AllOrphans = New-Object System.Collections.Generic.List[PSObject]

foreach ($Target in $SelectedCSVs) {
    
    $Path = $Target.Path
    $Node = $Target.ScannerNode
    
    Write-Host "`n>>> Processing: $($Target.Name)" -ForegroundColor Yellow
    Write-Host " -> Path: $Path"
    Write-Host " -> Node: $Node"

    if ([string]::IsNullOrEmpty($Path)) { continue }

    # CHECK REMOTE POWERSHELL CONNECTIVITY
    Write-Host " -> Testing WinRM connection to $Node..." -NoNewline
    if (Test-WSMan -ComputerName $Node -ErrorAction SilentlyContinue) {
        Write-Host " [OK]" -ForegroundColor Green
    }
    else {
        Write-Host " [FAILED]" -ForegroundColor Red
        Write-Warning "    Skipping this node. Ensure WinRM is enabled and you have Admin rights."
        continue
    }

    # EXECUTE REMOTE SCAN
    try {
        $RemoteResults = Invoke-Command -ComputerName $Node -ArgumentList $Path, $SystemExclusions -ScriptBlock {
            param($TargetRoot, $Exclusions)
            
            $Found = New-Object System.Collections.Generic.List[PSObject]
            
            if (Test-Path -Path $TargetRoot) {
                $CleanRoot = $TargetRoot.TrimEnd('\')
                $SubDirs = Get-ChildItem -Path $CleanRoot -Directory
                
                foreach ($Dir in $SubDirs) {
                    if ($Exclusions -notcontains $Dir.Name) {
                        $Obj = New-Object PSObject -Property @{
                            FolderName    = $Dir.Name
                            FullPath      = $Dir.FullName
                            LastWriteTime = $Dir.LastWriteTime
                            ScannedOnNode = $env:COMPUTERNAME
                        }
                        $Found.Add($Obj)
                    }
                }
            }
            return $Found
        }

        # FILTER RESULTS LOCALLY
        if ($RemoteResults) {
            foreach ($Item in $RemoteResults) {
                $TrimmedPath = $Item.FullPath.TrimEnd('\')
                
                if ($ProtectedPaths -notcontains $TrimmedPath) {
                    $Age = (New-TimeSpan -Start $Item.LastWriteTime -End (Get-Date)).Days
                    $Item | Add-Member -MemberType NoteProperty -Name "DaysOld" -Value $Age
                    $AllOrphans.Add($Item)
                }
            }
        }
        
    }
    catch {
        # FIX: Added $() around Node to prevent parser error with colon
        Write-Error "    [ERROR] Remote execution failed on $($Node): $_"
    }
}


# --- 6. DELETION SELECTION ---

if ($AllOrphans.Count -eq 0) {
    Write-Host "`n>>> System is clean. No orphans found." -ForegroundColor Green
    Exit
}

Write-Host "`n>>> Found $($AllOrphans.Count) orphaned folders." -ForegroundColor Yellow

$FoldersToDelete = Select-MultipleFromList -Title "SELECT FOLDERS TO PERMANENTLY DELETE" -Items $AllOrphans -DisplayProperty "FullPath"

if (-not $FoldersToDelete) {
    Write-Host "No folders selected. Exiting."
    Exit
}


# --- 7. EXECUTE DELETION (Remote PowerShell) ---

Write-Host "`n>>> Deleting selected folders..." -ForegroundColor Red

# Group by Node
$Nodes = $FoldersToDelete | Select-Object -ExpandProperty ScannedOnNode -Unique

foreach ($Node in $Nodes) {
    $PathsToRemove = ($FoldersToDelete | Where-Object { $_.ScannedOnNode -eq $Node }).FullPath
    
    Write-Host " -> Connecting to Node: $Node"
    
    Invoke-Command -ComputerName $Node -ArgumentList $PathsToRemove -ScriptBlock {
        param($Paths)
        foreach ($P in $Paths) {
            Write-Host "    Deleting: $P"
            try {
                Remove-Item -Path $P -Recurse -Force -ErrorAction Stop
            }
            catch {
                Write-Error "    FAILED: $_"
            }
        }
    }
}

Write-Host "`n[DONE] Cleanup finished." -ForegroundColor Green