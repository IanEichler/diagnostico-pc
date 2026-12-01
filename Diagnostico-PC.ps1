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
    [switch]$VerificarIntegridade,
    [string]$PastaRelatorios = (Join-Path $env:LOCALAPPDATA 'DiagnosticoPC\Relatorios'),
    [switch]$NaoAbrir,
    [switch]$NaoGerarPdf
)

$versao = '1.3.0'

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
            $texto = ConvertTo-TextoHtml $linha.$chave
            if ($chave -eq 'Gravidade') {
                $classeGravidade = @{ 'Crítico'='critica'; Alta='alta'; 'Atenção'='atencao'; Normal='normal'; Inconclusivo='inconclusiva' }[$linha.$chave]
                '<td class="gravidade {0}">{1}</td>' -f $classeGravidade, $texto
            } else { '<td>{0}</td>' -f $texto }
        }
        '<tr>{0}</tr>' -f ($celulas -join '')
    }
    '<div class="{0}"><table>{1}<thead><tr>{2}</tr></thead><tbody>{3}</tbody></table></div>' -f $classe, $grupoColunas, ($cabecalho -join ''), ($corpo -join "`n")
}

function New-Alerta {
    param(
        [string]$Area, [string]$Evidencia, [string]$Acao,
        [ValidateSet('Crítico', 'Alta', 'Atenção', 'Normal', 'Inconclusivo')]
        [string]$Gravidade = 'Atenção',
        [int]$Ocorrencias = 0
    )

    [pscustomobject]@{ Area = $Area; Gravidade = $Gravidade; Evidencia = $Evidencia; Acao = $Acao; Ocorrencias = $Ocorrencias }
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
                    Quantidade = 0; Pico = 0.0; Criticas = 0; Disco = $unidadeFisica; Processo = $null; ValorProcesso = 0.0
                }
            }
            $episodio.Fim = $amostra.Fim
            $episodio.Duracao += $amostra.Duracao
            $episodio.Quantidade++
            if ($regra.Campo -eq 'Memoria' -and $valor -ge 95) { $episodio.Criticas++ }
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

function Get-IntegridadeWindows {
    param([bool]$Executar)

    if (!$Executar) {
        return [pscustomobject]@{ Gravidade = 'Inconclusivo'; Mensagem = 'Verificação não executada. Use a opção 3 do menu ou -VerificarIntegridade.' }
    }
    $identidade = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identidade)
        if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            return [pscustomobject]@{ Gravidade = 'Inconclusivo'; Mensagem = 'A verificação de arquivos protegidos exige um PowerShell aberto como administrador.' }
        }
    } finally { $identidade.Dispose() }

    Write-Host 'Verificando os arquivos protegidos do Windows (SFC). Isso pode levar vários minutos...'
    try {
        $saida = & "$env:SystemRoot\System32\sfc.exe" /verifyonly 2>&1
        $codigo = $LASTEXITCODE
        $resultado = ($saida -join ' ') -replace '\x00', ''
        if ($resultado -match 'did not find any integrity violations|n[aã]o encontrou nenhuma viola[cç][aã]o de integridade|n[aã]o encontrou viola[cç][õo]es de integridade') {
            return [pscustomobject]@{ Gravidade = 'Normal'; Mensagem = 'O SFC não encontrou violações na integridade dos arquivos protegidos.' }
        }
        if ($resultado -match 'found integrity violations|encontrou viola[cç][õo]es de integridade|encontrou arquivos corrompidos') {
            return [pscustomobject]@{ Gravidade = 'Alta'; Mensagem = 'O SFC encontrou violações de integridade nos arquivos protegidos.' }
        }
        [pscustomobject]@{ Gravidade = 'Inconclusivo'; Mensagem = "Resultado do SFC indisponível ou não reconhecido (código de saída $codigo)." }
    } catch {
        [pscustomobject]@{ Gravidade = 'Inconclusivo'; Mensagem = 'O Windows não permitiu concluir a verificação de arquivos protegidos.' }
    }
}

function Get-TesteRede {
    $linhas = [System.Collections.Generic.List[object]]::new()
    $gateway = $null
    try {
        $rotas = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0', '::/0' -ErrorAction SilentlyContinue)
        $gateway = $rotas | Where-Object { $_.NextHop -and $_.NextHop -notin '0.0.0.0', '::' -and $_.State -ne 'Dead' } |
            Sort-Object @{Expression={ $_.AddressFamily -ne 'IPv4' }}, RouteMetric | Select-Object -First 1
    } catch { Write-Verbose 'Rota padrão indisponível.' }

    if ($gateway) {
        $destino = $gateway.NextHop
        if ($destino -like 'fe80:*' -and $destino -notlike '*%*') { $destino += '%' + $gateway.InterfaceIndex }
        $ping = [Net.NetworkInformation.Ping]::new()
        $envios = 0
        $tempos = @(
            try {
                for ($i=0; $i -lt 4; $i++) {
                    $resposta = $ping.Send($destino, 750)
                    $envios++
                    if ($resposta.Status -eq 'Success') { $resposta.RoundtripTime }
                }
            } catch { Write-Verbose 'O gateway não pôde ser testado por ICMP.' }
            finally { $ping.Dispose() }
        )
        $resultadoPing = 'Indisponível'
        if ($envios) {
            $perda = Format-Medida (100 * ($envios - $tempos.Count) / $envios) '%' 0
            $resultadoPing = "$($tempos.Count)/$envios respostas · $perda sem resposta"
            if ($tempos.Count) {
                $latencia = Format-Medida ($tempos | Measure-Object -Average).Average ' ms' 1
                $resultadoPing += " · média de $latencia"
            }
        }
        $linhas.Add([pscustomobject]@{
            Teste = 'Gateway padrão (ICMP)'
            Resultado = $resultadoPing
            Nota = 'Teste da rede local. O gateway pode filtrar ICMP.'
        })
    } else {
        $linhas.Add([pscustomobject]@{ Teste='Gateway padrão (ICMP)'; Resultado='Indisponível'; Nota='O Windows não informou uma rota padrão utilizável.' })
    }
    $cronometroDns = [Diagnostics.Stopwatch]::StartNew()
    try {
        $resolvido = Resolve-DnsName -Name 'www.microsoft.com' -Type A -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop |
            Where-Object IPAddress | Select-Object -First 1
        $resultadoDns = if ($resolvido) { 'Resolvido em ' + (Format-Medida $cronometroDns.Elapsed.TotalMilliseconds ' ms') } else { 'Sem endereço IPv4 na resposta' }
    } catch { $resultadoDns = 'A consulta não foi concluída.' }
    $linhas.Add([pscustomobject]@{ Teste='DNS (www.microsoft.com)'; Resultado=$resultadoDns; Nota='Resolução pelo Windows. O tempo pode incluir resposta em cache.'; FalhaDns=(-not $resolvido) })
    $linhas.ToArray()
}

