#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Responsavel,
    [string]$Chamado,
    [string]$Tecnico,
    [ValidateSet('Rapido', 'Lentidao')]
    [string]$Modo = 'Rapido',
    [switch]$EscolherModo,
    [ValidateRange(5, 300)]
    [int]$DuracaoSegundos = 45,
    [ValidateRange(1, 30)]
    [int]$DiasEventos = 7,
    [string]$PastaRelatorios = (Join-Path $env:LOCALAPPDATA 'DiagnosticoPC\Relatorios'),
    [switch]$NaoAbrir,
    [switch]$NaoGerarPdf
)

$versao = '1.2.3'

function Get-DadoCim {
    param([string]$Classe, [string]$Namespace = 'root\cimv2', [string]$Filtro)

    $consulta = @{ ClassName = $Classe; Namespace = $Namespace; ErrorAction = 'Stop' }
    if ($Filtro) { $consulta.Filter = $Filtro }

    try { Get-CimInstance @consulta }
    catch { Write-Verbose "Consulta $Namespace/$Classe indisponível: $($_.Exception.Message)" }
}

function Get-TipoFalhaLeitura {
    param([System.Management.Automation.ErrorRecord]$Falha)

    $status = [string]$Falha.Exception.StatusCode
    if ($status -in '2', 'AccessDenied' -or $Falha.CategoryInfo.Category -eq 'PermissionDenied' -or
        $Falha.Exception -is [UnauthorizedAccessException] -or $Falha.Exception.HResult -eq -2147024891) {
        return 'Permissao'
    }
    if ($status -in '3', '5', '6', 'InvalidNamespace', 'InvalidClass', 'NotFound') { return 'FonteAusente' }
    if ($status -in '7', 'NotSupported' -or $Falha.CategoryInfo.Category -eq 'NotImplemented') { return 'SemSuporte' }
    'Indisponivel'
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
    param([System.Collections.IDictionary]$Colunas, [object[]]$Linhas, [string]$Vazio = 'Não disponível', [int[]]$Larguras)

    if (!$Linhas.Count) { return ('<p class="nota">{0}</p>' -f (ConvertTo-TextoHtml $Vazio)) }

    $grupoColunas = ''
    $classe = 'tabela'
    if ($Larguras.Count -eq $Colunas.Count) {
        $grupoColunas = '<colgroup>' + (($Larguras | ForEach-Object { '<col style="width:{0}%">' -f $_ }) -join '') + '</colgroup>'
        $classe += ' tabela-com-largura'
    }
    $cabecalho = foreach ($titulo in $Colunas.Values) {
        '<th scope="col">{0}</th>' -f (ConvertTo-TextoHtml $titulo)
    }
    $corpo = foreach ($linha in $Linhas) {
        $celulas = foreach ($chave in $Colunas.Keys) {
            '<td>{0}</td>' -f (ConvertTo-TextoHtml $linha.$chave)
        }
        '<tr>{0}</tr>' -f ($celulas -join '')
    }
    '<div class="{0}"><table>{1}<thead><tr>{2}</tr></thead><tbody>{3}</tbody></table></div>' -f $classe, $grupoColunas, ($cabecalho -join ''), ($corpo -join "`n")
}

