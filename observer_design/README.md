# Mini IA observadora — desenho e testes isolados (#13)

Estado: **preparação somente**. Sem integração no cache até a #10 ser
liberada na revisão; nenhum arquivo do cache é importado aqui, nenhum log
real é lido ou publicado, nenhuma rede/credencial/custo. Fixtures são
sintéticas e marcadas `origin=oSynthetic` — nunca produção.

Correções do review independente do Dot no PR #3
(comentário 8290061057), todas com teste negativo sintético:

1. **Tipagem JSON exata** — `parseLine` rejeita qualquer campo com tipo
   JSON errado (`bytes:"not-an-integer"`, `action_applied:"not-a-bool"`,
   float/bool/null/objeto/array onde vai inteiro/string/bool, enum com
   caixa diferente ou ordinal, reward diferente de `null`). Nenhum
   default de `getInt`/`getBool`/`getStr` fabrica `0`/`false`/`""`.
   Entrada serializada tem teto de `MaxSerializedBytes = 1024` bytes
   conferido **antes** do parse; forma canônica v1 não usa escapes nem
   caracteres de controle, e chave duplicada/desconhecida/ausente é
   rejeitada (fail-closed).
2. **Data de calendário** — timestamp UTC precisa existir no calendário
   gregoriano (anos 0001–9999, regra de bissexto completa:
   `2027-02-31` e `2100-02-29` rejeitados, `2028-02-29` e
   `2000-02-29` aceitos). **Política de segundo bissexto:** segundo
   `60` é rejeitado — o schema v1 não tem marca de leap second, então o
   produtor normaliza/smear para `59` (ou `00` do minuto seguinte)
   antes de emitir; a perda entra no contador `dropped`.
3. **RAM limitada** — dedupe tem janela FIFO própria (`maxSeen`,
   padrão `DefaultMaxSeen = 4096` IDs), independente da rotação de
   linhas. Com `maxBytes=600` e 1.000 registros distintos, linhas
   retidas ficam ≤600 bytes e `seen`/`seenOrder` param no teto da
   janela, não crescem com o total de registros.

## Semântica de retenção e replay (explícita)

- Linhas retidas: `totalBytes <= maxBytes`, mais antigas saem primeiro
  (rotação). RAM total é limitada pela configuração: linhas até
  `maxBytes` + janela de dedupe de até `maxSeen` IDs (≤64 chars cada,
  no conjunto e na fila FIFO).
- Dedupe lembra só os últimos `maxSeen` IDs **aceitos**. ID repetido
  dentro da janela é duplicado (`duplicates`).
- Replay não depende da janela: registro repetido carrega
  `sequence <= lastSequence` (marca d'água do último aceito) e é
  descartado mesmo depois que o ID saiu da janela.
- ID reusado com sequência **nova** depois de sair da janela é aceito —
  é o preço explícito da memória limitada. O produtor continua
  obrigado a gerar ID novo por operação.
- Descarte, duplicado e falha de sink não avançam a sequência nem
  entram na janela: retry do mesmo registro pode ser aceito depois.
- Caps inválidos (`maxBytes`/`maxSeen` ≤ 0) são erro de programação e
  levantam na construção; `record` nunca levanta para o chamador.

## Desenho proposto para a integração futura

- Ligação automática no ciclo real das APIs/CLI (init/close, put,
  get hit/miss, inválido, TTL/rollback, GC, mensagem
  criada/duplicada/bloqueada/recusada; dispatch/review só se realmente
  observados). Uma operação = uma observação, ID técnico sem conteúdo,
  replay não duplica.
- **ID do evento:** o formato hex só valida a forma — um hex arbitrário
  pode codificar dado sensível. Na integração real o ID é gerado
  internamente (aleatório ou contador com nonce do processo), nunca
  aceito de quem chama e nunca derivado de prompt, mensagem, código,
  URL, credencial, segredo ou hash de conteúdo.
- Arquivo privado `mini_ia.observations.jsonl`, schema versionado v1,
  timestamp UTC, sequência monotônica, projeto/componente por allowlist,
  bytes/latência/RSS só quando medidos, erro/motivo por código de máquina,
  `action_applied` separado de `suggestion`, `reward=null` enquanto não
  houver rótulo verificado. Origem da métrica declarada
  (`oMeasured`/`oReplay`/`oSynthetic`); recompensa nunca fabricada.
- **Origem separada por construção:** cada `Observer` é ligado a uma
  única origem (padrão `oMeasured`, então sintético/replay nunca entra
  no log de produção; replay e testes usam observador/arquivo próprios)
  e `datasetFeatures` só exporta linha da origem pedida.
- Privacidade por construção: nenhum campo de texto livre. Sem prompt,
  texto de mensagem, código, nome privado, payload, URL, credencial,
  token ou dado pessoal. Parser rejeita chave desconhecida (fail-closed)
  e `toJsonLine` de observação inválida devolve `""` em vez de emitir o
  texto livre que estiver num campo.
- Operação nunca muda por falha de log: observador não levanta exceção
  para o chamador, conta perdas (`dropped`) e duplicados, tem limite e
  rotação. Integração real deve acrescentar: arquivo 0600 em diretório
  privado, append sob lock entre processos, fsync conforme política do
  cache, e prova de comportamento/hash iguais com e sem observador +
  benchmark de overhead (observações acertadas/esperadas).
- Mini IA não aceita hit, não aprova ação e não muda política nesta fase.

## Dataset futuro

Exportação é só vetor numérico de features (`features`), e só para
observação válida: entrada inválida (texto livre, métrica negativa,
reward inventado, data/enum inválido) devolve `none`, não um vetor
plausível. `datasetFeatures(obs, origem)` particiona por origem para
sintético/replay nunca virar dado medido. Compatibilidade com o trainer
da família mini IA exige labels auditados no formato `mini_ia.log`;
observação não vira recompensa automaticamente. Preparação: rótulos
reais auditados, split cronológico (sem vazamento de quase duplicados),
baseline determinística declarada antes de medir, treino e promoção em
fase separada com autorização e dados suficientes.

## Testes isolados

```sh
nim c -r observer_design/tests/test_observer.nim
nim c -d:release -r observer_design/tests/test_observer.nim
```

Cobrem: round-trip e reward null, todos os tipos de evento, allowlists de
privacidade, chave sensível desconhecida/duplicada/ausente/escapada,
reward inventado, métrica negativa, enum fora da faixa, tipagem JSON
exata campo a campo (string/float/bool/null/objeto/array/ordinal/caixa),
entrada acima do teto rejeitada antes do parse, datas impossíveis e
bissextos (incl. política de segundo bissexto), dedupe por ID com janela
limitada independente da rotação (1.000 registros em `maxBytes=600`,
teto padrão de 4096, replay bloqueado pela sequência após evicção),
separação de origem no observador e no dataset, `features` validado,
falha de sink com contador de perdas, rotação com teto de bytes e linha
maior que o teto.
