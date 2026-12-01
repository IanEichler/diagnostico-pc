#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Responsavel,
    [string]$Chamado,
    [string]$Tecnico,
    [ValidateRange(5, 300)]
    [int]$DuracaoSegundos = 45,
    [string]$PastaRelatorios = (Join-Path $env:LOCALAPPDATA 'DiagnosticoPC\Relatorios'),
    [switch]$NaoAbrir
)

$versao = '1.0.0'

function Get-DadoCim {
    param([string]$Classe, [string]$Namespace = 'root\cimv2', [string]$Filtro)

    $consulta = @{ ClassName = $Classe; Namespace = $Namespace; ErrorAction = 'Stop' }
    if ($Filtro) { $consulta.Filter = $Filtro }

    try { Get-CimInstance @consulta }
    catch { Write-Verbose "Consulta $Namespace/$Classe indisponível: $($_.Exception.Message)" }
}

function ConvertTo-TextoHtml {
    param($Valor)

    if ([string]::IsNullOrWhiteSpace([string]$Valor)) { return 'Não disponível' }
    [System.Net.WebUtility]::HtmlEncode([string]$Valor)
}

function Format-Medida {
    param($Valor, [string]$Unidade = '', [int]$Casas = 0)

    if ($null -ne $Valor) {
        ([double]$Valor).ToString("N$Casas", [cultureinfo]'pt-BR') + $Unidade
    }
}

function New-TabelaHtml {
    param([System.Collections.IDictionary]$Colunas, [object[]]$Linhas, [string]$Vazio = 'Não disponível')

    if (!$Linhas.Count) { return ('<p class="nota">{0}</p>' -f (ConvertTo-TextoHtml $Vazio)) }

    $cabecalho = foreach ($titulo in $Colunas.Values) {
        '<th scope="col">{0}</th>' -f (ConvertTo-TextoHtml $titulo)
    }
    $corpo = foreach ($linha in $Linhas) {
        $celulas = foreach ($chave in $Colunas.Keys) {
            '<td>{0}</td>' -f (ConvertTo-TextoHtml $linha.$chave)
        }
        '<tr>{0}</tr>' -f ($celulas -join '')
    }
    '<div class="tabela"><table><thead><tr>{0}</tr></thead><tbody>{1}</tbody></table></div>' -f ($cabecalho -join ''), ($corpo -join "`n")
}

function Get-ResumoMedicao {
    param([string]$Nome, [object[]]$Amostras, [string]$Campo, [string]$Unidade = '%')

    $valores = @($Amostras | ForEach-Object { $_.$Campo } | Where-Object { $null -ne $_ })
    $estatistica = $null
    if ($valores.Count) { $estatistica = $valores | Measure-Object -Average -Maximum }

    [pscustomobject]@{
        Nome = $Nome
        Media = Format-Medida $estatistica.Average $Unidade 1
        Pico = Format-Medida $estatistica.Maximum $Unidade 1
        Quantidade = $valores.Count
        ValorMedio = $estatistica.Average
    }
}

while ([string]::IsNullOrWhiteSpace($Responsavel)) {
    $Responsavel = Read-Host 'De quem é este computador? Digite o nome do responsável'
    if ([Console]::IsInputRedirected -and [string]::IsNullOrWhiteSpace($Responsavel)) {
        throw 'Informe o nome no terminal ou use o parâmetro -Responsavel.'
    }
}
$Responsavel = $Responsavel.Trim()

Write-Host 'Consultando inventário e estado do hardware...'

$pc = Get-DadoCim Win32_ComputerSystem | Select-Object -First 1
$windows = Get-DadoCim Win32_OperatingSystem | Select-Object -First 1
$bios = Get-DadoCim Win32_BIOS | Select-Object -First 1
$cpus = @(Get-DadoCim Win32_Processor)
$placasVideo = @(Get-DadoCim Win32_VideoController)
$modulosMemoria = @(Get-DadoCim Win32_PhysicalMemory)
$memoriaInstalada = ($modulosMemoria | Measure-Object Capacity -Sum).Sum
$nucleosLogicos = [math]::Max(1, [int]($cpus | Measure-Object NumberOfLogicalProcessors -Sum).Sum)
$duracaoLigado = $null
if ($windows.LastBootUpTime) {
    $duracaoLigado = Format-Medida ((Get-Date) - $windows.LastBootUpTime).TotalHours ' h' 1
}

