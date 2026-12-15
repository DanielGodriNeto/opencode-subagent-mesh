# Architecture & Failure Recovery Runbook

Este documento define **como o sistema deve funcionar** e **como diagnosticar e consertar qualquer falha** — independentemente de troca de modelos, encerramento de promoções gratuitas, atualização de CLI, estouro de cota ou mudança de provedor.

---

## 1. Como o sistema deve funcionar (Invariantes)

```mermaid
flowchart LR
    ORQ["Orquestrador Principal\n(Editor / CLI / IDE)"] --> WRAP["scripts/oc-subagent.ps1"]
    WRAP --> CFG["~/.config/opencode/opencode.json\n+ fallback-chains.json"]
    WRAP --> CLI["opencode-cli.exe\n(stdin vazio + --archived)"]
    CLI -->|Sucesso| OUT["Saida limpa + exit=0"]
    CLI -->|Falha / Cota / Modelo removido| FB["Proximo modelo da cadeia\n(automatico)"]
    FB --> CLI
    OUT --> TEL["~/.config/opencode/audit/telemetry.jsonl"]
    TEL --> AUD["oc-audit.ps1\n(auditor custo $0)"]
    AUD --> RUNS["~/.config/opencode/audit/runs.jsonl"]
    TEL --> WK["oc-weekly-report.ps1\n(revisao semanal)"]
    RUNS --> WK
    WK --> REP["weekly-YYYY-MM-DD.md"]
```

### 1.1 Regras que NUNCA podem ser quebradas

1. **Orquestrador nunca é substituído:** o modelo forte (orquestrador) planeja, decide escopo, passa apenas **caminhos de arquivo + objetivo + critério de aceite** e valida o resultado final. Nunca cola arquivos inteiros no prompt do subagente.
2. **Separação por peso da tarefa (economia de medidor compartilhado):**
   - `scout` (read-only, contexto longo): usa modelo gratuito (`∞`) para leitura, pesquisa e triagem a **0% do medidor pago**.
   - `worker` (escrita/bash): modelo rápido e abundante (ex.: `hy4-flash`) para CRUDs, scripts, testes unitários e edições isoladas.
   - `specialist` (escrita/bash): modelo mais capaz em raciocínio de código (ex.: `deepseek-v4.1-flash`) apenas para bugs difíceis e mudanças multi-arquivo acopladas.
   - `reviewer` (read-only + bash): valida diff e roda testes com limite estrito de linhas de saída para não desperdiçar tokens com verbosidade.
   - `auditor` (texto puro, `tools: { "*": false }`): nunca varre o disco; analisa apenas o resumo de `telemetry.jsonl` a custo zero.
3. **Higiene de Prompt Cache:**
   - Prompts dos agentes em `opencode.json` devem ser **100% estáticos** (zero data/hora ou variáveis dinâmicas no topo).
   - Para follow-ups na mesma tarefa em menos de 5 minutos (TTL padrão de cache), reutilizar `-Session <id>`. Para tarefas novas, deixar criar sessão limpa (`--archived`) para não carregar lixo de contexto antigo.
   - `-Session` aceita qualquer id escolhido pelo chamador (ex.: `ses_<tarefa>`); reutilize-o dentro do TTL de 5 minutos.
   - `-NoFallback` com `-Model X` tenta apenas `X`: se falhar, o script sai com código diferente de zero, sem usar o modelo configurado nem a cadeia de fallback. O stdin do CLI é fechado (vazio), então a chamada não pode ficar pendurada esperando entrada.
4. **Modo `"all"` obrigatório nos agentes:** `opencode run --agent <nome>` rejeita agentes com `"mode": "subagent"` e cai silenciosamente no agente padrão. Todos os perfis chamáveis via CLI devem ter `"mode": "all"`.
5. **Stdin fechado em chamadas não-interativas:** o `opencode-cli.exe` trava aguardando entrada se o stdin do processo pai ficar aberto. O wrapper sempre envia `"" | & $cliExe ...`.
6. **Prevenção por fallback automático:** o wrapper nunca deve depender de um único modelo. Toda chamada falha por erro de provedor/modelo/cota aciona o próximo candidato em `fallback-chains.json` e registra `fallbackUsed: true` na telemetria.

