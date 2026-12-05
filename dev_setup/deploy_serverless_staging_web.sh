#!/usr/bin/env bash
# Deploy the authenticated Lambda API and private CloudFront serverless frontend.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/load-aws-env.sh"
REGION="${AWS_REGION:-us-east-2}"
configure_aws_deployment_credentials
ENVIRONMENT_LABEL="${SERVERLESS_ENVIRONMENT_LABEL:-Serverless staging}"
export SERVERLESS_ENVIRONMENT_LABEL="$ENVIRONMENT_LABEL"
if [ "$ENVIRONMENT_LABEL" = "Serverless staging" ]; then
  export COGNITO_POOL_ID="${SERVERLESS_STAGING_COGNITO_POOL_ID:-${COGNITO_POOL_ID:-}}"
  export COGNITO_DOMAIN="${SERVERLESS_STAGING_COGNITO_DOMAIN:-${COGNITO_DOMAIN:-}}"
fi
FOUNDATION_STACK="${SERVERLESS_FOUNDATION_STACK:-${SERVERLESS_STAGING_FOUNDATION_STACK:-mopa-rasterizer-serverless-staging}}"
WORKER_STACK="${SERVERLESS_WORKER_STACK:-${SERVERLESS_STAGING_WORKER_STACK:-mopa-rasterizer-serverless-staging-worker}}"
ORCHESTRATION_STACK="${SERVERLESS_ORCHESTRATION_STACK:-${SERVERLESS_STAGING_ORCHESTRATION_STACK:-mopa-rasterizer-serverless-staging-orchestration}}"
WEB_STACK="${SERVERLESS_WEB_STACK:-${SERVERLESS_STAGING_WEB_STACK:-mopa-rasterizer-serverless-staging-web}}"
DEPLOYMENT_NAME="${SERVERLESS_DEPLOYMENT_NAME:-mopa-rasterizer-serverless-staging}"
API_FUNCTION_NAME="${SERVERLESS_API_FUNCTION_NAME:-mopa-rasterizer-serverless-staging-api}"
PRIMARY_HOSTNAME="${SERVERLESS_PRIMARY_HOSTNAME:-${SERVERLESS_STAGING_HOSTNAME:-}}"
ALTERNATE_HOSTNAME="${SERVERLESS_ALTERNATE_HOSTNAME:-}"

for name in COGNITO_POOL_ID COGNITO_DOMAIN; do
  [ -n "${!name:-}" ] || { echo "$name is required." >&2; exit 2; }
done
if [ "$ENVIRONMENT_LABEL" = "Serverless staging" ] && \
   [ "${SERVERLESS_STAGING_REQUIRE_ISOLATED_COGNITO:-false}" = "true" ]; then
  expected_pool="$(aws cloudformation describe-stacks --region "${AWS_REGION:-us-east-2}" \
    --stack-name "${SERVERLESS_STAGING_IDENTITY_STACK:-mopa-rasterizer-serverless-staging-identity}" \
    --query "Stacks[0].Outputs[?OutputKey=='UserPoolId'].OutputValue | [0]" --output text)"
  if [ -z "$expected_pool" ] || [ "$expected_pool" = "None" ] || \
     [ "$COGNITO_POOL_ID" != "$expected_pool" ]; then
    echo "Staging must use its dedicated Cognito pool." >&2
    exit 2
  fi
  signup_policy="$(aws cognito-idp describe-user-pool --region "${AWS_REGION:-us-east-2}" \
    --user-pool-id "$COGNITO_POOL_ID" \
    --query 'UserPool.AdminCreateUserConfig.AllowAdminCreateUserOnly' --output text)"
  if [ "$signup_policy" != "True" ]; then
    echo "Staging Cognito pool must disable self-service signup." >&2
    exit 2
  fi
fi
ADMIN_EMAIL="${SERVERLESS_ADMIN_EMAIL:-${SERVERLESS_STAGING_ADMIN_EMAIL:-${IDENTITY_CENTER_ADMIN_EMAIL:-}}}"
[ -n "$ADMIN_EMAIL" ] || { echo "SERVERLESS_ADMIN_EMAIL or IDENTITY_CENTER_ADMIN_EMAIL is required." >&2; exit 2; }
if [ "${SERVERLESS_ACCESS_GATE_AUTHORIZATION+x}" = "x" ]; then
  ACCESS_GATE_AUTHORIZATION="$SERVERLESS_ACCESS_GATE_AUTHORIZATION"