function New-Alerta {
    param([string]$Area, [string]$Evidencia, [string]$Acao)

    [pscustomobject]@{ Area = $Area; Evidencia = $Evidencia; Acao = $Acao }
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

function Get-CapturaDesempenho {
    param([bool]$Detalhada, [double]$MemoriaVisivelBytes, [System.Diagnostics.Stopwatch]$Relogio)

    $cpu = Get-DadoCim Win32_PerfFormattedData_PerfOS_Processor -Filtro "Name = '_Total'" | Select-Object -First 1
    $memoria = Get-DadoCim Win32_PerfFormattedData_PerfOS_Memory | Select-Object -First 1
    $discos = @()
    $processos = @()
    $discoMaisAtivo = $null
    if ($Detalhada) {
        $discos = @(Get-DadoCim Win32_PerfRawData_PerfDisk_PhysicalDisk -Filtro "Name <> '_Total'")
        $processos = @(Get-DadoCim Win32_PerfRawData_PerfProc_Process -Filtro "IDProcess > 0 AND IDProcess <> $PID")
    } else {
        $discoMaisAtivo = Get-DadoCim Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filtro "Name <> '_Total'" |
            Where-Object { $null -ne $_.PercentIdleTime -and $_.PercentIdleTime -le 100 } |
            Sort-Object PercentIdleTime | Select-Object -First 1
    }

    [pscustomobject]@{
        Instante = Get-Date
        Segundos = $Relogio.Elapsed.TotalSeconds
        Cpu = $cpu.PercentProcessorTime
        Memoria = $(if ($MemoriaVisivelBytes -gt 0 -and $null -ne $memoria.AvailableBytes) {
            [math]::Max(0, 100 * (1 - ($memoria.AvailableBytes / $MemoriaVisivelBytes)))
        })
        Disco = $(if ($discoMaisAtivo) { 100 - $discoMaisAtivo.PercentIdleTime })
        Discos = $discos
        Processos = $processos
    }
}

function Get-DiscosNoIntervalo {
    param([object[]]$Anterior, [object[]]$Atual)

    $porNome = @{}
    foreach ($disco in $Anterior) { $porNome[$disco.Name] = $disco }
    foreach ($disco in $Atual) {
        $base = $porNome[$disco.Name]
        if (!$base) { continue }

        $atividade = $null
        $latencia = $null
        if ($null -ne $disco.PercentIdleTime -and $null -ne $base.PercentIdleTime -and
            $disco.PercentIdleTime_Base -gt $base.PercentIdleTime_Base) {
            $tempo = [decimal]$disco.PercentIdleTime_Base - $base.PercentIdleTime_Base
            $ocioso = [decimal]$disco.PercentIdleTime - $base.PercentIdleTime
            if ($ocioso -ge 0 -and $ocioso -le $tempo) { $atividade = 100 * (1 - $ocioso / $tempo) }
        }

        # PERF_AVERAGE_TIMER divide a diferença de ticks pela frequência e pelo número de operações.
        if ($disco.Frequency_PerfTime -gt 0 -and $disco.Frequency_PerfTime -eq $base.Frequency_PerfTime -and
            $null -ne $disco.AvgDisksecPerTransfer -and $null -ne $base.AvgDisksecPerTransfer -and
            $disco.AvgDisksecPerTransfer_Base -gt $base.AvgDisksecPerTransfer_Base) {
            $ticks = [long]$disco.AvgDisksecPerTransfer - $base.AvgDisksecPerTransfer
            if ($ticks -lt 0) { $ticks += [long]4294967296 }
            $operacoes = [long]$disco.AvgDisksecPerTransfer_Base - $base.AvgDisksecPerTransfer_Base
            $latencia = 1000 * ($ticks / $disco.Frequency_PerfTime) / $operacoes
        }

        [pscustomobject]@{ Nome = $disco.Name; Atividade = $atividade; Latencia = $latencia }
    }
}

function Get-ProcessosNoIntervalo {
    param([object[]]$Anterior, [object[]]$Atual, [int]$Nucleos)

    $porPid = @{}
    foreach ($processo in $Anterior) { $porPid[$processo.IDProcess] = $processo }
    foreach ($processo in $Atual) {
        $base = $porPid[$processo.IDProcess]
        $cpu = $null
        $io = $null
        if ($base -and $processo.ElapsedTime -gt 0 -and $base.ElapsedTime -eq $processo.ElapsedTime -and
            $processo.Timestamp_Sys100NS -gt $base.Timestamp_Sys100NS) {
            $ticks = [decimal]$processo.Timestamp_Sys100NS - $base.Timestamp_Sys100NS
            if ($null -ne $processo.PercentProcessorTime -and $null -ne $base.PercentProcessorTime -and
                $processo.PercentProcessorTime -ge $base.PercentProcessorTime) {
                $uso = [decimal]$processo.PercentProcessorTime - $base.PercentProcessorTime
                $cpu = [math]::Min(100, [double](100 * $uso / $ticks / $Nucleos))
            }
            if ($null -ne $processo.IOReadBytesPersec -and $null -ne $base.IOReadBytesPersec -and
                $null -ne $processo.IOWriteBytesPersec -and $null -ne $base.IOWriteBytesPersec -and
                $processo.IOReadBytesPersec -ge $base.IOReadBytesPersec -and $processo.IOWriteBytesPersec -ge $base.IOWriteBytesPersec) {
                $bytes = ([decimal]$processo.IOReadBytesPersec - $base.IOReadBytesPersec) +
                    ([decimal]$processo.IOWriteBytesPersec - $base.IOWriteBytesPersec)
                $io = $bytes / ($ticks / 10000000) / 1MB
            }
        }
        [pscustomobject]@{
            Nome = '{0} (PID {1})' -f $processo.Name, $processo.IDProcess
            Cpu = $cpu
            Io = $io
            Memoria = $(if ($null -ne $processo.WorkingSetPrivate) { $processo.WorkingSetPrivate / 1MB })
        }
    }
}

function Get-IntervaloDesempenho {
    param($Anterior, $Atual, [bool]$Detalhado, [int]$Nucleos)

    $discoAtivo = $null
    $discoLento = $null
    $discos = @()
    $processos = @()
    $atividade = $Atual.Disco
    if ($Detalhado) {
        $discos = @(Get-DiscosNoIntervalo $Anterior.Discos $Atual.Discos)
        $discoAtivo = $discos | Where-Object { $null -ne $_.Atividade } | Sort-Object Atividade -Descending | Select-Object -First 1
        $discoLento = $discos | Where-Object { $null -ne $_.Latencia } | Sort-Object Latencia -Descending | Select-Object -First 1
        $atividade = $discoAtivo.Atividade
        $processos = @(Get-ProcessosNoIntervalo $Anterior.Processos $Atual.Processos $Nucleos)
    }

    [pscustomobject]@{
        Inicio = $Anterior.Instante
        Fim = $Atual.Instante
        Duracao = $Atual.Segundos - $Anterior.Segundos
        Cpu = $Atual.Cpu
        Memoria = $Atual.Memoria
        Disco = $atividade
        DiscoAtivo = $discoAtivo.Nome
        Latencia = $discoLento.Latencia
        DiscoLento = $discoLento.Nome
        LeiturasDiscos = $discos
        TopCpu = $processos | Where-Object Cpu -gt 0 | Sort-Object Cpu -Descending | Select-Object -First 1
        TopMemoria = $processos | Where-Object Memoria -gt 0 | Sort-Object Memoria -Descending | Select-Object -First 1
        TopIo = $processos | Where-Object Io -gt 0 | Sort-Object Io -Descending | Select-Object -First 1
    }
}

function Get-EpisodiosDesempenho {
    param([object[]]$Amostras, [object[]]$Regras)

    foreach ($regra in $Regras) {
        $episodio = $null
        foreach ($amostra in $Amostras) {
            $valor = $amostra.($regra.Campo)
            $unidadeFisica = $null
            if ($regra.CampoDisco) { $unidadeFisica = $amostra.($regra.CampoDisco) }
            $acimaDoLimiar = $null -ne $valor -and $valor -ge $regra.Limiar
            if ($episodio -and (!$acimaDoLimiar -or $unidadeFisica -ne $episodio.Disco)) {
                $episodio
                $episodio = $null
            }
            if (!$acimaDoLimiar) { continue }

            if (!$episodio) {
                $episodio = [pscustomobject]@{
                    Regra = $regra; Inicio = $amostra.Inicio; Fim = $amostra.Fim; Duracao = 0.0
                    Quantidade = 0; Pico = 0.0; Disco = $unidadeFisica; Processo = $null; ValorProcesso = 0.0
                }
            }
            $episodio.Fim = $amostra.Fim
            $episodio.Duracao += $amostra.Duracao
            $episodio.Quantidade++
            $episodio.Pico = [math]::Max([double]$episodio.Pico, [double]$valor)
            $processo = $amostra.($regra.CampoProcesso)
            $valorProcesso = $processo.($regra.MetricaProcesso)
            if ($valorProcesso -gt $episodio.ValorProcesso) {
                $episodio.Processo = $processo.Nome
                $episodio.ValorProcesso = $valorProcesso
            }
        }
        if ($episodio) { $episodio }
    }
}

function Format-PeriodoDesempenho {
    param([datetime]$Inicio, [datetime]$Fim)

    $formatoInicio = 'HH:mm:ss'
    if ($Inicio.Date -ne $Fim.Date) { $formatoInicio = 'dd/MM HH:mm:ss' }
    '{0} a {1}' -f $Inicio.ToString($formatoInicio), $Fim.ToString($formatoInicio)
}

function Format-ProcessoMedido {
    param([string]$Nome, $Valor, [string]$Metrica)

    if (!$Nome) { return 'Sem processo destacado na leitura' }
    $unidades = @{ Cpu = '% de CPU'; Memoria = ' MiB de RAM privada'; Io = ' MiB/s de E/S do processo' }
    '{0} · {1}' -f $Nome, (Format-Medida $Valor $unidades[$Metrica] 1)
}

function Get-NavegadoresPdf {
    $locais = @(
        foreach ($exe in 'msedge.exe', 'chrome.exe') {
            foreach ($registro in 'HKCU:', 'HKLM:') {
                $chave = "$registro\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$exe"
                $item = Get-Item -LiteralPath $chave -ErrorAction SilentlyContinue
                if ($item) { $item.GetValue('') }
            }
        }
        foreach ($raiz in $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA) {
            if (!$raiz) { continue }
            Join-Path $raiz 'Microsoft\Edge\Application\msedge.exe'
            Join-Path $raiz 'Google\Chrome\Application\chrome.exe'
        }
    )
    $locais | Where-Object { $_ -and [IO.Path]::IsPathRooted($_) -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Unique
}

function Export-LaudoPdf {
    param([string]$Origem, [string]$Destino)

    $navegadores = @(Get-NavegadoresPdf)
    if (!$navegadores.Count) { throw 'Microsoft Edge ou Google Chrome não foi encontrado para gerar o PDF.' }

    $raizTemporaria = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    $pastaTemporaria = Join-Path $raizTemporaria ('DiagnosticoPC-PDF-' + [guid]::NewGuid().ToString('N'))
    $url = ([uri]$Origem).AbsoluteUri
    $rascunho = $Destino + '.tmp.pdf'
    $null = New-Item -ItemType Directory -Path $pastaTemporaria -ErrorAction Stop
    try {
        foreach ($navegador in $navegadores) {
            $perfil = Join-Path $pastaTemporaria ([guid]::NewGuid().ToString('N'))
            $argumentos = @(
                '--headless', '--disable-background-networking', '--disable-component-update', '--disable-sync'
                '--disable-extensions', '--no-first-run', '--no-default-browser-check', '--no-pdf-header-footer'
                ('--user-data-dir="{0}"' -f $perfil), ('--print-to-pdf="{0}"' -f $rascunho), ('"{0}"' -f $url)
            )
            $processoPdf = $null
            try {
                $processoPdf = Start-Process -FilePath $navegador -ArgumentList $argumentos -WindowStyle Hidden -PassThru -ErrorAction Stop
                if (!$processoPdf.WaitForExit(30000)) {
                    if (!$processoPdf.HasExited) { $processoPdf.Kill() }
                    throw 'O navegador passou do tempo limite para gerar o PDF.'
                }
                if ($processoPdf.ExitCode -ne 0 -or !(Test-Path -LiteralPath $rascunho -PathType Leaf)) {
                    throw 'O navegador não retornou o arquivo PDF.'
                }
                $leitor = [IO.BinaryReader]::new([IO.File]::OpenRead($rascunho))
                try {
                    if ($leitor.BaseStream.Length -lt 100 -or [Text.Encoding]::ASCII.GetString($leitor.ReadBytes(5)) -ne '%PDF-') {
                        throw 'O arquivo retornado pelo navegador não é um PDF válido.'
                    }
                } finally { $leitor.Dispose() }
                [IO.File]::Move($rascunho, $Destino)
                return
            } catch {
                Write-Verbose "Falha na exportação com $([IO.Path]::GetFileName($navegador)): $($_.Exception.Message)"
            } finally {
                if ($processoPdf) { $processoPdf.Dispose() }
                if (Test-Path -LiteralPath $rascunho -PathType Leaf) {
                    Remove-Item -LiteralPath $rascunho -ErrorAction SilentlyContinue
                }
            }
        }
        throw 'O navegador não conseguiu finalizar a exportação automática.'
    } finally {
        $resolvida = Resolve-Path -LiteralPath $pastaTemporaria -ErrorAction SilentlyContinue
        if ($resolvida -and $resolvida.ProviderPath -eq $pastaTemporaria -and
            [IO.Path]::GetDirectoryName($resolvida.ProviderPath) -eq $raizTemporaria) {
            Remove-Item -LiteralPath $resolvida.ProviderPath -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-DiagnosticoDrivers {
    $dispositivos = @(Get-CimInstance Win32_PnPEntity -Filter 'Present = TRUE AND ConfigManagerErrorCode <> 0' -ErrorAction Stop)
    if (!$dispositivos.Count) { return }

    $driversPorId = @{}
    foreach ($driver in (Get-DadoCim Win32_PnPSignedDriver)) {
        if ($driver.DeviceID) { $driversPorId[$driver.DeviceID] = $driver.DriverVersion }
    }
    $significados = @{
        1 = 'Dispositivo sem configuração'
        10 = 'O dispositivo não iniciou'
        12 = 'Recursos insuficientes para o dispositivo'
        14 = 'Reinicialização necessária'
        18 = 'Reinstalação do driver necessária'
        22 = 'Desativado no Gerenciador de Dispositivos'
        28 = 'Driver não instalado'
        31 = 'O Windows não conseguiu carregar os drivers necessários'
        32 = 'Serviço do driver desativado'
        39 = 'O Windows não conseguiu carregar o driver do dispositivo'
        43 = 'O Windows interrompeu o dispositivo após detectar um problema'
        48 = 'Driver bloqueado pelo Windows'
        52 = 'O Windows não pôde verificar a assinatura digital do driver'
        56 = 'Configuração da classe do dispositivo pendente'
    }

    foreach ($dispositivo in ($dispositivos | Sort-Object Name)) {
        $codigo = [int]$dispositivo.ConfigManagerErrorCode
        [pscustomobject]@{
            Nome = $dispositivo.Name
            Classe = $dispositivo.PNPClass
            Codigo = $codigo
            Descricao = $(if ($significados.ContainsKey($codigo)) { $significados[$codigo] } else { 'Consulte o código no Gerenciador de Dispositivos' })
            Versao = $(if ($dispositivo.DeviceID) { $driversPorId[$dispositivo.DeviceID] })
        }
    }
}

function Get-DiagnosticoRede {
    $adaptadores = @(Get-NetAdapter -ErrorAction Stop)
    if (!$adaptadores.Count) { return }

    $configPorIndice = @{}
    try {
        foreach ($config in (Get-NetIPConfiguration -All -ErrorAction Stop)) {
            $configPorIndice[[int]$config.InterfaceIndex] = $config
        }
    } catch { Write-Verbose "Configuração IP indisponível: $($_.Exception.Message)" }

    $estadoRede = @{ Up = 'Conectado'; Disconnected = 'Desconectado'; Disabled = 'Desativado'; 'Not Present' = 'Ausente' }
    $estadoIp = @{ Internet = 'Internet'; LocalNetwork = 'Rede local'; Subnet = 'Sub-rede'; NoTraffic = 'Sem tráfego'; Disconnected = 'Desconectado' }
    foreach ($adaptador in ($adaptadores | Sort-Object @{ Expression = { $_.Status -eq 'Up' }; Descending = $true }, Name)) {
        $status = [string]$adaptador.Status
        $config = $configPorIndice[[int]$adaptador.ifIndex]
        $viaIpv4 = [string]$config.NetProfile.IPv4Connectivity
        $viaIpv6 = [string]$config.NetProfile.IPv6Connectivity
        [pscustomobject]@{
            Nome = $adaptador.Name
            Tipo = $(if ($adaptador.HardwareInterface) { 'Físico' } elseif ($null -ne $adaptador.HardwareInterface) { 'Lógico' })
            Estado = $(if ($estadoRede.ContainsKey($status)) { $estadoRede[$status] } else { $status })
            Velocidade = $(if ($status -eq 'Up') { $adaptador.LinkSpeed } else { '-' })
            IPv4 = $(if ($status -eq 'Up') { $estadoIp[$viaIpv4] } else { '-' })
            IPv6 = $(if ($status -eq 'Up') { $estadoIp[$viaIpv6] } else { '-' })
            Gateway = $(if ($status -ne 'Up') { '-' } elseif ($config) { if ($config.IPv4DefaultGateway -or $config.IPv6DefaultGateway) { 'Sim' } else { 'Não' } })
            Dns = $(if ($status -ne 'Up') { '-' } elseif ($config) { if ($config.DNSServer.ServerAddresses) { 'Sim' } else { 'Não' } })
        }
    }
}

function Get-HistoricoAtualizacoes {
    $sessao = New-Object -ComObject Microsoft.Update.Session -ErrorAction Stop
    $busca = $sessao.CreateUpdateSearcher()
    $quantidade = [math]::Min(12, $busca.GetTotalHistoryCount())
    if ($quantidade -eq 0) { return }

    $operacoes = @{ 1 = 'Instalação'; 2 = 'Remoção' }
    $resultados = @{ 0 = 'Não iniciada'; 1 = 'Em andamento'; 2 = 'Concluída'; 3 = 'Concluída com erros'; 4 = 'Falhou'; 5 = 'Cancelada' }
    $historico = $busca.QueryHistory(0, $quantidade)
    for ($indice = 0; $indice -lt $historico.Count; $indice++) {
        $entrada = $historico.Item($indice)
        $dataLocal = [DateTime]::SpecifyKind($entrada.Date, [DateTimeKind]::Utc).ToLocalTime()
        [pscustomobject]@{
            Data = $dataLocal.ToString('dd/MM/yyyy HH:mm')
            Nome = $entrada.Title
            Operacao = $operacoes[[int]$entrada.Operation]
            Resultado = $resultados[[int]$entrada.ResultCode]
            Codigo = $(if ($entrada.HResult) { '0x{0:X8}' -f [int]$entrada.HResult } elseif ($entrada.ResultCode -eq 2) { '-' })
        }
    }
}

if ($EscolherModo -and !$PSBoundParameters.ContainsKey('Modo')) {
    Write-Host 'Escolha sua opção' -ForegroundColor Green
    Write-Host '  [1] Diagnóstico rápido'
    Write-Host '  [2] Investigar lentidão'

    while ($true) {
        Write-Host 'Opção (Enter para 1): ' -ForegroundColor Green -NoNewline
        $opcao = ([string](Read-Host)).Trim()
        if ($opcao -in '', '1', '2') { break }
        Write-Host 'Opção inválida. Digite 1 ou 2.' -ForegroundColor Yellow
    }
    if ($opcao -eq '2') { $Modo = 'Lentidao' }
}
$modoDetalhado = $Modo -eq 'Lentidao'
if ($modoDetalhado -and !$PSBoundParameters.ContainsKey('DuracaoSegundos')) { $DuracaoSegundos = 120 }

while ([string]::IsNullOrWhiteSpace($Responsavel)) {
    Write-Host 'Nome do responsável pelo computador: ' -ForegroundColor Green -NoNewline
    $Responsavel = Read-Host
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
        Velocidade = $(if ($modulo.ConfiguredClockSpeed) { Format-Medida $modulo.ConfiguredClockSpeed ' MHz' })
        Fabricante = ([string]$modulo.Manufacturer).Trim()
    }
}

$alertas = [System.Collections.Generic.List[object]]::new()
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
            $alertas.Add((New-Alerta 'Espaço em disco' ('{0} tem {1} de espaço livre (limiar de 10%).' -f $volume.DeviceID, (Format-Medida $livre '%' 1)) 'Revise o uso de armazenamento e libere espaço após conferir os arquivos.'))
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
$motivoDiscos = 'O Windows não retornou discos físicos.'
try { $discos = @(Get-PhysicalDisk -ErrorAction Stop) }
catch {
    $motivoDiscos = 'A consulta aos discos físicos falhou.'
    if ((Get-TipoFalhaLeitura $_) -eq 'Permissao') { $motivoDiscos = 'O Windows negou acesso à consulta dos discos físicos.' }
    Write-Verbose "Discos físicos indisponíveis: $($_.Exception.Message)"
}

$linhasDiscos = @(
    foreach ($disco in $discos) {
        $confiabilidade = $null
        $motivo = $null
        try { $confiabilidade = Get-StorageReliabilityCounter -PhysicalDisk $disco -ErrorAction Stop }
        catch {
            $motivo = switch (Get-TipoFalhaLeitura $_) {
                'Permissao' { 'O Windows negou acesso aos contadores. Um técnico autorizado pode tentar como administrador.' }
                'SemSuporte' { 'O provedor informou que o dispositivo ou driver não oferece esta leitura.' }
                'FonteAusente' { 'O provedor de armazenamento não expôs os contadores desta unidade.' }
                default { 'O Windows não conseguiu acessar os contadores de confiabilidade da unidade.' }
            }
            Write-Verbose "Contadores de confiabilidade indisponíveis: $($_.Exception.Message)"
        }

        $estado = [string]$disco.HealthStatus
        $temperatura = $confiabilidade.Temperature
        $desgaste = $confiabilidade.Wear
        $errosLeitura = $confiabilidade.ReadErrorsUncorrected
        $errosGravacao = $confiabilidade.WriteErrorsUncorrected
        if (!$motivo -and ($temperatura -le 0 -or $temperatura -ge 200 -or $null -eq $desgaste -or $desgaste -gt 100 -or
            $null -eq $confiabilidade.PowerOnHours -or $null -eq $errosLeitura -or $null -eq $errosGravacao)) {
            $motivo = 'O dispositivo ou driver não retornou todos os valores de confiabilidade.'
        }
        $nomeDisco = $disco.FriendlyName
        if ($estado -in 'Warning', 'Unhealthy') {
            $alertas.Add((New-Alerta 'Saúde do disco' ("O Windows classificou $nomeDisco como $($estadoDisco[$estado]).") 'Verifique o backup e investigue o estado da unidade.'))
        } elseif ($errosLeitura -gt 0 -or $errosGravacao -gt 0) {
            $leituras = Format-Medida $errosLeitura
            $gravacoes = Format-Medida $errosGravacao
            if (!$leituras) { $leituras = 'indisponível' }
            if (!$gravacoes) { $gravacoes = 'indisponível' }
            $alertas.Add((New-Alerta 'Erros de disco' ("$nomeDisco informou erros irrecuperáveis. Leitura: $leituras. Gravação: $gravacoes.") 'Verifique o backup e os contadores da unidade.'))
        } elseif ($desgaste -eq 100) {
            $alertas.Add((New-Alerta 'Desgaste do disco' ("$nomeDisco informou 100% de desgaste.") 'Verifique o backup e o estado da unidade.'))
        }
        [pscustomobject]@{
            Modelo = $disco.FriendlyName
            Interface = $disco.BusType
            Capacidade = $(if ($disco.Size) { Format-Medida ($disco.Size / 1GB) ' GiB' 1 })
            Estado = $(if ($estadoDisco.ContainsKey($estado)) { $estadoDisco[$estado] } else { $estado })
            Temperatura = $(if ($temperatura -gt 0 -and $temperatura -lt 200) { Format-Medida $temperatura ' °C' })
            Desgaste = $(if ($null -ne $desgaste -and $desgaste -le 100) { Format-Medida $desgaste '%' })
            Horas = Format-Medida $confiabilidade.PowerOnHours ' h'
            Leitura = Format-Medida $errosLeitura
            Gravacao = Format-Medida $errosGravacao
            Motivo = $motivo
        }
    }
)
if (!$discos.Count) {
    $limitacoes.Add($motivoDiscos)
} elseif (@($linhasDiscos | Where-Object { $_.Motivo -or !$_.Estado -or $_.Estado -eq 'Não disponível' }).Count) {
    $limitacoes.Add('Alguns indicadores do disco estão indisponíveis. A seção de discos detalha o retorno por unidade.')
}

$baterias = @(Get-DadoCim Win32_Battery)
$linhasBateria = @()
$motivoBateria = 'Capacidade da bateria não disponível.'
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
                $percentual = if ($original -and $ultimaCarga) { 100 * $ultimaCarga / $original }
                if ($null -ne $percentual -and $percentual -lt 70) {
                    $alertas.Add((New-Alerta 'Saúde da bateria' ('A capacidade máxima atual é {0} da original (limiar de 70%).' -f (Format-Medida $percentual '%' 1)) 'Compare a autonomia real com a necessidade de uso e avalie a bateria.'))
                }
                [pscustomobject]@{
                    Nome = $bateria.Id
                    Projeto = $(if ($original) { Format-Medida $original $unidade })
                    Atual = $(if ($ultimaCarga) { Format-Medida $ultimaCarga $unidade })
                    CapacidadeRestante = Format-Medida $percentual '%' 1
                    Ciclos = Format-Medida $medidas.CycleCount
                }
            }
        )
    } catch {
        $motivoBateria = 'O comando de relatório de bateria do Windows falhou ou não retornou um relatório legível.'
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
if ($baterias.Count -and !$linhasBateria.Count) { $limitacoes.Add($motivoBateria) }

Write-Host "Amostrando o desempenho por aproximadamente $DuracaoSegundos segundos..."
if ($modoDetalhado) { Write-Host 'Use o computador como de costume para reproduzir a lentidão durante a coleta.' }
$passo = [math]::Min(5, $DuracaoSegundos / 2)
if ($modoDetalhado) { $passo = 2 }
Write-Progress -Activity 'Coletando desempenho' -Status 'Processando... 0% concluído' -PercentComplete 0
$cronometro = [System.Diagnostics.Stopwatch]::StartNew()
$memoriaVisivel = $windows.TotalVisibleMemorySize * 1KB
$captura = Get-CapturaDesempenho $modoDetalhado $memoriaVisivel $cronometro
$inicioMonotonico = $captura.Segundos
$fimMonotonico = $inicioMonotonico + $DuracaoSegundos
$amostras = @(
    while ($captura.Segundos -lt $fimMonotonico) {
        $proxima = [math]::Min($fimMonotonico, $captura.Segundos + $passo)
        $espera = $proxima - $cronometro.Elapsed.TotalSeconds
        if ($espera -gt 0) { Start-Sleep -Milliseconds ([math]::Ceiling($espera * 1000)) }
        $novaCaptura = Get-CapturaDesempenho $modoDetalhado $memoriaVisivel $cronometro
        Get-IntervaloDesempenho $captura $novaCaptura $modoDetalhado $nucleosLogicos
        $captura = $novaCaptura
        $progresso = [int][math]::Floor([math]::Min(100, 100 * ($captura.Segundos - $inicioMonotonico) / $DuracaoSegundos))
        Write-Progress -Activity 'Coletando desempenho' -Status "Processando... $progresso% concluído" -PercentComplete $progresso
    }
)
Write-Progress -Activity 'Coletando desempenho' -Completed
$duracaoObservada = Format-Medida ($captura.Segundos - $inicioMonotonico) ' s' 1
$modoTexto = if ($modoDetalhado) { 'Investigar lentidão' } else { 'Diagnóstico rápido' }
$regras = @(
    [pscustomobject]@{ Campo='Cpu'; Nome='Uso de CPU'; Limiar=85; Unidade='%'; CampoProcesso='TopCpu'; MetricaProcesso='Cpu'; Acao='Confira os processos com maior uso de CPU no intervalo.' }
    [pscustomobject]@{ Campo='Memoria'; Nome='Memória física em uso'; Limiar=90; Unidade='%'; CampoProcesso='TopMemoria'; MetricaProcesso='Memoria'; Acao='Revise os aplicativos com maior uso de memória e reproduza a lentidão.' }
    [pscustomobject]@{ Campo='Disco'; Nome='Atividade do disco mais ocupado'; Limiar=90; Unidade='%'; CampoDisco='DiscoAtivo'; CampoProcesso='TopIo'; MetricaProcesso='Io'; Acao='Confira a unidade e os processos com E/S no mesmo período.' }
    [pscustomobject]@{ Campo='Latencia'; Nome='Tempo de resposta do disco'; Limiar=50; Unidade=' ms'; CampoDisco='DiscoLento'; CampoProcesso='TopIo'; MetricaProcesso='Io'; Acao='Compare o tempo de resposta com a saúde do disco e com a atividade observada no intervalo.' }
)
$regrasAtivas = if ($modoDetalhado) { $regras } else { $regras[0..2] }
$linhasDesempenho = foreach ($regra in $regrasAtivas) {
    $resumo = Get-ResumoMedicao $regra.Nome $amostras $regra.Campo $regra.Unidade
    if (!$modoDetalhado -and $resumo.Quantidade -ge 2 -and $resumo.ValorMedio -ge $regra.Limiar) {
        $evidencia = '{0} em média e {1} de pico em {2} amostras (limiar de {3}).' -f $resumo.Media, $resumo.Pico, $resumo.Quantidade, (Format-Medida $regra.Limiar $regra.Unidade)
        $acaoRapida = 'Use o modo Investigar lentidão durante o problema para identificar os processos ativos.'
        $alertas.Add((New-Alerta $regra.Nome $evidencia $acaoRapida))
    }
    $resumo
}
if (@($linhasDesempenho | Where-Object { $_.Quantidade -lt 2 }).Count) {
    $limitacoes.Add('Alguns contadores de desempenho tiveram menos de duas amostras válidas.')
}
if ($modoDetalhado -and !($linhasDesempenho | Where-Object { $_.Nome -eq 'Tempo de resposta do disco' -and $_.Quantidade })) {
    $limitacoes.Add('A latência do disco requer operações no intervalo e contadores de transferência válidos.')
}

$detalhesDesempenho = ''
if ($modoDetalhado) {
    $episodios = @(Get-EpisodiosDesempenho $amostras $regrasAtivas | Sort-Object Inicio)
    foreach ($grupo in ($episodios | Group-Object { $_.Regra.Campo })) {
        $destaque = $grupo.Group | Sort-Object Duracao, Pico -Descending | Select-Object -First 1
        $regra = $destaque.Regra
        $periodo = Format-PeriodoDesempenho $destaque.Inicio $destaque.Fim
        $evidencia = 'Pico de {0} em {1}, por uma janela observada de {2} e {3} leitura(s) acima do limiar de {4}.' -f
            (Format-Medida $destaque.Pico $regra.Unidade 1), $periodo, (Format-Medida $destaque.Duracao ' s' 1),
            $destaque.Quantidade, (Format-Medida $regra.Limiar $regra.Unidade)
        if ($destaque.Disco) { $evidencia += " Unidade: $($destaque.Disco)." }
        if ($destaque.Processo) { $evidencia += ' Processo observado: ' + (Format-ProcessoMedido $destaque.Processo $destaque.ValorProcesso $regra.MetricaProcesso) + '.' }
        $alertas.Add((New-Alerta $regra.Nome $evidencia $regra.Acao))
    }

    $linhasEpisodios = foreach ($episodio in $episodios) {
        [pscustomobject]@{
            Indicador = $episodio.Regra.Nome
            Momento = Format-PeriodoDesempenho $episodio.Inicio $episodio.Fim
            Duracao = Format-Medida $episodio.Duracao ' s' 1
            Pico = Format-Medida $episodio.Pico $episodio.Regra.Unidade 1
            Disco = $(if ($episodio.Regra.CampoDisco) { $episodio.Disco } else { '-' })
            Processo = Format-ProcessoMedido $episodio.Processo $episodio.ValorProcesso $episodio.Regra.MetricaProcesso
        }
    }
    $destaquesProcessos = foreach ($regra in $regras[0..2]) {
        $campo = $regra.CampoProcesso
        $metrica = $regra.MetricaProcesso
        $janela = $amostras | Where-Object { $_.$campo } | Sort-Object { $_.$campo.$metrica } -Descending | Select-Object -First 1
        if (!$janela) { continue }
        $processo = $janela.$campo
        [pscustomobject]@{
            Categoria = @{ Cpu='CPU'; Memoria='Memória'; Io='E/S' }[$metrica]
            Momento = Format-PeriodoDesempenho $janela.Inicio $janela.Fim
            Processo = Format-ProcessoMedido $processo.Nome $processo.$metrica $metrica
        }
    }
    if (!$destaquesProcessos) { $limitacoes.Add('O Windows não retornou atividade de processos suficiente para destacar aplicativos.') }

    $linhasLatencia = foreach ($grupo in ($amostras.LeiturasDiscos | Group-Object Nome | Sort-Object Name)) {
        $resumo = Get-ResumoMedicao $grupo.Name $grupo.Group 'Latencia' ' ms'
        [pscustomobject]@{
            Unidade = $grupo.Name
            Media = $resumo.Media
            Pico = $resumo.Pico
            Amostras = $resumo.Quantidade
        }
    }
    $linhaDoTempo = foreach ($amostra in $amostras) {
        [pscustomobject]@{
            Periodo = Format-PeriodoDesempenho $amostra.Inicio $amostra.Fim
            Cpu = Format-Medida $amostra.Cpu '%' 1
            Ram = Format-Medida $amostra.Memoria '%' 1
            Disco = $(if ($amostra.DiscoAtivo) { '{0} · {1}' -f $amostra.DiscoAtivo, (Format-Medida $amostra.Disco '%' 1) })
            Latencia = $(if ($amostra.DiscoLento) { '{0} · {1}' -f $amostra.DiscoLento, (Format-Medida $amostra.Latencia ' ms' 1) })
        }
    }
    $detalhesDesempenho = @"
<h3>Episódios acima dos limiares</h3>
$(New-TabelaHtml -Colunas ([ordered]@{Indicador='Indicador';Momento='Horário';Duracao='Janela';Pico='Pico';Disco='Disco';Processo='Processo observado'}) -Linhas $linhasEpisodios -Larguras 18,17,9,9,12,35 -Vazio 'Nenhuma leitura disponível atingiu os limiares de alerta.')
<h3>Processos com maior atividade durante a coleta</h3>
$(New-TabelaHtml -Colunas ([ordered]@{Categoria='Categoria';Momento='Horário';Processo='Processo e medição'}) -Linhas $destaquesProcessos)
<p class="nota">A duração representa a janela das amostras consecutivas. A E/S de processos soma atividade de arquivos, rede e dispositivos. Use o horário como referência na investigação.</p>
<h3>Tempo de resposta por disco</h3>
$(New-TabelaHtml -Colunas ([ordered]@{Unidade='Disco';Media='Média por amostra';Pico='Pico';Amostras='Amostras válidas'}) -Linhas $linhasLatencia)
<details class="somente-tela"><summary>Ver linha do tempo completa</summary>
$(New-TabelaHtml -Colunas ([ordered]@{Periodo='Horário';Cpu='CPU';Ram='RAM';Disco='Disco mais ativo';Latencia='Maior latência'}) -Linhas $linhaDoTempo)
</details>
"@
} else {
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
    $detalhesDesempenho = '<h3>Processos com maior uso de CPU na leitura final</h3>' +
        (New-TabelaHtml -Colunas ([ordered]@{Nome='Processo';Cpu='CPU';Memoria='Memória privada residente'}) -Linhas $linhasProcessos)
}

$leiturasTemperatura = @()
$motivoTemperatura = 'O LibreHardwareMonitor não retornou leituras válidas de temperatura. A exposição dos sensores depende do hardware e das permissões da ferramenta.'
try {
    $leiturasTemperatura = @(Get-CimInstance -Namespace 'root\LibreHardwareMonitor' -ClassName Sensor -Filter "SensorType = 'Temperature'" -ErrorAction Stop)
} catch {
    $motivoTemperatura = switch (Get-TipoFalhaLeitura $_) {
        'Permissao' { 'O Windows negou acesso aos sensores do LibreHardwareMonitor. Um técnico autorizado pode conferir a execução com permissões adequadas.' }
        'FonteAusente' {
            if (Get-Process -Name LibreHardwareMonitor -ErrorAction SilentlyContinue) {
                'O LibreHardwareMonitor estava em execução, mas a interface WMI de sensores não estava disponível.'
            } else {
                'O LibreHardwareMonitor não estava em execução e a interface WMI de sensores não estava disponível.'
            }
        }
        'SemSuporte' { 'O provedor de sensores informou que esta leitura não é suportada.' }
        default { 'O Windows não conseguiu consultar os sensores publicados pelo LibreHardwareMonitor.' }
    }
    Write-Verbose "Temperaturas indisponíveis: $($_.Exception.Message)"
}
$sensores = @($leiturasTemperatura |
    Where-Object { $null -ne $_.Value -and $_.Value -gt -100 -and $_.Value -lt 250 })
$linhasTemperaturas = foreach ($sensor in $sensores) {
    [pscustomobject]@{
        Componente = $sensor.Parent
        Nome = $sensor.Name
        Temperatura = Format-Medida $sensor.Value ' °C' 1
    }
}
if (!$sensores.Count) {
    $limitacoes.Add('As temperaturas dos sensores externos estão indisponíveis. Consulte o motivo na seção Temperaturas.')
}

Write-Host 'Consultando drivers, rede, atualizações e registros do Windows...'
$linhasDrivers = @()
$driversVazio = 'Nenhum código de problema encontrado em dispositivos presentes.'
try {
    $linhasDrivers = @(Get-DiagnosticoDrivers)
    $driversComFalha = @($linhasDrivers | Where-Object Codigo -ne 22).Count
    if ($driversComFalha) {
        $alertas.Add((New-Alerta 'Drivers' ("O Gerenciador de Dispositivos informou códigos de problema em $driversComFalha dispositivo(s).") 'Consulte o código e a versão de cada dispositivo na seção de drivers.'))
    }
} catch {
    $driversVazio = 'Não foi possível consultar o Gerenciador de Dispositivos.'
    $limitacoes.Add($driversVazio)
    Write-Verbose $_.Exception.Message
}

$linhasRede = @()
$redeVazia = 'Nenhum adaptador de rede retornado pelo Windows.'
try { $linhasRede = @(Get-DiagnosticoRede) }
catch {
    $redeVazia = 'Não foi possível consultar os adaptadores de rede.'
    $limitacoes.Add($redeVazia)
    Write-Verbose $_.Exception.Message
}

$linhasAtualizacoes = @()
$atualizacoesVazio = 'O Windows Update não retornou entradas no histórico local.'
try { $linhasAtualizacoes = @(Get-HistoricoAtualizacoes) }
catch {
    $atualizacoesVazio = 'Não foi possível consultar o histórico local do Windows Update.'
    $limitacoes.Add($atualizacoesVazio)
    Write-Verbose $_.Exception.Message
}

$reinicioTexto = 'Reinicialização para concluir atualizações: não disponível.'
try {
    $reinicio = (New-Object -ComObject Microsoft.Update.SystemInfo -ErrorAction Stop).RebootRequired
    if ($reinicio) {
        $reinicioTexto = 'Reinicialização para concluir atualizações: pendente.'
        $alertas.Add((New-Alerta 'Windows Update' 'O Windows indica reinicialização pendente para concluir atualizações.' 'Combine com o responsável um horário para reiniciar e confira o status depois.'))
    } elseif ($null -ne $reinicio) {
        $reinicioTexto = 'Reinicialização para concluir atualizações: sem pendência informada.'
    }
} catch { Write-Verbose "Reinicialização do Windows Update indisponível: $($_.Exception.Message)" }

$diagnosticoMemoria = 'Nenhum teste de memória registrado no log Sistema.'
try {
    $filtrosMemoria = @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results'; Id = 1101, 1102, 1201, 1202 }
    $eventoMemoria = Get-WinEvent -FilterHashtable $filtrosMemoria -MaxEvents 1 -ErrorAction Stop
    if ($eventoMemoria.Id -in 1102, 1202) {
        $diagnosticoMemoria = 'O último teste de memória registrou erros de hardware.'
        $evidenciaMemoria = 'O teste de memória registrado em {0} detectou erros de hardware (evento {1}).' -f $eventoMemoria.TimeCreated.ToString('dd/MM/yyyy HH:mm'), $eventoMemoria.Id
        $alertas.Add((New-Alerta 'Memória RAM' $evidenciaMemoria 'Confira se o teste corresponde aos módulos instalados e investigue a RAM.'))
    } else {
        $diagnosticoMemoria = 'O último teste de memória não registrou erros.'
    }
    $diagnosticoMemoria += ' ' + $eventoMemoria.TimeCreated.ToString('dd/MM/yyyy HH:mm')
} catch {
    if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') {
        $diagnosticoMemoria = 'O histórico do Diagnóstico de Memória do Windows está indisponível.'
        Write-Verbose $_.Exception.Message
    }
}

$agora = Get-Date
$inicioEventos = $agora.Date.AddDays(1 - $DiasEventos)
$nomesLogs = [ordered]@{ System = 'Sistema'; Application = 'Aplicativo' }
$logsLidos = [System.Collections.Generic.List[string]]::new()
$eventos = @(
    foreach ($log in $nomesLogs.Keys) {
        try {
            Get-WinEvent -FilterHashtable @{ LogName = $log; Level = 1, 2; StartTime = $inicioEventos; EndTime = $agora } -ErrorAction Stop
            $logsLidos.Add($nomesLogs[$log])
        } catch {
            if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
                $logsLidos.Add($nomesLogs[$log])
            } else {
                $limitacoes.Add("O log $($nomesLogs[$log]) do Windows não pôde ser consultado.")
                Write-Verbose $_.Exception.Message
            }
        }
    }
)
$eventos = @($eventos | Where-Object { $_.TimeCreated -and $_.TimeCreated -ge $inicioEventos -and $_.TimeCreated -le $agora })

