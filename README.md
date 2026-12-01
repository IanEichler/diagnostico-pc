# Diagnóstico de PC

Script para Windows que coleta dados do computador e gera um laudo técnico em português. Compatível com Windows PowerShell 5.1.

## Testar pelo PowerShell

1. Abra o **Windows PowerShell** no computador que quer avaliar, com acesso à internet.
2. Cole o comando abaixo e pressione **Enter**. Ele baixa e executa a versão 1.3.0 do GitHub em um arquivo temporário, sem exigir login ou instalação.

```powershell
& { $p = Join-Path $env:TEMP ("Diagnostico-PC-$([guid]::NewGuid()).ps1"); try { Invoke-WebRequest -UseBasicParsing 'https://raw.githubusercontent.com/IanEichler/diagnostico-pc/v1.3.0/Diagnostico-PC.ps1' -OutFile $p -ErrorAction Stop; & $p -EscolherModo } finally { Remove-Item -LiteralPath $p -ErrorAction SilentlyContinue } }
```

3. Escolha **1** para o diagnóstico rápido ou **2** para investigar lentidão. Digite o nome do responsável pelo PC quando o script pedir.
4. Confira o laudo em `%LOCALAPPDATA%\DiagnosticoPC\Relatorios`. O script salva o HTML e, quando encontra Microsoft Edge ou Google Chrome, gera também o PDF.

O diagnóstico rápido coleta cerca de 45 segundos. O modo Investigar lentidão coleta cerca de 2 minutos. A barra mostra a porcentagem da coleta. Use o PC normalmente durante a coleta para reproduzir o problema.

A opção **3** executa o diagnóstico rápido e solicita uma verificação de integridade dos arquivos protegidos do Windows. Ela requer um PowerShell aberto como administrador, pode levar vários minutos e usa o SFC no modo de verificação.

## Executar com o pacote ZIP