else
  ACCESS_GATE_AUTHORIZATION="${SERVERLESS_STAGING_ACCESS_GATE_AUTHORIZATION:-}"
fi
GUEST_ACCESS_ENABLED="${SERVERLESS_GUEST_ACCESS_ENABLED:-${SERVERLESS_STAGING_GUEST_ACCESS_ENABLED:-true}}"
if [ "${SERVERLESS_ALLOWED_USER_SUB+x}" = "x" ]; then
  ALLOWED_USER_SUB="$SERVERLESS_ALLOWED_USER_SUB"
else
  ALLOWED_USER_SUB="${SERVERLESS_STAGING_ALLOWED_USER_SUB_OVERRIDE:-${SERVERLESS_STAGING_ALLOWED_USER_SUB:-}}"
fi
case "$GUEST_ACCESS_ENABLED" in
  true|false) ;;
  *) echo "SERVERLESS_GUEST_ACCESS_ENABLED must be true or false." >&2; exit 2 ;;
esac
RELEASE_EMAIL_SOURCE="${SERVERLESS_RELEASE_EMAIL_SOURCE:-}"
RELEASE_EMAIL_CONTACT_LIST="${SERVERLESS_RELEASE_EMAIL_CONTACT_LIST:-}"
RELEASE_EMAIL_TOPIC="${SERVERLESS_RELEASE_EMAIL_TOPIC:-}"
RELEASE_EMAIL_CONFIGURATION_SET="${SERVERLESS_RELEASE_EMAIL_CONFIGURATION_SET:-}"
RELEASE_ANNOUNCEMENT_LIVE_ENABLED="${SERVERLESS_RELEASE_ANNOUNCEMENT_LIVE_ENABLED:-false}"
case "$RELEASE_ANNOUNCEMENT_LIVE_ENABLED" in
  true|false) ;;
  *) echo "SERVERLESS_RELEASE_ANNOUNCEMENT_LIVE_ENABLED must be true or false." >&2; exit 2 ;;
esac

output() {
  aws cloudformation describe-stacks --region "$REGION" --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}

BUCKET="$(output "$FOUNDATION_STACK" ArtifactBucketName)"
STATIC_BUCKET="$(output "$FOUNDATION_STACK" StaticBucketName 2>/dev/null || true)"
if [ -z "$STATIC_BUCKET" ] || [ "$STATIC_BUCKET" = "None" ]; then
  STATIC_BUCKET="$BUCKET"
fi
TABLE="$(output "$FOUNDATION_STACK" RuntimeTableName)"
WORKER_LOG_GROUP="$(output "$WORKER_STACK" LogGroupName)"
QUEUE_URL="$(output "$FOUNDATION_STACK" JobQueueUrl)"
QUEUE_ARN="$(output "$FOUNDATION_STACK" JobQueueArn)"
PIPE_ARN="$(output "$ORCHESTRATION_STACK" PipeArn)"
PIPE_NAME="${PIPE_ARN##*/}"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf -- "$BUILD_DIR"' EXIT
cp "$REPO_ROOT/serverless_api/handler.py" "$BUILD_DIR/handler.py"
cp "$REPO_ROOT/lib/heat_reduction.py" "$BUILD_DIR/heat_reduction.py"
mkdir -p "$BUILD_DIR/dev_setup" "$BUILD_DIR/docs/releases"
cp "$REPO_ROOT/dev_setup/release_announcement_email.py" "$BUILD_DIR/dev_setup/release_announcement_email.py"
printf '' > "$BUILD_DIR/dev_setup/__init__.py"
cp "$REPO_ROOT/docs/releases/current-announcement.json" "$BUILD_DIR/docs/releases/current-announcement.json"
BUILD_DIR="$BUILD_DIR" python3 -c 'import os,zipfile
root=os.environ["BUILD_DIR"]
with zipfile.ZipFile(os.path.join(root,"function.zip"),"w",zipfile.ZIP_DEFLATED) as archive:
    for name in ("handler.py", "heat_reduction.py", "dev_setup/__init__.py", "dev_setup/release_announcement_email.py", "docs/releases/current-announcement.json"):
        info=zipfile.ZipInfo(name,(1980,1,1,0,0,0)); info.external_attr=0o644<<16
        archive.writestr(info,open(os.path.join(root,*name.split("/")),"rb").read())'
