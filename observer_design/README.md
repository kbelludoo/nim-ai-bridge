# Mini IA observadora — desenho e testes isolados (#13)

Estado: **preparação somente**. Sem integração no cache até a #10 ser
liberada na revisão; nenhum arquivo do cache é importado aqui, nenhum log
real é lido ou publicado, nenhuma rede/credencial/custo. Fixtures são
sintéticas e marcadas `origin=oSynthetic` — nunca produção.

## Desenho proposto para a integração futura

- Ligação automática no ciclo real das APIs/CLI (init/close, put,
  get hit/miss, inválido, TTL/rollback, GC, mensagem
  criada/duplicada/bloqueada/recusada; dispatch/review só se realmente
  observados). Uma operação = uma observação, ID técnico sem conteúdo,
  replay não duplica.
- Arquivo privado `mini_ia.observations.jsonl`, schema versionado v1,
  timestamp UTC, sequência monotônica, projeto/componente por allowlist,
  bytes/latência/RSS só quando medidos, erro/motivo por código de máquina,
  `action_applied` separado de `suggestion`, `reward=null` enquanto não
  houver rótulo verificado. Origem da métrica declarada
  (`oMeasured`/`oReplay`/`oSynthetic`); recompensa nunca fabricada.
- Privacidade por construção: nenhum campo de texto livre. Sem prompt,
  texto de mensagem, código, nome privado, payload, URL, credencial,
  token ou dado pessoal. Parser rejeita chave desconhecida (fail-closed).
- Operação nunca muda por falha de log: observador não levanta exceção
  para o chamador, conta perdas (`dropped`) e duplicados, tem limite e
  rotação. Integração real deve acrescentar: arquivo 0600 em diretório
  privado, append sob lock entre processos, fsync conforme política do
  cache, e prova de comportamento/hash iguais com e sem observador +
  benchmark de overhead (observações acertadas/esperadas).
- Mini IA não aceita hit, não aprova ação e não muda política nesta fase.

## Dataset futuro

Exportação é só vetor numérico de features (`features`). Compatibilidade
com o trainer da família mini IA exige labels auditados no formato
`mini_ia.log`; observação não vira recompensa automaticamente. Preparação:
rótulos reais auditados, split cronológico (sem vazamento de quase
duplicados), baseline determinística declarada antes de medir, treino e
promoção em fase separada com autorização e dados suficientes.

## Testes isolados

```sh
nim c -r observer_design/tests/test_observer.nim
nim c -d:release -r observer_design/tests/test_observer.nim
```

Cobrem: round-trip e reward null, todos os tipos de evento, allowlists de
privacidade, chave sensível desconhecida, reward inventado, métrica
negativa, timestamp inválido, dedupe por ID, sequência, falha de sink com
contador de perdas, rotação com teto de bytes e linha maior que o teto.
