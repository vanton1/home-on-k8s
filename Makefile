KCONF=KUBECONFIG=~/.kube/k8spi

.PHONY: k3s-install
k3s-install:
	ansible-playbook --inventory k3s/ansible/inventory.yaml k3s/ansible/ha_cluster.yaml

.PHONY: cert-manager
cert-manager:
	# 1.12 is the last release that supports Kubernetes 1.24 and has the fix for
	# Cloudflare's DNS record change (cert-manager issue 7540). Upgrade one minor
	# version at a time.
	helm upgrade --install cert-manager jetstack/cert-manager \
		--namespace cert-manager \
	    --version v1.12.17 \
		--create-namespace \
		--values cert-manager/helm/cert-manager.values.yaml
	$(KCONF) kubectl apply --filename=cert-manager/base/ --namespace cert-manager

# Stores a Cloudflare API token for cert-manager's DNS-01 challenges, after checking
# with Cloudflare that it is active and can read the zone. The token is typed at a
# hidden prompt and is never written to disk or shown. It needs Zone - DNS - Edit and
# Zone - Zone - Read, for vanton.xyz only.
.PHONY: cloudflare-token
cloudflare-token:
	@printf 'Cloudflare API token (not shown): '; stty -echo 2>/dev/null; read -r T; stty echo 2>/dev/null; echo; \
	test -n "$$T" || { echo "No token given."; exit 1; }; \
	printf 'Authorization: Bearer %s\n' "$$T" | curl -sS -H @- https://api.cloudflare.com/client/v4/user/tokens/verify | grep -q '"status":"active"' \
		|| { echo "Cloudflare did not accept the token."; exit 1; }; \
	n=$$(printf 'Authorization: Bearer %s\n' "$$T" | curl -sS -H @- 'https://api.cloudflare.com/client/v4/zones?name=vanton.xyz' | grep -o '"count":[0-9]*' | head -1 | cut -d: -f2); \
	test "$$n" = 1 || { echo "The token cannot read the zone vanton.xyz: give it Zone - Zone - Read for that zone."; exit 1; }; \
	printf '%s' "$$T" | $(KCONF) kubectl -n cert-manager create secret generic cloudflare-api-token-secret --from-file=api-token=/dev/stdin --dry-run=client -o yaml | $(KCONF) kubectl apply -f - >/dev/null \
		&& echo "Token checked and stored in the Secret cert-manager/cloudflare-api-token-secret."

.PHONY: home-assistant
home-assistant:
	helm install homeassistant ~vanton/projects/charts/charts/stable/home-assistant \
		--namespace homeassistant \
		--create-namespace \
		--values home-assistant/hass.values.yaml

.PHONY: mosquitto
mosquitto:
	$(KCONF) kubectl create namespace mosquitto || true
	@$(KCONF) kubectl -n mosquitto get secret mosquitto-passwd >/dev/null || { echo "Run 'make mosquitto-passwd' first: Mosquitto cannot start without its passwords."; exit 1; }
	$(KCONF) kubectl apply --filename=mosquitto/ --namespace mosquitto

# Creates or replaces the Secret holding the passwords of Mosquitto's users. It asks for each
# password twice, in a short-lived pod; only the password hashes are stored.
.PHONY: mosquitto-passwd
mosquitto-passwd:
	$(KCONF) kubectl create namespace mosquitto || true
	$(KCONF) kubectl -n mosquitto delete pod mosquitto-passwd --ignore-not-found --now
	$(KCONF) kubectl -n mosquitto run mosquitto-passwd --image=eclipse-mosquitto:2.0.23 --restart=Never --command -- sleep 600
	$(KCONF) kubectl -n mosquitto wait --for=condition=Ready --timeout=2m pod/mosquitto-passwd
	$(KCONF) kubectl -n mosquitto exec -it mosquitto-passwd -- sh -c 'for u in homeassistant tasmota; do echo "Password for MQTT user $$u"; mosquitto_passwd $$([ -f /tmp/passwd ] || echo -c) /tmp/passwd $$u || exit 1; done'
	tmp=$$(mktemp) && trap 'rm -f "$$tmp"' EXIT && \
	$(KCONF) kubectl -n mosquitto exec mosquitto-passwd -- cat /tmp/passwd > "$$tmp" && test -s "$$tmp" && \
	$(KCONF) kubectl -n mosquitto create secret generic mosquitto-passwd --from-file=passwd="$$tmp" --dry-run=client -o yaml | $(KCONF) kubectl apply -f -
	$(KCONF) kubectl -n mosquitto delete pod mosquitto-passwd --now

# Tests the Mosquitto manifests in Docker: logins, what each user may read and write, the
# init container, and the upgrade from 2.0.11. Changes nothing on the cluster.
.PHONY: mosquitto-test
mosquitto-test:
	bash mosquitto/test/e2e.sh

.PHONY: mariadb
mariadb:
	$(KCONF) kubectl create namespace databases || true
	$(KCONF) kubectl apply --filename=mariadb/storage/ --namespace databases
	$(KCONF) kubectl apply --filename=mariadb/ --namespace databases