$inventario = [ordered]@{
    'Fabricante e modelo' = (@($pc.Manufacturer, $pc.Model) | Where-Object { $_ }) -join ' — '
    'Windows' = (@($windows.Caption, $windows.BuildNumber) | Where-Object { $_ }) -join ' · build '
    'BIOS' = $bios.SMBIOSBIOSVersion
    'Processador' = ($cpus.Name | ForEach-Object { ([string]$_).Trim() } | Select-Object -Unique) -join ' / '
    'Núcleos / processadores lógicos' = $(if ($cpus.Count) { '{0} / {1}' -f ($cpus | Measure-Object NumberOfCores -Sum).Sum, $nucleosLogicos })
    'Memória instalada' = $(if ($memoriaInstalada) { Format-Medida ($memoriaInstalada / 1GB) ' GiB' 1 })
    'Memória visível ao Windows' = $(if ($windows.TotalVisibleMemorySize) { Format-Medida ($windows.TotalVisibleMemorySize / 1MB) ' GiB' 1 })
    'Placa de vídeo' = ($placasVideo.Name | Select-Object -Unique) -join ' / '
    'Última inicialização' = $(if ($windows.LastBootUpTime) { $windows.LastBootUpTime.ToString('dd/MM/yyyy HH:mm') })
    'Tempo ligado' = $duracaoLigado
}
$linhasInventario = foreach ($campo in $inventario.Keys) {
    [pscustomobject]@{ Item = $campo; Valor = $inventario[$campo] }
}
$linhasMemoria = foreach ($modulo in $modulosMemoria) {
    [pscustomobject]@{
        Slot = $modulo.DeviceLocator
        Capacidade = $(if ($modulo.Capacity) { Format-Medida ($modulo.Capacity / 1GB) ' GiB' 1 })
        Fabricante = ([string]$modulo.Manufacturer).Trim()
    }
}

$alertas = [System.Collections.Generic.List[string]]::new()
$limitacoes = [System.Collections.Generic.List[string]]::new()
if (!$pc -or !$windows -or !$cpus.Count -or !$modulosMemoria.Count -or !$placasVideo.Count -or !$bios) {
    $limitacoes.Add('O Windows não retornou todos os dados do inventário.')
}

$volumes = @(Get-DadoCim Win32_LogicalDisk -Filtro 'DriveType = 3' | Sort-Object DeviceID)
$linhasVolumes = foreach ($volume in $volumes) {
    $livre = $null
    if ($volume.Size -gt 0 -and $null -ne $volume.FreeSpace) {
        $livre = 100 * ($volume.FreeSpace / $volume.Size)
        if ($livre -lt 10) {
            $alertas.Add(('{0} tem {1} de espaço livre. Revise os arquivos antes de tentar liberar espaço.' -f $volume.DeviceID, (Format-Medida $livre '%' 1)))
        }
    }
    [pscustomobject]@{
        Unidade = $volume.DeviceID
        Total = $(if ($volume.Size) { Format-Medida ($volume.Size / 1GB) ' GiB' 1 })
        Livre = $(if ($null -ne $volume.FreeSpace) { Format-Medida ($volume.FreeSpace / 1GB) ' GiB' 1 })
        Percentual = Format-Medida $livre '%' 1
    }
}
if (!$volumes.Count) { $limitacoes.Add('O espaço livre das unidades não pôde ser consultado.') }

$estadoDisco = @{ Healthy = 'Saudável'; Warning = 'Atenção'; Unhealthy = 'Crítico'; Unknown = 'Não disponível' }
$discos = @()
try { $discos = @(Get-PhysicalDisk -ErrorAction Stop) }
catch { Write-Verbose "Discos físicos indisponíveis: $($_.Exception.Message)" }