function Get-PastasArmazenamento {
    param([string]$Raiz, [int]$LimiteSegundos = 8)

    if ($Raiz -notmatch '^[A-Za-z]:\\$' -or !(Test-Path -LiteralPath $Raiz -PathType Container)) { return }
    try {
        $pastas = @([IO.DirectoryInfo]::new($Raiz).EnumerateDirectories() |
            Where-Object { !($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
    } catch { return }
    if (!$pastas.Count) { return }

    $orcamento = [math]::Max(20, 1000 * $LimiteSegundos / $pastas.Count)
    $relogioGeral = [Diagnostics.Stopwatch]::StartNew()
    foreach ($pastaRaiz in $pastas) {
        if ($relogioGeral.Elapsed.TotalSeconds -ge $LimiteSegundos) { break }
        $cronometroPasta = [Diagnostics.Stopwatch]::StartNew()
        $pendentes = [System.Collections.Generic.Stack[System.IO.DirectoryInfo]]::new()
        $pendentes.Push($pastaRaiz)
        $bytes = 0L
        $itens = 0
        $parcial = $false
        while ($pendentes.Count) {
            if ($itens -ge 15000 -or $cronometroPasta.Elapsed.TotalMilliseconds -ge $orcamento -or
                $relogioGeral.Elapsed.TotalSeconds -ge $LimiteSegundos) { $parcial = $true; break }
            try {
                foreach ($item in $pendentes.Pop().EnumerateFileSystemInfos()) {
                    if ($itens -ge 15000 -or $cronometroPasta.Elapsed.TotalMilliseconds -ge $orcamento -or
                        $relogioGeral.Elapsed.TotalSeconds -ge $LimiteSegundos) { $parcial = $true; break }
                    $itens++
                    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                    if ($item -is [IO.DirectoryInfo]) { $pendentes.Push($item) }
                    else { $bytes += $item.Length }
                }
            } catch { $parcial = $true }
        }
        [pscustomobject]@{
            Pasta = $pastaRaiz.Name
            Bytes = $bytes
            Tamanho = Format-Medida ($bytes / 1GB) ' GiB' 2
            Cobertura = $(if ($parcial) { 'Parcial' } else { 'Pastas acessíveis' })
        }
    }
}

function Get-TipoEvento {
    param($Evento)

    if ($Evento.Id -eq 41 -and $Evento.ProviderName -eq 'Microsoft-Windows-Kernel-Power') { return 'Reinicialização inesperada' }
    if ($Evento.Id -eq 1001 -and $Evento.ProviderName -in 'Microsoft-Windows-WER-SystemErrorReporting','BugCheck') { return 'Tela azul registrada' }
    if ($Evento.Id -eq 6008 -and $Evento.ProviderName -eq 'EventLog') { return 'Desligamento inesperado' }
}

function Get-VolumeLivreGravidade {
    param([double]$Percentual)
    if ($Percentual -lt 1) { return 'Crítico' }
    if ($Percentual -lt 5) { return 'Alta' }
    'Atenção'
}

function Get-ProtecaoWindows {
    $produtos = @(Get-DadoCim AntivirusProduct -Namespace 'root\SecurityCenter2' | ForEach-Object DisplayName | Where-Object { $_ } | Sort-Object -Unique)
    $protecao = @(
        [pscustomobject]@{ Item='Antivírus registrados'; Estado=$produtos -join ', ' }
        try {
            if (!('DiagnosticoPc.SegurancaWindows' -as [type])) {
                Add-Type -ErrorAction Stop -TypeDefinition @'
using System.Runtime.InteropServices;
namespace DiagnosticoPc {
    public static class SegurancaWindows {
        [DllImport("wscapi.dll", ExactSpelling = true)]
        public static extern int WscGetSecurityProviderHealth(uint categoria, out int estado);
    }
}
'@
            }
            $categorias = [ordered]@{ 'Antivírus (Central de Segurança)'=4; 'Firewall (Central de Segurança)'=1 }
            $estados = @{ 0='Proteção adequada informada'; 1='Categoria não monitorada'; 2='Central sinalizou proteção insuficiente'; 3='Central informou proteção pausada' }
            foreach ($nomeCategoria in $categorias.Keys) {
                $estado = -1
                $resultado = [DiagnosticoPc.SegurancaWindows]::WscGetSecurityProviderHealth($categorias[$nomeCategoria], [ref]$estado)
                $alertaCentral = $resultado -eq 0 -and $estado -in 2, 3
                $descricao = if ($resultado -eq 0 -and $estados.ContainsKey($estado)) { $estados[$estado] } else { 'Status indisponível' }
                [pscustomobject]@{ Item=$nomeCategoria; Estado=$descricao; AlertaCentral=$alertaCentral }
            }
        } catch {
            [pscustomobject]@{ Item='Central de Segurança do Windows'; Estado='Status agregado de antivírus e firewall indisponível' }
        }
        try {
            $mp = Get-MpComputerStatus -ErrorAction Stop
            if ($mp) {
                $ativo = if ($mp.AntivirusEnabled) { 'Ativado' } else { 'Desativado' }
                $tempoReal = if ($mp.RealTimeProtectionEnabled) { 'Ativada' } else { 'Desativada' }
                [pscustomobject]@{
                    Item='Microsoft Defender'; Estado="$ativo · Tempo real: $tempoReal · Modo: $($mp.AMRunningMode)"
                    ProtecaoDesativada=($mp.AMRunningMode -eq 'Normal' -and $mp.RealTimeProtectionEnabled -eq $false)
                }
            }
        } catch { [pscustomobject]@{ Item='Microsoft Defender'; Estado='Status indisponível' } }
        try {
            $ativos = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | ForEach-Object NetworkCategory)
            foreach ($perfil in (Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop)) {
                $nome = @{ Domain='Domínio'; Private='Privado'; Public='Público' }[[string]$perfil.Name]
                $categoria = if ($perfil.Name -eq 'Domain') { 'DomainAuthenticated' } else { $perfil.Name }
                $emUso = [string]$categoria -in $ativos
                $status = switch ([string]$perfil.Enabled) { 'True' {'Ativado'} 'False' {'Desativado'} default {'Indisponível'} }
                $descricao = if ($emUso) { "$status · Perfil em uso" } else { $status }
                [pscustomobject]@{ Item="Firewall do Windows: $nome"; Estado=$descricao; PerfilDesativado=($emUso -and $status -eq 'Desativado') }
            }
        } catch { [pscustomobject]@{ Item='Firewall do Windows'; Estado='Status indisponível' } }
    )
    $protecao
}

function Get-AnaliseEvento {
    param([string]$Origem, [object[]]$Amostras)

    # Analisa algumas descrições recentes. Mensagens brutas podem conter nomes, caminhos ou credenciais.
    $sinais = foreach ($evento in $Amostras) {
        try { $descricao = [string]$evento.Message } catch { $descricao = '' }
        if ([string]::IsNullOrWhiteSpace($descricao)) { continue }
        switch -Regex ($descricao) {
            'description for event id .* cannot be found|descri[cç][aã]o.*n[aã]o (foi|p[oô]de ser) encontrad|message resource is present|recurso de mensagem' { 'Descrição do provedor indisponível'; break }
            'access (is )?denied|acesso negado|permiss[aã]o negada|0x80070005' { 'Falha de acesso ou permissão'; break }
            'timed? out|timeout|tempo limite|tempo de espera' { 'Tempo limite de resposta'; break }
            'spooler|spoolsv|fila de impress[aã]o|print queue' { 'Fila ou serviço de impressão citado na descrição'; break }
            'not enough (memory|storage)|insufficient (memory|resources)|mem[oó]ria insuficiente|recursos insuficientes|0x8007000e' { 'Recursos insuficientes citados na descrição'; break }
            'file not found|cannot find the file|arquivo.*n[aã]o .*encontrad|0x80070002' { 'Arquivo ausente ou inacessível citado na descrição'; break }
            default { 'Descrição disponível sem causa reconhecida' }
        }
    }
    $sinais = @($sinais | Select-Object -Unique)
    $leitura = if ($sinais.Count) { $sinais -join ' · ' } else { 'Descrição indisponível nas amostras' }
    $hipotese = if ('Falha de acesso ou permissão' -in $sinais) { 'Possível falha de permissões em um recurso do aplicativo.' }
        elseif ('Tempo limite de resposta' -in $sinais) { 'Possível atraso na resposta de um serviço ou dispositivo.' }
        elseif ('Fila ou serviço de impressão citado na descrição' -in $sinais) { 'Possível falha na comunicação com a fila ou o serviço de impressão.' }
        elseif ('Recursos insuficientes citados na descrição' -in $sinais) { 'Possível limitação dos recursos pedidos pelo aplicativo.' }
        elseif ('Arquivo ausente ou inacessível citado na descrição' -in $sinais) { 'Possível dependência ausente ou inacessível.' }
    if ($Origem -match '^Brother\b') {
        $causaBrother = 'Possível falha recorrente em um componente do software Brother.'
        if ($hipotese) { $causaBrother = "Componente Brother. $hipotese" }
        return [pscustomobject]@{
            Leitura=$leitura; Causa=$causaBrother
            Impacto='Pode dificultar a leitura do log e afetar funções da impressora ou do scanner associadas ao componente.'
            Acao='Confira os horários no Visualizador de Eventos e a versão do software Brother. Teste impressão e digitalização.'
        }
    }
    if (!$hipotese) { $hipotese = 'Causa inconclusiva pelas descrições amostradas.' }
    [pscustomobject]@{
        Leitura=$leitura; Causa=$hipotese; Impacto='O impacto depende da função afetada e da coincidência com o sintoma.'
        Acao='Abra os eventos da origem no Visualizador de Eventos e compare os horários com a falha relatada.'
    }
}

if ($EscolherModo -and !$PSBoundParameters.ContainsKey('Modo')) {
    Write-Host 'Escolha sua opção' -ForegroundColor Green
    Write-Host '  [1] Diagnóstico rápido'
    Write-Host '  [2] Investigar lentidão'
    Write-Host '  [3] Diagnóstico rápido e verificação de integridade do Windows (administrador)'

    while ($true) {
        Write-Host 'Opção (Enter para 1): ' -ForegroundColor Green -NoNewline
        $opcao = ([string](Read-Host)).Trim()
        if ($opcao -in '', '1', '2', '3') { break }
        Write-Host 'Opção inválida. Digite 1, 2 ou 3.' -ForegroundColor Yellow
    }
    if ($opcao -eq '2') { $Modo = 'Lentidao' }
    if ($opcao -eq '3') { $VerificarIntegridade = $true }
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
if ($windows.LastBootUpTime -and ((Get-Date) - $windows.LastBootUpTime).TotalDays -ge 14) {
    $diasLigado = Format-Medida ((Get-Date) - $windows.LastBootUpTime).TotalDays ' dias' 1
    $alertas.Add((New-Alerta 'Tempo ligado' ("Última inicialização há $diasLigado, segundo o Windows.") 'Confira se há manutenção ou atualizações pendentes e combine uma reinicialização se necessário.'))
}
if (!$pc -or !$windows -or !$cpus.Count -or !$modulosMemoria.Count -or !$placasVideo.Count -or !$bios) {
    $limitacoes.Add('O Windows não retornou todos os dados do inventário.')
}

$volumes = @(Get-DadoCim Win32_LogicalDisk -Filtro 'DriveType = 3' | Sort-Object DeviceID)
$linhasVolumes = foreach ($volume in $volumes) {
    $livre = $null
    if ($volume.Size -gt 0 -and $null -ne $volume.FreeSpace) {
        $livre = 100 * ($volume.FreeSpace / $volume.Size)
        if ($livre -lt 10) {
            $alertas.Add((New-Alerta 'Espaço em disco' ('{0} tem {1} de espaço livre (limiar de 10%).' -f $volume.DeviceID, (Format-Medida $livre '%' 1)) 'Confira as pastas com maior ocupação e revise os arquivos antes de liberar espaço.' (Get-VolumeLivreGravidade $livre)))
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
            $gravidadeDisco = if ($estado -eq 'Unhealthy') { 'Crítico' } else { 'Alta' }
            $alertas.Add((New-Alerta 'Saúde do disco' ("O Windows classificou $nomeDisco como $($estadoDisco[$estado]).") 'Verifique o backup e investigue o estado da unidade.' $gravidadeDisco))
        } elseif ($errosLeitura -gt 0 -or $errosGravacao -gt 0) {
            $leituras = Format-Medida $errosLeitura
            $gravacoes = Format-Medida $errosGravacao
            if (!$leituras) { $leituras = 'indisponível' }
            if (!$gravacoes) { $gravacoes = 'indisponível' }
            $alertas.Add((New-Alerta 'Erros de disco' ("$nomeDisco informou erros irrecuperáveis. Leitura: $leituras. Gravação: $gravacoes.") 'Verifique o backup e os contadores da unidade.' 'Alta'))
        } elseif ($desgaste -eq 100) {
            $alertas.Add((New-Alerta 'Desgaste do disco' ("$nomeDisco informou 100% de desgaste.") 'Verifique o backup e o estado da unidade.' 'Crítico'))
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
$linhasSmart = @(
    $discosWindows = @(Get-DadoCim Win32_DiskDrive)
    foreach ($smart in (Get-DadoCim MSStorageDriver_FailurePredictStatus -Namespace 'root\wmi' -Filtro 'Active = TRUE')) {
        if ($null -eq $smart.PredictFailure) { continue }
        $modelo = 'Unidade sem correspondência'
        $instancia = [string]$smart.InstanceName
        foreach ($unidade in $discosWindows) {
            if ($unidade.PNPDeviceID -and ($instancia -eq $unidade.PNPDeviceID -or
                $instancia.StartsWith(($unidade.PNPDeviceID + '_'), [StringComparison]::OrdinalIgnoreCase))) { $modelo = $unidade.Model; break }
        }
        if ($smart.PredictFailure) { $alertas.Add((New-Alerta 'SMART' ("O indicador preditivo do Windows sinalizou risco de falha em $modelo.") 'Verifique o backup e confirme o estado da unidade.' 'Crítico')) }
        [pscustomobject]@{ Unidade=$modelo; Estado=$(if ($smart.PredictFailure) { 'Falha prevista' } else { 'Sem falha prevista pelo indicador' }) }
    }
)
if (!$linhasSmart.Count -or ($linhasDiscos | Where-Object Motivo)) {
    $alertas.Add((New-Alerta 'Integridade do disco' 'O Windows não disponibilizou toda a telemetria de confiabilidade ou o indicador SMART preditivo.' 'Consulte o detalhamento dos discos e, se necessário, teste com a ferramenta do fabricante.' 'Inconclusivo'))
}
$linhasTrim = @(
    try {
        $saidaTrim = & "$env:SystemRoot\System32\fsutil.exe" behavior query DisableDeleteNotify 2>&1
        if ($LASTEXITCODE -eq 0) {
            foreach ($linha in $saidaTrim) {
                if ($linha -match '^\s*(NTFS|ReFS)\s+DisableDeleteNotify\s*=\s*([01])(?:\s|$)') {
                    [pscustomobject]@{ Sistema=$Matches[1]; Estado=$(if ($Matches[2] -eq '0') { 'Envio de notificações TRIM habilitado' } else { 'Envio de notificações TRIM desabilitado' }) }
                }
            }
        }
    } catch { Write-Verbose 'Política de TRIM indisponível.' }
)
$linhasPastas = @(Get-PastasArmazenamento -Raiz ($env:SystemDrive + '\') | Sort-Object Bytes -Descending | Select-Object -First 6)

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
                } elseif ($null -ne $percentual) {
                    $alertas.Add((New-Alerta 'Saúde da bateria' ('A capacidade máxima atual é {0} da original.' -f (Format-Medida $percentual '%' 1)) 'Nenhuma ação indicada por esta medição.' 'Normal'))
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
if ($baterias.Count -and !($linhasBateria | Where-Object CapacidadeRestante)) {
    $alertas.Add((New-Alerta 'Saúde da bateria' $motivoBateria 'Consulte o relatório de bateria com uma conta autorizada.' 'Inconclusivo'))
}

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
        $gravidade = if ($regra.Campo -eq 'Memoria' -and $resumo.ValorMedio -ge 95) { 'Crítico' } else { 'Alta' }
        $alertas.Add((New-Alerta $regra.Nome $evidencia $acaoRapida $gravidade))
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
$processosLeituraFinal = @(Get-DadoCim Win32_PerfFormattedData_PerfProc_Process -Filtro 'IDProcess > 0' |
    Where-Object { $_.IDProcess -ne $PID })
$linhasTopRam = foreach ($processo in ($processosLeituraFinal | Where-Object WorkingSetPrivate -gt 0 |
    Sort-Object WorkingSetPrivate -Descending | Select-Object -First 10)) {
    [pscustomobject]@{
        Nome = $processo.Name
        Pid = $processo.IDProcess
        Ram = Format-Medida ($processo.WorkingSetPrivate / 1MB) ' MiB' 1
    }
}

$compromisso = Get-DadoCim Win32_PerfFormattedData_PerfOS_Memory | Select-Object -First 1
$linhasMemoriaVirtual = @()
if ($compromisso.CommitLimit -gt 0 -and $null -ne $compromisso.CommittedBytes) {
    $usoVirtual = 100 * $compromisso.CommittedBytes / $compromisso.CommitLimit
    $linhasMemoriaVirtual += [pscustomobject]@{
        Item = 'Memória virtual comprometida'
        Uso = Format-Medida ($compromisso.CommittedBytes / 1GB) ' GiB' 2
        Limite = Format-Medida ($compromisso.CommitLimit / 1GB) ' GiB' 2
        Percentual = Format-Medida $usoVirtual '%' 1
    }
    if ($usoVirtual -ge 90) {
        $alertas.Add((New-Alerta 'Memória virtual' ('O sistema comprometeu {0} do limite de memória virtual.' -f (Format-Medida $usoVirtual '%' 1)) 'Confira os processos e a disponibilidade do arquivo de paginação.' 'Alta'))
    }
}
$paginacao = @(Get-DadoCim Win32_PageFileUsage | Where-Object { $null -ne $_.CurrentUsage -and $null -ne $_.AllocatedBaseSize })
if ($paginacao.Count) {
    $paginacaoUso = ($paginacao | Measure-Object CurrentUsage -Sum).Sum
    $paginacaoTotal = ($paginacao | Measure-Object AllocatedBaseSize -Sum).Sum
    $linhasMemoriaVirtual += [pscustomobject]@{
        Item = 'Arquivos de paginação'
        Uso = Format-Medida $paginacaoUso ' MiB'
        Limite = Format-Medida $paginacaoTotal ' MiB'
        Percentual = $(if ($paginacaoTotal -gt 0) { Format-Medida (100 * $paginacaoUso / $paginacaoTotal) '%' 1 })
    }
}
if ($modoDetalhado) {
    $episodios = @(Get-EpisodiosDesempenho $amostras $regrasAtivas | Sort-Object Inicio)
    foreach ($grupo in ($episodios | Group-Object { $_.Regra.Campo })) {
        $destaque = $grupo.Group | Sort-Object @{Expression={ $_.Criticas -ge 2 };Descending=$true}, @{Expression='Duracao';Descending=$true}, @{Expression='Pico';Descending=$true} | Select-Object -First 1
        $regra = $destaque.Regra
        $periodo = Format-PeriodoDesempenho $destaque.Inicio $destaque.Fim
        $evidencia = 'Pico de {0} em {1}, por uma janela observada de {2} e {3} leitura(s) acima do limiar de {4}.' -f
            (Format-Medida $destaque.Pico $regra.Unidade 1), $periodo, (Format-Medida $destaque.Duracao ' s' 1),
            $destaque.Quantidade, (Format-Medida $regra.Limiar $regra.Unidade)
        if ($destaque.Disco) { $evidencia += " Unidade: $($destaque.Disco)." }
        if ($destaque.Processo) { $evidencia += ' Processo observado: ' + (Format-ProcessoMedido $destaque.Processo $destaque.ValorProcesso $regra.MetricaProcesso) + '.' }
        $gravidade = if ($regra.Campo -eq 'Memoria' -and $destaque.Criticas -ge 2) { 'Crítico' } else { 'Alta' }
        $alertas.Add((New-Alerta $regra.Nome $evidencia $regra.Acao $gravidade))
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
    $processos = @($processosLeituraFinal | Sort-Object PercentProcessorTime, WorkingSetPrivate -Descending | Select-Object -First 5)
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
    $alertas.Add((New-Alerta 'Sensores térmicos' $motivoTemperatura 'Confira a ferramenta de sensores e suas permissões, se necessário.' 'Inconclusivo'))
}
$linhasTemperaturaGpu = @($linhasTemperaturas | Where-Object { $_.Componente -match 'gpu' -or $_.Nome -match '\bGPU\b' })
$leiturasGpu = foreach ($motor in (Get-DadoCim Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine)) {
    $tipo = [regex]::Match([string]$motor.Name, 'engtype_(.+)$').Groups[1].Value
    if ($tipo -and $null -ne $motor.UtilizationPercentage) {
        [pscustomobject]@{ Motor=$tipo; Uso=[double]$motor.UtilizationPercentage }
    }
}
$linhasUsoGpu = foreach ($grupo in ($leiturasGpu | Group-Object Motor | Sort-Object Name)) {
    $usoMotor = ($grupo.Group | Measure-Object Uso -Maximum).Maximum
    [pscustomobject]@{ Motor=$grupo.Name; Utilizacao=Format-Medida $usoMotor '%' 1 }
}

$linhasInicializacao = foreach ($programa in (Get-DadoCim Win32_StartupCommand | Sort-Object Name)) {
    $local = [string]$programa.Location
    $origem = if ($local -match '(?i)RunOnce$') { 'Registro RunOnce' }
        elseif ($local -match '(?i)Run$') { 'Registro Run' }
        elseif ($local -match '(?i)startup|inicializa[cç]') { 'Pasta de inicialização' }
        else { 'Origem informada pelo Windows' }
    $escopo = if ($local -match 'HKLM|Common') { 'Todos os usuários' } elseif ($programa.User) { 'Perfil de usuário' }
    [pscustomobject]@{ Programa=$programa.Name; Origem=$origem; Escopo=$escopo }
}
$linhasProtecao = @(Get-ProtecaoWindows)
foreach ($itemProtecao in ($linhasProtecao | Where-Object AlertaCentral)) {
    $alertas.Add((New-Alerta $itemProtecao.Item $itemProtecao.Estado 'Confira o produto responsável e a política de proteção com o administrador.' 'Alta'))
}
foreach ($perfil in ($linhasProtecao | Where-Object PerfilDesativado)) {
    $alertas.Add((New-Alerta 'Firewall do Windows' ("$($perfil.Item) está desativado para uma conexão em uso.") 'Confira a política de proteção e a presença de firewall de terceiros com o responsável.' 'Alta'))
}
if ($linhasProtecao | Where-Object ProtecaoDesativada) {
    $alertas.Add((New-Alerta 'Antivírus' 'O Microsoft Defender indicou que a proteção em tempo real está desativada no modo normal.' 'Confira a política de proteção com o responsável.' 'Alta'))
}
$integridade = Get-IntegridadeWindows ([bool]$VerificarIntegridade)
if ($VerificarIntegridade) {
    $acaoIntegridade = if ($integridade.Gravidade -eq 'Alta') { 'Confira a reparação planejada dos arquivos do Windows com um administrador.' }
        elseif ($integridade.Gravidade -eq 'Inconclusivo') { 'Revise as permissões e o resultado do SFC com um administrador.' }
        else { 'Nenhuma ação indicada por esta verificação.' }
    $alertas.Add((New-Alerta 'Integridade do Windows' $integridade.Mensagem $acaoIntegridade $integridade.Gravidade))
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
$linhasTesteRede = @(Get-TesteRede)
if ($linhasTesteRede | Where-Object FalhaDns) {
    $alertas.Add((New-Alerta 'Resolução DNS' 'O Windows não retornou um endereço IPv4 no teste DNS para www.microsoft.com.' 'Confira os servidores DNS e as regras da rede antes de repetir o teste.'))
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
        $alertas.Add((New-Alerta 'Memória RAM' $evidenciaMemoria 'Confira se o teste corresponde aos módulos instalados e investigue a RAM.' 'Alta'))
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
$dias = [ordered]@{}
for ($i = 0; $i -lt $DiasEventos; $i++) {
    $dias[$inicioEventos.AddDays($i)] = [pscustomobject]@{ Total = 0; Atualizacoes = 0 }
}

$totalEventos = 0
$falhasDisco = 0
$desligamentos = 0
$telasAzuis = 0
$atualizacoes = 0
$gruposEventos = @{}
foreach ($log in $nomesLogs.Keys) {
    try {
        Get-WinEvent -FilterHashtable @{ LogName = $log; Level = 1, 2; StartTime = $inicioEventos; EndTime = $agora } -ErrorAction Stop | ForEach-Object {
            $evento = $_
            $reter = $false
            if ($evento.TimeCreated -and $evento.TimeCreated -ge $inicioEventos -and $evento.TimeCreated -le $agora) {
                $totalEventos++
                $dia = $dias[$evento.TimeCreated.Date]
                $dia.Total++
                if ($evento.ProviderName -eq 'disk' -and $evento.Id -in 7, 51, 153, 157) { $falhasDisco++ }
                $tipo = Get-TipoEvento $evento
                if ($tipo -eq 'Reinicialização inesperada') { $desligamentos++ }
                if ($tipo -eq 'Tela azul registrada') { $telasAzuis++ }
                if ($evento.ProviderName -eq 'Microsoft-Windows-WindowsUpdateClient') {
                    $dia.Atualizacoes++
                    $atualizacoes++
                }
                $chaveGrupo = '{0}|{1}|{2}' -f $log, $evento.ProviderName, $evento.Id
                if (!$gruposEventos.ContainsKey($chaveGrupo)) {
                    $gruposEventos[$chaveGrupo] = [pscustomobject]@{
                        Origem=$evento.ProviderName; Id=$evento.Id; Log=$nomesLogs[$log]; Quantidade=0
                        Amostras=[System.Collections.Generic.List[object]]::new()
                    }
                }
                $grupo = $gruposEventos[$chaveGrupo]
                $grupo.Quantidade++
                if ($grupo.Amostras.Count -lt 3) {
                    $grupo.Amostras.Add($evento)
                    $reter = $true
                }
            }
            if (!$reter -and $evento -is [System.IDisposable]) { $evento.Dispose() }
        }
        $logsLidos.Add($nomesLogs[$log])
    } catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { $logsLidos.Add($nomesLogs[$log]) }
        else {
            $limitacoes.Add("A consulta ao log $($nomesLogs[$log]) do Windows foi interrompida ou está indisponível.")
            Write-Verbose $_.Exception.Message
        }
    }
}
if ($falhasDisco) { $alertas.Add((New-Alerta 'Eventos de disco' ("O log do Windows registrou $falhasDisco evento(s) de erro de disco na janela de $DiasEventos dia(s).") 'Verifique o backup e o histórico da unidade.' 'Alta')) }
if ($desligamentos) { $alertas.Add((New-Alerta 'Reinicializações inesperadas' ("Foram registrados $desligamentos evento(s) Kernel-Power 41 na janela analisada.") 'Consulte os horários no Visualizador de Eventos e confira relatos de perda de energia ou travamento.' 'Alta')) }
if ($telasAzuis) { $alertas.Add((New-Alerta 'Telas azuis' ("Foram registrados $telasAzuis evento(s) de reinicialização após erro de parada na janela analisada.") 'Confira o histórico de falhas e investigue os erros de parada.' 'Alta')) }

$linhasFalhasWindows = @()
$historicoFalhasVazio = 'Nenhum registro correspondente no período consultado.'
try {
    $inicioUtc = $inicioEventos.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $fimUtc = $agora.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $filtroFalhas = @"
*[System[
    ((Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=41)
    or ((Provider[@Name='Microsoft-Windows-WER-SystemErrorReporting'] or Provider[@Name='BugCheck']) and EventID=1001)
    or (Provider[@Name='EventLog'] and EventID=6008))
    and TimeCreated[@SystemTime>='$inicioUtc' and @SystemTime<='$fimUtc']
]]
"@
    $linhasFalhasWindows = @(
        foreach ($evento in (Get-WinEvent -LogName System -FilterXPath $filtroFalhas -MaxEvents 12 -ErrorAction Stop)) {
            try {
                $tipo = Get-TipoEvento $evento
                if (!$tipo) { continue }
                $codigo = $null
                if ($tipo -eq 'Tela azul registrada') {
                    try { $codigo = [regex]::Match([string]$evento.Message, '\b0x[0-9a-fA-F]{8}\b').Value }
                    catch { Write-Verbose 'A descrição do erro de parada não está disponível.' }
                }
                [pscustomobject]@{ Quando=$evento.TimeCreated.ToString('dd/MM/yyyy HH:mm'); Tipo=$tipo; Id=$evento.Id; Codigo=$codigo }
            } finally { if ($evento -is [System.IDisposable]) { $evento.Dispose() } }
        }
    )
} catch {
    if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') {
        $historicoFalhasVazio = 'O histórico de falhas não pôde ser consultado.'
    }
}
$linhasEventos = @()
try {
    $linhasEventos = @(
        $origensNoResumo = 0
        foreach ($grupo in ($gruposEventos.Values | Sort-Object Quantidade -Descending | Select-Object -First 8)) {
            $analise = Get-AnaliseEvento -Origem $grupo.Origem -Amostras ($grupo.Amostras.ToArray())
            $quantidade = Format-Medida $grupo.Quantidade
            $gravidadeEvento = if ($grupo.Quantidade -ge 100) { 'Alta' } elseif ($grupo.Quantidade -ge 25) { 'Atenção' } else { 'Inconclusivo' }
            if ($grupo.Quantidade -ge 25 -and $origensNoResumo -lt 3 -and
                $grupo.Origem -notin 'disk','Microsoft-Windows-Kernel-Power','Microsoft-Windows-WER-SystemErrorReporting','BugCheck') {
                $alertas.Add((New-Alerta ("Eventos: $($grupo.Origem)") ("$quantidade registros do evento $($grupo.Id). $($analise.Causa)") $analise.Acao $gravidadeEvento $grupo.Quantidade))
                $origensNoResumo++
            }
            [pscustomobject]@{
                Origem="$($grupo.Origem) · $($grupo.Log) · ID $($grupo.Id)"
                Registros=$quantidade; Gravidade=$gravidadeEvento; Leitura=$analise.Leitura
                Causa=$analise.Causa; Impacto=$analise.Impacto; Acao=$analise.Acao
            }
        }
    )
} finally {
    foreach ($grupo in $gruposEventos.Values) {
        foreach ($amostra in $grupo.Amostras) { if ($amostra -is [System.IDisposable]) { $amostra.Dispose() } }
    }
}

$resumoEventos = '<p class="nota">Os logs Sistema e Aplicativo estão indisponíveis.</p>'
$grafico = ''
if ($logsLidos.Count) {
    $maximo = [math]::Max(1, ($dias.Values | Measure-Object -Property Total -Maximum).Maximum)
    $barras = foreach ($data in $dias.Keys) {
        $dia = $dias[$data]
        $largura = [int](100 * $dia.Total / $maximo)
        $larguraUpdate = 0
        if ($dia.Total) { $larguraUpdate = [int](100 * $dia.Atualizacoes / $dia.Total) }
        $rotulo = '{0} · {1} de atualização · {2} de outras origens' -f $data.ToString('dd/MM'), $dia.Atualizacoes, ($dia.Total - $dia.Atualizacoes)
        '<li title="{0}"><span>{1}</span><span class="trilho" aria-hidden="true"><span class="barra" style="width:{2}%"><span class="barra-atualizacao" style="width:{3}%"></span></span></span><strong aria-label="{0}">{4}</strong></li>' -f (ConvertTo-TextoHtml $rotulo), $data.ToString('dd/MM'), $largura, $larguraUpdate, (Format-Medida $dia.Total)
    }
    $resumoEventos = @"
<p class="nota">$($inicioEventos.ToString('dd/MM/yyyy')) a $($agora.ToString('dd/MM/yyyy')) · Logs consultados: $($logsLidos -join ' e ').</p>
<p class="nota">$(Format-Medida $totalEventos) eventos de erro ou críticos · $(Format-Medida $atualizacoes) do Windows Update</p>
"@
    $grafico = @"
<ul class="grafico" aria-label="Eventos de erro ou críticos por dia">$($barras -join "`n")</ul>
<p class="legenda nota"><span class="legenda-atualizacao">Windows Update</span><span class="legenda-outros">Outras origens</span></p>
"@
}

$ordemGravidade = @{ 'Crítico'=0; Alta=1; 'Atenção'=2; Inconclusivo=3; Normal=4 }
$achados = @($alertas.ToArray() | Sort-Object @{Expression={ $ordemGravidade[$_.Gravidade] }}, @{Expression='Ocorrencias';Descending=$true})
$prioridades = @($achados | Where-Object { $_.Gravidade -in 'Crítico','Alta','Atenção' })
$estadoResumo = 'Sem alertas nos dados coletados'
$classeResumo = 'normal'
$avisosHtml = '<p>Nenhum indicador avaliado atingiu os critérios de alerta.</p>'
if ($prioridades.Count) {
    $estadoResumo = 'Maior gravidade identificada: ' + $prioridades[0].Gravidade
    $classeResumo = if ($prioridades[0].Gravidade -eq 'Crítico') { 'critico' } else { 'atencao' }
} elseif ($limitacoes.Count -or ($achados | Where-Object Gravidade -eq 'Inconclusivo')) {
    $estadoResumo = 'Avaliação parcial'
    $classeResumo = 'parcial'
}
if ($achados.Count) {
    $avisosHtml = New-TabelaHtml -Colunas ([ordered]@{Area='Área';Gravidade='Gravidade';Evidencia='Evidência';Acao='Próximo passo'}) -Linhas $achados -Larguras 16,13,37,34
}

$conclusao = 'Os indicadores avaliados ficaram dentro dos critérios do laudo.'
$acaoConclusao = 'Repita a coleta se houver lentidão recorrente ou mudança no comportamento do PC.'
if ($prioridades.Count) {
    $primeiros = @($prioridades | Select-Object -First 3)
    $conclusao = 'A avaliação identificou os seguintes pontos prioritários. ' +
        (($primeiros | ForEach-Object Evidencia) -join ' ')
    $acaoConclusao = (($primeiros | ForEach-Object Acao | Select-Object -Unique) -join ' ') +
        ' Repita o diagnóstico após as intervenções para comparar os indicadores.'
}
if ($limitacoes.Count -or ($achados | Where-Object Gravidade -eq 'Inconclusivo')) {
    $conclusao += ' As verificações com leitura indisponível aparecem como inconclusivas no laudo.'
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
.resumo.critico { border-color: #94302e; background: #fff1ef; }
.resumo.parcial { border-color: #536771; background: #eff3f5; }
.limites { margin-top: 8px; font-size: 13px; }
.resumo .tabela { background: white; }
.tabela { overflow-x: auto; }
table { width: 100%; border-collapse: collapse; text-align: left; font-size: 14px; }
.tabela-com-largura table { table-layout: fixed; }
th, td { padding: 6px 8px; border-bottom: 1px solid var(--line); vertical-align: top; overflow-wrap: break-word; }
th { color: var(--muted); background: #f3f6f7; }
.gravidade { font-weight: 650; }
.gravidade.critica { color: #922522; background: #fde9e7; }
.gravidade.alta { color: #834019; background: #fff0e3; }
.gravidade.atencao { color: #77540f; background: #fff6df; }
.gravidade.normal { color: #1c674e; background: #e9f5ee; }
.gravidade.inconclusiva { color: #485961; background: #eff3f5; }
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
  @page {
    size: A4;
    margin: 13mm;
    @bottom-right {
      content: "Página " counter(page) " de " counter(pages);
      font: 8pt 'Segoe UI', sans-serif;
      color: #465965;
      vertical-align: middle;
    }
  }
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
  .abertura-eventos, .conclusao { break-inside: avoid; }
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
    <h3>Processos com maior uso de RAM</h3>
    <p class="nota">Até 10 processos. Leitura final da memória física privada de cada processo.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Processo';Pid='PID';Ram='RAM privada'}) -Linhas $linhasTopRam)
    <h3>Memória virtual e paginação</h3>
    $(New-TabelaHtml -Colunas ([ordered]@{Item='Indicador';Uso='Uso';Limite='Limite ou alocação';Percentual='% usado'}) -Linhas $linhasMemoriaVirtual)
</section>
<section>
    <h2>Saúde dos discos e espaço livre</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Modelo='Disco físico';Interface='Interface';Capacidade='Capac.';Estado='Saúde (Windows)';Temperatura='Temp.';Desgaste='Desgaste';Horas='Tempo ligado';Leitura='Leitura';Gravacao='Gravação'}) -Linhas $linhasDiscos -Larguras 17,11,9,13,10,10,10,10,10 -Vazio $motivoDiscos)
    <p class="nota">A coluna de saúde reproduz o estado informado pelo Windows. Uma verificação completa depende da disponibilidade da telemetria, dos dados SMART e dos testes da unidade. Os contadores de leitura e gravação exibem erros dados como irrecuperáveis pela unidade.</p>
    $notasDiscosHtml
    <h3>Espaço por unidade</h3>
    $(New-TabelaHtml -Colunas ([ordered]@{Unidade='Unidade';Total='Total';Livre='Livre';Percentual='% livre'}) -Linhas $linhasVolumes)
    <h3>Maiores pastas verificadas no disco do sistema</h3>
    <p class="nota">Soma dos tamanhos lógicos observados nas até seis pastas listadas. A amostragem é limitada por tempo e quantidade de itens e considera arquivos acessíveis, exceto atalhos de sistema.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Pasta='Pasta na raiz';Tamanho='Tamanho observado';Cobertura='Cobertura'}) -Linhas $linhasPastas)
    <h3>TRIM e indicador SMART</h3>
    $(New-TabelaHtml -Colunas ([ordered]@{Sistema='Sistema de arquivos';Estado='Política de TRIM do Windows'}) -Linhas $linhasTrim -Vazio 'A política de TRIM está indisponível.')
    <p class="nota">A política de TRIM é do Windows. A leitura SMART abaixo depende dos dados expostos pelo driver.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Unidade='Disco';Estado='Indicador preditivo SMART'}) -Linhas $linhasSmart -Vazio 'Indicador preditivo SMART indisponível nas interfaces consultadas.')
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
    <h2>Utilização e temperatura da GPU</h2>
    <p class="nota">Maior utilização observada por tipo de motor gráfico na leitura final. Leituras de motores distintos podem ocorrer ao mesmo tempo.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Motor='Tipo de motor';Utilizacao='Maior utilização observada'}) -Linhas $linhasUsoGpu -Vazio 'Os contadores de utilização da GPU estão indisponíveis.')
    $(New-TabelaHtml -Colunas ([ordered]@{Componente='GPU';Nome='Sensor';Temperatura='Temperatura'}) -Linhas $linhasTemperaturaGpu -Vazio 'O LibreHardwareMonitor não retornou temperatura de GPU.')
</section>
<section>
    <h2>Inicialização automática</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Programa='Programa';Origem='Origem';Escopo='Escopo'}) -Linhas $linhasInicializacao -Vazio 'O Windows não retornou entradas de inicialização nos locais consultados.')
</section>
<section>
    <h2>Proteção e integridade do Windows</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Item='Item';Estado='Estado'}) -Linhas $linhasProtecao)
    <h3>Verificação dos arquivos protegidos do Windows</h3>
    <p class="nota">$(ConvertTo-TextoHtml $integridade.Mensagem)</p>