$dias = [ordered]@{}
for ($i = 0; $i -lt $DiasEventos; $i++) {
    $dias[$inicioEventos.AddDays($i)] = [pscustomobject]@{ Total = 0; Atualizacoes = 0 }
}
$falhasDisco = 0
$desligamentos = 0
$telasAzuis = 0
$atualizacoes = 0
foreach ($evento in $eventos) {
    $dia = $dias[$evento.TimeCreated.Date]
    $dia.Total++
    if ($evento.ProviderName -eq 'disk' -and $evento.Id -in 7, 51, 153, 157) { $falhasDisco++ }
    if ($evento.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $evento.Id -eq 41) { $desligamentos++ }
    if ($evento.ProviderName -eq 'Microsoft-Windows-WER-SystemErrorReporting' -and $evento.Id -eq 1001) { $telasAzuis++ }
    if ($evento.ProviderName -eq 'Microsoft-Windows-WindowsUpdateClient') {
        $dia.Atualizacoes++
        $atualizacoes++
    }
}
if ($falhasDisco) { $alertas.Add((New-Alerta 'Eventos de disco' ("O log do Windows registrou $falhasDisco evento(s) de erro de disco na janela de $DiasEventos dia(s).") 'Verifique o backup e o histórico da unidade.')) }
if ($desligamentos) { $alertas.Add((New-Alerta 'Desligamentos inesperados' ("Foram registrados $desligamentos evento(s) Kernel-Power 41 na janela de $DiasEventos dia(s).") 'Consulte os horários no Visualizador de Eventos e confira se houve perda de energia ou travamento.')) }
if ($telasAzuis) { $alertas.Add((New-Alerta 'Reinicializações após falha' ("Foram registrados $telasAzuis evento(s) de reinicialização após erro de parada na janela de $DiasEventos dia(s).") 'Investigue os registros de falha do Windows.')) }

