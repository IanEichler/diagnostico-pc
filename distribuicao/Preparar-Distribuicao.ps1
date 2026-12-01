#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$projeto = Split-Path -Parent $PSScriptRoot
$destino = Join-Path $projeto 'dist\ie-diag'
$output = Join-Path $destino '.vercel\output'
$funcao = Join-Path $output 'functions\download.func'

$null = New-Item -ItemType Directory -Path $funcao -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'config.json') -Destination $output
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'download.js'), (Join-Path $PSScriptRoot '.vc-config.json') -Destination $funcao
Copy-Item -LiteralPath (Join-Path $projeto 'Diagnostico-PC.ps1') -Destination $funcao
$destino
