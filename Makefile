SHELL := /bin/bash

.PHONY: help discovery ansible-deps preflight bootstrap tools k3s tailscale tailscale-status kubeconfig-external storage storage-test storage-test-status storage-test-recreate storage-test-placement storage-test-reprovision storage-test-delete backup-create backup-list backup-verify backup-install backup-status backup-run backup-prune backup-inventory restic-test restic-r2-secret restic-r2-install restic-r2-test restic-r2-sync restic-r2-status restic-r2-check restic-r2-maintenance dr-readiness dr-r2-rehearsal dr-r2-export dr-target-init dr-restore observability-install observability-status observability-validate observability-cpu-throttling-audit observability-tracing-install observability-tracing-status observability-logging-install observability-logging-status observability-logging-test observability-grafana observability-grafana-reload observability-grafana-datasources observability-grafana-dashboard-audit otel-go-demo-build otel-go-demo-deploy otel-go-demo-install otel-go-demo-status otel-go-demo-test otel-go-demo-metrics-test otel-go-demo-incident-test otel-go-demo-delete firecrawl-migration-audit firecrawl-k8s-validate firecrawl-k8s-status firewall-audit cluster-status lab-deploy lab-status lab-test lab-delete planetapeia-validate planetapeia-status secrets-test secret-edit secret-view secret-validate secret-apply tf-cloudflare-discovery tf-cloudflare-init tf-cloudflare-fmt tf-cloudflare-validate tf-cloudflare-import tf-cloudflare-plan tf-cloudflare-apply tf-cloudflare-token tf-cloudflare-bootstrap tf-r2-init tf-r2-fmt tf-r2-validate tf-r2-plan tf-r2-apply registry-status registry-validate registry-login ai-hub-build ai-hub-validate ai-hub-status ai-hub-test ai-router-status ai-router-test ai-memory-status ai-memory-test ai-validate ai-status

