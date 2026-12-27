# ============================================================================
# Script Name : create-shortcuts.ps1
# Description : Creates Windows Desktop shortcuts for Gada infrastructure.
#
# Shortcuts Created:
#   1. Gada - Start   : Starts Gada infrastructure and applications.
#   2. Gada - Destroy : Destroys Gada infrastructure.
#
# Requirements:
#   - Git for Windows must be installed.
#   - gada-start.sh and gada-destroy.sh must exist in the K3s directory.
#   - PowerShell must be available on Windows.
#
# Usage:
#   powershell -File .\create-shortcuts.ps1
#
# Notes:
#   - Existing shortcuts will be overwritten.
#   - Git Bash is detected automatically.
#   - The terminal remains open after execution for reviewing output.
#   - This script only creates shortcuts; it does not execute Gada scripts.
# ============================================================================

# Stop execution immediately if any PowerShell command encounters an error.
$ErrorActionPreference = 'Stop'

# ============================================================================
# 1. CONFIGURATION
# ============================================================================

# Define the Git Bash path to the directory containing the Gada scripts.
$WindowsFolder = $PSScriptRoot

# Define the Gada shell scripts used by the Desktop shortcuts.
$StartScript = 'gada-start.sh'
$DestroyScript = 'gada-destroy.sh'

# Define the shortcut names displayed on the Windows Desktop.
$StartShortcutName = 'Gada - Start'
$DestroyShortcutName = 'Gada - Destroy'

# ============================================================================
# 2. LOCATE GIT FOR WINDOWS AND GIT BASH
# ============================================================================

# Display the Git detection status.
Write-Host "`nLocating Git for Windows..." -ForegroundColor Cyan

# Locate the installed Git executable.
$GitCommand = Get-Command git.exe -ErrorAction Stop

# Retrieve the full path of the Git executable.
$GitExecutable = $GitCommand.Source

# Derive the Git installation root directory.
# Example:
#   Git executable: C:\Program Files\Git\mingw64\bin\git.exe
#   Git root:       C:\Program Files\Git
$GitRoot = Split-Path (Split-Path (Split-Path $GitExecutable))

# Define possible Git Bash executable locations.
# Git for Windows may install Bash in different directories.
$BashCandidates = @(
    (Join-Path $GitRoot 'usr\bin\bash.exe')
    (Join-Path $GitRoot 'bin\bash.exe')
    (Join-Path $GitRoot 'mingw64\bin\bash.exe')
)

# Find the first existing Git Bash executable.
$BashExecutable = $BashCandidates |
    Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
    Select-Object -First 1

# Stop execution if Git Bash cannot be located.
if (-not $BashExecutable) {
    throw "Git Bash executable not found. Checked: $($BashCandidates -join ', ')"
}

# Convert the script directory to the path format understood by Git Bash.
$env:GADA_SHORTCUT_PATH = $WindowsFolder
try {
    $BashFolder = (& $BashExecutable --login -c 'cygpath -u "$GADA_SHORTCUT_PATH"').Trim()
    if ($LASTEXITCODE -ne 0 -or -not $BashFolder) {
        throw "Could not convert the script directory for Git Bash: $WindowsFolder"
    }
}
finally {
    Remove-Item Env:GADA_SHORTCUT_PATH -ErrorAction SilentlyContinue
}

# Display the detected Git installation paths.
Write-Host "Git executable : $GitExecutable" -ForegroundColor Green
Write-Host "Git root       : $GitRoot" -ForegroundColor Green
Write-Host "Git Bash       : $BashExecutable" -ForegroundColor Green

# Locate the Git Bash executable icon.
$GitBashIcon = Join-Path $GitRoot 'git-bash.exe'

# ============================================================================
# 3. VALIDATE GADA SCRIPT FILES
# ============================================================================

# Display the validation status.
Write-Host "`nValidating Gada scripts..." -ForegroundColor Cyan

# Verify that the configured Gada directory exists.
if (-not (Test-Path -LiteralPath $WindowsFolder -PathType Container)) {
    throw "Gada directory does not exist: $WindowsFolder"
}

# Define the list of shell scripts required for shortcut creation.
$RequiredScripts = @(
    $StartScript
    $DestroyScript
)

# Verify that each required shell script exists.
foreach ($Script in $RequiredScripts) {

    # Construct the complete Windows path of the shell script.
    $ScriptPath = Join-Path $WindowsFolder $Script

    # Stop execution if the required script is missing.
    if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
        throw "Required script is missing: $ScriptPath"
    }

    # Display successful script validation.
    Write-Host "Found: $ScriptPath" -ForegroundColor Green
}

# ============================================================================
# 4. INITIALIZE WINDOWS DESKTOP SHORTCUT CREATION
# ============================================================================

# Retrieve the current user's actual Windows Desktop directory.
$DesktopPath = [Environment]::GetFolderPath('Desktop')

