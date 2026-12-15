# Creates the driver's device preferences and their translations in your SmartThings account.
# Run once per account from the repository root:  & .\tools\create-preferences.ps1
# Preferences that already exist are reported and skipped. The created ids have the form
# <your-namespace>.<name>; the profiles and src/init.lua expect the namespace set in
# src/init.lua (PREF_NS) and in profiles/*.yml - update both if yours differs.
[CmdletBinding()]
param(
    [string]$PreferencesDir = (Join-Path $PSScriptRoot '..\preferences')
)

# Native CLI errors (e.g. 409 = already exists) are handled via $LASTEXITCODE below.
$ErrorActionPreference = 'Continue'
$translationsDir = Join-Path $PreferencesDir 'translations'

foreach ($file in Get-ChildItem -Path $PreferencesDir -Filter '*.json' -File) {
    $name = $file.BaseName
    Write-Host "== $name"
    $created = smartthings devicepreferences:create -i $file.FullName -j | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "create failed for $name (409 = already exists); add translations manually if needed"
        continue
    }
    $id = ($created | ConvertFrom-Json).preferenceId
    Write-Host "created $id"

    foreach ($tr in Get-ChildItem -Path $translationsDir -Filter "$name.*.json" -File) {
        smartthings devicepreferences:translations:create $id -i $tr.FullName -j | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "translation $($tr.Name) failed for $id" }
        else { Write-Host "  translation $($tr.Name)" }
    }
}