$grafico = '<p class="nota">Os logs Sistema e Aplicativo estão indisponíveis.</p>'
if ($logsLidos.Count) {
    $maximo = [math]::Max(1, ($dias.Values | Measure-Object -Property Total -Maximum).Maximum)
    $barras = foreach ($data in $dias.Keys) {
        $dia = $dias[$data]
        $largura = [int](100 * $dia.Total / $maximo)
        $larguraUpdate = 0
        if ($dia.Total) { $larguraUpdate = [int](100 * $dia.Atualizacoes / $dia.Total) }
        $rotulo = '{0} · {1} de atualização · {2} de outras origens' -f $data.ToString('dd/MM'), $dia.Atualizacoes, ($dia.Total - $dia.Atualizacoes)
        '<li title="{0}"><span>{1}</span><span class="trilho" aria-hidden="true"><span class="barra" style="width:{2}%"><span class="barra-atualizacao" style="width:{3}%"></span></span></span><strong aria-label="{0}">{4}</strong></li>' -f (ConvertTo-TextoHtml $rotulo), $data.ToString('dd/MM'), $largura, $larguraUpdate, $dia.Total
    }
    $origens = foreach ($grupo in ($eventos | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 6)) {
        [pscustomobject]@{ Origem = $grupo.Group[0].ProviderName; Evento = $grupo.Group[0].Id; Registros = $grupo.Count }
    }
    $tabelaOrigens = ''
    if ($origens) {
        $tabelaOrigens = '<h3>Eventos mais frequentes</h3>' + (New-TabelaHtml -Colunas ([ordered]@{Origem='Origem';Evento='ID';Registros='Registros'}) -Linhas $origens)
    }
    $grafico = @"
<p class="nota">$($inicioEventos.ToString('dd/MM/yyyy')) a $($agora.ToString('dd/MM/yyyy')) · Logs consultados: $($logsLidos -join ' e ').</p>
<p class="nota">$($eventos.Count) eventos de erro ou críticos · $atualizacoes do Windows Update</p>
<ul class="grafico" aria-label="Eventos de erro ou críticos por dia">$($barras -join "`n")</ul>
<p class="legenda nota"><span class="legenda-atualizacao">Windows Update</span><span class="legenda-outros">Outras origens</span></p>
$tabelaOrigens
"@
}

