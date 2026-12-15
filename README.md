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

## Onde ficam os arquivos em execução

- Scripts instalados: `~/bin/oc-*.ps1`
- Configuração e cadeias de fallback: `~/.config/opencode/opencode.json` e `~/.config/opencode/fallback-chains.json`
- Telemetria, auditorias e relatórios semanais (nunca versionados): `~/.config/opencode/audit/`