</section>
<section>
    <h2>Drivers e dispositivos com problemas</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Dispositivo';Classe='Classe';Codigo='Código';Descricao='Situação';Versao='Versão do driver'}) -Linhas $linhasDrivers -Vazio $driversVazio)
</section>
<section>
    <h2>Rede</h2>
    $(New-TabelaHtml -Colunas ([ordered]@{Nome='Adaptador';Tipo='Tipo';Estado='Estado';Velocidade='Velocidade do link';IPv4='IPv4';IPv6='IPv6';Gateway='Gateway';Dns='DNS'}) -Linhas $linhasRede -Larguras 23,9,13,12,12,12,10,9 -Vazio $redeVazia)
    <p class="nota">Conectividade e configuração informadas pelo Windows. Gateway e DNS indicam se há configuração na interface.</p>
    <h3>Latência, perda de pacotes e DNS</h3>
    $(New-TabelaHtml -Colunas ([ordered]@{Teste='Teste';Resultado='Resultado';Nota='Observação'}) -Linhas $linhasTesteRede)
</section>
<section>
    <h2>Atualizações do Windows</h2>
    <p class="nota">Até 12 operações recentes do histórico local. $(ConvertTo-TextoHtml $reinicioTexto)</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Data='Data';Nome='Atualização';Operacao='Operação';Resultado='Resultado';Codigo='Erro'}) -Linhas $linhasAtualizacoes -Larguras 16,42,12,16,14 -Vazio $atualizacoesVazio)