$linhasDiscos = @(
    foreach ($disco in $discos) {
        $confiabilidade = $null
        try { $confiabilidade = Get-StorageReliabilityCounter -PhysicalDisk $disco -ErrorAction Stop }
        catch { Write-Verbose "Contadores de confiabilidade indisponíveis: $($_.Exception.Message)" }

        $estado = [string]$disco.HealthStatus
        $temperatura = $confiabilidade.Temperature
        $desgaste = $confiabilidade.Wear
        if ($estado -in 'Warning', 'Unhealthy') {
            $alertas.Add(('O Windows marcou o disco {0} para revisão. Verifique o backup e investigue o estado da unidade.' -f $disco.FriendlyName))
        }
        [pscustomobject]@{
            Modelo = $disco.FriendlyName
            Interface = $disco.BusType
            Capacidade = $(if ($disco.Size) { Format-Medida ($disco.Size / 1GB) ' GiB' 1 })
            Estado = $(if ($estadoDisco.ContainsKey($estado)) { $estadoDisco[$estado] } else { $estado })
            Temperatura = $(if ($temperatura -gt 0 -and $temperatura -lt 200) { Format-Medida $temperatura ' °C' })
            Desgaste = $(if ($null -ne $desgaste -and $desgaste -le 100) { Format-Medida $desgaste '%' })
        }
    }
)
if (!$discos.Count -or @($linhasDiscos | Where-Object { !$_.Temperatura -or !$_.Desgaste -or !$_.Estado -or $_.Estado -eq 'Não disponível' }).Count) {
    $limitacoes.Add('Nem todos os indicadores de saúde, desgaste e temperatura dos discos foram disponibilizados pelo Windows.')
}

$baterias = @(Get-DadoCim Win32_Battery)
$linhasBateria = @()
if ($baterias.Count) {
    $arquivoBateria = Join-Path ([IO.Path]::GetTempPath()) ('diagnostico-bateria-' + [guid]::NewGuid().ToString('N') + '.xml')
    try {
        $saidaPowercfg = & "$env:SystemRoot\System32\powercfg.exe" /batteryreport /xml /output $arquivoBateria 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($saidaPowercfg -join ' ') }
        $relatorioBateria = [xml]::new()
        $relatorioBateria.XmlResolver = $null
        $relatorioBateria.Load($arquivoBateria)

        $linhasBateria = @(
            foreach ($bateria in $relatorioBateria.SelectNodes("/*/*[local-name()='Batteries']/*[local-name()='Battery']")) {
                $medidas = @{}
                foreach ($campo in 'DesignCapacity', 'FullChargeCapacity', 'CycleCount') {
                    $valor = 0L
                    $no = $bateria.SelectSingleNode("*[local-name()='$campo']")
                    if ($no -and [long]::TryParse($no.InnerText, [ref]$valor) -and $valor -ge 0 -and $valor -lt [uint32]::MaxValue) {
                        $medidas[$campo] = $valor
                    }
                }
                $original = $medidas.DesignCapacity
                $ultimaCarga = $medidas.FullChargeCapacity
                $unidade = if ($bateria.RelativeCapacity -in '1', 'true') { ' unid. relativas' } else { ' mWh' }
                [pscustomobject]@{
                    Nome = $bateria.Id
                    Projeto = $(if ($original) { Format-Medida $original $unidade })
                    Atual = $(if ($ultimaCarga) { Format-Medida $ultimaCarga $unidade })
                    CapacidadeRestante = $(if ($original -and $ultimaCarga) { Format-Medida (100 * $ultimaCarga / $original) '%' 1 })
                    Ciclos = Format-Medida $medidas.CycleCount
                }
            }
        )
    } catch {
        Write-Verbose "Capacidade da bateria indisponível: $($_.Exception.Message)"
    } finally {
        if (Test-Path -LiteralPath $arquivoBateria) {
            Remove-Item -LiteralPath $arquivoBateria -ErrorAction SilentlyContinue
        }
    }
}
$linhasCarga = @(
    foreach ($bateria in $baterias) {
        if ($null -ne $bateria.EstimatedChargeRemaining -and $bateria.EstimatedChargeRemaining -le 100) {
            '{0} ({1})' -f $bateria.Name, (Format-Medida $bateria.EstimatedChargeRemaining '%')
        }
    }
)
if ($baterias.Count -and !$linhasBateria.Count) { $limitacoes.Add('Foi detectada bateria, mas o Windows não disponibilizou a capacidade.') }