help:
	@echo "guiosoft-k3s-lab"
	@echo
	@echo "Targets disponíveis:"
	@echo "  make discovery             Executa discovery read-only deste host"
	@echo "  make ansible-check-prod    Dry-run do backup Ansible em produção (sem aplicar)"
	@echo "  make ansible-deps          Instala Ansible e collections necessárias"
	@echo "  make preflight             Valida DNS, Tailscale, portas e serviços preservados"
	@echo "  make bootstrap             Prepara Debian e ferramentas de IaC para K3s"
	@echo "  make tools                 Instala/valida Terraform, SOPS, age, restic e Helm"
	@echo "  make k3s                   Instala/valida K3s, kubectl e local-path dedicado"
	@echo "  make tailscale             Instala/configura o Tailscale como subnet router (rode no host)"
	@echo "  make tailscale-status      Mostra o estado do Tailscale (rode no host)"
	@echo "  make kubeconfig-external   Exibe kubeconfig admin usando o InternalIP do servidor"
	@echo "  make storage               Prepara layout persistente sem mover ou apagar dados"
	@echo "  make storage-test          Cria PVC + Deployment para testar persistência"
	@echo "  make storage-test-status   Mostra PVC/PV/Pod e o marker persistente"
	@echo "  make storage-test-recreate Remove o Pod e valida persistência após recriação"
	@echo "  make storage-test-placement Valida o caminho físico do PVC de teste atual"
	@echo "  make storage-test-reprovision Recria o PVC descartável e valida o path atual"
	@echo "  make storage-test-delete   Remove workload e PVC de teste"
	@echo "  make backup-create         Cria backup local do datastore SQLite + token do K3s"
	@echo "  make backup-list           Lista backups locais e checksums do K3s"
	@echo "  make backup-verify         Reidrata e valida o backup mais recente sem tocar no K3s ativo"
	@echo "  make backup-install        Instala timer systemd, retenção local e sync R2 via Ansible"
	@echo "  make backup-status         Mostra timer e últimas execuções do backup"
	@echo "  make backup-run            Executa a cadeia completa e mostra evidência local/remota"
	@echo "  make backup-prune          Executa manualmente a retenção local configurada"
	@echo "  make backup-inventory      Inventaria PVCs/PVs e caminhos persistentes sem alterar dados"
	@echo "  make restic-test           Valida backup/restore restic em repositório temporário local"
	@echo "  make restic-r2-secret      Cria/atualiza credenciais R2 cifradas com SOPS"
	@echo "  make restic-r2-install     Instala credenciais R2 runtime em /etc/k3s-backup"
	@echo "  make restic-r2-test        Valida round-trip real Restic -> R2 -> restore"
	@echo "  make restic-r2-sync        Envia o backup K3s mais recente e aplica retenção remota"
	@echo "  make restic-r2-status      Lista o snapshot R2 mais recente"
	@echo "  make restic-r2-check       Executa restic check no repositório R2"
	@echo "  make restic-r2-maintenance Aplica retenção/prune e check no repositório R2"
	@echo "  make dr-readiness          Audita pré-requisitos de disaster recovery sem alterar estado"
	@echo "  make dr-r2-rehearsal       Restaura do R2 em staging isolado e valida o artefato K3s"
	@echo "  make dr-r2-export DEST=... Exporta do R2 um par archive/checksum verificado"
	@echo "  make dr-target-init        Marca explicitamente este host como alvo isolado de rehearsal"
	@echo "  make dr-restore FILE=...   Restaura K3s apenas em alvo DR marcado e confirmado"
	@echo "  make observability-install Instala/atualiza Prometheus, Alertmanager e Grafana"
	@echo "  make observability-status  Mostra release, pods, services, PVCs e targets básicos"
	@echo "  make observability-validate Valida Pods/PVCs, targets, alertas e datasources sem alterar estado"
	@echo "  make observability-cpu-throttling-audit Diagnostica CPUThrottlingHigh sem alterar recursos"
	@echo "  make observability-tracing-install Instala Tempo e OpenTelemetry Collector"
	@echo "  make observability-tracing-status Mostra releases/pods/services/PVCs de tracing"
	@echo "  make observability-logging-install Instala Loki e Grafana Alloy"
	@echo "  make observability-logging-status Mostra releases/pods/services/PVCs de logs"
	@echo "  make observability-logging-test Valida ingestão no Loki e correlação por trace_id"
	@echo "  make observability-grafana Abre Grafana via port-forward; use ADDRESS=... para LAN"
	@echo "  make observability-grafana-reload Reinicia Grafana e recarrega provisioning de datasources"
	@echo "  make observability-grafana-datasources Valida Prometheus, Tempo e Loki na API do Grafana"
	@echo "  make observability-grafana-dashboard-audit Audita dashboards Grafana e referências de datasource"
	@echo "  make otel-go-demo-install  Builda, importa no K3s e publica o demo Go instrumentado"
	@echo "  make otel-go-demo-test     Gera trace distribuído e confirma os dois serviços no Tempo"
	@echo "  make otel-go-demo-metrics-test Gera tráfego e valida métricas customizadas no Prometheus"
	@echo "  make otel-go-demo-incident-test Injeta falha temporária no downstream e valida métricas/alerta/log/trace/recuperação"
	@echo "  make otel-go-demo-status   Mostra Deployment, Pod, Service e ServiceMonitor do demo Go"
	@echo "  make otel-go-demo-delete   Remove o demo Go do namespace lab"
	@echo "  make firecrawl-migration-audit Audita o Docker Compose Firecrawl sem imprimir secrets"
	@echo "  make firecrawl-k8s-validate Valida o scaffold Kubernetes Firecrawl sem aplicar recursos"
	@echo "  make firecrawl-k8s-status  Mostra recursos Firecrawl caso o namespace já exista"
	@echo "  make registry-status       Mostra Deployment, PVC, Ingress e Pods do registry"
	@echo "  make registry-validate     Valida ponta a ponta o registry OCI na LAN"
	@echo "  make registry-login        Exibe o comando docker login do registry"
	@echo "  make ai-hub-build          Gera o portal estático (index.html + catalog.json)"
	@echo "  make ai-hub-validate       Valida catálogo, manifests, Terraform e testes offline"
	@echo "  make ai-hub-status         Mostra recursos do portal no namespace ai"
	@echo "  make ai-hub-test           Testa o portal na LAN, o status ao vivo e o bloqueio público"
	@echo "  make ai-router-status      Mostra Deployment, Pod, PVC, Redis, Ingress e Probe do OmniRoute"
	@echo "  make ai-router-test        Testa OmniRoute na LAN (401, login, models, chat) e bloqueio público"
	@echo "  make ai-memory-status      Mostra Deployment, Pod, PVC, Ingress e Probe do memory"
	@echo "  make ai-memory-test        Testa MCP/REST do memory na LAN, auth, round-trip e bloqueio público"
	@echo "  make ai-validate           Valida offline a plataforma AI (alias de ai-hub-validate)"
	@echo "  make ai-status             Mostra recursos, Flux e Firecrawl da plataforma AI"
	@echo "  make firewall-audit        Audita firewall/listeners após K3s sem alterar regras"
	@echo "  make cluster-status        Mostra nodes, pods e services do cluster"
	@echo "  make lab-deploy            Cria namespace e workload de teste"
	@echo "  make lab-status            Mostra recursos do workload de teste"
	@echo "  make lab-test              Testa o Ingress localmente via Traefik"
	@echo "  make lab-delete            Remove o workload de teste"
	@echo "  make planetapeia-validate  Valida o scaffold Kubernetes do Planetapéia sem aplicar recursos"
	@echo "  make planetapeia-status    Mostra recursos do Planetapéia caso o namespace já exista"
	@echo "  make secrets-test          Valida round-trip SOPS + age sem persistir segredo"
	@echo "  make secret-edit FILE=...  Cria/edita Secret Kubernetes cifrado com SOPS"
	@echo "  make secret-view FILE=...  Mostra Secret descriptografado sem gravar plaintext"
	@echo "  make secret-validate FILE=... Valida manifest cifrado via kubectl dry-run"
	@echo "  make secret-apply FILE=... Aplica manifest cifrado sem gravar plaintext"
	@echo "  make tf-cloudflare-discovery Descobre IDs existentes sem imprimir tokens"
	@echo "  make tf-cloudflare-init    Inicializa provider Terraform da Cloudflare"
	@echo "  make tf-cloudflare-fmt     Valida formatação Terraform"
	@echo "  make tf-cloudflare-validate Valida configuração Terraform"
	@echo "  make tf-cloudflare-import  Importa recursos existentes para o state local"
	@echo "  make tf-cloudflare-plan    Mostra plano Cloudflare sem aplicar mudanças"
	@echo "  make tf-cloudflare-apply   Aplica o plano Cloudflare"
	@echo "  make tf-cloudflare-token   Imprime o token do connector do Tunnel (sensível)"
	@echo "  make tf-cloudflare-bootstrap init + import + plan para adotar uma conta existente"
	@echo "  make tf-r2-init            Inicializa stack Terraform dedicada ao bucket R2"
	@echo "  make tf-r2-fmt             Valida formatação da stack R2"
	@echo "  make tf-r2-validate        Valida configuração Terraform do R2"
	@echo "  make tf-r2-plan            Mostra plano do bucket R2 sem aplicar mudanças"
	@echo "  make tf-r2-apply           Cria/atualiza o bucket R2 após revisão explícita do plano"

