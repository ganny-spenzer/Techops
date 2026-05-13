#!/bin/bash
set -e

echo "=== Debezium MySQL CDC Startup Script ==="
echo "Starting at $(date)"

required_vars=("S3_CONFIG_BUCKET" "S3_CONFIG_KEY" "AWS_REGION" "DB_HOSTNAME" "DB_USERNAME" "DB_PASSWORD")
for var in "${required_vars[@]}"; do
    if [ -z "${!var}" ]; then
        echo "ERROR: Required environment variable $var is not set"
        exit 1
    fi
done

export RANDOM_SERVER_ID=$((200000 + RANDOM % 100000))
echo "Generated unique server ID: $RANDOM_SERVER_ID"

echo "✓ Environment variables validated"

echo "Testing AWS IAM access..."
aws sts get-caller-identity --region "$AWS_REGION" || {
    echo "ERROR: Failed to authenticate with AWS. Check ECS task role permissions."
    exit 1
}
echo "✓ IAM access confirmed"

echo "Downloading Debezium configuration from s3://${S3_CONFIG_BUCKET}/${S3_CONFIG_KEY}..."
aws s3 cp "s3://${S3_CONFIG_BUCKET}/${S3_CONFIG_KEY}" /tmp/debezium-config-template.properties --region "$AWS_REGION" || {
    echo "ERROR: Failed to download configuration from S3"
    exit 1
}
echo "✓ Configuration downloaded"

echo "Injecting runtime configuration..."
mkdir -p /debezium/config
mkdir -p /debezium/data

# Clean any stale offset/history files from the base image
rm -f /debezium/data/offsets.dat
rm -f /debezium/data/dbhistory.dat
envsubst < /tmp/debezium-config-template.properties > /debezium/config/application.properties

echo "✓ Configuration prepared at /debezium/config/application.properties"

# Derive instance name from S3_CONFIG_KEY (e.g. debezium/bruno/application.properties -> bruno)
INSTANCE_NAME=$(echo "$S3_CONFIG_KEY" | cut -d'/' -f2)
S3_OFFSET_PATH="s3://${S3_CONFIG_BUCKET}/debezium/${INSTANCE_NAME}/offsets.dat"
S3_HISTORY_PATH="s3://${S3_CONFIG_BUCKET}/debezium/${INSTANCE_NAME}/dbhistory.dat"

echo "=== Restoring offset and history files ==="

# Restore offsets.dat from S3 if it exists
if aws s3 ls "$S3_OFFSET_PATH" --region "$AWS_REGION" > /dev/null 2>&1; then
    echo "Found existing offset file in S3, downloading..."
    aws s3 cp "$S3_OFFSET_PATH" /debezium/data/offsets.dat --region "$AWS_REGION"
    echo "✓ Offset file restored from S3"
else
    echo "No existing offset file found in S3, starting fresh"
fi

# Restore dbhistory.dat from S3 if it exists
if aws s3 ls "$S3_HISTORY_PATH" --region "$AWS_REGION" > /dev/null 2>&1; then
    echo "Found existing history file in S3, downloading..."
    aws s3 cp "$S3_HISTORY_PATH" /debezium/data/dbhistory.dat --region "$AWS_REGION"
    echo "✓ History file restored from S3"
else
    echo "No existing history file found in S3, starting fresh"
fi

# Background job to periodically sync offset and history files to S3
sync_to_s3() {
    while true; do
        sleep 60
        if [ -f /debezium/data/offsets.dat ]; then
            aws s3 cp /debezium/data/offsets.dat "$S3_OFFSET_PATH" --region "$AWS_REGION" --quiet 2>/dev/null || true
        fi
        if [ -f /debezium/data/dbhistory.dat ]; then
            aws s3 cp /debezium/data/dbhistory.dat "$S3_HISTORY_PATH" --region "$AWS_REGION" --quiet 2>/dev/null || true
        fi
    done
}
sync_to_s3 &
SYNC_PID=$!
echo "✓ Background S3 sync started (PID: $SYNC_PID)"

# Upload files to S3 on shutdown
cleanup() {
    echo "=== Shutting down: uploading offset and history files to S3 ==="
    if [ -f /debezium/data/offsets.dat ]; then
        aws s3 cp /debezium/data/offsets.dat "$S3_OFFSET_PATH" --region "$AWS_REGION" || true
        echo "✓ Offset file uploaded to S3"
    fi
    if [ -f /debezium/data/dbhistory.dat ]; then
        aws s3 cp /debezium/data/dbhistory.dat "$S3_HISTORY_PATH" --region "$AWS_REGION" || true
        echo "✓ History file uploaded to S3"
    fi
    kill $SYNC_PID 2>/dev/null || true
    echo "=== Cleanup complete ==="
}
trap cleanup SIGTERM SIGINT EXIT

echo "=== Configuration Preview (sanitized) ==="
sed 's/\(password\|secret\|key\)=.*/\1=***REDACTED***/gi' /debezium/config/application.properties

echo "=== Starting Debezium Server ==="
cd /debezium
/debezium/run.sh &
DEBEZIUM_PID=$!

# Wait for Debezium to exit
wait $DEBEZIUM_PID
EXIT_CODE=$?

echo "Debezium exited with code: $EXIT_CODE"
exit $EXIT_CODE
