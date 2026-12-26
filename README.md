# HTTPS-to-NTP Relay (`https-to-ntp-relay`)

[![License: CC BY-NC-SA 4.0](https://img.shields.io/badge/License-CC%20BY--NC--SA%204.0-lightgrey.svg)](https://creativecommons.org/licenses/by-nc-sa/4.0/)

> [!IMPORTANT]
> **Aviso de uso de IA:** este projeto e sua documentação foram criados com auxílio de ferramentas de IA generativa. O código deve ser revisado, testado e validado antes de qualquer uso em produção. Use por sua conta e risco.

Container Docker autocontido que obtém a hora **exclusivamente pelos cabeçalhos `Date` de servidores HTTPS públicos** e a serve via **NTP (UDP 123)** para a sua LAN. Não lê o relógio de parede do host em nenhum momento.

**Motivação:** permitir que a LAN tenha um servidor NTP local mesmo quando o provedor de internet (ISP) bloqueia o acesso de saída a servidores NTP externos, incluindo os oficiais. O relay obtém a hora por HTTPS (porta 443, normalmente liberada) e a redistribui localmente por UDP 123 para dispositivos como DVRs, câmeras IP, IoT, rádios e placas antigas.

**Repositório:** <https://github.com/veckia9x/https-to-ntp-relay> · **Licença:** [CC BY-NC-SA 4.0](LICENSE) · **Autor:** `veckia9x`

---

## Índice

- [Visão geral](#visão-geral)
- [Como funciona](#como-funciona)
- [Estrutura do projeto](#estrutura-do-projeto)
- [Requisitos](#requisitos)
- [Implantação](#implantação)
- [Configuração](#configuração)
- [Operação e verificação](#operação-e-verificação)
- [Segurança e isolamento](#segurança-e-isolamento)
- [Precisão e limitações](#precisão-e-limitações)
- [Solução de problemas](#solução-de-problemas)
- [Licença](#licença)
- [Aviso de uso de IA](#aviso-de-uso-de-ia)

---

## Visão geral

- **Fonte da hora:** cabeçalhos `Date` (resolução de 1 s) de respostas de várias fontes HTTPS, com TLS verificado e requisições paralelas.
- **Algoritmo:** interseção de janelas de tempo de várias amostras em fases diferentes do segundo + mediana entre fontes + rejeição de fontes divergentes.
- **Distribuição:** `chronyd` sob `libfaketime`, com `-x` (nunca altera o relógio do kernel e não precisa de `CAP_SYS_TIME`).
- **Fail-closed:** nada é servido antes do primeiro sync bem-sucedido; se ficar tempo demais sem sincronizar, o container encerra.
- **Endurecido:** rootfs somente leitura, usuário sem privilégios, capabilities mínimas, rede NTP restrita a `NTP_ALLOW`, rate limit, sem volumes do host.
- **Imagem fixa:** Alpine com tag + digest, sem supervisor, cron ou Python.

---

## Como funciona

```text
 Fontes HTTPS (Google, Microsoft, Apple, Amazon...)
        │  HEAD + TLS verificado (curl)
        ▼
 sync-time.sh ──► mede janelas de tempo usando /proc/uptime
        │         calcula âncora = hora real − uptime
        │         grava /run/relay/anchor e /run/relay/last_sync
        ▼
 libfaketime (lê /run/relay/spec) ──► chronyd -x ──► UDP 123 (LAN)
```

### 1. Medição da hora (`sync-time.sh`)

1. Dispara `SAMPLES` (padrão 12) requisições `HEAD` HTTPS em paralelo para cada fonte de `TIME_SOURCES`.
2. Para cada requisição o `curl` informa os tempos (`time_pretransfer`, `time_starttransfer`, `time_total`) e o cabeçalho `Date` é extraído da resposta.
3. Como o servidor gera o `Date` entre o envio da requisição e a chegada do primeiro byte, e o cabeçalho `Date` tem resolução de 1 segundo, cada amostra define uma janela para a **âncora** (`hora real − uptime`):
   - `glo = envio + time_pretransfer` (limite inferior do instante de geração)
   - `ghi = fim − (time_total − time_starttransfer)` (limite superior do instante de geração)
   - `âncora ∈ [Date − ghi, Date + 1 − glo]`
4. As amostras são espaçadas aleatoriamente (0,1–0,6 s) para cair em fases diferentes do segundo. A **interseção** de todas as janelas de uma fonte estreita a âncora para dezenas de milissegundos.
5. Uma fonte só é considerada válida se tiver pelo menos `SAMPLES / 3` amostras aproveitáveis e a janela final tiver largura ≤ 0,05 s.
6. Entre as fontes válidas, usa-se a **mediana** das âncoras. Se a dispersão (maior − menor) passar de `MAX_SPREAD_MS` ou houver menos de `MIN_SOURCES` fontes válidas, o sync falha e o estado anterior é mantido.
7. O resultado é gravado atomicamente em `/run/relay/anchor`, e o uptime atual em `/run/relay/last_sync`.

> O relógio de parede do host (`CLOCK_REALTIME`/`date`) nunca é consultado. As medições de intervalo usam apenas o contador monotônico do kernel, exposto em `/proc/uptime`.

### 2. Injeção da hora no NTP (`libfaketime` + `chronyd`)

- O `chronyd` roda com `-x`, portanto **não controla o relógio do kernel**; ele usa como referência a hora que o `libfaketime` entrega ao processo.
- O `libfaketime` é configurado com `FAKETIME_TIMESTAMP_FILE=/run/relay/spec` e `FAKETIME_NO_CACHE=1` (relê o arquivo a cada consulta ao relógio). O conteúdo do arquivo é `@YYYY-MM-DD HH:MM:SS.mmm`, que fixa a hora do processo naquele instante e a faz avançar normalmente a partir dali.
- Na inicialização, o `entrypoint.sh` mede a latência do próprio fork/exec para prever o uptime exato em que o `chronyd` iniciará e grava a especificação correspondente (`sync-time.sh --spec-only`).
- Nos re-syncs, se a diferença entre a âncora medida e a última aplicada passar de `STEP_THRESHOLD_MS`, o script calcula o instante-alvo de uptime, troca o arquivo `spec` atomicamente nesse instante e chama `chronyc -n tracking` para forçar o `chronyd` a processar a nova hora.

### 3. Ciclo de vida (`entrypoint.sh`)

1. Executa o sync inicial com backoff exponencial (5 s → ... → 60 s) até obter uma hora válida. Nenhum serviço NTP é iniciado antes disso.
2. Gera `/run/relay/chrony.conf` com as diretivas abaixo.
3. Inicia em segundo plano o loop de sync periódico a cada `SYNC_INTERVAL` segundos, com jitter aleatório de até 20%.
4. Calcula a hora de início prevista do `chronyd` e executa `chronyd -d -x -u chrony` como processo final (PID 1 via `tini`).

### Configuração gerada do `chronyd`

```conf
local stratum 3            # fonte local (hora do libfaketime), anunciada como stratum 3
cmdport 0                  # desliga a porta de rede do chronyc
pidfile /run/pid/chronyd.pid
ratelimit interval 3 burst 8 leak 2
allow 192.168.0.0/16       # uma linha por rede em NTP_ALLOW
allow 10.0.0.0/8
allow 172.16.0.0/12
```

### Watchdog / fail-closed

- O loop periódico verifica `/run/relay/last_sync`. Se o último sync bem-sucedido for mais antigo que `MAX_STALE` segundos (padrão 21600 = 6 h), o container encerra com `SIGTERM`.
- O `healthcheck` considera o container saudável somente se o `chronyd` responder (`chronyc -n tracking`) **e** o último sync tiver menos de `3 × SYNC_INTERVAL` segundos.

---

## Estrutura do projeto

| Arquivo | Função |
|---|---|
| `Dockerfile` | Imagem Alpine fixada por tag + digest; instala `chrony`, `curl`, `libfaketime`, `tini`, `su-exec` e `ca-certificates`; define healthcheck e entrypoint. |
| `docker-compose.yml` | Serviço `https-to-ntp-relay`: publicação da porta `123/udp`, hardening, tmpfs, limites e rotação de logs. |
| `entrypoint.sh` | Sync inicial com backoff, geração do `chrony.conf`, loop de sync periódico e execução do `chronyd` sob `libfaketime`. |
| `sync-time.sh` | Medição da hora via HTTPS, cálculo da âncora, escrita atômica do estado e atualização do `spec` do `libfaketime`. |
| `healthcheck.sh` | Verifica se o `chronyd` responde e se o último sync está dentro do limite. |
| `LICENSE` | Licença CC BY-NC-SA 4.0 (uso não comercial, créditos obrigatórios e compartilhamento igual). |
| `README.md` | Este documento. |

---

## Requisitos

- Docker Engine com Docker Compose v2.
- Acesso de saída HTTPS (porta 443) e DNS funcional para as fontes de `TIME_SOURCES`. Não é necessário acesso de saída a servidores NTP: todo o tráfego NTP externo pode permanecer bloqueado pelo ISP; apenas os clientes da LAN falam com o relay local por UDP 123.
- Porta `123/udp` disponível no host e liberada para a LAN.
- Acesso ao host para `docker compose` (o container em si já roda com privilégios mínimos).

---

## Implantação

```bash
# NTP_BIND = IP da LAN do host (ex.: 192.168.1.115)
# NTP_ALLOW = rede autorizada a consultar
NTP_BIND=192.168.1.115 NTP_ALLOW="192.168.1.0/24" docker compose up -d --build
```

### Por que definir `NTP_BIND`

O Docker publica portas diretamente nas regras de iptables/nftables, **ignorando ufw/firewalld**. O padrão do compose é `0.0.0.0`, que expõe a porta `123/udp` em todas as interfaces. Sempre que possível, informe o IP da LAN do host em `NTP_BIND` para restringir a exposição à interface desejada.

### Personalizando variáveis

O `docker-compose.yml` só repassa ao container as variáveis listadas em `environment`. Para alterar outras variáveis sem editar o compose principal, crie um `docker-compose.override.yml` ao lado dele:

```yaml
services:
  https-to-ntp-relay:
    environment:
      - TIME_SOURCES=https://www.google.com https://www.microsoft.com https://www.apple.com https://www.amazon.com
      - SYNC_INTERVAL=900
      - MIN_SOURCES=2
      - MAX_SPREAD_MS=1500
      - SAMPLES=12
      - STEP_THRESHOLD_MS=150
      - MAX_STALE=21600
      - NTP_STRATUM=3
```

Os valores de `NTP_BIND` e `NTP_ALLOW` podem ser passados por variável de ambiente no momento do `docker compose up` (já são referenciados no compose).

---

## Configuração

| Variável | Padrão | Descrição |
|---|---|---|
| `NTP_BIND` | `0.0.0.0` | IP/interface do host onde a porta `123/udp` será publicada. Recomenda-se o IP da LAN. |
| `NTP_ALLOW` | `192.168.0.0/16 10.0.0.0/8 172.16.0.0/12` | Redes autorizadas a consultar o NTP, separadas por espaço. |
| `TIME_SOURCES` | `https://www.google.com https://www.microsoft.com https://www.apple.com https://www.amazon.com` | URLs HTTPS usadas como fonte de hora (precisam responder com cabeçalho `Date` e aceitar `HEAD`). |
| `SYNC_INTERVAL` | `900` | Intervalo entre syncs em segundos; o loop adiciona jitter aleatório de até 20%. |
| `MIN_SOURCES` | `2` | Mínimo de fontes válidas e concordantes para aceitar a hora. |
| `MAX_SPREAD_MS` | `1500` | Dispersão máxima (ms) entre as âncoras das fontes; acima disso o sync é rejeitado. |
| `SAMPLES` | `12` | Número de requisições por fonte a cada sync. |
| `STEP_THRESHOLD_MS` | `150` | Erro mínimo (ms) para corrigir a hora do relay em execução. |
| `MAX_STALE` | `21600` | Tempo máximo (s) sem sync bem-sucedido antes de o container encerrar. |
| `NTP_STRATUM` | `3` | Stratum anunciado pelo `chronyd` (`local stratum`). |
| `STATE_DIR` | `/run/relay` | Diretório interno de estado (tmpfs); normalmente não precisa ser alterado. |
| `TZ` | `UTC` | Forçado para `UTC` no entrypoint. |

> O `healthcheck` usa `SYNC_INTERVAL` para calcular o limite de idade do último sync. Se alterar `SYNC_INTERVAL`, altere também no ambiente do container (via override) para manter o healthcheck coerente.

---

## Operação e verificação

### Acompanhar logs

```bash
docker logs -f https_to_ntp_relay
```

Exemplos de mensagens:

- `[sync-time] âncora 1735... (4 fontes, melhor janela 0.0xxs, dispersão 0.0xxs, variação +0.012s)`
- `[entrypoint] iniciando chronyd`
- `[sync-time] apenas 1 fonte(s) válida(s) (mínimo 2); mantendo estado atual`

### Status do healthcheck

```bash
docker inspect --format '{{.State.Health.Status}}' https_to_ntp_relay
docker ps --filter name=https_to_ntp_relay
```

### Consultar o `chronyd` de dentro do container

```bash
docker exec https_to_ntp_relay su-exec chrony chronyc -n tracking
```

### Testar o NTP a partir de outro host da LAN

```bash
# Com chrony instalado:
chronyd -Q 'server 192.168.1.115 iburst'

# Ou com ntpdate (se disponível):
ntpdate -q 192.168.1.115
```

### Parar / remover

```bash
docker compose down
# ou, mantendo a imagem construída:
docker compose stop
```

---

## Segurança e isolamento

- **Sem relógio do host:** o container não lê `CLOCK_REALTIME`, `/etc/localtime`, fuso horário do host nem monta volumes do host.
- **Sem `CAP_SYS_TIME`:** o `chronyd` usa `-x` e nunca altera o relógio do kernel.
- **Usuário sem privilégios:** o `entrypoint` roda como root apenas para o privdrop; `sync-time.sh` e o restante rodam como `chrony` via `su-exec`. O `chronyd` inicia como root e faz privdrop para `chrony` (`-u chrony`).
- **Capabilities mínimas:** `cap_drop: [ALL]` e apenas `SETUID`, `SETGID`, `NET_BIND_SERVICE`.
- **`no-new-privileges: true`** em todos os processos.
- **Rootfs somente leitura** (`read_only: true`), com `/run`, `/run/pid` e `/tmp` em `tmpfs` com `noexec,nosuid` e tamanhos limitados.
- **Limites de recursos:** memória (64 MB), pids (64), CPU (0,5).
- **Rede NTP restrita:** diretiva `allow` gerada apenas para `NTP_ALLOW`; `ratelimit interval 3 burst 8 leak 2`; `cmdport 0` desativa a porta de rede do `chronyc`.
- **Base fixada:** `alpine:3.24@sha256:...` — atualize de forma consciente, nunca via `:latest`.
- **Superfície mínima:** sem supervisor, cron, Python ou dependências desnecessárias; apenas `chrony`, `curl`, `libfaketime`, `tini`, `su-exec` e `ca-certificates`.
- **Log rotation:** driver `json-file` com `max-size: 1m` e `max-file: 3`.
- **Healthcheck** ativo no `Dockerfile`.
- **TLS verificado** e protocolo mínimo TLS 1.2 nas requisições às fontes.

> A porta `123/udp` é liberada por `sysctl` (`net.ipv4.ip_unprivileged_port_start=0`), além da capability `NET_BIND_SERVICE`.

---

## Precisão e limitações

- **Precisão típica:** aproximadamente ±0,1–0,3 s, limitada pela resolução de 1 s do cabeçalho `Date`. É adequado para DVRs, câmeras e IoT; **não substitui um stratum 1 real**.
- **Stratum anunciado:** 3 (configurável por `NTP_STRATUM`).
- **Dependência do tick monotônico:** a medição de intervalos e o avanço do relógio do `libfaketime` usam o contador monotônico do kernel. O relógio de parede do host não é lido, mas um **salto** desse relógio após o início pode deslocar a hora servida até a próxima correção (o `libfaketime` calcula a hora a partir do relógio real do processo).
- **Dependência de rede/DNS:** se todas as fontes HTTPS ficarem inacessíveis, o relay continua servindo a última hora válida até `MAX_STALE` e depois encerra (fail-closed).
- **Disponibilidade das fontes:** fontes podem ser bloqueadas, mudar de comportamento ou atrasar; por isso o mínimo de `MIN_SOURCES` e a checagem de dispersão evitam aceitar uma fonte isolada errada.
- **Fuso horário:** o NTP sempre distribui UTC; o fuso é responsabilidade dos clientes.
- **Ajustes de clock do cliente:** o relay é uma fonte NTP comum (`chronyd`), então os clientes devem usar seus próprios clientes NTP (`chronyd`, `ntpd`, `systemd-timesyncd`, etc.).

---

## Solução de problemas

### O container fica reiniciando ou não abre a porta 123

- Verifique os logs (`docker logs https_to_ntp_relay`). O mais comum é o sync inicial estar falhando.
- Teste a saída HTTPS/DNS do container/host para as fontes:
  ```bash
  docker exec https_to_ntp_relay su-exec chrony curl -sI https://www.google.com | head
  ```
- Verifique se há firewall/proxy bloqueando HTTPS (443) ou DNS.
- Confirme que `TIME_SOURCES` contém URLs com `Date` e que aceitam `HEAD`.

### Container fica `unhealthy`

- O healthcheck exige `chronyc -n tracking` funcionando e sync recente (< `3 × SYNC_INTERVAL`).
- Veja `docker logs https_to_ntp_relay` e procure falhas de sync (`fontes divergentes`, `apenas N fonte(s) válida(s)`).
- Aumente `SAMPLES` ou adicione fontes mais estáveis em `TIME_SOURCES`.
- Se a internet estiver instável, considere aumentar `SYNC_INTERVAL`/`MAX_STALE` com cautela (a hora servida dependerá de uma âncora mais antiga).

### Clientes da LAN não conseguem consultar

- Confirme `NTP_BIND` igual ao IP da LAN do host e a porta publicada (`docker compose ps` / `ss -lunp | grep 123`).
- Confirme que a sub-rede do cliente está em `NTP_ALLOW` (o `chrony` só responde a redes com `allow`).
- Lembre que o Docker ignora ufw/firewalld ao publicar portas: restrinja via `NTP_BIND` ou regras próprias.
- Verifique se a rede do cliente permite UDP 123 de saída.

### Sync rejeitado por dispersão alta

- Mensagem `fontes divergentes (... > ...ms)` indica que as fontes não concordam. Pode ser relógio errado em uma fonte, latência muito assimétrica ou bloqueio/inspeção TLS.
- Remova a fonte problemática de `TIME_SOURCES` e mantenha pelo menos `MIN_SOURCES` fontes confiáveis.
- Só aumente `MAX_SPREAD_MS` se entender o risco.

### Hora servida deslocada após algum tempo

- Pode ser deriva do oscilador do host ou um salto do relógio de parede do host; o próximo sync corrige se o erro passar de `STEP_THRESHOLD_MS`.
- Reiniciar o container força um novo sync inicial.
- Para diagnosticar, compare a âncora nos logs com a hora de um cliente NTP e verifique `chronyc -n tracking`.

### `docker compose up` falha ao reservar a porta

- Outro serviço já usa `123/udp` no host. Pare-o ou ajuste `NTP_BIND`/mapeamento.

---

## Licença

Este projeto está licenciado sob a **Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International (CC BY-NC-SA 4.0)** — veja o texto completo em [`LICENSE`](LICENSE).

Em resumo:

- **Uso não comercial permitido:** você pode usar, estudar, modificar e redistribuir o projeto para fins não comerciais.
- **Créditos obrigatórios:** qualquer cópia, distribuição ou obra derivada deve manter a atribuição ao autor original (`veckia9x`) e indicar se foram feitas alterações.
- **Compartilhamento igual (ShareAlike):** alterações e obras derivadas devem ser distribuídas sob esta mesma licença (CC BY-NC-SA 4.0), preservando a restrição de uso não comercial.
- **Uso comercial:** não é permitido sem autorização prévia do detentor dos direitos autorais.
- **Sem garantias:** o software é fornecido como está.

O texto acima é apenas um resumo informativo; em caso de dúvida, prevalece o texto integral da licença em [`LICENSE`](LICENSE).

## Aviso de uso de IA

Este projeto (código, scripts, configurações e documentação) foi criado com auxílio de ferramentas de IA generativa. Revise o conteúdo com atenção, teste em seu ambiente e valide o comportamento antes de utilizá-lo em produção ou em redes críticas. Os autores não se responsabilizam por danos decorrentes do uso deste material.