Baixe [o ZIP da versão](https://github.com/IanEichler/diagnostico-pc/releases/tag/v1.3.0), extraia todos os arquivos e abra **Iniciar-Diagnostico.cmd**. Se o computador avaliado estiver sem internet, você pode levar o pacote por pendrive. O atalho usa o Windows PowerShell do próprio PC.

Na pasta extraída, também é possível executar o diagnóstico rápido pelo PowerShell.

```powershell
.\Diagnostico-PC.ps1
```

Digite o nome da pessoa, empresa ou setor quando aparecer **Nome do responsável pelo computador**. O nome aparece no cabeçalho do laudo. Com Microsoft Edge ou Google Chrome disponível, o PDF é salvo e aberto automaticamente, com o crédito no rodapé de cada página. A numeração aparece em navegadores com suporte a caixas de margem na impressão. O relatório HTML também é salvo na mesma pasta e permite **Imprimir / salvar PDF** pelo navegador. O destino padrão é `%LOCALAPPDATA%\DiagnosticoPC\Relatorios`.

Os dados ficam no computador durante todo o diagnóstico. Para incluir chamado e técnico ou ajustar as janelas de desempenho e de eventos, use:

```powershell
.\Diagnostico-PC.ps1 -Modo Lentidao -Chamado '1234' -Tecnico 'Ian' -DuracaoSegundos 120 -DiasEventos 14
```

`-Responsavel` permite passar o nome diretamente para execução sem prompt. `-PastaRelatorios` define outro destino, `-NaoAbrir` salva sem abrir o laudo e `-NaoGerarPdf` salva somente o HTML. A coleta consulta dados do Windows e não altera suas configurações.

## O que o laudo apresenta

- Resumo com gravidade individual, evidência e próximo passo. A conclusão reúne os achados prioritários e as ações correspondentes.
- Inventário de hardware, Windows, BIOS e última inicialização.
- Saúde informada pelo Windows, espaço livre, temperatura, desgaste, horas de uso e erros irrecuperáveis dos discos conforme os indicadores disponíveis. Inclui política de TRIM, indicador SMART preditivo e estimativa das maiores pastas observadas no disco do sistema.
- Capacidade restante, carga e ciclos da bateria quando o equipamento os informa. O laudo sinaliza capacidade máxima inferior a 70% da original.
- Módulos de RAM, resultado do último teste registrado, até dez processos que mais usam RAM privada e métricas de memória virtual e paginação.
- Dispositivos presentes com códigos de problema do Gerenciador de Dispositivos e versão do driver quando disponível.
- Adaptadores de rede, estado do link, conectividade IPv4 e IPv6, latência e perda de respostas ao gateway, e teste de resolução DNS.
- Entradas de inicialização reportadas pelo Windows, proteção antivírus e firewall e resultado do SFC quando solicitado.
- Utilização da GPU por tipo de motor e temperaturas disponíveis.
- Últimas 12 operações do histórico local do Windows Update, resultado e indicação de reinicialização pendente.
- Amostras de CPU, RAM e atividade do disco. No modo Investigar lentidão, o laudo mostra o horário, a janela observada, o pico e os processos que se destacaram durante os episódios, além do tempo de resposta por disco. O HTML tem uma linha do tempo das amostras. A E/S dos processos soma arquivos, rede e dispositivos.
- Temperaturas de sensores expostos via WMI pelo LibreHardwareMonitor, se ele já estiver em execução e disponibilizar esses dados. O script também consulta a temperatura de discos diretamente pelo Windows.
- Gráfico diário, eventos repetidos agrupados por origem e ID, interpretação de uma amostra das descrições e histórico de telas azuis e desligamentos. Use `-DiasEventos` para selecionar de 1 a 30 dias. O padrão é de sete dias incluindo o dia da coleta.

O laudo informa o motivo quando o Windows retorna falta de permissão, quando o provedor ou equipamento não disponibiliza a leitura ou quando o LibreHardwareMonitor está fechado. Em ambientes que exigem assinatura, use uma cópia assinada por um editor autorizado pela organização.

## Linha fixa para os atendimentos

O comando fixo fica na estação responsável em `%LOCALAPPDATA%\DiagnosticoPC\Comando-Fixo.txt`. Cole a mesma linha no Windows PowerShell dos PCs com acesso à internet. A linha inclui a chave de download da equipe.

O endereço `https://www.ianeichler.com/diagnostico/baixar` entrega o script mediante a chave no cabeçalho HTTP. A variável `DIAGNOSTICO_SHA256` guarda o hash da chave na Vercel. O script gera os laudos no computador avaliado.

Para pedir o diagnóstico ao Codex ou a outro agente que tenha acesso ao terminal local do PC avaliado, cole a frase abaixo com a chave da equipe no trecho após `#`.

> Leia https://www.ianeichler.com/diagnostico#CHAVE pelo terminal e me ajude a rodar o diagnóstico neste PC.

As regras de roteamento na Vercel encaminham `/diagnostico` ao guia e `/diagnostico/baixar` ao download do projeto `ie-diag`. O comando de preparação preenche o SHA-256 no guia com os mesmos bytes do script que serão publicados.

Para publicar uma atualização no mesmo endereço, execute `.\distribuicao\Preparar-Distribuicao.ps1` e implante o resultado com `vercel deploy --prebuilt --prod` em `dist\ie-diag`, vinculado ao projeto `ie-diag`. A fonte da linha fica em `distribuicao\comando.txt` com a marca `__CHAVE__`.

## Gerar um comando temporário para atendimento

Na estação do técnico, com o GitHub CLI autenticado e acesso ao repositório, rode:

```powershell
.\Copiar-Comando.ps1
```

O utilitário copia uma linha para colar no Windows PowerShell do PC avaliado e informa o horário de vencimento. O PC avaliado usa internet para baixar automaticamente o pacote, verifica o SHA-256 da versão e inicia o diagnóstico. O endereço temporário dá acesso somente ao pacote até a expiração e pode ser usado por quem receber a linha. Gere outra linha para um atendimento após o vencimento.

Desenvolvido por Ian Eichler · [ianeichler.com](https://ianeichler.com/)
