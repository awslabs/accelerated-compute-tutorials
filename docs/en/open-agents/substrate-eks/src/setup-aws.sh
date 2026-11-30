#!/usr/bin/env bash
# Creates the AWS resources Agent Substrate needs on EKS:
#   - a private S3 bucket for actor snapshots
#   - an IAM role scoped to that bucket
#   - EKS Pod Identity associations for the atelet and ate-api-server service accounts
#   - public ECR repositories for the demo images (optional, --with-ecr)
#
# Usage: CLUSTER_NAME=... AWS_REGION=... ./setup-aws.sh [--with-ecr]
set -euo pipefail

: "${CLUSTER_NAME:?set CLUSTER_NAME}"
: "${AWS_REGION:?set AWS_REGION}"
export AWS_PAGER=""

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET="${BUCKET:-ate-snapshots-${ACCOUNT_ID}-${AWS_REGION}}"
ROLE_NAME="${ROLE_NAME:-substrate-objectstore-${CLUSTER_NAME}}"
NAMESPACE="${NAMESPACE:-ate-system}"

echo "==> S3 bucket s3://${BUCKET}"
if [ "${AWS_REGION}" = "us-east-1" ]; then
  aws s3api create-bucket --bucket "${BUCKET}" --region "${AWS_REGION}" >/dev/null
else
  aws s3api create-bucket --bucket "${BUCKET}" --region "${AWS_REGION}" \
    --create-bucket-configuration "LocationConstraint=${AWS_REGION}" >/dev/null
fi
aws s3api put-public-access-block --bucket "${BUCKET}" \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-encryption --bucket "${BUCKET}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-bucket-lifecycle-configuration --bucket "${BUCKET}" \
  --lifecycle-configuration '{"Rules":[{"ID":"abort-incomplete-mpu","Status":"Enabled","Filter":{"Prefix":""},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":2}}]}'

echo "==> IAM role ${ROLE_NAME}"
TRUST=$(mktemp)
POLICY=$(mktemp)
cat >"${TRUST}" <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"pods.eks.amazonaws.com"},"Action":["sts:AssumeRole","sts:TagSession"]}]}
EOF
cat >"${POLICY}" <<EOF
{"Version":"2012-10-17","Statement":[
{"Effect":"Allow","Action":["s3:ListBucket","s3:GetBucketLocation","s3:ListBucketMultipartUploads"],"Resource":"arn:aws:s3:::${BUCKET}"},
{"Effect":"Allow","Action":["s3:GetObject","s3:PutObject","s3:DeleteObject","s3:AbortMultipartUpload","s3:ListMultipartUploadParts"],"Resource":"arn:aws:s3:::${BUCKET}/*"}]}
EOF
aws iam create-role --role-name "${ROLE_NAME}" --assume-role-policy-document "file://${TRUST}" \
  --description "Agent Substrate objectstore-plugin (atelet, ate-api-server) S3 access" >/dev/null
aws iam put-role-policy --role-name "${ROLE_NAME}" --policy-name s3-snapshots --policy-document "file://${POLICY}"
ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ROLE_NAME}"

echo "==> Pod Identity associations (${NAMESPACE}/atelet, ${NAMESPACE}/ate-api-server)"
# A freshly created role can take a few seconds to become passable; retry.
for sa in atelet ate-api-server; do
  for attempt in 1 2 3 4 5 6; do
    if aws eks create-pod-identity-association --cluster-name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
      --namespace "${NAMESPACE}" --service-account "${sa}" --role-arn "${ROLE_ARN}" >/dev/null 2>&1; then
      echo "    ${sa}: ok"
      break
    fi
    [ "${attempt}" = 6 ] && { echo "    ${sa}: failed"; exit 1; }
    sleep 15
  done
done

if [ "${1:-}" = "--with-ecr" ]; then
  echo "==> Public ECR repositories (us-east-1) for demo images"
  for repo in substrate/counter substrate/ateworker-gvisor; do
    aws ecr-public create-repository --region us-east-1 --repository-name "${repo}" >/dev/null
  done
  ALIAS=$(aws ecr-public describe-registries --region us-east-1 --query 'registries[0].aliases[0].name' --output text)
  echo "    KO_DOCKER_REPO=public.ecr.aws/${ALIAS}/substrate"
fi

echo
echo "BUCKET=${BUCKET}"
echo "ROLE_ARN=${ROLE_ARN}"