Write-Host "Amostrando o desempenho por aproximadamente $DuracaoSegundos segundos..."
$cronometro = [System.Diagnostics.Stopwatch]::StartNew()
$amostras = do {
    Write-Progress -Activity 'Coletando desempenho' -PercentComplete ([math]::Min(100, 100 * $cronometro.Elapsed.TotalSeconds / $DuracaoSegundos))
    $cpu = Get-DadoCim Win32_PerfFormattedData_PerfOS_Processor -Filtro "Name = '_Total'" | Select-Object -First 1
    $memoria = Get-DadoCim Win32_PerfFormattedData_PerfOS_Memory | Select-Object -First 1
    $discosAtivos = @(Get-DadoCim Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filtro "Name <> '_Total'")
    $ociosidade = $discosAtivos | Where-Object { $null -ne $_.PercentIdleTime -and $_.PercentIdleTime -le 100 } |
        Measure-Object PercentIdleTime -Minimum

    [pscustomobject]@{
        Cpu = $cpu.PercentProcessorTime
        Memoria = $(if ($windows.TotalVisibleMemorySize -gt 0 -and $null -ne $memoria.AvailableBytes) {
            [math]::Max(0, 100 * (1 - ($memoria.AvailableBytes / ($windows.TotalVisibleMemorySize * 1KB))))
        })
        Disco = $(if ($ociosidade.Count) { 100 - $ociosidade.Minimum })
    }

    $tempoRestante = $DuracaoSegundos - $cronometro.Elapsed.TotalSeconds
    if ($tempoRestante -gt 0) { Start-Sleep -Milliseconds ([math]::Ceiling([math]::Min(5, $tempoRestante) * 1000)) }
} while ($tempoRestante -gt 0)

Write-Progress -Activity 'Coletando desempenho' -Completed
$resumoCpu = Get-ResumoMedicao 'Uso de CPU' $amostras 'Cpu'
$resumoMemoria = Get-ResumoMedicao 'Memória física em uso' $amostras 'Memoria'
$resumoDisco = Get-ResumoMedicao 'Atividade do disco mais ocupado a cada amostra' $amostras 'Disco'
$linhasDesempenho = @($resumoCpu, $resumoMemoria, $resumoDisco)
if ($resumoCpu.Quantidade -ge 2 -and $resumoCpu.ValorMedio -ge 85) {
    $alertas.Add('CPU com média de 85% ou mais durante a coleta. Revise os processos com maior uso.')
}
if ($resumoMemoria.Quantidade -ge 2 -and $resumoMemoria.ValorMedio -ge 90) {
    $alertas.Add('Uso médio de memória física de 90% ou mais durante a coleta. Revise os aplicativos em execução.')
}
if ($resumoDisco.Quantidade -ge 2 -and $resumoDisco.ValorMedio -ge 90) {
    $alertas.Add('Disco mais ocupado com atividade média de 90% ou mais. Verifique os processos e a unidade que apresentou a lentidão.')
}
if (@($linhasDesempenho | Where-Object { $_.Quantidade -lt 2 }).Count) {
    $limitacoes.Add('Alguns contadores de desempenho tiveram menos de duas amostras.')
}

$processos = @(Get-DadoCim Win32_PerfFormattedData_PerfProc_Process -Filtro 'IDProcess > 0' |
    Where-Object { $_.IDProcess -ne $PID } | Sort-Object PercentProcessorTime, WorkingSetPrivate -Descending | Select-Object -First 5)
$linhasProcessos = foreach ($processo in $processos) {
    [pscustomobject]@{
        Nome = $processo.Name
        Cpu = $(if ($null -ne $processo.PercentProcessorTime) {
            Format-Medida ([math]::Min(100, ($processo.PercentProcessorTime / $nucleosLogicos))) '%' 1
        })
        Memoria = $(if ($null -ne $processo.WorkingSetPrivate) { Format-Medida ($processo.WorkingSetPrivate / 1MB) ' MiB' 1 })
    }
}

