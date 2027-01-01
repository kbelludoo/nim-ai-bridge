# Contador e seletor determinístico de cotas

`router.nim` lê um ledger local, valida o formato e recomenda um candidato
para uma categoria. Ele **não inicia tarefas, não autentica, não chama APIs e
não contorna limites**. A decisão final de despacho continua com o coordenador
humano/IA indicado pelo protocolo do repositório.

## Uso

Compilar com Nim 2.4.4, somente biblioteca padrão:

```sh
nim c -d:release --hints:off -o:/tmp/quota-router quota/router.nim
/tmp/quota-router validate quota/ledger.json
/tmp/quota-router select quota/ledger.json bulk
```

Também é aceita a forma curta:

```sh
/tmp/quota-router quota/ledger.json bulk
```

Categorias: `bulk`, `implement`, `research`, `diagnostic`,
`complex_review`, `isolated_tests` e `verification`.

A saída JSON contém `decision` (`candidate` ou `wait`), candidato,
justificativa, limites na unidade nativa, fallback determinístico, provedores
rejeitados com motivos e se é necessária revisão/confirmação.

## Regras de seleção

- Muse é prioritária para volume, implementação e pesquisa.
- Antigravity e Grok, quando conectados e elegíveis, vêm antes para revisão
  complexa.
- Kiro é preferido para diagnóstico restrito.
- OpenHands é preferido para testes isolados.
- Mistral só pode ser escolhido quando o ledger indicar acesso pronto; status
  pendente é rejeitado.
- Dot é revisor: só aparece como candidato em `verification`, nunca como
  trabalhador de rotina.
- Acesso pendente/bloqueado, saldo comprovadamente zero e
  `active >= max_active` tornam o provedor inelegível.
- Se ninguém for elegível, a decisão é explicitamente `wait`.

Unidades diferentes nunca são comparadas, somadas ou convertidas. Jobs não
viram tokens, créditos, sessões ou sandboxes. `null` significa saldo
desconhecido: não é zero nem infinito. Um candidato com saldo restante
desconhecido retorna `requires_confirmation: true` e
`requires_review: true`, para confirmação humana/coordenador antes do
despacho. Capacidade relatada (`reported_capacity`) também não é saldo
verificado.

## Atualização explícita por evento

Eventos são locais e idempotentes por `event_id`. Sem `--write`, o comando só
imprime o ledger resultante; com `--write`, grava atomicamente no caminho
informado.

```sh
/tmp/quota-router apply-event quota/ledger.json evento.json
/tmp/quota-router apply-event quota/ledger.json evento.json --write
```

Exemplo artificial de contagem, sem alterar saldo:

```json
{
  "event_id": "exemplo-claimed-1",
  "provider_id": "muse",
  "kind": "claimed",
  "occurred_at": "2027-01-01T00:00:00Z"
}
```

Tipos: `claimed`, `done`, `blocked`, `provider_status` e
`balance_observation`.

- `claimed` incrementa `jobs.claimed` e `jobs.active`, mas é recusado se o
  provedor estiver inelegível: acesso pendente/bloqueado/indisponível, saldo
  comprovadamente zero ou slot cheio (`active >= max_active`). Evento
  recusado não altera contadores nem saldo.
- `done` incrementa `jobs.done` e reduz `active` sem ficar negativo.
- `blocked` incrementa `jobs.blocked` e reduz `active` sem ficar negativo.
- Contadores de jobs ficam separados do saldo real; nenhum deles inventa
  consumo.
- `balance_observation` exige `source`, `occurred_at` e pelo menos um de
  `limit`, `used` ou `remaining`. A unidade, se informada, precisa ser a
  unidade nativa já registrada.
- `provider_status` exige `source`, `occurred_at` e um status conhecido.
- Repetir o mesmo `event_id` com conteúdo idêntico retorna
  `duplicate: true` e não aplica de novo. O mesmo `event_id` com conteúdo
  diferente (provedor, tipo, instante, fonte, status ou valor observado) é
  recusado explicitamente como conflito.
- Evidência atrasada é recusada: `balance_observation` ou
  `provider_status` com `occurred_at` anterior à última evidência do mesmo
  provedor (observação da métrica ou evento de evidência já registrado) não
  sobrescreve o estado atual. A comparação é por instante real, respeitando
  offsets de fuso, então uma observação antiga não ressuscita saldo zero já
  comprovado depois dela.

## Validação

O validador confere `schema_version`, tipos, unidades, IDs únicos, status
conhecidos, saldos não negativos ou `null`, coerência entre
`limit`/`used`/`remaining`, fonte, timestamps, contadores inteiros e eventos
sem IDs duplicados. Créditos fracionários são preservados.

## Testes

Os testes usam somente fixtures artificiais:

```sh
nim c -r --hints:off quota/tests/test_router.nim
nim c -r -d:release --hints:off quota/tests/test_router.nim
```

## Limitações

- O ledger pode ficar desatualizado; o seletor não consulta serviços para
  confirmar saldo ou conexão.
- Saldo desconhecido exige confirmação antes do despacho.
- A ordem por categoria é política determinística, não uma comparação de
  qualidade nem de saldo entre unidades incompatíveis.
- Não há lock entre processos: se dois coordenadores gravarem eventos ao mesmo
  tempo no mesmo arquivo, um pode sobrescrever o outro. O uso previsto é um
  coordenador por vez, com revisão do diff.
- O programa recomenda; ele não reserva slot nem garante que o provedor
  aceitará a tarefa.


Os timestamps aceitam segundos de calendário 00–59 (a notação de segundo intercalar é rejeitada). Frações de segundo são comparadas exatamente, inclusive além de nove casas decimais.