CODE_DIGEST="$(sha256sum "$BUILD_DIR/function.zip" | cut -d' ' -f1)"
CODE_KEY="web-deploy/api-${CODE_DIGEST}.zip"
aws s3 cp "$BUILD_DIR/function.zip" "s3://$STATIC_BUCKET/$CODE_KEY" --region "$REGION" --only-show-errors

DOMAIN_PARAMETERS=()
if [ -n "$PRIMARY_HOSTNAME" ]; then
  CERTIFICATE_ARN="${SERVERLESS_CERTIFICATE_ARN:-${SERVERLESS_STAGING_CERTIFICATE_ARN:-$(aws acm list-certificates --region us-east-1 \
    --certificate-statuses ISSUED --query "CertificateSummaryList[?DomainName=='${PRIMARY_HOSTNAME}'].CertificateArn | [0]" --output text)}}"
  if [ -z "$CERTIFICATE_ARN" ] || [ "$CERTIFICATE_ARN" = "None" ]; then
    echo "No issued us-east-1 certificate exists for $PRIMARY_HOSTNAME." >&2
    exit 2
  fi
  DOMAIN_PARAMETERS+=("StagingHostname=$PRIMARY_HOSTNAME" "AlternateHostname=$ALTERNATE_HOSTNAME" "CloudFrontCertificateArn=$CERTIFICATE_ARN")
fi

aws cloudformation deploy --region "$REGION" --stack-name "$WEB_STACK" \
  --template-file "$REPO_ROOT/ecs/serverless-staging-web.yaml" \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides \
    "ArtifactBucketName=$BUCKET" "StaticBucketName=$STATIC_BUCKET" "RuntimeTableName=$TABLE" \
    "WorkerLogGroupName=$WORKER_LOG_GROUP" \
    "QueueUrl=$QUEUE_URL" "QueueArn=$QUEUE_ARN" "WorkerPipeName=$PIPE_NAME" \
    "LambdaCodeBucket=$STATIC_BUCKET" "LambdaCodeKey=$CODE_KEY" \
    "CognitoUserPoolId=$COGNITO_POOL_ID" "CognitoDomain=$COGNITO_DOMAIN" \
    "AdminEmail=$ADMIN_EMAIL" \
    "ReleaseEmailSource=$RELEASE_EMAIL_SOURCE" \
    "ReleaseEmailContactList=$RELEASE_EMAIL_CONTACT_LIST" \
    "ReleaseEmailTopic=$RELEASE_EMAIL_TOPIC" \
    "ReleaseEmailConfigurationSet=$RELEASE_EMAIL_CONFIGURATION_SET" \
    "ReleaseAnnouncementLiveEnabled=$RELEASE_ANNOUNCEMENT_LIVE_ENABLED" \
    "AccessGateAuthorization=$ACCESS_GATE_AUTHORIZATION" \
    "GuestAccessEnabled=$GUEST_ACCESS_ENABLED" "AllowedUserSub=$ALLOWED_USER_SUB" \
    "DeploymentName=$DEPLOYMENT_NAME" "ApiFunctionName=$API_FUNCTION_NAME" \
    "${DOMAIN_PARAMETERS[@]}" \
  --no-fail-on-empty-changeset

API_URL="$(output "$WEB_STACK" ApiUrl)"
WEB_URL="$(output "$WEB_STACK" PublicUrl)"
PUBLIC_BASE_URL="${SERVERLESS_PUBLIC_URL:-${SERVERLESS_STAGING_PUBLIC_URL:-$WEB_URL}}"
python3 "$SCRIPT_DIR/build_serverless_depthmap.py" \
  "$REPO_ROOT/templates/depthmap_generator.html" "$BUILD_DIR/depthmap.html" "$PUBLIC_BASE_URL"
python3 "$SCRIPT_DIR/build_serverless_community.py" "$BUILD_DIR/community-set" "$PUBLIC_BASE_URL"
python3 "$SCRIPT_DIR/build_serverless_experimental.py" \
  "$REPO_ROOT/templates/experimental_laboratories.html" "$BUILD_DIR/experimental-laboratories" "$PUBLIC_BASE_URL"