$sensores = @(Get-DadoCim Sensor -Namespace 'root\LibreHardwareMonitor' -Filtro "SensorType = 'Temperature'" |
    Where-Object { $null -ne $_.Value -and $_.Value -gt -100 -and $_.Value -lt 250 })
$linhasTemperaturas = foreach ($sensor in $sensores) {
    [pscustomobject]@{
        Componente = $sensor.Parent
        Nome = $sensor.Name
        Temperatura = Format-Medida $sensor.Value ' °C' 1
    }
}
if (!$sensores.Count) { $limitacoes.Add('Temperaturas de CPU e GPU dependem dos sensores disponibilizados pelo LibreHardwareMonitor via WMI.') }

Write-Host 'Consultando eventos do Windows e montando o laudo...'
$agora = Get-Date
$inicioEventos = $agora.Date.AddDays(-6)
$eventos = @()
$eventosDisponiveis = $true
try {
    $eventos = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = $inicioEventos; EndTime = $agora } -ErrorAction Stop)
} catch {
    if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') {
        $eventosDisponiveis = $false
        $limitacoes.Add('O log Sistema do Windows não pôde ser consultado.')
        Write-Verbose $_.Exception.Message
    }
}

$dias = [ordered]@{}
for ($i = 0; $i -lt 7; $i++) { $dias[$inicioEventos.AddDays($i).ToString('dd/MM')] = 0 }
$falhasDisco = 0
$desligamentos = 0
$telasAzuis = 0
$atualizacoes = 0
foreach ($evento in $eventos) {
    $dia = $evento.TimeCreated.ToString('dd/MM')
    $dias[$dia]++
    if ($evento.ProviderName -eq 'disk' -and $evento.Id -in 7, 51, 153, 157) { $falhasDisco++ }
    if ($evento.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $evento.Id -eq 41) { $desligamentos++ }
    if ($evento.ProviderName -eq 'Microsoft-Windows-WER-SystemErrorReporting' -and $evento.Id -eq 1001) { $telasAzuis++ }
    if ($evento.ProviderName -eq 'Microsoft-Windows-WindowsUpdateClient') { $atualizacoes++ }
}
if ($falhasDisco) { $alertas.Add("O Windows registrou $falhasDisco evento(s) de erro de disco no período. Verifique o backup e o histórico da unidade.") }
if ($desligamentos) { $alertas.Add("O Windows registrou $desligamentos desligamento(s) inesperado(s) no período. Verifique se houve travamentos ou falhas de energia.") }
if ($telasAzuis) { $alertas.Add("O Windows registrou $telasAzuis reinicialização(ões) após erro de parada no período. Investigue os registros de falha.") }

$grafico = '<p class="nota">Log Sistema não disponível.</p>'
if ($eventosDisponiveis) {
    $maximo = [math]::Max(1, ($dias.Values | Measure-Object -Maximum).Maximum)
    $barras = foreach ($dia in $dias.Keys) {
        $largura = [int](100 * $dias[$dia] / $maximo)
        '<li><span>{0}</span><span class="trilho" aria-hidden="true"><span style="width:{1}%"></span></span><strong>{2}</strong></li>' -f $dia, $largura, $dias[$dia]
    }
    $grafico = @"
<p class="nota">$($eventos.Count) eventos de erro ou críticos no log Sistema. $atualizacoes de atualização do Windows.</p>
<ul class="grafico" aria-label="Eventos de erro ou críticos por dia">$($barras -join "`n")</ul>
"@
}

