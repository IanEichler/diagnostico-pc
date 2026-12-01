# Diagnóstico de PC

Script para Windows que coleta dados do computador e gera um laudo técnico em português. Compatível com Windows PowerShell 5.1.

## Executar no computador avaliado

Extraia o pacote, abra o PowerShell na pasta e execute:

```powershell
.\Diagnostico-PC.ps1
```

Digite o nome da pessoa, empresa ou setor responsável pelo PC quando aparecer **De quem é este computador?**. O nome aparece no cabeçalho do laudo. A coleta de desempenho leva aproximadamente 45 segundos. O laudo abre no navegador e o botão **Imprimir / salvar PDF** permite exportá-lo. O PowerShell também mostra o caminho do arquivo, salvo por padrão em `%LOCALAPPDATA%\DiagnosticoPC\Relatorios`.

Os dados ficam no computador durante todo o diagnóstico. Para incluir chamado e técnico ou ajustar a janela de coleta, use:

```powershell
.\Diagnostico-PC.ps1 -Chamado '1234' -Tecnico 'Ian' -DuracaoSegundos 60
```

`-Responsavel` permite passar o nome diretamente para execução sem prompt. `-PastaRelatorios` define outro destino e `-NaoAbrir` apenas salva o arquivo. A coleta consulta dados do Windows e não altera suas configurações.

## O que o laudo apresenta

- Inventário de hardware, memória, Windows, BIOS e última inicialização.
- Espaço livre, saúde, desgaste e temperatura dos discos, conforme os indicadores disponíveis.
- Capacidade, carga e ciclos da bateria quando o equipamento os informa.
- Amostras de uso de CPU, memória física e atividade dos discos. As medições refletem a janela de coleta. Para avaliar um episódio de lentidão, rode o script enquanto ele acontece.
- Temperaturas de sensores expostos via WMI pelo LibreHardwareMonitor, se ele já estiver em execução e disponibilizar esses dados. O script também consulta a temperatura de discos diretamente pelo Windows.
- Contagem de erros e eventos críticos do log Sistema no dia da coleta e nos seis dias anteriores.

O laudo indica as limitações encontradas. Alguns dados podem depender do hardware, dos drivers e das permissões da conta. Em ambientes que exigem assinatura, use uma cópia assinada por um editor autorizado pela organização.

## Baixar do GitHub por comando

O repositório é privado. Em uma estação com [GitHub CLI](https://cli.github.com/) e uma conta com acesso ao repositório, autentique-se uma vez com `gh auth login`. Em seguida, cole este bloco no PowerShell:

```powershell
& {
    $pasta = Join-Path $env:TEMP ('Diagnostico-PC-' + [guid]::NewGuid().ToString('N'))
    gh release download v1.0.0 --repo IanEichler/diagnostico-pc --pattern Diagnostico-PC-v1.0.0.zip --dir $pasta
    if ($LASTEXITCODE -ne 0) { throw 'Falha ao baixar o pacote do GitHub.' }
    Expand-Archive -LiteralPath (Join-Path $pasta 'Diagnostico-PC-v1.0.0.zip') -DestinationPath $pasta -ErrorAction Stop
    & (Join-Path $pasta 'Diagnostico-PC.ps1')
}
```

Em máquinas de clientes, você também pode baixar [o ZIP da versão](https://github.com/IanEichler/diagnostico-pc/releases/tag/v1.0.0) em uma estação autorizada e levar o pacote por pendrive ou outro meio. Para executar esse pacote no PC avaliado, basta o PowerShell.

Desenvolvido por Ian Eichler · [ianeichler.com](https://ianeichler.com/)
