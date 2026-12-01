#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('^v[0-9]+\.[0-9]+\.[0-9]+$')]
    [string]$Versao = 'v1.2.3',
    [string]$Arquivo
)

$ErrorActionPreference = 'Stop'
$repo = 'IanEichler/diagnostico-pc'
$nomePacote = "Diagnostico-PC-$Versao.zip"
$gh = Get-Command gh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (!$gh) { throw 'Gere o comando em uma estação com GitHub CLI instalado e acesso ao repositório.' }

$json = & $gh.Source api --hostname github.com "repos/$repo/releases/tags/$Versao"
if ($LASTEXITCODE -ne 0) { throw 'Confira sua autenticação no GitHub CLI e o acesso à versão solicitada.' }
$release = ($json -join [Environment]::NewLine) | ConvertFrom-Json
$pacote = $release.assets | Where-Object name -eq $nomePacote | Select-Object -First 1
if (!$pacote.id -or $pacote.digest -notmatch '^sha256:[0-9a-f]{64}$') {
    throw 'O GitHub não retornou o pacote ou o hash SHA-256 publicado.'
}
$hash = $pacote.digest.Substring(7)

$token = & $gh.Source auth token --hostname github.com
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) { throw 'Autentique-se no GitHub CLI com gh auth login.' }

Add-Type -AssemblyName System.Net.Http
$handler = [System.Net.Http.HttpClientHandler]::new()
$handler.AllowAutoRedirect = $false
$cliente = [System.Net.Http.HttpClient]::new($handler)
try {
    $cliente.Timeout = [timespan]::FromSeconds(30)
    $cliente.DefaultRequestHeaders.UserAgent.ParseAdd('Diagnostico-PC')
    $cliente.DefaultRequestHeaders.Accept.ParseAdd('application/octet-stream')
    $cliente.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token.Trim())
    $cache = [guid]::NewGuid().ToString('N')
    $api = "https://api.github.com/repos/$repo/releases/assets/$($pacote.id)?nonce=$cache"
    $resposta = $cliente.GetAsync($api, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    try {
        $url = $resposta.Headers.Location
        if ([int]$resposta.StatusCode -ne 302 -or !$url -or !$url.IsAbsoluteUri -or
            $url.Scheme -ne 'https' -or $url.Host -ne 'release-assets.githubusercontent.com') {
            throw 'O GitHub não forneceu um endereço temporário válido para o pacote.'
        }
    } finally { $resposta.Dispose() }
} finally {
    $cliente.Dispose()
    $token = $null
}

$validade = [regex]::Match($url.Query, '(?:[?&])se=([^&]+)').Groups[1].Value
$expires = [DateTimeOffset]::MinValue
if (![DateTimeOffset]::TryParse([Net.WebUtility]::UrlDecode($validade), [ref]$expires)) {
    throw 'O endereço temporário retornado pelo GitHub não tem validade identificável.'
}

# O link pode trazer um segundo prazo de validade no JWT da distribuição.
$jwt = [regex]::Match($url.Query, '(?:[?&])jwt=([^&]+)').Groups[1].Value
if ($jwt) {
    try {
        $partes = [Net.WebUtility]::UrlDecode($jwt).Split('.')
        if ($partes.Count -ne 3) { throw 'JWT inválido.' }
        $payload = $partes[1].Replace('-', '+').Replace('_', '/')
        $padded = $payload.PadRight([int]([math]::Ceiling($payload.Length / 4) * 4), '=')
        $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($padded))
        $claims = $json | ConvertFrom-Json
        if ($null -eq $claims.exp) { throw 'JWT sem data de vencimento.' }
        $jwtExpires = [DateTimeOffset]::FromUnixTimeSeconds([long]$claims.exp)
        if ($jwtExpires -lt $expires) { $expires = $jwtExpires }
    } catch { throw 'O endereço temporário tem um prazo de validade que não pôde ser lido.' }
}
if ($expires -le [DateTimeOffset]::UtcNow) {
    throw 'O endereço temporário retornado pelo GitHub já está vencido. Gere outro comando.'
}

$modelo = @'
& {
    $ErrorActionPreference = 'Stop';
    $p = Join-Path ([IO.Path]::GetTempPath()) ('Diagnostico-PC-' + [guid]::NewGuid().ToString('N'));
    $null = New-Item -ItemType Directory -Path $p;
    $zip = Join-Path $p 'diagnostico.zip';
    try {
        Write-Host 'Baixando o diagnóstico...';
        Invoke-WebRequest -UseBasicParsing -Uri '__URL__' -OutFile $zip -TimeoutSec 45;
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne '__HASH__') { throw 'A verificação de integridade do pacote falhou.' };
        Expand-Archive -LiteralPath $zip -DestinationPath $p;
        & (Join-Path $p 'Diagnostico-PC.ps1') -EscolherModo
    } finally {
        foreach ($nome in 'diagnostico.zip', 'Diagnostico-PC.ps1', 'Iniciar-Diagnostico.cmd', 'README.md') {
            $item = Join-Path $p $nome;
            if (Test-Path -LiteralPath $item -PathType Leaf) { Remove-Item -LiteralPath $item -ErrorAction SilentlyContinue }
        };
        try { [IO.Directory]::Delete($p, $false) } catch {}
    }
}
'@

# O comando de destino é apresentado em uma linha para colar no PowerShell.
$linha = (($modelo.Trim() -split '\r?\n') | ForEach-Object { $_.Trim() }) -join ' '
$linha = $linha.Replace('__URL__', $url.AbsoluteUri.Replace("'", "''")).Replace('__HASH__', $hash)

if ($Arquivo) {
    $caminho = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Arquivo)
    [IO.File]::WriteAllText($caminho, $linha + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    Write-Host "Comando salvo em $caminho"
} else {
    Set-Clipboard -Value $linha
    Write-Host 'Comando copiado. Cole no Windows PowerShell do PC avaliado.'
}
Write-Host ('Válido até {0} (horário desta estação).' -f $expires.ToLocalTime().ToString('dd/MM/yyyy HH:mm:ss'))