$estadoResumo = 'Sem alertas nos dados coletados'
$classeResumo = 'normal'
$avisosHtml = '<p>Nenhum indicador avaliado atingiu os critérios de alerta.</p>'
if ($alertas.Count) {
    $estadoResumo = 'Atenção'
    $classeResumo = 'atencao'
    $lista = foreach ($alerta in $alertas) { '<li>{0}</li>' -f (ConvertTo-TextoHtml $alerta) }
    $avisosHtml = '<ul>' + ($lista -join "`n") + '</ul>'
} elseif ($limitacoes.Count) {
    $estadoResumo = 'Avaliação parcial'
    $classeResumo = 'parcial'
}
$limitacoesHtml = ''
if ($limitacoes.Count) {
    $lista = foreach ($limitacao in $limitacoes) { '<li>{0}</li>' -f (ConvertTo-TextoHtml $limitacao) }
    $limitacoesHtml = '<div class="limites"><h3>Limitações da coleta</h3><ul>' + ($lista -join "`n") + '</ul></div>'
}
$extras = @(
    if ($Chamado -and $Chamado.Trim()) { '<div><dt>Chamado</dt><dd>{0}</dd></div>' -f (ConvertTo-TextoHtml $Chamado.Trim()) }
    if ($Tecnico -and $Tecnico.Trim()) { '<div><dt>Técnico</dt><dd>{0}</dd></div>' -f (ConvertTo-TextoHtml $Tecnico.Trim()) }
)
$dataFormatada = $agora.ToString('dd/MM/yyyy HH:mm:ss zzz')
$cargaHtml = ''
if ($linhasCarga.Count) { $cargaHtml = '<p class="nota">Carga atual: {0}</p>' -f (ConvertTo-TextoHtml ($linhasCarga -join ' · ')) }
$bateriaVazia = 'Capacidade da bateria não disponível.'
if (!$baterias.Count -and !$linhasBateria.Count) { $bateriaVazia = 'O Windows não retornou dados de bateria.' }

