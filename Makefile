IMG_NAME := website
NAMESPACE := website
HOST := irrationalidiom.com

# kubeconfig context for the k3s host; override with `make deploy KUBE_CONTEXT=...`
KUBE_CONTEXT ?= k3s-home
KUBECTL := kubectl --context $(KUBE_CONTEXT) -n $(NAMESPACE)


.PHONY: website
website: content
	podman build -t $(IMG_NAME) .


content/css/normalize.css:
	curl "https://raw.githubusercontent.com/necolas/normalize.css/master/normalize.css" -o content/css/normalize.css


.PHONY: fmt
fmt:
	./caddy fmt --overwrite Caddyfile


.PHONY: run
run:
	podman run --rm -p 8080:80 $(IMG_NAME)


# Cluster bootstrap (run once, safe to re-run): applies bootstrap.yaml (namespace +
# deploy-only identity) via ssh + sudo on the node, then writes the local kubeconfig context.
# `make deployer-rotate` revokes the current token and issues a new one.
.PHONY: deployer deployer-rotate
deployer:
	KUBE_CONTEXT=$(KUBE_CONTEXT) NAMESPACE=$(NAMESPACE) ./scripts/setup-deployer.sh

deployer-rotate:
	KUBE_CONTEXT=$(KUBE_CONTEXT) NAMESPACE=$(NAMESPACE) ./scripts/setup-deployer.sh --rotate


# The image tag is :latest, so restart to pull whatever CI last pushed
.PHONY: deploy
deploy:
	$(KUBECTL) apply --validate=strict -f deployment.yaml
	$(KUBECTL) rollout restart deployment/website


.PHONY: deploy-check
deploy-check:
	$(KUBECTL) rollout status deployment/website --timeout=180s
	LB_IP=$$($(KUBECTL) get ingress website-ingress -o jsonpath='{.status.loadBalancer.ingress[0].ip}'); \
	curl -fsS -H 'Host: $(HOST)' http://$$LB_IP/ | grep -q 'lucas martin-king' && echo "OK: $(HOST) served via $$LB_IP"
