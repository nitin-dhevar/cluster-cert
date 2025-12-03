#!/bin/bash

set -euo pipefail

# Input validation
if [ $# -ne 4 ] && [ $# -ne 5 ]; then
    echo "Usage: $0 <cluster_name> <hosted_zone_name> <claimed_cluster_kubeconfig> <namespace> [certificate_duration]"
    exit 1
fi

# CONSTANTS
CLUSTER_NAME="$1"
CERT_NAME="apps-domain-tls-cert-${CLUSTER_NAME}"
HOSTED_ZONE_NAME="$2"
CLAIMED_CLUSTER_KUBECONFIG="$3"
NAMESPACE="$4"
CERT_DURATION="${5:-8760h0m0s}" 

cat <<EOF | oc apply -f -
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${CERT_NAME}
  namespace: ${NAMESPACE}
  labels:
    use-dns01-solver: "true"
spec:
  secretName: ${CERT_NAME}-secret
  subject:
    organizations:
    - Open Cluster Management
  usages:
    - server auth
    - client auth
  dnsNames:
    - apps.${CLUSTER_NAME}.${HOSTED_ZONE_NAME}
    - "*.apps.${CLUSTER_NAME}.${HOSTED_ZONE_NAME}"
  duration: ${CERT_DURATION}
  privateKey:
    algorithm: "RSA"
    size: 2048
  issuerRef:
    name: console-squad-public-issuer
    kind: ClusterIssuer
EOF

echo "Waiting for certificate to be ready on collective..."
oc wait --for=condition=Ready certificate/${CERT_NAME} -n ${NAMESPACE} --timeout=900s

# Get the actual secret name from the certificate status
echo "Getting actual secret name from certificate status..."
SECRET_NAME=$(oc get certificate ${CERT_NAME} -n ${NAMESPACE} -o jsonpath='{.spec.secretName}')

# Extract the certificate secret from collective
echo "Extracting certificate secret from collective..."
CERT_SECRET_YAML=$(oc get secret "${SECRET_NAME}" -n "${NAMESPACE}" -o yaml)

# Switch to claimed cluster
echo "Switching to claimed cluster to apply certificate..."
export KUBECONFIG="${CLAIMED_CLUSTER_KUBECONFIG}"

# Clean up the secret YAML
CLEAN_CERT_SECRET_YAML=$(echo "${CERT_SECRET_YAML}" | \
    sed '/resourceVersion:/d' | \
    sed '/uid:/d' | \
    sed '/creationTimestamp:/d' | \
    sed '/ownerReferences:/,/^[^ ]/d' | \
    sed '/^[[:space:]]*$/d')

echo "Copying certificate secret to openshift-ingress namespace on claimed cluster..."
echo "${CLEAN_CERT_SECRET_YAML}" | \
    sed "s/namespace: ${NAMESPACE}/namespace: openshift-ingress/" | \
    oc apply -f -

echo "Waiting for IngressController to be available..."
oc wait --for=condition=Available ingresscontroller/default \
  -n openshift-ingress-operator --timeout=300s

echo "Patching the certificate into the IngressController on claimed cluster..."
oc patch ingresscontroller.operator default \
     --type=merge -p \
     "{\"spec\":{\"defaultCertificate\": {\"name\": \"${SECRET_NAME}\"}}}" \
     -n openshift-ingress-operator

echo "Successfully created certificate on collective and applied to claimed cluster."