$html = @"
<!doctype html>
<html lang="pt-BR">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Laudo técnico de diagnóstico</title>
<style>
:root { color-scheme: light; --ink: #182631; --muted: #465965; --accent: #12645d; --line: #d5e1e6; }
* { box-sizing: border-box; }
body { margin: 0; color: var(--ink); background: #eef3f5; font: 15px/1.5 'Segoe UI', system-ui, sans-serif; }
main { max-width: 920px; margin: 32px auto; padding: 36px 44px 24px; background: white; }
header { display: flex; justify-content: space-between; align-items: start; gap: 16px; padding-bottom: 16px; border-bottom: 3px solid var(--accent); }
h1, h2, h3, p { margin: 0; }
h1 { font-size: clamp(24px, 4vw, 34px); line-height: 1.2; }
h2 { margin-bottom: 10px; padding-bottom: 4px; border-bottom: 1px solid var(--line); font-size: 19px; }
h3 { margin: 14px 0 6px; font-size: 15px; }
button { padding: 8px 12px; border: 1px solid var(--accent); border-radius: 5px; background: white; color: var(--accent); font: inherit; cursor: pointer; }
dl { display: flex; flex-wrap: wrap; gap: 12px 28px; margin: 16px 0 24px; }
dt, .nota { color: var(--muted); font-size: 13px; }
dd { margin: 0; font-weight: 600; overflow-wrap: anywhere; }
section { margin-top: 24px; }
.resumo { border-left: 4px solid var(--accent); padding: 12px 16px; background: #eef7f5; }
.resumo h2 { border: 0; }
.resumo ul { margin: 6px 0 0; padding-left: 20px; }
.resumo.atencao { border-color: #915700; background: #fff6e5; }
.resumo.parcial { border-color: #536771; background: #eff3f5; }
.limites { margin-top: 8px; font-size: 13px; }
.tabela { overflow-x: auto; }
table { width: 100%; border-collapse: collapse; text-align: left; font-size: 14px; }
th, td { padding: 6px 8px; border-bottom: 1px solid var(--line); vertical-align: top; overflow-wrap: anywhere; }
th { color: var(--muted); background: #f3f6f7; }
.nota { margin-top: 6px; }
.grafico { margin: 8px 0 0; padding: 0; list-style: none; }
.grafico li { display: grid; grid-template-columns: 48px 1fr 56px; gap: 8px; align-items: center; padding: 2px 0; }
.grafico strong { text-align: right; }
.trilho { height: 9px; background: #eef3f5; }
.trilho span { display: block; height: 100%; background: var(--accent); }
footer { margin-top: 28px; padding-top: 10px; border-top: 1px solid var(--line); color: var(--muted); font-size: 12px; }
a { color: var(--accent); }
@media (max-width: 600px) { main { margin: 0; padding: 20px 16px; } header { flex-wrap: wrap; } }
@media print {
  @page { size: A4; margin: 13mm; }
  body { background: white; font-size: 10pt; print-color-adjust: exact; -webkit-print-color-adjust: exact; }
  main { margin: 0; padding: 0; max-width: none; }
  button { display: none; }
  h2, h3 { break-after: avoid; }
  thead { display: table-header-group; }
  tr, .grafico, footer { break-inside: avoid; }
  .tabela { overflow: visible; }
}
</style>
</head>
<body>
<main>
<header>
    <h1>Laudo técnico de diagnóstico</h1>
    <button type="button" onclick="window.print()">Imprimir / salvar PDF</button>
</header>
<dl>
    <div><dt>Responsável pelo computador</dt><dd>$(ConvertTo-TextoHtml $Responsavel)</dd></div>
    <div><dt>Inspeção realizada em</dt><dd>$dataFormatada</dd></div>
    $($extras -join "`n")
</dl>
<section class="resumo $classeResumo">
    <h2>Resumo da avaliação</h2>
    <p><strong>$estadoResumo</strong></p>
    $avisosHtml
    $limitacoesHtml
</section>
<section>
    <h2>Inventário do computador</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Item='Item';Valor='Informação'}) -Linhas $linhasInventario)
    <h3>Módulos de memória</h3>
    $(New-TabelaHtml -Colunas ([ordered]@{Slot='Slot';Capacidade='Capacidade';Fabricante='Fabricante'}) -Linhas $linhasMemoria)
</section>
<section>
    <h2>Discos e partições</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Modelo='Disco físico';Interface='Interface';Capacidade='Capacidade';Estado='Saúde';Temperatura='Temp.';Desgaste='Desgaste'}) -Linhas $linhasDiscos)
    <h3>Espaço por unidade</h3>
    $(New-TabelaHtml -Colunas ([ordered]@{Unidade='Unidade';Total='Total';Livre='Livre';Percentual='% livre'}) -Linhas $linhasVolumes)
</section>
<section>
    <h2>Bateria</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Bateria';Projeto='Capacidade original';Atual='Capacidade máxima atual';CapacidadeRestante='% da original';Ciclos='Ciclos'}) -Linhas $linhasBateria -Vazio $bateriaVazia)
    $cargaHtml
</section>
<section>
    <h2>Desempenho</h2>
    <p class="nota">Janela solicitada de $DuracaoSegundos segundos. Os valores descrevem a atividade no momento do diagnóstico.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Indicador';Media='Média';Pico='Pico';Quantidade='Amostras'}) -Linhas $linhasDesempenho)
    <h3>Processos com maior uso de CPU na leitura final</h3>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Processo';Cpu='CPU';Memoria='Memória privada residente'}) -Linhas $linhasProcessos)
</section>
<section>
    <h2>Temperaturas</h2>
    <p class="nota">Leitura pontual dos sensores expostos pelo LibreHardwareMonitor. A temperatura do disco, quando lida pelo Windows, aparece na seção de discos.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Componente='Componente';Nome='Sensor';Temperatura='Temperatura'}) -Linhas $linhasTemperaturas)
</section>
<section>
    <h2>Eventos do Windows nos últimos sete dias</h2>
    $grafico
</section>
<footer>Desenvolvido por Ian Eichler · <a href="https://ianeichler.com/">ianeichler.com</a> · Versão $versao</footer>
</main>
</body>
</html>
"@

$null = New-Item -ItemType Directory -Path $PastaRelatorios -Force -ErrorAction Stop
$pastaResolvida = (Get-Item -LiteralPath $PastaRelatorios -ErrorAction Stop).FullName
$identificador = [guid]::NewGuid().ToString('N').Substring(0, 8)
$arquivo = Join-Path $pastaResolvida "Diagnostico-$($agora.ToString('yyyyMMdd-HHmmss'))-$identificador.html"
Set-Content -LiteralPath $arquivo -Value $html -Encoding UTF8 -ErrorAction Stop

if (!$NaoAbrir) {
    try { Invoke-Item -LiteralPath $arquivo -ErrorAction Stop }
    catch { Write-Warning 'Abra o arquivo do laudo manualmente.' }
}
Write-Host 'Laudo gerado. Use o botão Imprimir / salvar PDF para exportar.'
$arquivo