# Verify that the Desktop directory exists.
if (-not (Test-Path -LiteralPath $DesktopPath -PathType Container)) {
    throw "Desktop directory not found: $DesktopPath"
}

# Initialize the Windows Script Host COM object for creating shortcuts.
$Shell = New-Object -ComObject WScript.Shell

# ============================================================================
# 5. DEFINE THE GADA SHORTCUT CREATION FUNCTION
# ============================================================================

function New-GadaShortcut {

    # Define the parameters required to create a Gada shortcut.
    param(
        [Parameter(Mandatory = $true)]
        [string]$ShortcutName,

        [Parameter(Mandatory = $true)]
        [string]$ScriptName,

        [Parameter(Mandatory = $true)]
        [string]$CompletionMessage
    )

    # Construct the complete Windows Desktop shortcut path.
    $ShortcutPath = Join-Path $DesktopPath "$ShortcutName.lnk"

    # Create a new shortcut or overwrite an existing shortcut.
    $Shortcut = $Shell.CreateShortcut($ShortcutPath)

    # Set Git Bash as the executable used to launch the shortcut.
    $Shortcut.TargetPath = $BashExecutable

    # Change to the Gada directory before executing the requested script.
    # Keep the terminal open after execution so the user can review output.
    $BashCommand = "cd '$BashFolder' && bash './$ScriptName'; echo; read -r -p '$CompletionMessage' _"

    # Pass the Git Bash command-line arguments to the shortcut.
    $Shortcut.Arguments = "--login -i -c `"$BashCommand`""

    # Set the working directory to the Gada K3s directory.
    $Shortcut.WorkingDirectory = $WindowsFolder

    # Open the Git Bash terminal in a normal window.
    $Shortcut.WindowStyle = 1

    # Assign the Git Bash icon if the icon file exists.
    if (Test-Path -LiteralPath $GitBashIcon -PathType Leaf) {
        $Shortcut.IconLocation = "$GitBashIcon,0"
    }

    # Set the description displayed in the shortcut properties.
    $Shortcut.Description = $ShortcutName

    # Save the Windows Desktop shortcut.
    $Shortcut.Save()

    # Display the shortcut creation confirmation.
    Write-Host "Created successfully: $ShortcutPath" -ForegroundColor Green
}

# ============================================================================
# 6. CREATE GADA DESKTOP SHORTCUTS
# ============================================================================

# Display the shortcut creation status.
Write-Host "`nCreating Gada Desktop shortcuts..." -ForegroundColor Cyan

# Create the shortcut used to start Gada infrastructure.
New-GadaShortcut `
    -ShortcutName $StartShortcutName `
    -ScriptName $StartScript `
    -CompletionMessage 'Gada Start process finished. Press Enter to close this window.'

# Create the shortcut used to destroy Gada infrastructure.
New-GadaShortcut `
    -ShortcutName $DestroyShortcutName `
    -ScriptName $DestroyScript `
    -CompletionMessage 'Gada Destroy process finished. Press Enter to close this window.'

# ============================================================================
# 7. VALIDATE CREATED DESKTOP SHORTCUTS
# ============================================================================

# Display the final validation status.
Write-Host "`nValidating Desktop shortcuts..." -ForegroundColor Cyan

# Define the expected Desktop shortcut filenames.
$ExpectedShortcuts = @(
    "$StartShortcutName.lnk"
    "$DestroyShortcutName.lnk"
)

# Verify that both Desktop shortcuts were created successfully.
foreach ($ShortcutFile in $ExpectedShortcuts) {

    # Construct the complete shortcut path.
    $ShortcutPath = Join-Path $DesktopPath $ShortcutFile

    # Confirm that the shortcut exists.
    if (Test-Path -LiteralPath $ShortcutPath -PathType Leaf) {
        Write-Host "Verified: $ShortcutPath" -ForegroundColor Green
    }
    else {
        throw "Shortcut creation failed: $ShortcutPath"
    }
}

# ============================================================================
# 8. DISPLAY COMPLETION MESSAGE
# ============================================================================

# Display the successful execution message.
Write-Host "`n============================================================" -ForegroundColor Green
Write-Host " GADA DESKTOP SHORTCUTS CREATED SUCCESSFULLY" -ForegroundColor Green
Write-Host "============================================================" -ForegroundColor Green

# Display the shortcuts created on the Windows Desktop.
Write-Host "`nAvailable shortcuts:" -ForegroundColor Cyan
Write-Host "  1. Gada - Start"
Write-Host "  2. Gada - Destroy"

# Display the Desktop directory containing the shortcuts.
Write-Host "`nDesktop location: $DesktopPath"

# Display the final instruction.
Write-Host "`nYou can now use the shortcuts from your Windows Desktop." -ForegroundColor Green