$estadoResumo = 'Sem alertas nos dados coletados'
$classeResumo = 'normal'
$avisosHtml = '<p>Nenhum indicador avaliado atingiu os critérios de alerta.</p>'
if ($alertas.Count) {
    $estadoResumo = 'Atenção'
    $classeResumo = 'atencao'
    $avisosHtml = New-TabelaHtml -Colunas ([ordered]@{Area='Área';Evidencia='Evidência';Acao='Próximo passo'}) -Linhas ($alertas.ToArray()) -Larguras 19,45,36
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
$bateriaVazia = $motivoBateria
if (!$baterias.Count -and !$linhasBateria.Count) { $bateriaVazia = 'O Windows não retornou dados de bateria.' }
$notasDiscos = foreach ($linha in $linhasDiscos) {
    if ($linha.Motivo) {
        '<li><strong>{0}</strong> · {1}</li>' -f (ConvertTo-TextoHtml $linha.Modelo), (ConvertTo-TextoHtml $linha.Motivo)
    }
}
$notasDiscosHtml = ''
if ($notasDiscos) { $notasDiscosHtml = '<ul class="notas-discos nota">' + ($notasDiscos -join '') + '</ul>' }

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
.resumo .tabela { background: white; }
.tabela { overflow-x: auto; }
table { width: 100%; border-collapse: collapse; text-align: left; font-size: 14px; }
.tabela-com-largura table { table-layout: fixed; }
th, td { padding: 6px 8px; border-bottom: 1px solid var(--line); vertical-align: top; overflow-wrap: break-word; }
th { color: var(--muted); background: #f3f6f7; }
.nota { margin-top: 6px; }
.notas-discos { padding-left: 19px; }
details { margin-top: 14px; }
summary { color: var(--accent); font-weight: 600; cursor: pointer; }
.grafico { margin: 8px 0 0; padding: 0; list-style: none; }
.grafico li { display: grid; grid-template-columns: 48px 1fr 56px; gap: 8px; align-items: center; padding: 2px 0; }
.grafico strong { text-align: right; }
.trilho { height: 9px; background: #eef3f5; }
.trilho span { display: block; height: 100%; }
.barra, .legenda-outros::before { background: #677e91; }
.barra-atualizacao, .legenda-atualizacao::before { background: var(--accent); }
.legenda { display: flex; flex-wrap: wrap; gap: 6px 18px; }
.legenda span::before { content: ''; display: inline-block; width: 10px; height: 10px; margin-right: 6px; }
footer { margin-top: 28px; padding-top: 10px; border-top: 1px solid var(--line); color: var(--muted); font-size: 12px; }
.espaco-rodape { display: none; }
a { color: var(--accent); }
@media screen and (max-width: 600px) {
  main { margin: 0; padding: 20px 16px; }
  header { flex-wrap: wrap; }
  .tabela-com-largura table { min-width: 580px; }
}
@media print {
  @page { size: A4; margin: 13mm; }
  body { background: white; font-size: 10pt; print-color-adjust: exact; -webkit-print-color-adjust: exact; }
  main { display: table; table-layout: fixed; width: 100%; margin: 0; padding: 0; max-width: none; }
  .corpo-laudo { display: table-row-group; }
  /* A reserva se repete na impressão para manter o conteúdo acima do rodapé. */
  .espaco-rodape { display: table-footer-group; break-inside: avoid; }
  .espaco-rodape > span { display: table-cell; height: 9mm; }
  footer { position: fixed; bottom: 0; left: 0; right: 0; margin: 0; padding-top: 2mm; font-size: 9pt; line-height: 1.3; }
  button, .somente-tela { display: none; }
  section { margin-top: 16px; }
  h2 { margin-bottom: 7px; font-size: 14pt; }
  h3 { margin-top: 10px; font-size: 11pt; }
  table { font-size: 9pt; }
  th, td { padding: 4px 6px; }
  .nota { font-size: 9pt; }
  h2, h3 { break-after: avoid; }
  thead { display: table-header-group; }
  tr, .grafico li { break-inside: avoid; }
  .tabela { overflow: visible; }
}
</style>
</head>
<body>
<main>
<div class="corpo-laudo">
<header>
    <h1>Laudo técnico de diagnóstico</h1>
    <button type="button" onclick="window.print()">Imprimir / salvar PDF</button>
</header>
<dl>
    <div><dt>Responsável pelo computador</dt><dd>$(ConvertTo-TextoHtml $Responsavel)</dd></div>
    <div><dt>Inspeção realizada em</dt><dd>$dataFormatada</dd></div>
    <div><dt>Modo</dt><dd>$modoTexto</dd></div>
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
</section>
<section>
    <h2>Memória RAM</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Slot='Slot';Capacidade='Capacidade';Velocidade='Velocidade configurada';Fabricante='Fabricante'}) -Linhas $linhasMemoria)
    <p class="nota">$(ConvertTo-TextoHtml $diagnosticoMemoria)</p>
</section>
<section>
    <h2>Saúde dos discos e espaço livre</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Modelo='Disco físico';Interface='Barramento';Capacidade='Capac.';Estado='Saúde';Temperatura='Temp.';Desgaste='Desgaste';Horas='Tempo ligado';Leitura='Leitura';Gravacao='Gravação'}) -Linhas $linhasDiscos -Larguras 18,12,9,11,10,10,10,10,10 -Vazio $motivoDiscos)
    <p class="nota">Os contadores exibem erros irrecuperáveis de leitura e gravação informados pela unidade.</p>
    $notasDiscosHtml
    <h3>Espaço por unidade</h3>
    $(New-TabelaHtml -Colunas ([ordered]@{Unidade='Unidade';Total='Total';Livre='Livre';Percentual='% livre'}) -Linhas $linhasVolumes)
