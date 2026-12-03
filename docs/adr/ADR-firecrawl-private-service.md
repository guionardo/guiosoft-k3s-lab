# ADR — Firecrawl como serviço privado do homelab

- Data: 2026-12-03
- Estado: aceito; promoção IPv4 aprovada, qualificação SSRF pendente
- Escopo: Firecrawl no K3s, clientes OpenCode/MCP e JobScout

## Contexto

O Firecrawl foi migrado de Docker Compose para K3s. Desde 2026-09-14, a configuração declarada no Terraform impede o acesso público pelo Cloudflare Tunnel antes da regra wildcard. Clientes da LAN usam DNS split-horizon e acessam o Traefik diretamente. A decisão de hoje torna esse modelo o limite de exposição intencional, não uma restrição temporária.

O serviço processa páginas externas não confiáveis. Restringir quem pode chamar a API não restringe automaticamente os destinos que a API, os workers e o navegador podem acessar.

## Decisão

1. Firecrawl é infraestrutura privada de uso local. Não publicar a API na internet, inclusive por Tunnel, encaminhamento de portas ou regra wildcard. Preservar o bloqueio explícito existente.
2. Clientes autorizados na LAN usam o DNS interno. OpenCode/MCP e JobScout não precisam de um endpoint público. Uma VPN privada poderá ser avaliada futuramente para acesso remoto, sem tornar a API pública.
3. TLS interno com certificado válido e autenticação da API são melhorias independentes. HTTP na LAN é admitido para a qualificação controlada atual, sem transmitir credenciais ou dados sensíveis. Não desativar a verificação TLS dos clientes.
4. Acesso privado não dispensa defesa contra SSRF. Antes de habilitar o fallback do JobScout, demonstrar isolamento de saída e validação de destinos, incluindo DNS rebinding, redirects, IPv4/IPv6 especiais, metadata e sub-recursos do navegador.
5. ATS nativo permanece prioritário. Firecrawl é um provider opcional; configuração do endpoint ou sucesso de um smoke test não constituem autorização para fallback regular.

## Evidência disponível em 2026-12-03

- DNS interno de firecrawl.guiosoft.info resolveu para 192.168.88.9.
- A negociação HTTPS apresentou o certificado padrão autoassinado do Traefik, sem identidade adequada para o hostname; a validação TLS falhou.
- O smoke test sem credenciais via HTTP na LAN, POST /v1/scrape para https://example.com/, retornou success=true, 958 caracteres de Markdown e 1516 de HTML. São tamanhos observados, não constantes de teste.
- O snapshot do Git c05356dd declara cinco Deployments e imagens por digest; não contém NetworkPolicies do Firecrawl. Não foram verificadas as políticas efetivas, os digests em execução ou os controles internos de destino da versão implantada.
- USE_DB_AUTHENTICATION=false consta no ConfigMap. Isso não equivale a uma autorização formal de todos os clientes na LAN.

O sucesso da API comprova compatibilidade funcional do endpoint para o payload testado, não a versão exata do software, nem a segurança do servidor.

## Critérios de qualificação (pendentes)

- Confirmar configuração real do cluster, CIDRs, CNI/controlador de políticas, NetworkPolicies existentes, DNS, proxies e digests em execução.
- Confirmar bloqueio público por teste de fora da LAN, incluindo a precedência da regra explícita sobre o wildcard; confirmar acesso local.
- Definir e qualificar deny-by-default e permissões mínimas por componente: API/workers, Playwright, PostgreSQL/NuQ, Redis, RabbitMQ, DNS e destinos públicos autorizados. Não pressupor que todos os fluxos estão documentados; validar saúde e scrape após mudanças.
- Demonstrar bloqueio contra destinos privados e especiais IPv4/IPv6, DNS rebinding, redirects e requisições de sub-recursos. Usar alvos controlados e observação de conexões, não serviços internos reais nem endpoints reais de metadata. Timeout ou erro de scrape isoladamente não comprovam isolamento.
- Considerar limites de NetworkPolicy (loopback, tráfego do nó, DNAT/SNAT, proxies, exceções do CNI, dependências internas explicitamente permitidas). Avaliar defesa adicional na aplicação ou gateway de egress quando necessário. Restringir acesso à API e credenciais de workloads como camadas complementares.
- Confirmar a API e as imagens efetivamente executadas; registrar evidências e procedimento de rollback antes de mudanças de infraestrutura.
- No JobScout, comparar uma fonte ATS autorizada com seu adaptador nativo quanto a cobertura, correção, latência e taxa de erro. Documentar resultados antes da decisão de habilitar fallback opt-in.

## Consequências

Não instalar VPN ou cert-manager neste momento. A definição de política de rede e os testes ativos exigem qualificação do ambiente real; este ADR não aplica alterações ao cluster. Manter o fallback desabilitado até os gates revisados abaixo. A promoção das políticas IPv4 é uma melhoria independente, não uma autorização de fallback.

Referências:
- [Migração Firecrawl](../firecrawl-migration.md)
- [Configuração Cloudflare](../../terraform/cloudflare/access-firecrawl.tf)
- [Issue JobScout #18](https://github.com/guionardo/jobscout/issues/18)

## Revisão de risco — 2026-12-03

SEC-001: o ensaio IPv6 RUN_ID 1796332158-42383 demonstrou que API e Playwright alcançam um canário link-local mesmo sob as seis políticas candidatas. IPv4 mapeado foi bloqueado nos quatro caminhos testados. Não foi demonstrada exploração pela API HTTP do Firecrawl. O risco não desaparece por o serviço ser privado: páginas externas permanecem não confiáveis.

Decisão: promover o conjunto IPv4 já qualificado como redução de risco; manter SEC-001 aberto no backlog, sem modificar CNI, kubelet, sysctls ou privilégios nesta etapa. A postergação é condicionada a uso exclusivamente privado por operadores confiáveis, sem exposição pública, sem dados sensíveis no scraping e sem entrada arbitrária de URLs pelo JobScout. Não declarar isolamento IPv6 completo. A mitigação da camada de rede IPv6 não é mais pré-requisito absoluto para um futuro piloto restrito; a aceitação definitiva depende de qualificar a aplicação e documentar risco residual. Esta revisão prevalece sobre critérios históricos que exigiam bloqueio IPv6 na rede antes de qualquer piloto.

Antes de habilitar o fallback: identificar versão/imagens e controles SSRF da aplicação, testar destinos controlados privados/especiais, redirects, rebinding e sub-recursos do navegador, incluindo a lacuna link-local quando aplicável; confirmar bloqueio público atual; exigir allowlist de hosts ATS autorizados no JobScout e revalidação de destinos/redirecionamentos no lado que efetivamente realiza conexões. Uma allowlist apenas da URL inicial não é defesa suficiente. Comparar adaptador nativo e Firecrawl em cobertura, correção, latência e erros. Falha de segurança explorável ou evidência insuficiente mantém fallback desligado. Revisar SEC-001 antes de acesso por terceiros, URLs arbitrárias, mudança de topologia, dual-stack ou exposição remota. VPN não elimina esse risco.