---

## 2. Contrato de Telemetria e Melhoria Contínua

1. **Toda execução** (exceto `auditor`) grava em `~/.config/opencode/audit/telemetry.jsonl`:
   `ts`, `agent`, `model`, `fallbackUsed`, `attemptedModels`, `dir`, `session`, `elapsedSec`, `exitCode`, `promptChars`, `outputChars`, `estTokens`.
2. **Após tarefas não-triviais**, rodar `oc-audit.ps1 -Task "..."`: o `auditor` classifica adequação do modelo, desperdício de tokens, falha de instrução/memória e sugere 1-2 ajustes práticos em `runs.jsonl`.
3. **Semanalmente**, rodar `oc-weekly-report.ps1`: agrega chamadas, erros, acionamentos de fallback, tempo médio e tokens estimados por agente/modelo em `weekly-YYYY-MM-DD.md`. Se um modelo estiver lento, verboso, errando ou acionando fallback toda hora, troque-o em `opencode.json` e `fallback-chains.json`.

---

## 3. Runbook de Recuperação e Conserto (Cenário por Cenário)

Sempre comece rodando o diagnóstico único:

```powershell
~\bin\oc-health.ps1
```

Ele testa CLI, autenticação, disponibilidade de todos os modelos primários e fallbacks no catálogo ao vivo e integridade dos logs.

### Cenário A — Modelo removido, renomeado ou promoção `∞` encerrada
- **Sintoma:** `[WARN] ... missing from catalog` no `oc-health.ps1`, ou `oc-subagent.ps1` passando a acionar fallback em toda chamada (`fallback=True` em `telemetry.jsonl`).
- **Por que o sistema não para:** `oc-subagent.ps1` detecta `ModelNotFoundError` / `ProviderModelNotFoundError` e cai automaticamente para o próximo item de `~/.config/opencode/fallback-chains.json`.
- **Conserto definitivo:**
  1. Liste os modelos ativos no provedor atual:
     ```powershell
     & "$env:APPDATA\ai.opencode.desktop\cli\2.5.1-x64\opencode-cli.exe" models
     ```
     *(ou `opencode models` se usar o CLI standalone)*
  2. Escolha o novo modelo equivalente no catálogo (ex.: um `:free` para `scout`/`auditor`, um flash rápido para `worker`, o mais forte em código para `specialist`/`reviewer`).
  3. Atualize o campo `model` em `~/.config/opencode/opencode.json` e a ordem da lista em `~/.config/opencode/fallback-chains.json`.
  4. Rode `~\bin\oc-health.ps1` até todos os agentes retornarem `[OK]`.

### Cenário B — `Free usage limit reached` / Auth expirado / 0 credenciais no CLI
- **Sintoma:** `exit=1` com `Free usage limit reached` ou `[WARN] Auth: no stored credentials found`.
- **Causa comum:** o usuário logou apenas no app desktop ou navegador, ou o token expirou no CLI; ou o agente está apontando para `opencode/<modelo>-free` (cota anônima) em vez do provedor autenticado (`opencode-go/<modelo>`).
- **Conserto:**
  1. Autentique no CLI que o wrapper usa:
     ```powershell
     & "$env:APPDATA\ai.opencode.desktop\cli\2.5.1-x64\opencode-cli.exe" auth login
     ```
  2. Confirme com `auth list` se aparece `stored`.
  3. Garanta que `opencode.json` e `fallback-chains.json` usam o prefixo do provedor pago (`opencode-go/...`), nunca o catálogo anônimo `opencode/...`, quando quiser usar a assinatura.

### Cenário C — DeepSeek bloqueado ou falhando mesmo com assinatura ativa
- **Sintoma:** `opencode-go/deepseek-v4.1-flash` retorna erro de região/permissão ou não responde.
- **Causa comum:** no Console web do OpenCode, a política de privacidade padrão restringe regiões e bloqueia endpoints da DeepSeek.
- **Conserto:**
  1. Abra o Console web do OpenCode -> **Settings -> Privacy**.
  2. Altere a região para **Global**.
  3. Enquanto não ajusta, o fallback automático do `specialist` e `reviewer` assume com `opencode-go/glm-5.3` ou `opencode-go/hy4-flash`.