</section>
<section>
    <h2>Saúde da bateria</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Bateria';Projeto='Capacidade original';Atual='Capacidade máxima atual';CapacidadeRestante='% da original';Ciclos='Ciclos'}) -Linhas $linhasBateria -Vazio $bateriaVazia)
    $cargaHtml
</section>
<section>
    <h2>Desempenho</h2>
    <p class="nota">Janela observada de $duracaoObservada. Os valores descrevem a atividade durante o diagnóstico.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Indicador';Media='Média';Pico='Pico';Quantidade='Amostras'}) -Linhas $linhasDesempenho)
    $detalhesDesempenho
</section>
<section>
    <h2>Temperaturas</h2>
    <p class="nota">Leitura pontual dos sensores expostos pelo LibreHardwareMonitor. A temperatura do disco, quando lida pelo Windows, aparece na seção de discos.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Componente='Componente';Nome='Sensor';Temperatura='Temperatura'}) -Linhas $linhasTemperaturas -Vazio $motivoTemperatura)
</section>
<section>
    <h2>Drivers e dispositivos com problemas</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Dispositivo';Classe='Classe';Codigo='Código';Descricao='Situação';Versao='Versão do driver'}) -Linhas $linhasDrivers -Vazio $driversVazio)
</section>
<section>
    <h2>Rede</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Adaptador';Tipo='Tipo';Estado='Estado';Velocidade='Velocidade do link';IPv4='IPv4';IPv6='IPv6';Gateway='Gateway';Dns='DNS'}) -Linhas $linhasRede -Larguras 23,9,13,12,12,12,10,9 -Vazio $redeVazia)
    <p class="nota">Conectividade e configuração informadas pelo Windows. Gateway e DNS indicam se há configuração na interface.</p>