python3 "$SCRIPT_DIR/build_serverless_docs.py" "$BUILD_DIR/docs" "$PUBLIC_BASE_URL"
python3 "$SCRIPT_DIR/build_serverless_changelog.py" "$BUILD_DIR/changelog" "$PUBLIC_BASE_URL"
python3 "$SCRIPT_DIR/build_serverless_seo.py" "$BUILD_DIR/seo" "$PUBLIC_BASE_URL"
CLIENT_ID="$(output "$WEB_STACK" CognitoClientId)"
DISTRIBUTION_ID="$(output "$WEB_STACK" DistributionId)"
bash "$SCRIPT_DIR/apply_cognito_managed_branding.sh" "$CLIENT_ID"
CLOUDFRONT_URL="$(output "$WEB_STACK" CloudFrontUrl)"
if [ "${SERVERLESS_CONFIGURE_ARTIFACT_CORS:-false}" = "true" ]; then
  CORS_ORIGINS=("${CLOUDFRONT_URL%/}")
  [ -z "$PRIMARY_HOSTNAME" ] || CORS_ORIGINS+=("https://$PRIMARY_HOSTNAME")
  [ -z "$ALTERNATE_HOSTNAME" ] || CORS_ORIGINS+=("https://$ALTERNATE_HOSTNAME")
  CORS_ALLOWED_ORIGINS="$(IFS=,; echo "${CORS_ORIGINS[*]}")"
  CORS_CONFIGURATION="$(CORS_ALLOWED_ORIGINS="$CORS_ALLOWED_ORIGINS" CORS_ENVIRONMENT_LABEL="$ENVIRONMENT_LABEL" python3 -c 'import json,os
origins=[value for value in os.environ["CORS_ALLOWED_ORIGINS"].split(",") if value]
rules=[{"AllowedHeaders":["*"],"AllowedMethods":["POST"],"AllowedOrigins":origins,"ExposeHeaders":["ETag"],"MaxAgeSeconds":600}]
if os.environ["CORS_ENVIRONMENT_LABEL"] == "Serverless staging":
    rules.append({"AllowedMethods":["GET"],"AllowedOrigins":["https://serverless-staging.mopa-laser-rasterizer.com"],"MaxAgeSeconds":600})
print(json.dumps({"CORSRules":rules},separators=(",",":")))')"
  aws s3api put-bucket-cors --region "$REGION" --bucket "$BUCKET" \
    --cors-configuration "$CORS_CONFIGURATION"
  echo "Artifact upload CORS configured for: ${CORS_ORIGINS[*]}"
fi
if [ "${SERVERLESS_USE_CLOUDFRONT_CALLBACK:-false}" = "true" ]; then
  CALLBACK_URL="$CLOUDFRONT_URL"
else
  CALLBACK_URL="${SERVERLESS_CALLBACK_URL:-$WEB_URL}"
fi
API_URL="$API_URL" CALLBACK_URL="$CALLBACK_URL" CLIENT_ID="$CLIENT_ID" COGNITO_DOMAIN="$COGNITO_DOMAIN" \
python3 -c 'import json,os; print(json.dumps({
 "api_url":os.environ["API_URL"], "callback_url":os.environ["CALLBACK_URL"],
 "client_id":os.environ["CLIENT_ID"], "cognito_domain":os.environ["COGNITO_DOMAIN"]
},separators=(",",":")))' \
  > "$BUILD_DIR/config.json"
