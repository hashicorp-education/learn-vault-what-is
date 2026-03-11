#!/bin/bash -l

# wait until pod is ready
function waitforpod {
  local timeout=1
  sleep 5
  while [[ "$(kubectl get pods -n $1 -o='jsonpath'='{.items[0].status.containerStatuses[0].ready}')" != 'true'  ]]
  do
    echo "waiting for $1 pod."
    sleep "$timeout"
    # exponential back-off
    timeout=$(($timeout * 2))
  done
}

helm repo add hashicorp https://helm.releases.hashicorp.com
helm repo update

export VAULT_ADDR=http://localhost:8200
export VAULT_TOKEN=root

podname="vault"
helm install vault hashicorp/vault -n $podname --create-namespace --values vault/vault-values.yaml

waitforpod $podname

## install VSO
helm install vault-secrets-operator hashicorp/vault-secrets-operator --version 0.3.1 -n vault-secrets-operator-system --create-namespace --values vault/vault-operator-values.yaml
# kubectl create ns app

waitforpod "vault-secrets-operator-system"

kubectl apply -f vault/vault-auth-static.yaml
kubectl apply -f vault/static-secret.yaml

export KUBE_PORT_TCP_ADDR=$(kubectl exec vault-0 -n vault -- sh -c 'echo $KUBERNETES_PORT_443_TCP_ADDR')

kubectl exec -i --tty=false vault-0 -n vault -- /bin/sh <<EOF 
export VAULT_ADDR=http://vault:8200
export VAULT_TOKEN=root

vault auth enable -path demo-auth-mount kubernetes
vault write auth/demo-auth-mount/config kubernetes_host=https://$KUBE_PORT_TCP_ADDR:443

vault secrets enable -path=kvv2 kv-v2
vault policy write dev - <<POLEOF
path "kvv2/*" {
  capabilities = ["read"]
}
POLEOF

vault write auth/demo-auth-mount/role/role1 \
  bound_service_account_names=default \
  bound_service_account_namespaces=default \
  policies=dev \
  audience=vault \
  ttl=24h

vault kv put kvv2/webapp/config username="static-user" password="static-password"
EOF

kubectl create ns postgres
helm repo add bitnami https://charts.bitnami.com/bitnami
helm upgrade --install postgres bitnami/postgresql --namespace postgres --set auth.audit.logConnections=true --set auth.postgresPassword=secret-pass

waitforpod "postgres"

kubectl exec -i --tty=false vault-0 -n vault -- /bin/sh <<EOF
export VAULT_ADDR=http://vault:8200
export VAULT_TOKEN=root

vault secrets enable -path=demo-db database
EOF

sleep 5

kubectl exec -i --tty=false vault-0 -n vault -- /bin/sh <<EOF 
export VAULT_ADDR=http://vault:8200
export VAULT_TOKEN=root
vault write demo-db/config/demo-db \
      plugin_name=postgresql-database-plugin \
      allowed_roles="dev-postgres" \
      connection_url="postgresql://{{username}}:{{password}}@postgres-postgresql.postgres.svc.cluster.local:5432/postgres?sslmode=disable" \
      username="postgres" \
      password="secret-pass"

vault write demo-db/roles/dev-postgres \
      db_name=demo-db \
      creation_statements="CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}'; \
         GRANT ALL PRIVILEGES ON DATABASE postgres TO \"{{name}}\";" \
      backend=demo-db \
      name=dev-postgres \
      default_ttl="5m" \
      max_ttl="5m"

vault policy write demo-auth-policy-db - <<POLEOF
  path "demo-db/creds/dev-postgres" {
    capabilities = ["read"]
  }
POLEOF

vault secrets enable -path=demo-transit transit
vault write -force demo-transit/keys/vso-client-cache

vault policy write demo-auth-policy-operator - <<POLEOF
path "demo-transit/encrypt/vso-client-cache" {
  capabilities = ["create", "update"]
}
path "demo-transit/decrypt/vso-client-cache" {
  capabilities = ["create", "update"]
}
POLEOF

sleep 4

vault write auth/demo-auth-mount/role/auth-role-operator \
  bound_service_account_names=demo-operator \
  bound_service_account_namespaces=vault-secrets-operator-system \
  token_ttl=0 \
  token_period=120 \
  token_policies=demo-auth-policy-db \
  audience=vault

vault write auth/demo-auth-mount/role/auth-role \
   bound_service_account_names=default \
   bound_service_account_namespaces=default \
   token_ttl=0 \
   token_period=120 \
   token_policies=demo-auth-policy-db \
   audience=vault

EOF

sleep 5

# kubectl create ns demo-ns
kubectl apply -f secrets/.