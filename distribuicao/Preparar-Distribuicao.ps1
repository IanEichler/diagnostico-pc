#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$projeto = Split-Path -Parent $PSScriptRoot
$destino = Join-Path $projeto 'dist\ie-diag'
$output = Join-Path $destino '.vercel\output'
$funcao = Join-Path $output 'functions\download.func'
$estatico = Join-Path $output 'static'
$diagnostico = Join-Path $projeto 'Diagnostico-PC.ps1'

$null = New-Item -ItemType Directory -Path $funcao, $estatico -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'config.json') -Destination $output
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'download.js'), (Join-Path $PSScriptRoot '.vc-config.json') -Destination $funcao
Copy-Item -LiteralPath $diagnostico -Destination $funcao
$hash = (Get-FileHash -LiteralPath (Join-Path $funcao 'Diagnostico-PC.ps1') -Algorithm SHA256).Hash
$guia = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'guia.txt')).Replace('__SHA256__', $hash)
[IO.File]::WriteAllText((Join-Path $estatico 'guia.txt'), $guia, [Text.UTF8Encoding]::new($false))
$destino