aws s3 cp "$REPO_ROOT/serverless_web/staging-shell-v2.css" "s3://$STATIC_BUCKET/web/staging-shell-v2.css" \
  --region "$REGION" --content-type text/css --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/changelog-v1.css" "s3://$STATIC_BUCKET/web/changelog-v1.css" \
  --region "$REGION" --content-type text/css --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/output-rendering-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/output-rendering-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/jobs-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/jobs-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/submission-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/submission-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/artwork-preview-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/artwork-preview-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/panel-tiling-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/panel-tiling-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/palette-resources-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/palette-resources-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/shape-assets-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/shape-assets-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/flow-painter-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/flow-painter-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/geometry-controls-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/geometry-controls-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/image-style-matching-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/image-style-matching-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/session-api-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/session-api-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/form-state-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/form-state-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/ui-helpers-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/ui-helpers-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/material-input-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/material-input-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer-v4.js" "s3://$STATIC_BUCKET/web/rasterizer-v4.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/heat-reduction-v1.js" "s3://$STATIC_BUCKET/web/rasterizer/heat-reduction-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/submission-v2.js" "s3://$STATIC_BUCKET/web/rasterizer/submission-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer/form-state-v2.js" "s3://$STATIC_BUCKET/web/rasterizer/form-state-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/rasterizer-v5.js" "s3://$STATIC_BUCKET/web/rasterizer-v5.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/static/community-set-v1.js" "s3://$STATIC_BUCKET/web/static/community-set-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/static/docs-search-v1.js" "s3://$STATIC_BUCKET/web/static/docs-search-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$BUILD_DIR/seo/index.html" "s3://$STATIC_BUCKET/web/index.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/seo/fauxlographic.html" "s3://$STATIC_BUCKET/web/fauxlographic.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/holographic-redirect-v1.js" "s3://$STATIC_BUCKET/web/holographic-redirect-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/holographic-redirect.html" "s3://$STATIC_BUCKET/web/holographic.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/holographic.js" "s3://$STATIC_BUCKET/web/holographic.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/seo/color-lab.html" "s3://$STATIC_BUCKET/web/color-lab.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/color-lab.js" "s3://$STATIC_BUCKET/web/color-lab.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/custom-image-vectorizer-v1.js" "s3://$STATIC_BUCKET/web/custom-image-vectorizer-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/state-v1.js" "s3://$STATIC_BUCKET/web/mandala/state-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/state-v2.js" "s3://$STATIC_BUCKET/web/mandala/state-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/palette-routing-v1.js" "s3://$STATIC_BUCKET/web/mandala/palette-routing-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/geometry-v1.js" "s3://$STATIC_BUCKET/web/mandala/geometry-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/preview-v2.js" "s3://$STATIC_BUCKET/web/mandala/preview-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/preview-v3.js" "s3://$STATIC_BUCKET/web/mandala/preview-v3.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/asset-constraints-v2.js" "s3://$STATIC_BUCKET/web/mandala/asset-constraints-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/asset-constraints-v3.js" "s3://$STATIC_BUCKET/web/mandala/asset-constraints-v3.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/job-lifecycle-v1.js" "s3://$STATIC_BUCKET/web/mandala/job-lifecycle-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/job-lifecycle-v2.js" "s3://$STATIC_BUCKET/web/mandala/job-lifecycle-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/layer-editor-v2.js" "s3://$STATIC_BUCKET/web/mandala/layer-editor-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/layer-editor-v3.js" "s3://$STATIC_BUCKET/web/mandala/layer-editor-v3.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/layer-editor-v4.js" "s3://$STATIC_BUCKET/web/mandala/layer-editor-v4.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala/layer-editor-v5.js" "s3://$STATIC_BUCKET/web/mandala/layer-editor-v5.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala.js" "s3://$STATIC_BUCKET/web/mandala.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/mandala.css" "s3://$STATIC_BUCKET/web/mandala.css" \
  --region "$REGION" --content-type text/css --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/seo/mandala.html" "s3://$STATIC_BUCKET/web/mandala.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph/geometry-v2.js" "s3://$STATIC_BUCKET/web/spiralgraph/geometry-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph/hardware-preview-v2.js" "s3://$STATIC_BUCKET/web/spiralgraph/hardware-preview-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph/canvas-preview-v2.js" "s3://$STATIC_BUCKET/web/spiralgraph/canvas-preview-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph/drawing-editor-v2.js" "s3://$STATIC_BUCKET/web/spiralgraph/drawing-editor-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph/drawing-editor-v3.js" "s3://$STATIC_BUCKET/web/spiralgraph/drawing-editor-v3.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph/state-v2.js" "s3://$STATIC_BUCKET/web/spiralgraph/state-v2.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph/palette-routing-v1.js" "s3://$STATIC_BUCKET/web/spiralgraph/palette-routing-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph/job-lifecycle-v1.js" "s3://$STATIC_BUCKET/web/spiralgraph/job-lifecycle-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph.js" "s3://$STATIC_BUCKET/web/spiralgraph.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/spiralgraph.css" "s3://$STATIC_BUCKET/web/spiralgraph.css" \
  --region "$REGION" --content-type text/css --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/seo/spiralgraph.html" "s3://$STATIC_BUCKET/web/spiralgraph.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/seo/spiralgrap.html" "s3://$STATIC_BUCKET/web/spiralgrap.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/staging-shell.css" "s3://$STATIC_BUCKET/web/staging-shell.css" \
  --region "$REGION" --content-type text/css --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/static/machine_chrome.css" "s3://$STATIC_BUCKET/web/machine_chrome.css" \
  --region "$REGION" --content-type text/css --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/staging-pages.css" "s3://$STATIC_BUCKET/web/staging-pages.css" \
  --region "$REGION" --content-type text/css --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/staging-shell.js" "s3://$STATIC_BUCKET/web/staging-shell.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/blank-palette.js" "s3://$STATIC_BUCKET/web/blank-palette.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/depthmap.html" "s3://$STATIC_BUCKET/web/depthmap.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/static/depthmap_generator.js" "s3://$STATIC_BUCKET/web/depthmap_generator.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/static/depthmap_parallax.js" "s3://$STATIC_BUCKET/web/depthmap_parallax.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/static/depthmap_parallax_svg.js" "s3://$STATIC_BUCKET/web/depthmap_parallax_svg.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/static/depthmap_layered_relief.js" "s3://$STATIC_BUCKET/web/depthmap_layered_relief.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/static/depthmap_lightburn.js" "s3://$STATIC_BUCKET/web/depthmap_lightburn.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/depthmap_bootstrap.js" "s3://$STATIC_BUCKET/web/depthmap_bootstrap.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
