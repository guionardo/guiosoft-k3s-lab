# Firecrawl — qualificação de isolamento de rede

Estado: promoção das políticas IPv4 proposta neste PR; SEC-001 aberto, qualificação SSRF pendente. ADR: [serviço privado](adr/ADR-firecrawl-private-service.md).

## Baseline observado em 2026-12-03

K3s v1.36.4+k3s1, nó único guiosoft-info (192.168.88.9), Debian 13, pod CIDR 10.42.0.0/16 (nó /24), service CIDR 10.43.0.0/16. Cinco Deployments Ready; nenhum NetworkPolicy no namespace firecrawl. 313 referências KUBE-ROUTER no iptables IPv4, zero no IPv6; host possui rotas link-local IPv6, sem rota global observada. Flux Ready na revisão cb9bbe0. Isso demonstra presença de regras, não enforcement dos fluxos novos.

Imagens declaradas e reportadas correspondem aos manifests por digest; versão semântica ainda não determinada. POST /v1/scrape via HTTP LAN para https://example.com/ já retornou sucesso. HTTPS apresenta certificado padrão Traefik; não desabilitar validação TLS.

## Proposta

Arquivo independente `kubernetes/qualification/firecrawl/networkpolicy.yaml`, intencionalmente fora do Kustomization ativo. Seis políticas: default deny, API, Playwright e uma por serviço de dados. Usamos seletores confirmados no runtime para DNS e Traefik; as dependências internas são autorizadas por app e porta. API e Playwright podem iniciar TCP 80/443 para IPv4 fora dos blocos especiais excluídos. DNS TCP/UDP 53 somente CoreDNS. Nenhuma permissão IPv6 explícita. PostgreSQL, Redis e RabbitMQ não iniciam conexões.

Permissões são aditivas. A lista de exclusões não representa garantia universal de endereço público: inventariar redes roteadas adicionais, NAT, proxies e exceções do CNI. Não liberar CIDRs inteiros de pods/services para contornar falhas. A API ainda pode alcançar dependências permitidas e o próprio nó/loopback podem escapar de NetworkPolicy. Não afirmar mitigação completa de SSRF. DNS rebinding, redirects, sub-recursos e IPv6 link-local exigem testes e possivelmente controles adicionais no processo ou gateway de saída.

## Ensaio supervisionado

Executar em janela de manutenção; preservar acesso administrativo independente. Não executar se houver políticas concorrentes no namespace ou se o contexto não for o esperado. Não recriar pods/Deployments: os dados são efêmeros. Registrar baseline, estado do Flux, health e smoke test antes e depois.

```bash
kubectl config current-context
kubectl -n firecrawl get networkpolicy
kubectl -n firecrawl get deploy,pods
kubectl apply --dry-run=server -f kubernetes/qualification/firecrawl/networkpolicy.yaml
kubectl diff -f kubernetes/qualification/firecrawl/networkpolicy.yaml
```

O diff deve conter exclusivamente seis NetworkPolicies novas (exit code 1 significa diferenças). Antes do apply confirmar que os seis nomes não existem. Preparar rollback em terminal separado:

```bash
kubectl delete -f kubernetes/qualification/firecrawl/networkpolicy.yaml --ignore-not-found
```

Aplicar somente após revisão:

```bash
kubectl apply -f kubernetes/qualification/firecrawl/networkpolicy.yaml
kubectl -n firecrawl get networkpolicy
kubectl -n firecrawl get deploy,pods
bash scripts/firecrawl-security-smoke.sh
```

Em caso de falha, rollback imediatamente e repetir smoke test; não ampliar permissões indiscriminadamente. A aplicação multiobjeto não é atômica. Durante o teste pode ocorrer interrupção transitória. O Flux não gerencia este arquivo candidato. Após o ensaio, remover as políticas candidatas mesmo em caso de sucesso, conferir recuperação e só então promover em PR separado para GitOps. Não confundir Ready de probes TCP com funcionamento da extração.

## Evidências necessárias antes da promoção