</section>
<section>
    <h2>Atualizações do Windows</h2>
    <p class="nota">Até 12 operações recentes do histórico local. $(ConvertTo-TextoHtml $reinicioTexto)</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Data='Data';Nome='Atualização';Operacao='Operação';Resultado='Resultado';Codigo='Erro'}) -Linhas $linhasAtualizacoes -Larguras 16,42,12,16,14 -Vazio $atualizacoesVazio)
</section>
<section>
    <h2>Erros e eventos críticos do Windows</h2>
    $grafico
</section>
</div>
<div class="espaco-rodape" aria-hidden="true"><span></span></div>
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

$arquivoParaAbrir = $arquivo
if (!$NaoGerarPdf) {
    $pdf = [IO.Path]::ChangeExtension($arquivo, '.pdf')
    Write-Host 'Gerando o PDF do laudo...'
    try {
        Export-LaudoPdf -Origem $arquivo -Destino $pdf
        $arquivoParaAbrir = $pdf
        Write-Host "PDF salvo em $pdf"
    } catch {
        Write-Warning "$($_.Exception.Message) Use Imprimir / salvar PDF no laudo HTML."
    }
}
if (!$NaoAbrir) {
    try { Invoke-Item -LiteralPath $arquivoParaAbrir -ErrorAction Stop }
    catch { Write-Warning 'Abra o arquivo do laudo manualmente.' }
}
Write-Host 'Laudo HTML salvo em:'
$arquivo
