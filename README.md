# OpenCode Subagent Mesh

Arquitetura de subagentes para orquestradores de código (CLI / IDE), focada em **máximo volume de tokens**, **custo mínimo**, **prevenção automática contra quedas de modelo/cota** e **melhoria contínua semanal**.

- **Estado atual:** ativo e validado em Windows PowerShell 5.1 com `opencode-cli.exe` v2.5.1.
- **Documentação técnica completa e runbook de conserto:** [ARCHITECTURE-AND-RECOVERY.md](./ARCHITECTURE-AND-RECOVERY.md).

## Arquitetura

- **Orquestrador externo** (modelo forte): planeja, divide tarefas por peso, envia apenas caminhos de arquivo e critérios de aceite, e valida entregas.
- **Camada de execução (`scripts/oc-subagent.ps1`)**:
  - `scout` (read-only, 4M contexto, custo 0%): pesquisa e mapeamento de código.
  - `worker` (escrita/bash): burro de carga rápido para scripts, CRUDs, testes unitários e edições isoladas.
  - `specialist` (escrita/bash): bugs difíceis e alterações multi-arquivo acopladas.
  - `reviewer` (read-only + bash): revisão de diff, testes e edge cases.
  - `auditor` (texto puro, custo 0%): auditoria pós-tarefa e síntese semanal.
- **Prevenção automática:** cada agente possui uma cadeia de modelos em `config/fallback-chains.json`. Se o modelo primário falhar, atingir cota ou sumir do catálogo, o wrapper troca automaticamente para o próximo da lista e registra o evento em telemetria.

## Instalação Rápida (Windows)

```powershell
git clone https://github.com/DanielGodriNeto/opencode-subagent-mesh.git
cd opencode-subagent-mesh
.\scripts\install.ps1 -UpdateConfig
```

Em seguida, valide CLI, autenticação e modelos de fallback:

```powershell
~\bin\oc-health.ps1
```

*(Para gravar uma nova configuração completa sobrescrevendo `opencode.json`, use `-ForceConfig`; um backup automático com timestamp é salvo antes.)*

## Uso Diário

```powershell
# 1. Pesquisa read-only a custo zero
~\bin\oc-subagent.ps1 -Agent scout -Dir C:\caminho\do\repo -Prompt "Diagnostique bugs em src/cart.py sem editar arquivos."

# 2. Implementação rápida pelo worker (reaproveitando sessao dentro de 5 min para cache hit)
~\bin\oc-subagent.ps1 -Agent worker -Dir C:\caminho\do\repo -Session ses_123 -Prompt "Corrija src/cart.py e rode os testes."

# 3. Revisão independente
~\bin\oc-subagent.ps1 -Agent reviewer -Dir C:\caminho\do\repo -Prompt "Revise git diff e rode os testes."

# 4. Auditoria pós-tarefa (custo $0)
~\bin\oc-audit.ps1 -Task "Correcao e testes de cart.py"

# 5. Relatório semanal de eficiência
~\bin\oc-weekly-report.ps1
```

## Tiers

Roteamento por tier no wrapper (`-Tier d1|d2|d3`), com escada de escalonamento de no maximo 3 tentativas: tentativa 1 usa o agente do tier; tentativa 2 repete o mesmo agente com o erro anexado ao prompt; tentativa 3 sobe um tier (`d1->d2`, `d2->d3`, `d3->d3x`); se ainda falhar, imprime `ESCALATE` com o ultimo erro. Cada tentativa registra `tier`, `attempt`, `model`, `exit` e `elapsedSec` em `~/.config/opencode/audit/telemetry.jsonl`. `-Agent` continua funcionando como antes.

```powershell
~\bin\oc-subagent.ps1 -Tier d1 -Dir C:\caminho\do\repo -Prompt "Renomeie X para Y e prove com um comando."
~\bin\oc-subagent.ps1 -Tier d2 -Dir C:\caminho\do\repo -Prompt "Implemente o parser e escreva os testes."
```

| Tier | Agente | Modelo | Uso |
|------|--------|--------|-----|
| D1 | `d1` | `opencode-go/hy4-flash` | Edicoes mecanicas, provadas com um comando. |
| D2 | `d2` | `opencode-go/deepseek-v4.1-flash` | Codigo normal, com testes escritos ou rodados. |
| D3 | `d3` | `opencode-go/deepseek-v4.1-flash` | Trabalho dificil: testes primeiro, `diagnosing-bugs`, riscos explicados. |
| D3x | `d3x` | `opencode-go/qwen4-max` | Escalonamento raro quando o D3 falha. |

## Vereditos

Cada execucao normal com sessao imprime `verdict pending for session X`. Registre o resultado sem chamar modelo:

```powershell
~\bin\oc-subagent.ps1 -Verdict pass -Session ses_123 -Note "aceito como entregue"
```

`pass` = aceito; `fixed` = precisou de correcao; `redo` = descartado/refeito por outro modelo. `-Note` e opcional (max 200 chars). O veredito vai para `verdicts.jsonl` em `~/.config/opencode/audit/` (ou `$env:OC_AUDIT_DIR`), com tier/agent/model da ultima linha de telemetria da sessao. Sessao desconhecida falha com exit 1 sem gravar. O relatorio semanal mostra por modelo e tier: runs, vereditos, taxa de pass (so com 10+ vereditos), fixed, redo e sem veredito; vereditos repetidos para a mesma sessao/linha usam o ultimo.

## Onde ficam os arquivos em execução

- Scripts instalados: `~/bin/oc-*.ps1`
- Configuração e cadeias de fallback: `~/.config/opencode/opencode.json` e `~/.config/opencode/fallback-chains.json`
- Telemetria, auditorias e relatórios semanais (nunca versionados): `~/.config/opencode/audit/`