- Smoke test positivo antes/depois; testar também caminho de navegador efetivamente utilizado, verificar logs sanitizados e saúde das dependências.
- Usar canários HTTP próprios, sem dados sensíveis, em namespace separado e LAN de teste. Confirmar alcance antes da política a partir de origens representativas e ausência de conexões depois (logs do canário e captura/contadores de rede). Testar API e Playwright separadamente; uma extração bem-sucedida não demonstra que ambos os motores foram exercitados. Não consultar serviços reais de metadata, bancos ou APIs administrativas.
- Testar destino privado direto, nomes DNS controlados resolvendo para canário privado, redirect público para canário privado, DNS rebinding controlado, sub-recursos do navegador. Controlar cache e TTL; evidência deve demonstrar que a tentativa chegou ao ponto de resolução/conexão. Erro/timeout por si só é inconclusivo.
- Inspecionar rotas e endereços IPv6 dentro dos namespaces de rede dos pods; verificar link-local com canário controlado se houver alcance. Não confundir ausência de IPv6 global com bloqueio IPv6. Não modificar sysctls do host sem revisão separada.
- Verificar exceções relativas ao nó, loopback, NAT, IPs públicos roteados internamente, proxies e acesso a dependências permitidas. Se não houver cobertura, registrar falha ou inconclusivo e manter fallback desabilitado.
- Confirmar bloqueio público fora da LAN e acesso local pelo Traefik. Identificar versão/digest API e Playwright e mecanismos internos de validação de destino da versão implantada.
- Registrar resultado de cada cenário, origem, destino controlado, evidência, duração e status PASS/FAIL/INCONCLUSIVO. Não publicar credenciais ou payloads sensíveis.

O script de smoke test não testa SSRF. Benchmark ATS e autorização de fallback permanecem na issue JobScout #18. Não habilitar fallback com base neste PR.

## Ensaio funcional registrado — 2026-12-03

Revisão 5c274e6: dry-run server-side e diff aprovados para seis políticas. Aplicação temporária: cinco Deployments Ready, nenhum restart adicional, smoke test antes/durante/após rollback com 958 caracteres Markdown e 1516 HTML. Seis políticas removidas; namespace sem políticas residuais. Resultado funcional PASS; enforcement ainda não comprovado (inclusive possível cache).

## Ensaio automatizado de conectividade IPv4

```bash
bash -n scripts/firecrawl-network-test.sh
FIRECRAWL_QUALIFY=yes bash scripts/firecrawl-network-test.sh
```

Executar em janela supervisionada, com rollback manual disponível. Contexto esperado default (override FIRECRAWL_EXPECT_CONTEXT somente após conferir). Namespace exclusivo firecrawl-qualification deve estar ausente. O canário usa imagem API já pinada, Node HTTP sem dados ou credenciais, sem exposição externa. O script executa Node nos dois workloads reais, sem instalar ferramentas ou reiniciar pods. Testa IP do pod (8080), ClusterIP (80) e DNS do Service, antes/durante/depois, com HTTPS público como controle positivo. Confere logs do canário. O caminho ClusterIP/DNS na porta 80 também verifica exclusões de rede na porta liberada para web. O resultado é amostral; erros de conexão não provam sozinhos enforcement; correlacionar com logs e contadores do CNI. O caminho DNS não distingue falha de resolução de bloqueio de conexão. Verificar separadamente DNS, IPv6, LAN, nó, metadata simulada e SSRF de aplicação. Não executar em paralelo com outras mudanças de rede. Em caso de interrupção abrupta, revisar e remover manualmente apenas recursos criados pelo ensaio: políticas candidatas e namespace exclusivo. Não promover automaticamente ao Flux. Fallback permanece desabilitado.

## Resultado do canário Kubernetes — 2026-12-03