.PHONY: mimic3
mimic3:
	$(KCONF) kubectl create namespace mycroft || true
	$(KCONF) kubectl apply --filename=mimic3-tts/pvc/ --namespace mycroft
	$(KCONF) kubectl apply --filename=mimic3-tts/ --namespace mycroft

nas-shutdown:
#	$(KCONF) kubectl scale --replicas=0 --timeout=1m statefulset/unifi-controller --namespace unifi
	$(KCONF) kubectl scale --replicas=0 --timeout=1m statefulset/photoprism --namespace photoprism
#	$(KCONF) kubectl scale --replicas=0 --timeout=1m deployment/photoprism-mariadb --namespace databases
#	$(KCONF) kubectl scale --replicas=0 --timeout=1m deployment/nextcloud --namespace nextcloud
#	$(KCONF) kubectl scale --replicas=0 --timeout=1m deployment/nextcloud-postgres --namespace nextcloud
	$(KCONF) kubectl scale --replicas=0 --timeout=1m deployment/mimic3-tts --namespace mycroft

nas-restart:
	$(KCONF) kubectl scale --replicas=1 --timeout=5m statefulset/unifi-controller --namespace unifi
	$(KCONF) kubectl scale --replicas=1 --timeout=5m statefulset/photoprism --namespace photoprism
	$(KCONF) kubectl scale --replicas=1 --timeout=5m deployment/photoprism-mariadb --namespace databases
	$(KCONF) kubectl scale --replicas=1 --timeout=5m deployment/nextcloud --namespace nextcloud
	$(KCONF) kubectl scale --replicas=1 --timeout=5m deployment/nextcloud-postgres --namespace nextcloud
	$(KCONF) kubectl scale --replicas=1 --timeout=5m deployment/mimic3-tts --namespace mycroft

.PHONY: nextcloud
nextcloud:
	$(KCONF) kubectl create namespace nextcloud || true
	$(KCONF) kubectl apply --filename=nextcloud/postgres/ --namespace nextcloud
	$(KCONF) kubectl apply --filename=nextcloud/secret.yaml --namespace nextcloud
	helm install nextcloud nextcloud/nextcloud \
   		--namespace nextcloud \
    	--values nextcloud/nextcloud.values.yml

nextcloud-clean:
	helm uninstall nextcloud --namespace nextcloud

.PHONY: nfs-install
nfs-install:
	$(KCONF) kubectl apply --filename=nfs-subdir/rbac.yaml
	$(KCONF) kubectl apply --filename=nfs-subdir/standard/
  # enable if you have 2 types of SSD on your Network-Attached Storage (NAS) and you want to have
  # 2 storage classes: one for SSD, one for HDD.
	#$(KCONF) kubectl apply --filename=nfs-subdir/fast/


.PHONY: photoprism
photoprism:
	$(KCONF) kubectl create namespace photoprism || true
	$(KCONF) kubectl apply --filename=photoprism/storage/ --namespace photoprism
	$(KCONF) kubectl apply --filename=photoprism/ --namespace photoprism

.PHONY: shairport-sync
shairport-sync:
	$(KCONF) kubectl create namespace shairport-sync || true
	$(KCONF) kubectl apply --filename=shairport-sync/ --namespace shairport-sync

.PHONY: traefik
traefik:
	$(KCONF) kubectl apply --filename=traefik/ --namespace kube-system

# Opens the Traefik dashboard on http://localhost:9000/dashboard/ until you press Ctrl-C.
# It is not published on a hostname, because it shows every route without a login.
.PHONY: traefik-dashboard
traefik-dashboard:
	@echo "Open http://localhost:9000/dashboard/ (Ctrl-C to stop)."
	$(KCONF) kubectl -n kube-system port-forward daemonset/traefik 9000:9000

# Installs and loads the firewall for the Pi's Wi-Fi address (k3s/pi-firewall/), over SSH.
# The rules are checked on the Pi before anything is replaced.
PI_SSH ?= vanton@192.168.1.11
.PHONY: pi-firewall
pi-firewall:
	ssh $(PI_SSH) 'sudo nft --check --file /dev/stdin' < k3s/pi-firewall/wlan0-guard.nft
	ssh $(PI_SSH) 'sudo tee /etc/wlan0-guard.nft >/dev/null' < k3s/pi-firewall/wlan0-guard.nft
	ssh $(PI_SSH) 'sudo tee /etc/systemd/system/wlan0-guard.service >/dev/null' < k3s/pi-firewall/wlan0-guard.service
	ssh $(PI_SSH) 'sudo systemctl daemon-reload && sudo systemctl enable wlan0-guard && sudo systemctl restart wlan0-guard && sudo nft list chain inet wlan0_guard drop_it'

.PHONY: unifi-controller
unifi-controller:
	$(KCONF) kubectl create namespace unifi || true
	$(KCONF) kubectl apply --filename=unifi-controller/ --namespace unifi