discovery:
	sudo bash scripts/discovery.sh

ansible-deps:
	sudo apt-get update
	sudo apt-get install -y ansible-core
	cd ansible && ansible-galaxy collection install -r requirements.yml

preflight:
	cd ansible && ansible-playbook -K -i inventory/production.yml playbooks/preflight.yml

bootstrap:
	cd ansible && ansible-playbook -K -i inventory/production.yml playbooks/bootstrap.yml

tools:
	cd ansible && ansible-playbook -K -i inventory/production.yml playbooks/tools.yml

k3s:
	cd ansible && ansible-playbook -K -i inventory/production.yml playbooks/k3s.yml

tailscale:
	cd ansible && ansible-playbook -K -i inventory/production.yml playbooks/tailscale.yml

tailscale-status:
	tailscale status

kubeconfig-external:
	@K3S_EXTERNAL_ADDRESS="$(ADDRESS)" K3S_EXTERNAL_PORT="$(PORT)" bash scripts/kubeconfig-external.sh

storage:
	cd ansible && ansible-playbook -K -i inventory/production.yml playbooks/storage.yml

storage-test:
	kubectl apply -f kubernetes/namespaces/lab.yaml
	kubectl apply -f kubernetes/storage/persistence-test.yaml
	kubectl rollout status deployment/persistence-test -n lab --timeout=120s
	$(MAKE) storage-test-status