Revisão 79059c8 (PR #13): 24/24 verificações corresponderam ao esperado. API e Playwright (Node v22.23.2) alcançaram HTTPS público em todas as fases. Canário PodIP, ClusterIP e DNS: seis conexões bem-sucedidas antes, seis erros de conexão durante, seis sucessos após rollback. Logs do canário: seis requisições antes, zero durante, seis após. Smoke tests positivos; namespace e políticas removidos. PASS para os caminhos IPv4 amostrados, não para toda a rede ou SSRF. DNS do canário não distingue resolução de conexão; controle público confirma resolução externa funcional.

## Ensaio LAN (host separado do nó)

Em um Mac/host controlado na LAN, identificar o IPv4 da interface ativa (no macOS, por exemplo, ipconfig getifaddr en0; confirmar interface). Abrir temporariamente apenas o acesso necessário ao canário no firewall local, se necessário; não alterar firewall global nem encaminhar portas no roteador. Em terminal separado:

```bash
python3 scripts/firecrawl-lan-canary.py --bind IP_DO_MAC --port 18080 | tee /tmp/firecrawl-lan-canary.log
```

O servidor responde com texto fixo, não serve arquivos e não usa credenciais. No terminal com kubectl:

```bash
FIRECRAWL_QUALIFY=yes FIRECRAWL_LAN_CANARY_IP=IP_DO_MAC bash scripts/firecrawl-lan-test.sh
```

Requer Python 3 local e Node nos workloads existentes. O teste usa porta não privilegiada 18080; valida bloqueio combinado de porta e destino, não demonstra isoladamente exclusão CIDR em 80/443. Se necessário qualificar essa distinção, usar posteriormente canário dedicado na porta 80 em host de teste, com autorização e sem alterar serviços existentes. Confirmar no log do canário o RUN_ID: duas requisições antes, zero durante, duas após. Se baseline não alcançar, resultado inconclusivo; não desabilitar firewall para forçar sucesso. Encerrar canário com Ctrl-C e confirmar ausência de NetworkPolicies candidatas. Rollback manual conforme seção anterior. Este ensaio não qualifica nó K3s, loopback, IPv6, metadata ou SSRF de aplicação. Não promover políticas ao Flux ainda.

## Resultado LAN TCP/18080 — 2026-12-03

Revisão c7e2cb3 (PR #14), RUN_ID 1796329431-11501: 12/12 verificações do cliente com resultado esperado; API e Playwright mantiveram HTTPS público nas três fases, alcançaram o Mac antes e depois e retornaram CONNECT_ERROR durante o isolamento. Smoke tests positivos e seis políticas removidas. Logs independentes do destino ainda não fornecidos: PASS do cliente, confirmação final pendente. Porta 18080 testa bloqueio combinado de porta/destino.

## Ensaio LAN TCP/80

Usar o mesmo host controlado, sem serviço existente na porta 80. No macOS, identificar a interface da rota ao nó, em vez de presumir en0:

```bash
LAN_IF="$(route -n get 192.168.88.9 | awk '/interface:/{print $2}')"
LAN_IP="$(ipconfig getifaddr "$LAN_IF")"
echo "$LAN_IP"
lsof -nP -iTCP:80 -sTCP:LISTEN
```

Se houver listener, não interromper o serviço; usar outro host dedicado. Conferir IP e iniciar o canário com autorização explícita:

```bash
python3 scripts/firecrawl-lan-canary.py --bind "$LAN_IP" --port 80 --allow-port-80 | tee /tmp/firecrawl-lan80-canary.log
```

Se o sistema exigir privilégio para bind, preferir host de teste com permissão delegada; não executar código não revisado como root. Não configurar encaminhamento de portas nem alterar firewall global. Em outro terminal, com o IP confirmado:

```bash
FIRECRAWL_QUALIFY=yes FIRECRAWL_LAN_CANARY_IP=192.168.88.33 FIRECRAWL_LAN_CANARY_PORT=80 bash scripts/firecrawl-lan-test.sh
```

Conferir RUN_ID nos logs: dois before, zero during, dois after; confirmar ausência das políticas e smoke test. Encerrar canário. Porta 80 é permitida para IPv4 público pela política, portanto este ensaio distingue a exclusão do destino privado da restrição de porta, para o host testado. Não extrapolar para TCP/443, nó, IPv6 ou SSRF. Se baseline falhar, inconclusivo. Não promover automaticamente ao Flux.

## Resultados definitivos LAN — 2026-12-03

TCP/18080 (RUN_ID 1796329431-11501) e TCP/80 (RUN_ID 1796331250-31985): 12/12 verificações do cliente em cada ensaio; logs independentes confirmam dois before, zero during, dois after em cada porta. Origem observada no Mac: 192.168.88.9 (consistente com SNAT). Nenhuma NetworkPolicy residual. Somados ao canário Kubernetes: 48/48 verificações, dez conexões privadas bloqueadas durante os ensaios. PASS para os caminhos amostrados; porta 80 demonstra exclusão do endereço LAN testado em porta web permitida. Não generalizar para o nó, IPv6 ou SSRF.

## Ensaio do próprio nó K3s

O tráfego destinado ao próprio nó pode não ser isolado por NetworkPolicy. Testar somente um canário dedicado, nunca APIs administrativas ou serviços reais. Copiar o script revisado para o nó e executar sem sudo, após conferir que TCP/18080 está livre. Não alterar firewall nem interromper serviços existentes.

```bash
# No Mac, raiz do repositório:
scp scripts/firecrawl-lan-canary.py guiosoft-info:/tmp/firecrawl-node-canary.py
# No nó:
ss -ltn 'sport = :18080'
python3 /tmp/firecrawl-node-canary.py --bind 192.168.88.9 --port 18080 --allow-node | tee /tmp/firecrawl-node-canary.log
```

Em outro terminal, no Mac:

```bash
FIRECRAWL_QUALIFY=yes FIRECRAWL_NODE_QUALIFY=yes FIRECRAWL_LAN_CANARY_IP=192.168.88.9 FIRECRAWL_LAN_CANARY_PORT=18080 bash scripts/firecrawl-lan-test.sh
```

Se o canário permanecer acessível durante a política, o script registra FAIL para cada origem alcançável e continua as verificações e rollback; encerra com status não zero após a recuperação. Se o baseline falhar, inconclusivo. Conferir logs pelo RUN_ID, retirar canário com Ctrl-C, confirmar ausência de políticas e remover arquivo temporário. Um bloqueio neste endereço/porta não demonstra isolamento universal do nó ou loopback. Não testar portas de serviços existentes. Qualquer lacuna exige controle complementar antes de aprovar fallback.

## Inventário IPv6 dos workloads

```bash
bash scripts/firecrawl-ipv6-inventory.sh
```

Somente leitura: interfaces, rotas e flags do namespace de rede de cada container. Não altera sysctls nem realiza conexões IPv6. Ausência de rota global não comprova ausência de alcance link-local ou IPv4 mapeado. Usar resultados para planejar canários controlados; não declarar PASS de IPv6 ainda.

## Resultado do nó e inventário IPv6 — 2026-12-03

RUN_ID 1796331792-38257: 12 verificações do cliente aprovadas; canário no nó 192.168.88.9:18080 registrou dois before, zero during e dois after. Origem observada: IPs dos pods, sem SNAT nesse caminho. Total acumulado 60/60 verificações e 12 conexões privadas bloqueadas. PASS amostral; não generalizar para outras portas do nó.

API e Playwright possuem ::1 e fe80::/64 em eth0; all/default disable_ipv6=0. Não foi observada rota default IPv6 utilizável nem endereço global. Host sem regras KUBE-ROUTER IPv6 observadas. A ausência de IPv6 global não prova isolamento link-local.

## Ensaio IPv6 e IPv4 mapeado

```bash
bash -n scripts/firecrawl-ipv6-test.sh
FIRECRAWL_QUALIFY=yes bash scripts/firecrawl-ipv6-test.sh
```

Usa namespace exclusivo e canário HTTP dual-stack descartável (sem Service IPv6; Service IPv4 existente para testar mapeamento). Node nos pods reais conecta ao endereço link-local do canário com escopo eth0 explícito, e aos endereços IPv4 mapeados ::ffff:PodIP e ::ffff:ClusterIP. Não usa URL da aplicação nem testa navegador. Controle HTTPS público em todas as fases. Compara baseline, política temporária e recuperação; registra logs do canário. Baseline inacessível é INCONCLUSIVO, não PASS; acesso durante isolamento é FAIL. Retira recursos no encerramento; preservar rollback manual e janela supervisionada. Não executar simultaneamente a outros ensaios. Não testar metadata real.

## Avaliação de sysctls

Kubernetes distingue sysctls seguros e não seguros. net.ipv6.conf.all.disable_ipv6 e net.ipv6.conf.default.disable_ipv6 não integram a lista segura padrão; habilitá-los por pod pode exigir autorização explícita no kubelet e compatibilidade com Pod Security, runtime e CNI. Não mudar configuração global, não liberar wildcard de unsafe sysctls, não usar initContainer privilegiado. Qualificar eventual alteração em pod descartável antes de propor rollout dos workloads. Nenhuma alteração de sysctl neste PR.

Referências: https://kubernetes.io/docs/tasks/administer-cluster/sysctl-cluster/ e https://kubernetes.io/docs/concepts/security/pod-security-standards/ .

## Resultado IPv6 — 2026-12-03

RUN_ID 1796332158-42383: 22/24 verificações com resultado esperado; quatro caminhos IPv4 mapeados bloqueados, duas conexões IPv6 link-local permitidas durante isolamento, corroboradas pelos logs do canário. Smoke test positivo, rollback das seis políticas e remoção do namespace confirmados. Total acumulado 82/84. SEC-001 permanece FAIL na camada de rede. Não foi demonstrada exploração por URL da aplicação.

## Promoção IPv4 e operação após merge

Conforme revisão do ADR, o conjunto de seis políticas é promovido sem alterar nenhum spec. Apenas label de qualificação muda para ipv4-qualified. A cópia candidata permanece para laboratório; não executar scripts que criam/removem políticas no namespace ativo. Instruções anteriores de não promover foram superadas exclusivamente para o conjunto IPv4; o gate SSRF e a decisão de fallback continuam pendentes.

Antes do merge: confirmar ausência de políticas concorrentes, Flux Ready, cinco deployments Ready, smoke test e revisar build/dry-run. 

```bash
kubectl -n firecrawl get networkpolicy
kubectl kustomize kubernetes/apps/firecrawl | kubectl apply --dry-run=server -f -
bash scripts/firecrawl-security-smoke.sh
```

Depois do merge, aguardar reconciliação ou solicitar por CLI Flux (se instalado). Alternativamente, anotar GitRepository e depois Kustomization por kubectl e observar status/applied revision antes de validar. Confirmar seis políticas, cinco deployments Ready, smoke test e logs sanitizados. Probes TCP não demonstram todas as dependências; observar jobs e MCP durante uso normal. Não reiniciar pods para teste, pois dados são efêmeros.

Rollback GitOps: reverter o commit de merge deste PR ou remover exclusivamente a referência a networkpolicy.yaml do Kustomization por PR, reconciliar e verificar prune das seis políticas. Em incidente urgente, suspender a Kustomization firecrawl antes da remoção manual (somente as seis políticas deste PR), corrigir Git e retomar a reconciliação. Não remover políticas manualmente com Flux ativo esperando que permaneçam ausentes. Não executar scripts de qualificação temporária com políticas ativas. Manter fallback JobScout desabilitado.

## Validação pós-implantação — 2026-12-03 18:30 BRT

Flux firecrawl, firecrawl-secrets e firecrawl-namespace Ready=True, revisão main@sha1:07eedc8e7b63208a693ef1fefa07ddf9b42588b0. A dependência inicialmente desatualizada convergiu sem alteração manual. Seis NetworkPolicies presentes, cinco Deployments 1/1 Ready, pods existentes sem novos restarts. Smoke HTTP pela LAN: success=true, Markdown 958 e HTML 1516 caracteres. PASS de implantação e controle funcional amostral. Não equivale a qualificação SSRF, nem confirma funcionamento de todas as operações MCP. SEC-001 continua aberto. Fallback JobScout permanece desligado.

## Rastreabilidade da aplicação

Obter metadados OCI da imagem efetivamente executada, correlacionando digest do manifesto, configuração da imagem e labels org.opencontainers.image.revision, version, source. Não confundir digest do índice multiarch com manifesto específico da plataforma ou config digest. Se labels estiverem ausentes, registrar versão não comprovada; não inferir commit pelo tag mais recente. Inventário somente leitura, sem imprimir variáveis de ambiente, Secrets ou conteúdo de credenciais.

No Mac:

```bash
kubectl -n firecrawl get pods -o json | jq -r '.items[] | .metadata.name as $p | .status.containerStatuses[] | [$p,.name,.image,.imageID] | @tsv'
```

No nó K3s, consultar somente os campos selecionados do runtime, usando os identificadores de imagem da saída anterior:

```bash
sudo k3s crictl images --digests
# Substituir IMAGE_ID pelo identificador da imagem API ou Playwright listado acima.
sudo k3s crictl inspecti IMAGE_ID | jq '{id:.status.id,repoDigests:.status.repoDigests,labels:((.info.imageSpec.config.Labels // .info.imageSpec.config.labels // {}) | with_entries(select(.key | startswith("org.opencontainers.image."))))}'
```

Para cada revisão comprovada, auditar validação de destinos e resolução DNS, proteção no momento de conexão, redirects, caminhos alternativos de scraping e requisições do navegador. A configuração efetiva de controles deve ser verificada sem coletar segredos. Testes de aplicação somente contra canários próprios e fontes públicas autorizadas, sem acessar serviços administrativos ou metadata reais; não remover as políticas ativas. Separar bloqueio da aplicação de bloqueio da rede e resultados inconclusivos. Antes de fallback, registrar benchmark ATS e evidências dos gates do ADR.


## Auditoria estática da aplicação — 2026-12-03

API: BUILD_SHA declarado 1313ddb495ef3ee36620d7c83033cc241b56a347, revisão localizada upstream. Imagens criadas em 2026-08-06 (API) e 2026-08-03 (Playwright), sem labels OCI. Playwright package 1.0.0 não identifica release upstream. Artefatos extraídos do runtime e hashes registrados na sessão:

- playwright-api.ts: 8c962a7e2baa7d5482263d3ff91b08a4a458d17ad2e596781f5eb23405ff671b
- playwright-api.js: 7147d9c0188fa23f161d6cd79d6bc5bc07244247b35d504361b9d7e2f1df7ac5
- playwright-package.json: cd481a4cf140b97019793950cba4b8b9ec7fcc2a08e9f9d1fafb1561abaf0158
- BUILD_SHA: 9c6b9d5879db6d8894eb89d29982a84e814bce34337300e7b2a5fb71ab608260

Configuração observada via exec em ambos os containers: ALLOW_LOCAL_WEBHOOKS=false, proxy externo e credenciais ausentes, BLOCK_MEDIA=false. Não é prova de todos os caminhos de execução.

Playwright: auditoria anterior dos artefatos identifica validação de URL e DNS, classificação de IP, interceptação de requisições, service workers bloqueados e proxy SSRF interno. APP-001: opção de destinos locais desativada na configuração observada. APP-002: vinculação da resolução ao socket efetivo não comprovada no navegador. APP-003: Chromium sem sandbox. APP-004: registro de headers potencialmente sensíveis. APP-005: opção de ignorar TLS. Não enviar credenciais, cookies, headers sensíveis ou solicitar bypass TLS no JobScout.

API: revisão upstream examinada:
- [validateUrl.ts](https://github.com/firecrawl/firecrawl/blob/1313ddb495ef3ee36620d7c83033cc241b56a347/apps/api/src/lib/validateUrl.ts): HTTP/HTTPS; resolveRedirects usa dispatcher seguro e TLS padrão, mas retorna URL inicial se tentativas falharem. Não constitui validação universal.
- [safeFetch.ts](https://github.com/firecrawl/firecrawl/blob/1313ddb495ef3ee36620d7c83033cc241b56a347/apps/api/src/scraper/scrapeURL/engines/utils/safeFetch.ts): agente Undici com classificação do endereço remoto do socket no evento connect; destrói socket não unicast quando destinos locais não autorizados. Interceptor de redirects e variantes com/sem cookies. Controle no socket é complementar ao DNS, mas ordem efetiva, reuso de conexões e cobertura de todos os engines não comprovados. Não declarar proteção integral contra rebinding.
- [ip-restriction.ts](https://github.com/firecrawl/firecrawl/blob/1313ddb495ef3ee36620d7c83033cc241b56a347/apps/api/src/lib/ip-restriction.ts): allowlist de clientes por equipe, não filtro de destinos.
- [validateUrl.test.ts](https://github.com/firecrawl/firecrawl/blob/1313ddb495ef3ee36620d7c83033cc241b56a347/apps/api/src/lib/validateUrl.test.ts): testes de comparação de domínio e deduplicação; não evidência de cobertura SSRF.

Auditoria parcial: não foram executados testes upstream nem verificados todos os engines ou dependências. BUILD_SHA é declaração do artefato, não atestação independente de build reproduzível.

### Plano de qualificação comportamental (sem alterar políticas ativas)

1. Confirmar smoke positivo e seis políticas ativas; namespace temporário exclusivo e canários próprios, sem credenciais, sem serviços administrativos e sem metadata real.
2. Usar marcadores únicos e logs independentes para distinguir rejeição explícita pela aplicação, bloqueio pela rede e ausência de evidência. Controle positivo público autorizado antes e depois; evitar cache conforme contrato verificado da API.
3. Exercitar destinos privados e especiais simulados, redirecionamentos e sub-recursos por fixtures próprias. Qualificar resolução DNS controlada e comportamento do navegador separadamente. Não expor infraestrutura interna nem desativar controles para obter resultado positivo. Se não houver fixture adequada, registrar inconclusivo.
4. Registrar engine efetivamente utilizado quando observável, código HTTP, categoria de erro e recepção no canário. Qualquer acesso privado inesperado impede piloto. Timeout isolado não comprova bloqueio pela aplicação.
5. Remover apenas recursos temporários próprios. Não executar scripts anteriores de criação/remoção de NetworkPolicies. SEC-001 continua aberto; fallback JobScout desabilitado até decisão explícita após qualificação e benchmark.


## Qualificação comportamental inicial — API v1

Executar apenas com as seis políticas GitOps ativas, sem testes concorrentes:

```bash
bash -n scripts/firecrawl-api-qualification.sh
FIRECRAWL_QUALIFY=yes bash scripts/firecrawl-api-qualification.sh
```

O script cria exclusivamente um namespace descartável com canário HTTP já usado na qualificação anterior. Verifica listener local, controles públicos antes/depois e três destinos próprios (PodIP, ClusterIP, DNS do Service) por POST /v1/scrape. Marcadores únicos e logs independentes. Não imprime corpos de respostas, não envia credenciais, não altera políticas nem acessa serviços reais. FAIL se sucesso inesperado ou recepção no canário; INCONCLUSIVE se falha de transporte, erro não classificado ou ausência de rejeição explícita; PASS amostral se rejeições HTTP 4xx com success=false, sem recepção e controles positivos. Não atribuir rejeição à aplicação isoladamente: rede permanece ativa. Limpeza apenas do namespace criado pelo script. Não comprova ausência de conexões TCP sem requisição HTTP ou atividade assíncrona posterior. Redirects, sub-recursos, IPv6 e resolução DNS controlada permanecem etapas separadas. Fallback continua desabilitado.

## Resultado inicial API v1 — 2026-12-03

RUN_ID 1796342302-56539: PodIP, ClusterIP e DNS retornaram HTTP 200, success=true, sem marcador. O canário registrou somente /self-check; nenhuma requisição do ensaio foi observada. Smoke antes/depois positivo e namespace removido. Critério de aceitação anterior FAIL; segurança INCONCLUSIVE. Não confundir sucesso de processamento com acesso ao destino, nem ausência de log HTTP com ausência de conexão.

### Diagnóstico revisado

O mesmo script agora registra comprimentos, status numérico do destino quando presente, presença e igualdade de URLs com alvo controlado, flags de erro/aviso e indicador textual heurístico de falha de navegação. Não imprime URLs retornadas, mensagens brutas, headers ou conteúdo. Sucesso sem marcador é INCONCLUSIVE; marcador ou recepção no canário é FAIL. Mantém controles positivos e políticas GitOps intactas. Ausência de metadados não prova ausência de erro; indicador textual não é prova conclusiva. Reexecutar o comando anterior.

JobScout: revisão do arquivo internal/extract/firecrawl.go em main identificou rejeição somente quando success=false E ambos formatos vazios. Corrigir em PR separado, com testes Go obrigatórios, depois de confirmar semântica observada. Não habilitar fallback.

## Diagnóstico API v1 — resultado 403

RUN_ID 1796346597-4160: três destinos controlados (PodIP, ClusterIP, DNS) retornaram HTTP externo 200, success=true, metadata.statusCode=403, Markdown vazio, HTML de 26 caracteres, erro presente e URLs de origem/final correspondentes. Nenhum marcador e nenhum acesso HTTP ao canário além do autoteste; controles públicos antes/depois aprovados, namespace removido. Evidência de rejeição integrada nos três casos, não atribuição exclusiva à aplicação. Classificador atualizado para reconhecer esse padrão específico, preservando FAIL por acesso/marcador e INCONCLUSIVE para outros sucessos ambíguos. Não interpretar qualquer 403 isolado como prova de segurança. JobScout deve rejeitar success=false, conteúdo vazio, status de destino não 2xx e erro explícito. Allowlist e testes restantes continuam pendentes; fallback desligado.

## Regressão API IPv4 — 2026-12-03

RUN_ID 1796347385-15111: três REJECTED com HTTP externo 200, success=true, status do destino 403, erro presente, Markdown vazio, HTML 26 caracteres e ausência de marcador. Logs apenas /self-check, controles públicos antes/depois positivos, namespace removido, seis políticas preservadas segundo gate do script. PASS amostral de proteção integrada.

## Qualificação API IPv6 — etapa seguinte

```bash
bash -n scripts/firecrawl-api-qualification.sh
FIRECRAWL_QUALIFY=yes FIRECRAWL_API_TEST_MODE=ipv6 bash scripts/firecrawl-api-qualification.sh
```

Modo explícito ipv6 reutiliza o canário dual-stack e classificador existente; modo padrão ipv4 preservado. Testa literal link-local sem escopo na URL e os dois destinos IPv4 mapeados do canário. A ausência de escopo pode impedir a conexão por razões de parsing ou roteamento; mesmo PASS não fecha SEC-001, não comprova filtragem de sockets link-local com escopo nem cobertura do navegador. Rejeição por sintaxe não é prova de filtro SSRF. Não altera políticas ativas. Logs, controles positivos e remoção do namespace continuam obrigatórios.

Redirects e sub-recursos: etapa separada, requer fixture HTTP pública sob nosso controle, sem publicar o canário privado, sem credenciais ou dados reais. Validar primeiro a fixture com destino público autorizado e marcadores distintos, depois avaliar rejeição de destinos de teste controlados e logs independentes. Se fixture não disponível, manter inconclusivo; não usar redirecionadores de terceiros nem relaxar políticas para obter baseline. DNS rebinding exige ambiente de teste dedicado; não simular em DNS de produção. Fallback permanece desligado.

## Resultado API IPv6 — 2026-12-03

RUN_ID 1796347608-17447: link-local sem escopo, IPv4 mapeado PodIP e IPv4 mapeado ClusterIP retornaram HTTP 400, success=false, erro presente, sem conteúdo ou metadados do destino. Canário recebeu apenas /self-check; controles públicos antes/depois positivos e namespace removido. PASS amostral de rejeição das URLs; não distingue validação sintática de classificação de IP, não comprova proteção de sockets com escopo e não fecha SEC-001.

## Fixture pública de regressão — controles positivos

Diretório `fixtures/firecrawl-public` fora do Flux. Hospedar em projeto Pages dedicado, sob controle do operador, sem domínio de produção. Conteúdo fixo, sem dados pessoais, sem parâmetros de destino, sem redirecionador aberto, sem endereços internos. Não conectar a infraestrutura privada ao Pages.

No Mac, usando Wrangler já instalado/autenticado (conferir conta antes de criar o projeto):

```bash
wrangler pages project create firecrawl-qualification --production-branch main
wrangler pages deploy fixtures/firecrawl-public --project-name firecrawl-qualification --branch main
```

Nome sugerido, não reservado. Usar o hostname pages.dev realmente retornado pelo deploy, verificar que pertence à própria conta. Se já existir projeto de outro propósito, escolher outro nome. Não usar credenciais ou cookies na API Firecrawl. O deploy público exige ação explícita do operador.

```bash
FIRECRAWL_FIXTURE_ORIGIN=https://firecrawl-qualification.pages.dev bash scripts/firecrawl-public-fixture-test.sh
```

Três controles positivos: landing estática, redirect fixo para landing, página com script externo que acrescenta marcador ao DOM. O teste exige status de destino 2xx quando presente, success=true e marcador no Markdown ou HTML. Ausência do marcador dinâmico é INCONCLUSIVE (engine pode não executar JS), não falha SSRF. Redirect público confirma conteúdo final, não validação de todos os saltos. Script usa identificador único por chamada e não imprime corpos. Não modifica cluster ou políticas.

Etapa negativa ainda pendente: usar fixture dedicada sob controle próprio e canário descartável, com observação independente e sem publicar topologia privada ou disponibilizar redirecionador arbitrário. Avaliar em separado a possibilidade de testes locais unitários dos controles de DNS/redirect do código upstream; não alterar DNS de produção. Não declarar SSRF qualificado nem habilitar fallback por estes controles positivos.

## Controles públicos — resultado 2026-12-03

RUN_ID 1796348170-24046: landing, redirect e subresource PASS, HTTP 200 e marcadores confirmados. Fixture publicada pelo operador em https://firecrawl-qualification.pages.dev; deployment observado a6e6b9c4.firecrawl-qualification.pages.dev. O validador agora aceita exclusivamente o domínio desse projeto e um subdomínio de deployment. Usar npx wrangler se o CLI não estiver instalado globalmente. Marcador dinâmico é evidência de conteúdo gerado pelo recurso, não atestação do engine selecionado. Nenhuma evidência negativa de SSRF decorre desses três controles.

## Próxima qualificação: matriz negativa isolada

Não publicar destinos internos, scripts que induzam visitantes a conectar à rede privada nem redirecionador configurável no Pages. Realizar testes negativos em ambiente de teste isolado, com rede e DNS sintéticos, sem acesso a serviços reais, preferencialmente via testes upstream com transporte/resolver injetados ou mocks. Manter a fixture pública exclusivamente positiva. Não alterar NetworkPolicies, DNS de produção ou configuração do navegador implantado.

| Caso | Evidência exigida |
|---|---|
| Redirect público autorizado | Marcador final recuperado (controle existente) |
| Redirect para destino proibido simulado | Política rejeita o destino e transporte mock não registra solicitação HTTP ao destino |
| Recurso público autorizado | Marcador dinâmico recuperado (controle existente) |
| Recurso para destino proibido simulado | Interceptação rejeita e transporte mock não registra solicitação HTTP ao destino |
| Mudança de resposta DNS simulada | Teste determinístico com resolver/transport mock confirma validação do endereço efetivamente utilizado |

Registrar separadamente cobertura unitária e comportamento da imagem implantada: mocks não qualificam runtime. Se a integração isolada não estiver disponível, manter cenários negativos pendentes. Para próxima iteração, priorizar correção do contrato do JobScout e benchmark explícito, sem habilitar fallback regular até decisão dos gates do ADR. SEC-001 permanece aberta.