# The integration module allows only the explicit staging and production origins;
# controls require discovery of an extension packaged for the current origin.
# Publish dependencies before the History document.
aws s3 cp "$REPO_ROOT/serverless_web/lightburn-integration.js" "s3://$STATIC_BUCKET/web/lightburn-integration.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/lightburn-integration.css" "s3://$STATIC_BUCKET/web/lightburn-integration.css" \
  --region "$REGION" --content-type text/css --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/history.html" "s3://$STATIC_BUCKET/web/history.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/history.js" "s3://$STATIC_BUCKET/web/history.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
if [ "$ENVIRONMENT_LABEL" = "Serverless staging" ]; then
  # Isolated extension POC; dependencies precede the page. Never publish to production.
  aws s3 cp "$REPO_ROOT/serverless_web/lightburn-connection-test.js" "s3://$STATIC_BUCKET/web/lightburn-connection-test.js" \
    --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
  aws s3 cp "$REPO_ROOT/serverless_web/lightburn-connection-test.css" "s3://$STATIC_BUCKET/web/lightburn-connection-test.css" \
    --region "$REGION" --content-type text/css --cache-control no-cache --only-show-errors
  aws s3 cp "$REPO_ROOT/serverless_web/lightburn-connection-test.html" "s3://$STATIC_BUCKET/web/lightburn-connection-test.html" \
    --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
fi
aws s3 cp "$REPO_ROOT/serverless_web/admin.html" "s3://$STATIC_BUCKET/web/admin.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/admin.js" "s3://$STATIC_BUCKET/web/admin.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/admin.css" "s3://$STATIC_BUCKET/web/admin.css" \
  --region "$REGION" --content-type text/css --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/lightburn-page-bridge.js" "s3://$STATIC_BUCKET/web/lightburn-page-bridge.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
EXTENSION_ENVIRONMENT=production
if [ "$ENVIRONMENT_LABEL" = "Serverless staging" ]; then EXTENSION_ENVIRONMENT=staging; fi
python3 "$REPO_ROOT/dev_setup/package_lightburn_extension.py" --output "$BUILD_DIR/lightburn-extension.zip" \
  --origin "$PUBLIC_BASE_URL" --environment "$EXTENSION_ENVIRONMENT" --guide-output "$BUILD_DIR/lightburn-extension.html"
aws s3 cp "$BUILD_DIR/lightburn-extension.zip" "s3://$STATIC_BUCKET/web/downloads/mopa-lightburn-extension-beta.zip" \
  --content-type application/zip --cache-control no-cache --region "$REGION" --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/lightburn-extension-guide.css" "s3://$STATIC_BUCKET/web/lightburn-extension-guide.css" \
  --content-type text/css --cache-control no-cache --region "$REGION" --only-show-errors
