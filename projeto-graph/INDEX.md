# projeto-graph: opencode-subagent-mesh

## Arquitetura & Módulos
- `scripts/oc-subagent.ps1` — Executor principal com cadeia automática de fallback e registro de telemetria (`telemetry.jsonl`).
- `scripts/oc-health.ps1` — Health check de CLI, credenciais, disponibilidade ao vivo de primários/fallbacks e logs.
- `scripts/oc-audit.ps1` — Auditoria pós-tarefa via agente `auditor` (texto puro, custo zero), gravando em `runs.jsonl`.
- `scripts/oc-weekly-report.ps1` — Agregador semanal de métricas por agente/modelo e síntese de melhorias em `weekly-YYYY-MM-DD.md`.
- `scripts/install.ps1` — Instalador portátil para `~/bin` e `~/.config/opencode`.
- `config/fallback-chains.json` — Cadeias de fallback por agente (`scout`, `worker`, `specialist`, `reviewer`, `auditor`).
- `config/opencode.template.json` e `config/AGENTS.template.md` — Templates limpos sem credenciais nem caminhos pessoais.
- `ARCHITECTURE-AND-RECOVERY.md` — Especificação de funcionamento e runbook de recuperação cenário por cenário.

## Regras Fixas
- Repo público: zero caminhos pessoais, segredos, tokens ou logs reais versionados.
- Scripts portáteis via `$env:USERPROFILE`, `$env:APPDATA` e `$PSScriptRoot`.

## Estado Atual
- Implementado, publicado no GitHub (`DanielGodriNeto/opencode-subagent-mesh`) e em validação local.