storage-test-status:
	kubectl get pvc persistence-test -n lab -o wide
	kubectl get pv -o wide
	kubectl get pods -n lab -l app=persistence-test -o wide
	@POD=$$(kubectl get pod -n lab -l app=persistence-test -o jsonpath='{.items[0].metadata.name}'); \
	  echo "Marker from $$POD:"; \
	  kubectl exec -n lab "$$POD" -- cat /data/marker.txt

storage-test-recreate:
	@OLD_POD=$$(kubectl get pod -n lab -l app=persistence-test -o jsonpath='{.items[0].metadata.name}'); \
	  echo "Deleting $$OLD_POD"; \
	  kubectl delete pod -n lab "$$OLD_POD" --wait=true; \
	  kubectl wait -n lab --for=condition=Ready pod -l app=persistence-test --timeout=120s; \
	  NEW_POD=$$(kubectl get pod -n lab -l app=persistence-test -o jsonpath='{.items[0].metadata.name}'); \
	  echo "Recreated as $$NEW_POD"; \
	  kubectl exec -n lab "$$NEW_POD" -- cat /data/marker.txt

storage-test-placement:
	@PV=$$(kubectl get pvc persistence-test -n lab -o jsonpath='{.spec.volumeName}'); \
	  test -n "$$PV" || { echo "ERROR: persistence-test PVC is not bound" >&2; exit 1; }; \
	  PATH_VALUE=$$(kubectl get pv "$$PV" -o json | jq -r '.spec.hostPath.path // .spec.local.path // empty'); \
	  echo "Provisioned $$PV at $$PATH_VALUE"; \
	  test -n "$$PATH_VALUE" || { echo "ERROR: PV has neither spec.hostPath.path nor spec.local.path" >&2; kubectl get pv "$$PV" -o yaml; exit 1; }; \
	  case "$$PATH_VALUE" in \
	    /mnt/store1/k3s/local-path/*) echo "local-path placement OK" ;; \
	    *) echo "ERROR: expected path below /mnt/store1/k3s/local-path" >&2; exit 1 ;; \
	  esac

storage-test-reprovision:
	@echo "Reprovisioning disposable lab/persistence-test PVC; its test marker will be deleted."
	kubectl delete -f kubernetes/storage/persistence-test.yaml --ignore-not-found --wait=true
	kubectl apply -f kubernetes/storage/persistence-test.yaml
	kubectl rollout status deployment/persistence-test -n lab --timeout=120s
	$(MAKE) storage-test-placement
	$(MAKE) storage-test-status

storage-test-delete:
	kubectl delete -f kubernetes/storage/persistence-test.yaml --ignore-not-found

backup-create:
	sudo bash scripts/k3s-backup.sh

backup-list:
	sudo find /srv/k3s/backups/k3s -maxdepth 1 -type f \( -name 'k3s-*.tar.gz' -o -name 'k3s-*.tar.gz.sha256' \) -printf '%TY-%Tm-%Td %TH:%TM %10s %p\n' 2>/dev/null | sort || true

backup-verify:
	sudo bash scripts/k3s-backup-verify.sh $(if $(FILE),"$(FILE)",)

backup-install:
	cd ansible && ansible-playbook -K -i inventory/production.yml playbooks/backup.yml

backup-status:
	sudo systemctl status k3s-backup.timer --no-pager
	sudo systemctl list-timers k3s-backup.timer --no-pager
	@echo
	@echo "Últimas execuções:"
	sudo journalctl -u k3s-backup.service -n 60 --no-pager

backup-run:
	sudo systemctl start k3s-backup.service
	@echo
	@echo "== Backups locais =="
	$(MAKE) backup-list
	@echo
	@echo "== Última execução do serviço =="
	@sudo journalctl -u k3s-backup.service -n 40 --no-pager
	@echo
	@echo "== Snapshot off-host mais recente =="
	@$(MAKE) --no-print-directory restic-r2-status

backup-prune:
	sudo K3S_BACKUP_KEEP=$${K3S_BACKUP_KEEP:-14} bash scripts/k3s-backup-prune.sh

backup-inventory:
	bash scripts/k3s-persistence-inventory.sh

restic-test:
	sudo bash scripts/restic-smoke-test.sh

restic-r2-secret:
	bash scripts/restic-r2-secret.sh

restic-r2-install:
	bash scripts/restic-r2-install.sh

restic-r2-test:
	sudo bash scripts/restic-r2-test.sh

restic-r2-sync:
	sudo RESTIC_R2_KEEP_DAILY=$${RESTIC_R2_KEEP_DAILY:-7} \
	  RESTIC_R2_KEEP_WEEKLY=$${RESTIC_R2_KEEP_WEEKLY:-4} \
	  RESTIC_R2_KEEP_MONTHLY=$${RESTIC_R2_KEEP_MONTHLY:-2} \
	  bash scripts/restic-r2-sync.sh

restic-r2-status:
	@sudo bash -c 'set -euo pipefail; set -a; source /etc/k3s-backup/r2.env; set +a; export RESTIC_REPOSITORY_FILE=/etc/k3s-backup/restic.repository RESTIC_PASSWORD_FILE=/etc/k3s-backup/restic.password; restic snapshots --tag k3s-control-plane --latest 1'

restic-r2-check:
	@sudo bash -c 'set -euo pipefail; set -a; source /etc/k3s-backup/r2.env; set +a; export RESTIC_REPOSITORY_FILE=/etc/k3s-backup/restic.repository RESTIC_PASSWORD_FILE=/etc/k3s-backup/restic.password; restic check'

restic-r2-maintenance:
	sudo RESTIC_R2_KEEP_DAILY=$${RESTIC_R2_KEEP_DAILY:-7} \
	  RESTIC_R2_KEEP_WEEKLY=$${RESTIC_R2_KEEP_WEEKLY:-4} \
	  RESTIC_R2_KEEP_MONTHLY=$${RESTIC_R2_KEEP_MONTHLY:-2} \
	  RESTIC_R2_PV_KEEP_WEEKLY=$${RESTIC_R2_PV_KEEP_WEEKLY:-4} \
	  RESTIC_R2_PV_KEEP_MONTHLY=$${RESTIC_R2_PV_KEEP_MONTHLY:-2} \
	  bash scripts/k3s-restic-maintenance.sh

dr-readiness:
	sudo bash scripts/dr-readiness.sh

dr-r2-rehearsal:
	sudo bash scripts/dr-r2-restore-rehearsal.sh

dr-r2-export:
	@test -n "$(DEST)" || (echo "Use: make dr-r2-export DEST=/secure/path" >&2; exit 2)
	sudo bash scripts/dr-r2-export.sh "$(DEST)"

dr-target-init:
	sudo bash scripts/dr-target-init.sh

dr-restore:
	@test -n "$(FILE)" || (echo "Use somente no alvo isolado: make dr-restore FILE=/path/k3s-backup.tar.gz" >&2; exit 2)
	sudo DR_RESTORE_CONFIRM=restore-isolated-k3s bash scripts/dr-restore-k3s.sh "$(FILE)"

observability-install:
	bash scripts/observability-install.sh
	$(MAKE) observability-status

observability-status:
	@helm list -n monitoring
	@echo
	kubectl get pods -n monitoring -o wide
	@echo
	kubectl get services -n monitoring
	@echo
	kubectl get pvc -n monitoring -o wide
	@echo
	@kubectl get prometheus,alertmanager -n monitoring 2>/dev/null || true

observability-validate:
	bash scripts/observability-validate.sh

observability-cpu-throttling-audit:
	bash scripts/cpu-throttling-audit.sh

observability-tracing-install:
	bash scripts/tracing-install.sh
	$(MAKE) observability-install
	$(MAKE) observability-tracing-status

observability-tracing-status:
	@helm list -n monitoring | grep -E '^(tempo|otel-collector|NAME)' || true
	@echo
	kubectl get pods -n monitoring -o wide | grep -E 'tempo|otel-collector|NAME' || true
	@echo
	kubectl get services -n monitoring | grep -E 'tempo|otel-collector|NAME' || true
	@echo
	kubectl get pvc -n monitoring -o wide | grep -E 'tempo|NAME' || true

observability-logging-install:
	bash scripts/logging-install.sh
	$(MAKE) observability-install
	$(MAKE) observability-grafana-reload
	$(MAKE) observability-logging-status

observability-logging-status:
	@helm list -n monitoring | grep -E '^(loki|alloy|NAME)' || true
	@echo
	kubectl get pods -n monitoring -o wide | grep -E 'loki|alloy|NAME' || true
	@echo
	kubectl get services -n monitoring | grep -E 'loki|alloy|NAME' || true
	@echo
	kubectl get pvc -n monitoring -o wide | grep -E 'loki|NAME' || true

observability-logging-test:
	bash scripts/logging-validate.sh

observability-grafana-datasources:
	bash scripts/grafana-datasources.sh validate

observability-grafana-reload:
	bash scripts/grafana-datasources.sh reload-and-validate

observability-grafana-dashboard-audit:
	bash scripts/grafana-dashboard-audit.sh

observability-grafana:
	@ADDRESS="$(if $(ADDRESS),$(ADDRESS),127.0.0.1)"; PORT="$(if $(PORT),$(PORT),3000)"; \
	  echo "Grafana admin user: admin"; \
	  echo -n "Grafana admin password: "; \
	  kubectl get secret -n monitoring kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo; \
	  echo "Open http://$$ADDRESS:$$PORT (Ctrl-C to stop port-forward)"; \
	  kubectl port-forward --address "$$ADDRESS" -n monitoring svc/kube-prometheus-stack-grafana "$$PORT":80

otel-go-demo-build:
	bash scripts/otel-go-demo.sh build

otel-go-demo-deploy:
	bash scripts/otel-go-demo.sh deploy

otel-go-demo-install:
	bash scripts/otel-go-demo.sh install

otel-go-demo-status:
	bash scripts/otel-go-demo.sh status

otel-go-demo-test:
	bash scripts/otel-go-demo.sh test

otel-go-demo-metrics-test:
	bash scripts/otel-go-demo.sh metrics-test

otel-go-demo-incident-test:
	bash scripts/otel-go-demo-incident.sh

otel-go-demo-delete:
	bash scripts/otel-go-demo.sh delete

firecrawl-migration-audit:
	bash scripts/firecrawl-migration-audit.sh

firecrawl-k8s-validate:
	bash scripts/firecrawl-k8s.sh validate

firecrawl-k8s-status:
	bash scripts/firecrawl-k8s.sh status

registry-status:
	bash scripts/registry.sh status

registry-validate:
	bash scripts/registry.sh validate

registry-login:
	bash scripts/registry-credentials.sh login

ai-hub-build:
	python3 scripts/ai-hub-build.py

ai-hub-validate:
	bash scripts/ai-hub.sh validate

ai-hub-status:
	bash scripts/ai-hub.sh status

ai-hub-test:
	bash scripts/ai-hub.sh test

ai-router-status:
	bash scripts/ai-router-test.sh status

ai-router-test:
	bash scripts/ai-router-test.sh test

ai-memory-status:
	bash scripts/ai-memory-test.sh status

ai-memory-test:
	bash scripts/ai-memory-test.sh test

ai-validate: ai-hub-validate

ai-status:
	kubectl -n ai get deploy,statefulset,pod,svc,pvc,ingress,probe,configmap -o wide
	kubectl -n flux-system get kustomizations ai-namespace ai-secrets ai-apps
	kubectl -n firecrawl get deploy,pod -o wide

firewall-audit:
	cd ansible && ansible-playbook -K -i inventory/production.yml playbooks/firewall-audit.yml

cluster-status:
	kubectl get nodes -o wide
	kubectl get pods -A -o wide
	kubectl get services -A

lab-deploy:
	kubectl apply -f kubernetes/namespaces/lab.yaml
	kubectl apply -f kubernetes/apps/k3s-test/

lab-status:
	kubectl get all -n lab -o wide
	kubectl get ingress -n lab -o wide

lab-test:
	curl --fail --show-error --silent -H 'Host: k3s-test.guiosoft.info' http://127.0.0.1/

lab-delete:
	kubectl delete -f kubernetes/apps/k3s-test/ --ignore-not-found
	kubectl delete -f kubernetes/namespaces/lab.yaml --ignore-not-found

planetapeia-validate:
	bash scripts/planetapeia.sh validate

planetapeia-status:
	bash scripts/planetapeia.sh status

secrets-test:
	@set -euo pipefail; \
	TMPDIR=$$(mktemp -d); \
	trap 'rm -rf "$$TMPDIR"' EXIT; \
	PLAIN="$$TMPDIR/test.sops.yaml"; \
	ENC="$$TMPDIR/encrypted.sops.yaml"; \
	DEC="$$TMPDIR/decrypted.yaml"; \
	printf '%s\n' 'secret: sops-age-roundtrip-ok' > "$$PLAIN"; \
	sops --encrypt --config .sops.yaml "$$PLAIN" > "$$ENC"; \
	sops --decrypt "$$ENC" > "$$DEC"; \
	diff -u "$$PLAIN" "$$DEC"; \
	echo "SOPS + age round-trip OK"

secret-edit:
	@test -n "$(FILE)" || (echo "Use: make secret-edit FILE=kubernetes/secrets/name.sops.yaml" >&2; exit 2)
	bash scripts/sops-k8s-secret.sh edit "$(FILE)"

secret-view:
	@test -n "$(FILE)" || (echo "Use: make secret-view FILE=kubernetes/secrets/name.sops.yaml" >&2; exit 2)
	bash scripts/sops-k8s-secret.sh view "$(FILE)"

secret-validate:
	@test -n "$(FILE)" || (echo "Use: make secret-validate FILE=kubernetes/secrets/name.sops.yaml" >&2; exit 2)
	bash scripts/sops-k8s-secret.sh validate "$(FILE)"

secret-apply:
	@test -n "$(FILE)" || (echo "Use: make secret-apply FILE=kubernetes/secrets/name.sops.yaml" >&2; exit 2)
	bash scripts/sops-k8s-secret.sh apply "$(FILE)"

tf-cloudflare-discovery:
	bash scripts/cloudflare-discovery.sh

tf-cloudflare-init:
	cd terraform/cloudflare && terraform init

tf-cloudflare-fmt:
	cd terraform/cloudflare && terraform fmt -check -recursive

tf-cloudflare-validate:
	cd terraform/cloudflare && terraform validate

tf-cloudflare-import:
	bash scripts/cloudflare-import.sh

tf-cloudflare-plan:
	cd terraform/cloudflare && terraform plan

tf-cloudflare-apply:
	cd terraform/cloudflare && terraform apply

tf-cloudflare-token:
	cd terraform/cloudflare && terraform output -raw tunnel_token

tf-cloudflare-bootstrap: tf-cloudflare-init tf-cloudflare-import tf-cloudflare-plan

tf-r2-init:
	cd terraform/r2 && terraform init

tf-r2-fmt:
	cd terraform/r2 && terraform fmt -check -recursive

tf-r2-validate:
	cd terraform/r2 && terraform validate

tf-r2-plan:
	cd terraform/r2 && terraform plan

tf-r2-apply:
	cd terraform/r2 && terraform apply
.PHONY: ansible-check-prod
ansible-check-prod:
	@test -f ansible/inventory/prod.yml || { \
	  echo "ERROR: ansible/inventory/prod.yml not found; copy inventory-examples/prod.example.yml to inventory/prod.yml and configure it first." >&2; \
	  exit 1; \
	}
	ANSIBLE_CONFIG="$(CURDIR)/ansible/ansible.cfg" \
	ansible-playbook \
	  -i "$(CURDIR)/ansible/inventory/prod.yml" \
	  "$(CURDIR)/ansible/playbooks/backup.yml" \
	  --check --diff -k -K