aws s3 cp "$BUILD_DIR/lightburn-extension.html" "s3://$STATIC_BUCKET/web/lightburn-extension.html" \
  --content-type text/html --cache-control no-cache --region "$REGION" --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/lightburn-palette-model.js" "s3://$STATIC_BUCKET/web/lightburn-palette-model.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/lightburn-processing-model.js" "s3://$STATIC_BUCKET/web/lightburn-processing-model.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/lightburn-processing-import.js" "s3://$STATIC_BUCKET/web/lightburn-processing-import.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/lightburn-palette-import.js" "s3://$STATIC_BUCKET/web/lightburn-palette-import.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/lightburn-palette-import.css" "s3://$STATIC_BUCKET/web/lightburn-palette-import.css" \
  --region "$REGION" --content-type text/css --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/vault.html" "s3://$STATIC_BUCKET/web/vault.html" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/vault.js" "s3://$STATIC_BUCKET/web/vault.js" \
  --region "$REGION" --content-type application/javascript --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/community-set" "s3://$STATIC_BUCKET/web/community-set" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/experimental-laboratories" "s3://$STATIC_BUCKET/web/experimental-laboratories" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/release-story-v1.js" "s3://$STATIC_BUCKET/web/release-story-v1.js" \
  --region "$REGION" --content-type application/javascript --cache-control public,max-age=31536000,immutable --only-show-errors
aws s3 cp "$REPO_ROOT/serverless_web/release-story.html" "s3://$STATIC_BUCKET/web/release-story" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/changelog" "s3://$STATIC_BUCKET/web/changelog" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
# Upload release-story media sequentially so large video transfers do not
# compete for local CPU, disk, and network resources during deployment.
for media_file in "$REPO_ROOT"/serverless_web/release-story-media/*; do
  media_name="$(basename "$media_file")"
  case "$media_name" in
    *.jpeg|*.jpg) media_type="image/jpeg"; media_cache_control="no-cache" ;;
    *.png) media_type="image/png"; media_cache_control="no-cache" ;;
    *.svg) media_type="image/svg+xml"; media_cache_control="no-cache" ;;
    *.mp4) media_type="video/mp4"; media_cache_control="public,max-age=604800" ;;
    *.mov) media_type="video/quicktime"; media_cache_control="public,max-age=604800" ;;
    *) continue ;;
  esac
  aws s3 cp "$media_file" "s3://$STATIC_BUCKET/web/release-story-media/$media_name" \
    --region "$REGION" --content-type "$media_type" --cache-control "$media_cache_control" --only-show-errors
done
for route in laser-engraving-tool color-laser-engraving-tool depthmap-relief-engraving-tool; do
  aws s3 cp "$BUILD_DIR/seo/$route" "s3://$STATIC_BUCKET/web/$route" \
    --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
done
aws s3 cp "$BUILD_DIR/seo/sitemap.xml" "s3://$STATIC_BUCKET/web/sitemap.xml" \
  --region "$REGION" --content-type application/xml --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/seo/robots.txt" "s3://$STATIC_BUCKET/web/robots.txt" \
  --region "$REGION" --content-type text/plain --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/docs/index.html" "s3://$STATIC_BUCKET/web/docs" \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/docs/" "s3://$STATIC_BUCKET/web/docs/" --recursive --exclude index.html \
  --region "$REGION" --content-type text/html --cache-control no-cache --only-show-errors
# Explicitly remove retired documentation routes. Recursive copy does not delete
# objects that are no longer present in the generated documentation catalog.
if [ "${SERVERLESS_REMOVE_RETIRED_DOCS:-true}" = "true" ]; then
  aws s3 rm "s3://$STATIC_BUCKET/web/docs/glyph-mosaic-filter" \
    --region "$REGION" --only-show-errors
fi
aws s3 cp "$REPO_ROOT/static/docs/" "s3://$STATIC_BUCKET/web/static/docs/" --recursive \
  --region "$REGION" --cache-control no-cache --only-show-errors
aws s3 cp "$BUILD_DIR/config.json" "s3://$STATIC_BUCKET/web/config.json" \
  --region "$REGION" --content-type application/json --cache-control no-store --only-show-errors
aws cloudfront create-invalidation --distribution-id "$DISTRIBUTION_ID" --paths '/*' >/dev/null

echo "Authenticated $ENVIRONMENT_LABEL web deployed: $WEB_URL"
echo "API: $API_URL"
echo "CloudFront preview: $CLOUDFRONT_URL"