### Cenário D — Estouro da janela de 5 horas (~20%) ou semanal (~50%)
- **Sintoma:** requisições pagas começam a retornar rate limit / 429; o fallback tenta outros modelos do mesmo medidor compartilhado e também falha.
- **Causa:** no plano compartilhado, todos os modelos pagos drenam do mesmo medidor; modelos pesados (`kimi-k3.1-pro`, `step-5`, `claude-haiku-5-5`, `gpt-6-luna`) queimam a cota rápido.
- **Conserto imediato (zero parada):**
  1. Verifique se algum agente foi configurado por engano com modelo caro e remova-o.
  2. Rebaixe temporariamente `worker`/`specialist` para os modelos `∞` / `:free` do catálogo (ex.: `opencode-go/subq-savant-1.4-free`, `opencode-go/muse-ember-1.1-free`, `opencode-go/iceman-contributor-free`) em `fallback-chains.json`.
  3. Para escala além do plano mensal, configure um provedor secundário no OpenCode (`auth login` para API direta da DeepSeek, OpenRouter ou Fireworks) e adicione o ID desse provedor ao final de `fallback-chains.json`.

### Cenário E — CLI atualizado, travamento em stdin ou caminho quebrado
- **Sintoma:** `OpenCode CLI not found`, comando trava sem saída por >30s, ou `--archived` / `--agent` falha após update do OpenCode.
- **Diagnóstico:**
  1. Cheque qual CLI está sendo resolvido por `oc-health.ps1`.
  2. Teste manualmente com stdin fechado e log em DEBUG:
     ```powershell
     "" | & "<caminho-do-cli>" run --agent scout --auto --print-logs --log-level DEBUG "Reply only OK"
     ```
  3. Se o log mostrar `falling back to default agent`, confira se `"mode": "all"` continua presente em `opencode.json`.
  4. Se o Desktop App mudou o nome da pasta/binário em `%APPDATA%\ai.opencode.desktop\cli\`, atualize `Resolve-OpenCodeCli` em `scripts/oc-subagent.ps1` e rode `scripts/install.ps1`.
  5. Se o servidor background do Desktop travar, adicione `--standalone` temporariamente aos argumentos em `oc-subagent.ps1`.

### Cenário F — Qualidade caiu ou subagente está gastando tokens demais (verbosidade)
- **Sintoma:** `oc-weekly-report.ps1` mostra um agente consumindo >50% dos tokens em saídas enormes, ou testes falhando com frequência.
- **Conserto:**
  1. Se for **verbosidade** (ex.: `reviewer` imprimindo logs inteiros): reduza o teto no `prompt` do agente em `opencode.json` (ex.: *"Maximo 8 linhas, sem colar codigo ou logs completos"*).
  2. Se for **baixa qualidade** do `worker`: troque a ordem da cadeia em `fallback-chains.json` promovendo um modelo mais forte para primário e movendo o fraco para fallback.
  3. Se o `auditor` ficar lento ou caro: garanta `"tools": { "*": false }` no bloco do `auditor` em `opencode.json` e aponte-o para o modelo `:free` mais rápido disponível.

### Cenário G — Troca total de provedor (sem reescrever o sistema)
Se amanhã o OpenCode Go mudar de preço, acabar ou surgir um provedor melhor (API direta da DeepSeek, OpenRouter, Together, Fireworks, Anthropic, modelo local no `llama.cpp`/Ollama):
1. Autentique o novo provedor no OpenCode (`opencode auth login` ou bloco `provider` em `opencode.json`).
2. Liste os novos IDs com `opencode models`.
3. Atualize apenas os nomes `provedor/modelo` em `~/.config/opencode/opencode.json` e `~/.config/opencode/fallback-chains.json`.
4. Rode `~\bin\oc-health.ps1` e `~\bin\oc-subagent.ps1 -Agent scout -Prompt "Reply OK"`.
Todo o restante (telemetria, fallback, `oc-audit.ps1`, `oc-weekly-report.ps1` e regras dos orquestradores) continua funcionando intacto.