</section>
<section>
    <div class="abertura-eventos">
        <h2>Erros e eventos críticos do Windows</h2>
        $resumoEventos
        $grafico
    </div>
    <h3>Eventos agrupados por origem e ID</h3>
    <p class="nota">Até três descrições por grupo. A gravidade considera o volume de recorrência. As hipóteses dependem da coincidência com o sintoma.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Origem='Origem e ID';Registros='Registros';Gravidade='Gravidade';Leitura='Sinais nas descrições'}) -Linhas $linhasEventos -Larguras 35,12,15,38 -Vazio 'Nenhum grupo encontrado nos dados coletados.')
    <h3>Possível causa, impacto e recomendação</h3>
    $(New-TabelaHtml -Colunas ([ordered]@{Origem='Origem e ID';Causa='Possível causa';Impacto='Impacto';Acao='Recomendação'}) -Linhas $linhasEventos -Larguras 22,25,24,29)
    <h3>Histórico de telas azuis e desligamentos inesperados</h3>
    <p class="nota">Até 12 registros no período. Uma ocorrência pode gerar registros de origens diferentes.</p>
    $(New-TabelaHtml -Colunas ([ordered]@{Quando='Data e hora';Tipo='Registro';Id='ID';Codigo='Código de parada'}) -Linhas $linhasFalhasWindows -Vazio $historicoFalhasVazio)
</section>
<section class="conclusao">
    <h2>Conclusão técnica</h2>
    <p>$(ConvertTo-TextoHtml $conclusao)</p>
    <p class="nota">$(ConvertTo-TextoHtml $acaoConclusao)</p>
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
